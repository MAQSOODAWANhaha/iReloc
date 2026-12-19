import Foundation
import GeoKit

public struct ProtocolEvent: Identifiable, Sendable {
    public let id = UUID()
    /// Correlates a run across network changes and accessory reconnects.
    var sessionID: UUID?
    /// Local filter metadata. The original sample is exported only once.
    var isDeviationTransition = false
    public let timestamp: Date
    public let name: String
    public let detail: String
    public let isError: Bool

    public init(timestamp: Date = Date(), name: String, detail: String, isError: Bool = false) {
        self.timestamp = timestamp
        self.name = name
        self.detail = detail
        self.isError = isError
    }
}

/// Stable categories for diagnostics. Localized error text stays on the device.
enum ProtocolFailureKind: String {
    case timeout
    case socketIO = "socket_io"
    case socketClosed = "socket_closed"
    case protocolError = "protocol_error"
    case linkReset = "link_reset"
    case authenticationFailed = "authentication_failed"
    case identificationRejected = "identification_rejected"
    case transportIncompatible = "transport_incompatible"
    case transportUnavailable = "transport_unavailable"
    case other

    init(_ error: Error) {
        guard let failure = error as? IAP2LinkError else {
            // RLStreamSocket and RLIAP2Wire also propagate NSError directly.
            // Only interpret RLErrorCode values in their own domain.
            let underlying = error as NSError
            guard underlying.domain == RLErrorDomain else { self = .other; return }
            switch underlying.code {
            case 2002: self = .socketIO
            case 2003: self = .timeout
            case 2004: self = .socketClosed
            case 4001: self = .protocolError
            default: self = .other
            }
            return
        }
        switch failure {
        case .timeout: self = .timeout
        case .protocolError: self = .protocolError
        case .linkReset: self = .linkReset
        case .authenticationFailed: self = .authenticationFailed
        case .identificationRejected: self = .identificationRejected
        }
    }
}

public struct SessionSnapshot: Equatable, Sendable {
    public var isRunning: Bool = false
    public var mode: SessionMode = .send
    public var linkReady: Bool = false
    public var identified: Bool = false
    public var authenticated: Bool = false
    public var activeSentences: [UInt16] = []
    public var packetsAcknowledged: Int = 0
    public var lastError: String? = nil
    private(set) var locationSubscriptionID: UUID?
    private(set) var minimumUpdateInterval: TimeInterval = 0

    public init() {}

    enum SubscriptionChange: Equatable {
        case requested, withdrawn, inactive
    }

    @discardableResult
    mutating func updateSubscription(
        _ sentences: Set<UInt16>, acknowledgements: LocationAcknowledgements,
        minimumIntervals: [UInt16: TimeInterval] = [:]
    ) -> SubscriptionChange {
        let wasSubscribed = !activeSentences.isEmpty
        activeSentences = sentences.sorted()
        // The next location message is due when any of the requested sentences is due.
        minimumUpdateInterval = sentences.map { minimumIntervals[$0] ?? 0.25 }.min() ?? 0
        locationSubscriptionID = acknowledgements.setSubscribed(!sentences.isEmpty)
        if !sentences.isEmpty { return .requested }
        return wasSubscribed ? .withdrawn : .inactive
    }

    mutating func completeSuccessfully(packetCount: Int) {
        packetsAcknowledged = packetCount
        lastError = nil
    }

    /// The duration can run out during a reconnect backoff. An error from that gap does not turn
    /// a working session into a failure, but one that never delivered a packet did fail.
    mutating func completeAtDeadline() {
        if packetsAcknowledged > 0 { lastError = nil }
    }
}

public enum SessionMode: String, Sendable {
    case probe
    case send
}

public struct SessionConfiguration: Sendable {
    public var mode: SessionMode
    public var intervalSeconds: TimeInterval
    /// 0 means run continuously until stopped manually.
    public var durationSeconds: TimeInterval

    public init(
        mode: SessionMode = .send,
        intervalSeconds: TimeInterval = 1.0,
        durationSeconds: TimeInterval = 0
    ) {
        self.mode = mode
        self.intervalSeconds = max(1.0, intervalSeconds)
        self.durationSeconds = max(0, durationSeconds)
    }
}

/// Thread-safe holder for live target coordinates while a session is streaming.
public final class LiveLocationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TargetLocation

    public init(_ initial: TargetLocation) {
        self.current = initial
    }

    public func get() -> TargetLocation {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    public func set(_ location: TargetLocation) {
        lock.lock()
        current = location
        lock.unlock()
    }
}

/// Runs iAP2 / MFi / NMEA through a software-only local accessory endpoint, hardened for
/// multi-hour continuous background operation (monotonic clocks, zero busy-wait polling,
/// background micro-jitter, and endless capped exponential backoff for transient disruptions).
public final class AccessoryLocationSession: @unchecked Sendable {
    public typealias EventCallback = @Sendable (ProtocolEvent) -> Void
    public typealias SnapshotCallback = @Sendable (SessionSnapshot) -> Void

    public let id: UUID
    private let queue = DispatchQueue(label: "com.ireloc.session", qos: .userInitiated)
    private let stateLock = NSLock()
    private let locationAcknowledgements = LocationAcknowledgements()
    let activityDiagnostics = LocationActivityDiagnostics()
    private let sleepCondition = NSCondition()
    private var cancelled = false
    private var wakeReconnectRequested = false
    private var runGeneration: UInt64 = 0
    private var isLoopActive = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeLink: IAP2Link?
    private var activeSocket: RLStreamSocket?
    private var activeVirtualTransport: RLVirtualAccessoryTransport?
    private var coreLocationConfirmed = false
    private var microJitterEnabled = false
    private var fastBurstUntil: TimeInterval = 0
    private var pendingKalmanReset = false
    private var burstMotionPacketsRemaining = 0
    private var pendingReconnectReason: String?
    private var fallbackRealLocation: TargetLocation?
    private var telemetrySynthesizer = NMEATelemetrySynthesizer()

    public let locationBox: LiveLocationBox
    private let trajectoryDriver: TrajectoryDriver?
    private let joystickDriver: JoystickDriver?
    private let onEvent: EventCallback
    private let onSnapshot: SnapshotCallback
    private let onTrajectoryProgress: (@Sendable (TrajectoryProgress) -> Void)?
    private let onJoystickProgress: (@Sendable (JoystickProgress) -> Void)?
    private let onAuthenticated: (@Sendable () -> Void)?
    private let onLocationRequested: (@Sendable () -> Void)?
    private let onLocationStopped: (@Sendable () -> Void)?
    private let onLocationSubscriptionWithdrawn: (@Sendable () -> Void)?
    private let onSubscriptionRestarted: (@Sendable () -> Void)?
    private let onReconnecting: (@Sendable () -> Void)?

    public init(
        id: UUID = UUID(),
        initialLocation: TargetLocation,
        microJitterEnabled: Bool = false,
        trajectoryDriver: TrajectoryDriver? = nil,
        joystickDriver: JoystickDriver? = nil,
        onEvent: @escaping EventCallback,
        onSnapshot: @escaping SnapshotCallback,
        onTrajectoryProgress: (@Sendable (TrajectoryProgress) -> Void)? = nil,
        onJoystickProgress: (@Sendable (JoystickProgress) -> Void)? = nil,
        onAuthenticated: (@Sendable () -> Void)? = nil,
        onLocationRequested: (@Sendable () -> Void)? = nil,
        onLocationStopped: (@Sendable () -> Void)? = nil,
        onLocationSubscriptionWithdrawn: (@Sendable () -> Void)? = nil,
        onSubscriptionRestarted: (@Sendable () -> Void)? = nil,
        onReconnecting: (@Sendable () -> Void)? = nil
    ) {
        self.id = id
        self.locationBox = LiveLocationBox(initialLocation)
        self.microJitterEnabled = microJitterEnabled
        self.trajectoryDriver = trajectoryDriver
        self.joystickDriver = joystickDriver
        self.onEvent = onEvent
        self.onSnapshot = onSnapshot
        self.onTrajectoryProgress = onTrajectoryProgress
        self.onJoystickProgress = onJoystickProgress
        self.onAuthenticated = onAuthenticated
        self.onLocationRequested = onLocationRequested
        self.onLocationStopped = onLocationStopped
        self.onLocationSubscriptionWithdrawn = onLocationSubscriptionWithdrawn
        self.onSubscriptionRestarted = onSubscriptionRestarted
        self.onReconnecting = onReconnecting
    }

    private static var monotonicNow: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    /// Returns the live expected target coordinate (moving trajectory/joystick point when active,
    /// otherwise the static target coordinate) for accurate CoreLocation lock verification.
    public func currentComparisonLocation() -> TargetLocation {
        trajectoryDriver?.currentTargetLocation()
            ?? joystickDriver?.currentTargetLocation()
            ?? locationBox.get()
    }

    public func isTrajectoryWaitingForLock() -> Bool {
        trajectoryDriver?.isWaitingForLock()
            ?? joystickDriver?.isWaitingForLock()
            ?? false
    }

    /// Updates whether iOS CoreLocation has confirmed `isProducedByAccessory == true` for the target.
    public func markCoreLocationConfirmed(_ confirmed: Bool) {
        stateLock.lock()
        coreLocationConfirmed = confirmed
        let sock = activeSocket
        stateLock.unlock()
        if confirmed {
            if trajectoryDriver?.releaseStartLock() == true {
                emitEvent("trajectory_lock_released")
            }
            if joystickDriver?.releaseStartLock() == true {
                emitEvent("joystick_lock_released")
            }
            sock?.nudge()
        } else {
            if trajectoryDriver?.holdForRelock() == true {
                emitEvent("trajectory_held_for_relock")
            }
            if joystickDriver?.holdForRelock() == true {
                emitEvent("joystick_held_for_relock")
            }
        }
    }

    public func setTrajectoryPaused(_ paused: Bool) {
        trajectoryDriver?.setPaused(paused)
        stateLock.lock()
        let sock = activeSocket
        stateLock.unlock()
        sock?.nudge()
    }

    public func setTrajectorySpeed(_ mps: Double) {
        trajectoryDriver?.setTargetSpeed(mps)
    }

    public func setTrajectoryPreset(_ preset: RouteTransportPreset) {
        trajectoryDriver?.setPreset(preset)
    }

    public func setTrajectoryLoopMode(_ mode: RouteLoopMode) {
        trajectoryDriver?.setLoopMode(mode)
    }

    public func setTrajectoryRealisticMotion(_ enabled: Bool) {
        trajectoryDriver?.setRealisticMotionEnabled(enabled)
        joystickDriver?.setRealisticMotionEnabled(enabled)
    }

    public func setTrajectoryBriefStops(_ enabled: Bool) {
        trajectoryDriver?.setBriefStopsEnabled(enabled)
    }

    public func setJoystickVector(magnitude: Double, headingDegrees: Double?) {
        let shouldNudge = joystickDriver?.setInput(magnitude: magnitude, headingDegrees: headingDegrees) ?? false
        if shouldNudge {
            stateLock.lock()
            let sock = activeSocket
            stateLock.unlock()
            sock?.nudge()
        }
    }

    public func setJoystickSpeed(_ mps: Double) {
        joystickDriver?.setMaxSpeed(mps)
    }

    public func setJoystickCruiseLocked(_ locked: Bool) {
        joystickDriver?.setCruiseLocked(locked)
        stateLock.lock()
        let sock = activeSocket
        stateLock.unlock()
        sock?.nudge()
    }

    public func updateJoystickAltitude(_ altitude: Double) {
        joystickDriver?.updateAltitude(altitude)
    }

    /// Toggles stationary sub-meter GPS micro-jitter directly on the session thread (no main-thread timer).
    public func setMicroJitterEnabled(_ enabled: Bool) {
        stateLock.lock()
        microJitterEnabled = enabled
        let sock = activeSocket
        stateLock.unlock()
        sock?.nudge()
    }

    /// Stores the most recent known internal real location so stop-time accuracy degradation
    /// can gently hand control back to `locationd` indoors without user intervention.
    public func setFallbackRealLocation(_ location: TargetLocation?) {
        stateLock.lock()
        fallbackRealLocation = location
        stateLock.unlock()
    }

    /// Requests a temporary high-cadence NMEA acquisition burst (5 Hz)
    /// so `locationd` locks onto the external accessory GPS as rapidly as possible.
    public func triggerFastBurst(seconds: TimeInterval = 15.0) {
        stateLock.lock()
        fastBurstUntil = max(fastBurstUntil, Self.monotonicNow + seconds)
        let sock = activeSocket
        stateLock.unlock()
        sock?.nudge()
    }

    /// Wakes the streaming loop immediately on coordinate change, running a high-authority
    /// fast acquisition burst without dropping external GPS lock via void-fix frames.
    public func notifyLocationUpdated(resetKalman: Bool = false, burstSeconds: TimeInterval = 12.0) {
        resetLocationAcknowledgements()
        stateLock.lock()
        coreLocationConfirmed = false
        if resetKalman {
            pendingKalmanReset = true
            burstMotionPacketsRemaining = max(burstMotionPacketsRemaining, 2)
        }
        fastBurstUntil = max(fastBurstUntil, Self.monotonicNow + burstSeconds)
        let sock = activeSocket
        stateLock.unlock()
        sock?.nudge()
    }

    func resetLocationAcknowledgements() {
        locationAcknowledgements.reset()
    }

    var acknowledgedPacketCount: Int { locationAcknowledgements.total }

    func locationAcknowledgementStatus(for snapshot: SessionSnapshot) -> (total: Int, ready: Bool) {
        locationAcknowledgements.status(for: snapshot.activeSentences.isEmpty ? nil : snapshot.locationSubscriptionID)
    }

    func hasCurrentLocationAcknowledgements(for snapshot: SessionSnapshot) -> Bool {
        locationAcknowledgementStatus(for: snapshot).ready
    }

    /// Requests a clean iAP2 link reset & immediate reconnect (e.g. if `0xFFFA` or lock stalls).
    public func requestLinkReconnect(reason: String) {
        stateLock.lock()
        pendingReconnectReason = reason
        let sock = activeSocket
        stateLock.unlock()
        sock?.nudge()
        wakeBackoffSleep()
    }

    /// Interrupts any exponential reconnect backoff immediately (e.g. when returning to foreground).
    public func wakeForImmediateReconnect() {
        wakeBackoffSleep()
    }

    private func wakeBackoffSleep() {
        sleepCondition.lock()
        wakeReconnectRequested = true
        sleepCondition.broadcast()
        sleepCondition.unlock()
    }

    private func consumeReconnectReason() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let reason = pendingReconnectReason
        pendingReconnectReason = nil
        return reason
    }

    private func isFastBurstActive(now: TimeInterval) -> Bool {
        stateLock.lock()
        let confirmed = coreLocationConfirmed
        let burstDeadline = fastBurstUntil
        stateLock.unlock()
        return !confirmed && now < burstDeadline
    }

    private func isConfirmedAndJitter() -> (confirmed: Bool, jitter: Bool) {
        stateLock.lock()
        let result = (coreLocationConfirmed, microJitterEnabled)
        stateLock.unlock()
        return result
    }

    /// Uses the same MFi / NMEA session and refresh workflow over a software-only endpoint.
    public func start(configuration: SessionConfiguration, mfiSigner: RLMFiSigner) {
        let myGeneration = resetCancellation(markLoopActive: true)
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.markLoopFinished(forGeneration: myGeneration) }
            self.locationAcknowledgements.beginRun()
            // Wall-clock deadline respects real elapsed time across device sleep / screen lock.
            let wallDeadline = configuration.durationSeconds > 0
                ? Date().addingTimeInterval(configuration.durationSeconds) : nil
            var finalSnapshot = SessionSnapshot()
            finalSnapshot.mode = configuration.mode
            finalSnapshot.isRunning = true
            self.onSnapshot(finalSnapshot)
            var shouldReconnect = true
            var consecutiveFailures = 0
            while shouldReconnect && !self.isCancelled(forGeneration: myGeneration) {
                if let wallDeadline, Date() >= wallDeadline {
                    finalSnapshot.completeAtDeadline()
                    break
                }
                var reconnectDelay: TimeInterval = 0.5
                do {
                    let transport = try RLVirtualAccessoryTransport(
                        eventHandler: self.transportEventHandler,
                        shouldCancel: { [weak self] in
                            self?.isCancelled(forGeneration: myGeneration) ?? true
                        }
                    )
                    self.stateLock.lock()
                    self.activeVirtualTransport = transport
                    let cancelled = self.cancelled || self.runGeneration != myGeneration
                    self.stateLock.unlock()
                    defer {
                        // Only the session worker waits. Cancellation must still unblock I/O immediately.
                        transport.closeAndWait()
                        self.stateLock.lock()
                        self.activeVirtualTransport = nil
                        self.stateLock.unlock()
                    }
                    if cancelled { break }
                    let outcome = self.runOnSocket(
                        socket: transport.socket, configuration: configuration, mfiSigner: mfiSigner,
                        initialSnapshot: finalSnapshot, overallWallDeadline: wallDeadline,
                        keepRunningOnExit: true, generation: myGeneration
                    )
                    switch outcome {
                    case .completed(let count):
                        finalSnapshot.completeSuccessfully(packetCount: count)
                        shouldReconnect = false
                    case .fatalError(let message):
                        finalSnapshot.lastError = message
                        shouldReconnect = false
                    case .reconnectRequested(let reason, let count):
                        finalSnapshot.packetsAcknowledged = count
                        consecutiveFailures = 0
                        reconnectDelay = 0.4
                        self.onReconnecting?()
                        self.emitEvent("virtual_accessory_reconnecting", details: ["reason": reason])
                    case .recoverableError(let error, let didSendPackets, let count):
                        finalSnapshot.packetsAcknowledged = count
                        if didSendPackets {
                            consecutiveFailures = 0
                            reconnectDelay = 0.5
                        } else {
                            consecutiveFailures += 1
                            reconnectDelay = min(30.0, 0.5 * pow(2.0, Double(min(consecutiveFailures - 1, 6))))
                        }
                        self.onReconnecting?()
                        self.emitEvent("virtual_accessory_reconnecting", details: [
                            "reason": error.localizedDescription,
                            "error_kind": ProtocolFailureKind(error).rawValue,
                            "backoff_s": reconnectDelay,
                        ])
                    }
                } catch {
                    let nsError = error as NSError
                    if nsError.domain == RLVirtualAccessoryErrorDomain &&
                        nsError.code == RLVirtualAccessoryErrorCode.cancelled.rawValue {
                        shouldReconnect = false
                        break
                    }
                    let message = error.localizedDescription
                    // Only stop permanently for incompatible framework/ABI errors.
                    // Transient failures (e.g. accessoryd restart / screen-lock transition) keep retrying
                    // with capped exponential backoff so multi-hour sessions self-heal automatically.
                    let isPermanent = nsError.domain == RLVirtualAccessoryErrorDomain &&
                        nsError.code == RLVirtualAccessoryErrorCode.incompatible.rawValue
                    let kind: ProtocolFailureKind = nsError.domain == RLVirtualAccessoryErrorDomain
                        ? (isPermanent ? .transportIncompatible : .transportUnavailable)
                        : ProtocolFailureKind(error)
                    consecutiveFailures += 1
                    self.emitEvent("virtual_accessory_error", details: [
                        "detail": message,
                        "error_kind": kind.rawValue,
                        "attempt": consecutiveFailures,
                    ], isError: true)
                    if isPermanent {
                        finalSnapshot.lastError = message
                        shouldReconnect = false
                    } else {
                        finalSnapshot.lastError = message
                        self.onSnapshot(finalSnapshot)
                        self.onReconnecting?()
                        reconnectDelay = min(30.0, 0.5 * pow(2.0, Double(min(consecutiveFailures - 1, 6))))
                    }
                }
                if shouldReconnect && !self.isCancelled(forGeneration: myGeneration) {
                    self.sleepCondition.lock()
                    self.wakeReconnectRequested = false
                    self.sleepCondition.unlock()
                    self.sleepCancellable(reconnectDelay, wallDeadline: wallDeadline, generation: myGeneration)
                }
            }
            finalSnapshot.isRunning = false
            self.onSnapshot(finalSnapshot)
        }
    }

    /// Starts directly over an already-connected socket (used for loopback unit testing).
    public func start(
        socket: RLStreamSocket,
        configuration: SessionConfiguration,
        mfiSigner: RLMFiSigner,
        completion: (() -> Void)? = nil
    ) {
        let myGeneration = resetCancellation(markLoopActive: true)
        queue.async { [weak self] in
            defer {
                self?.markLoopFinished(forGeneration: myGeneration)
                completion?()
            }
            self?.locationAcknowledgements.beginRun()
            _ = self?.runOnSocket(
                socket: socket,
                configuration: configuration,
                mfiSigner: mfiSigner,
                initialSnapshot: SessionSnapshot(),
                generation: myGeneration
            )
        }
    }

    public func stop() {
        stateLock.lock()
        cancelled = true
        let stopGeneration = runGeneration
        let hasActiveLink = (activeLink != nil)
        let sock = activeSocket
        stateLock.unlock()

        wakeBackoffSleep()
        sock?.nudge()

        if !hasActiveLink {
            forceCloseActiveTransports()
            return
        }

        // Give `runOnSocket` up to 0.9s to flush degraded/void NMEA and an iAP2 RST control packet
        // so iOS immediately detaches the external GPS accessory, then force-close as a failsafe.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let sameRunAndCancelled = (self.runGeneration == stopGeneration && self.cancelled)
            self.stateLock.unlock()
            if sameRunAndCancelled {
                self.forceCloseActiveTransports()
            }
        }
    }

    /// Wait for the worker, including the transport cleanup, before starting a replacement.
    public func stopAndWait() async {
        stop()
        await withCheckedContinuation { continuation in
            stateLock.lock()
            if !isLoopActive {
                stateLock.unlock()
                continuation.resume()
                return
            }
            stopWaiters.append(continuation)
            stateLock.unlock()
        }
    }

    private func markLoopFinished(forGeneration generation: UInt64) {
        stateLock.lock()
        guard runGeneration == generation else {
            stateLock.unlock()
            return
        }
        isLoopActive = false
        let waiters = stopWaiters
        stopWaiters.removeAll()
        stateLock.unlock()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func forceCloseActiveTransports() {
        stateLock.lock()
        let link = activeLink
        let virtualTransport = activeVirtualTransport
        stateLock.unlock()

        link?.close()
        virtualTransport?.close()
    }

    @discardableResult
    private func resetCancellation(markLoopActive: Bool = false) -> UInt64 {
        stateLock.lock()
        cancelled = false
        pendingKalmanReset = false
        burstMotionPacketsRemaining = 0
        pendingReconnectReason = nil
        runGeneration &+= 1
        let gen = runGeneration
        if markLoopActive {
            isLoopActive = true
        }
        stateLock.unlock()

        sleepCondition.lock()
        wakeReconnectRequested = false
        sleepCondition.unlock()
        return gen
    }

    private func isCancelled() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelled
    }

    private func isCancelled(forGeneration generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelled || runGeneration != generation
    }

    private func shouldInterruptLink(forGeneration generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelled || runGeneration != generation || pendingReconnectReason != nil
    }

    private static func sanitizeJSONValue(_ value: Any) -> Any {
        switch value {
        case let number as Double:
            return number.isFinite ? number : NSNull()
        case let number as Float:
            return number.isFinite ? number : NSNull()
        case let number as NSNumber:
            let d = number.doubleValue
            return d.isFinite ? number : NSNull()
        case let dict as [String: Any]:
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = sanitizeJSONValue(v)
            }
            return out
        case let array as [Any]:
            return array.map { sanitizeJSONValue($0) }
        case is String, is Bool, is NSNull:
            return value
        default:
            return String(describing: value)
        }
    }

    /// close() can report cleanup after the session is released. Keep only its log callback.
    var transportEventHandler: @Sendable (String, [String: Any]) -> Void {
        { [onEvent] name, details in
            onEvent(Self.makeEvent(name, details: details, isError: name == "virtual_accessory_cleanup_error"))
        }
    }

    private func emitEvent(_ name: String, details: [String: Any] = [:], isError: Bool = false) {
        onEvent(Self.makeEvent(name, details: details, isError: isError))
    }

    private static func makeEvent(_ name: String, details: [String: Any], isError: Bool) -> ProtocolEvent {
        var payload = details
        payload["event"] = name
        let sanitized = Self.sanitizeJSONValue(payload)
        let detailText: String
        if JSONSerialization.isValidJSONObject(sanitized),
           let jsonData = try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys]),
           let str = String(data: jsonData, encoding: .utf8) {
            detailText = str
        } else {
            detailText = "{\"event\":\"\(name)\"}"
        }
        return ProtocolEvent(name: name, detail: detailText, isError: isError)
    }

    private enum SocketRunOutcome {
        case completed(packetCount: Int)
        case reconnectRequested(String, packetCount: Int)
        case recoverableError(Error, didSendPackets: Bool, packetCount: Int)
        case fatalError(String)
    }

    /// Zero-CPU-wakeup condition wait for reconnect backoff; wakes immediately on cancel or resume.
    private func sleepCancellable(_ seconds: TimeInterval, wallDeadline: Date?, generation: UInt64) {
        let nowDate = Date()
        var targetDate = nowDate.addingTimeInterval(max(0.01, seconds))
        if let wallDeadline, wallDeadline < targetDate {
            targetDate = wallDeadline
        }
        sleepCondition.lock()
        defer { sleepCondition.unlock() }
        while !isCancelled(forGeneration: generation) && !wakeReconnectRequested {
            if Date() >= targetDate { break }
            _ = sleepCondition.wait(until: targetDate)
        }
        wakeReconnectRequested = false
    }

    private func runOnSocket(
        socket: RLStreamSocket,
        configuration: SessionConfiguration,
        mfiSigner: RLMFiSigner,
        initialSnapshot: SessionSnapshot,
        overallWallDeadline: Date? = nil,
        keepRunningOnExit: Bool = false,
        generation: UInt64
    ) -> SocketRunOutcome {
        var snapshot = initialSnapshot
        snapshot.isRunning = true
        snapshot.mode = configuration.mode
        let initialPacketCount = snapshot.packetsAcknowledged
        onSnapshot(snapshot)

        let link = IAP2Link(
            socket: socket,
            shouldCancel: { [weak self] in self?.shouldInterruptLink(forGeneration: generation) ?? true }
        ) { [weak self] event, details in
            self?.emitEvent(event, details: details)
        }

        stateLock.lock()
        activeLink = link
        activeSocket = socket
        pendingReconnectReason = nil
        coreLocationConfirmed = false
        pendingKalmanReset = false
        burstMotionPacketsRemaining = 0
        stateLock.unlock()

        defer {
            locationAcknowledgements.setSubscribed(false)
            link.close()
            stateLock.lock()
            activeLink = nil
            activeSocket = nil
            stateLock.unlock()
        }

        do {
            try link.handshake()
            snapshot.linkReady = true
            onSnapshot(snapshot)

            let startMonotonic = Self.monotonicNow
            let authDeadline = startMonotonic + 12.0
            let wallDeadline: Date? = overallWallDeadline ?? (
                configuration.durationSeconds > 0
                    ? Date().addingTimeInterval(configuration.durationSeconds)
                    : nil
            )

            var activeSentences = Set<UInt16>()
            var lastSent: [UInt16: TimeInterval] = [:]
            var minIntervals: [UInt16: TimeInterval] = [:]
            var sawLocationStopped = false
            var reachedNaturalExpiry = false

            while !isCancelled(forGeneration: generation) {
                if let reconnectReason = consumeReconnectReason() {
                    if snapshot.authenticated {
                        // Avoid emitting void NMEA before a reconnect so `locationd` doesn't
                        // immediately snap back to Wi-Fi/Cell during the brief link handoff.
                        link.sendReset()
                        emitEvent("iap2_link_reset_sent", details: ["reason": reconnectReason])
                        Thread.sleep(forTimeInterval: 0.04)
                    }
                    return .reconnectRequested(reconnectReason, packetCount: snapshot.packetsAcknowledged)
                }

                let now = Self.monotonicNow
                activityDiagnostics.record(.loop)
                if let wallDeadline, Date() >= wallDeadline {
                    reachedNaturalExpiry = true
                    break
                }
                if !(snapshot.authenticated && snapshot.identified) && now >= authDeadline {
                    throw IAP2LinkError.timeout("Accessory identification/authentication timed out")
                }

                // Event-driven poll slice: sleep cleanly until the next NMEA frame is actually due.
                // Incoming iAP2 frames, coordinate updates, reconnect requests, and stop() all wake
                // `poll()` in < 1 ms via the socket or wake pipe.
                var pollSlice: TimeInterval
                if !(snapshot.authenticated && snapshot.identified) {
                    pollSlice = min(0.5, max(0.01, authDeadline - now))
                } else if configuration.mode == .send,
                          !activeSentences.isEmpty {
                    let burstActive = isFastBurstActive(now: now)
                    stateLock.lock()
                    let hasKalmanReset = pendingKalmanReset
                    stateLock.unlock()
                    if hasKalmanReset {
                        pollSlice = 0.01
                    } else {
                        let effectiveInterval: TimeInterval
                        if let joy = joystickDriver {
                            effectiveInterval = joy.isActivelyMoving() ? min(configuration.intervalSeconds, 0.5) : min(configuration.intervalSeconds, 1.0)
                        } else if trajectoryDriver != nil {
                            effectiveInterval = min(configuration.intervalSeconds, 1.0)
                        } else {
                            effectiveInterval = configuration.intervalSeconds
                        }
                        let nextDue = activeSentences.map { id -> TimeInterval in
                            let last = lastSent[id] ?? -.infinity
                            let minReq = minIntervals[id] ?? 0.25
                            let required = burstActive ? max(0.25, minReq) : max(effectiveInterval, minReq)
                            return last.isFinite ? (last + required) : now
                        }.min() ?? (now + 1.0)
                        pollSlice = min(2.0, max(0.01, nextDue - now))
                    }
                } else {
                    pollSlice = 1.0
                }
                if let wallDeadline {
                    let wallRemaining = wallDeadline.timeIntervalSinceNow
                    pollSlice = min(pollSlice, max(0.01, wallRemaining))
                }

                var incomingTimeout = pollSlice
                var processedCount = 0
                while !isCancelled(forGeneration: generation), processedCount < 16, let message = try link.receive(timeout: incomingTimeout) {
                    processedCount += 1
                    incomingTimeout = 0.001
                    let fields = try RLIAP2Parameter.parseParameters(from: message.body)
                    emitEvent("message", details: [
                        "identifier": String(format: "0x%04x", message.identifier),
                        "parameters": fields.map { ["id": Int($0.identifier), "bytes": $0.data.count] },
                    ])

                    switch message.identifier {
                    case 0x1D00: // StartIdentification
                        let idMsg = try NMEAGenerator.identificationMessage()
                        try link.send(idMsg)

                    case 0x1D02: // IdentificationAccepted
                        snapshot.identified = true
                        onSnapshot(snapshot)
                        emitEvent("identification_accepted")

                    case 0x1D03: // IdentificationRejected
                        let rejectedIds = fields.map { Int($0.identifier) }
                        throw IAP2LinkError.identificationRejected("Identification rejected: \(rejectedIds)")

                    case 0xAA00: // RequestAuthenticationCertificate
                        let certBody = RLIAP2Parameter.encode(0, data: mfiSigner.certificateContainerData)
                        try link.send(RLIAP2Message(identifier: 0xAA01, body: certBody))

                    case 0xAA02: // RequestAuthenticationChallengeResponse
                        let challenges = fields.filter { $0.identifier == 0 }.map(\.data)
                        guard challenges.count == 1 else {
                            throw IAP2LinkError.protocolError("Invalid authentication challenge parameters")
                        }
                        let signature = try mfiSigner.signChallenge(challenges[0])
                        let sigBody = RLIAP2Parameter.encode(0, data: signature)
                        try link.send(RLIAP2Message(identifier: 0xAA03, body: sigBody))

                    case 0xAA05: // AuthenticationSucceeded
                        snapshot.authenticated = true
                        snapshot.lastError = nil
                        onSnapshot(snapshot)
                        emitEvent("authentication_succeeded")
                        onAuthenticated?()

                    case 0xAA04: // AuthenticationFailed
                        throw IAP2LinkError.authenticationFailed("Accessory authentication failed (0xAA04)")

                    case 0xFFFA: // StartLocationInformation
                        activeSentences = Set(
                            fields
                                .filter { ($0.identifier == 1 || $0.identifier == 2) && $0.data.isEmpty }
                                .map(\.identifier)
                        )
                        minIntervals.removeAll()
                        var minIntervalsMsLog: [String: Int] = [:]
                        for field in fields where (field.identifier == 0x8001 || field.identifier == 0x8002) && field.data.count == 4 {
                            let ms = field.data.withUnsafeBytes { ptr -> UInt32 in
                                let raw = ptr.loadUnaligned(as: UInt32.self)
                                return UInt32(bigEndian: raw)
                            }
                            let sid = field.identifier - 0x8000
                            minIntervals[sid] = max(0.2, Double(ms) / 1000.0)
                            minIntervalsMsLog["\(sid)"] = Int(ms)
                        }
                        lastSent.removeAll()
                        stateLock.lock()
                        pendingKalmanReset = false
                        burstMotionPacketsRemaining = 0
                        stateLock.unlock()
                        let change = snapshot.updateSubscription(
                            activeSentences, acknowledgements: locationAcknowledgements, minimumIntervals: minIntervals
                        )
                        if change == .requested { triggerFastBurst(seconds: 15.0) }
                        onSnapshot(snapshot)
                        emitEvent("location_requested", details: [
                            "sentences": snapshot.activeSentences.map(Int.init),
                            "min_intervals_ms": minIntervalsMsLog,
                        ])
                        switch change {
                        case .requested:
                            onLocationRequested?()
                            if sawLocationStopped {
                                sawLocationStopped = false
                                onSubscriptionRestarted?()
                            }
                        case .withdrawn:
                            // Losing the last supported sentence isn't an explicit 0xFFFC.
                            onLocationSubscriptionWithdrawn?()
                        case .inactive:
                            break
                        }

                    case 0xFFFC: // StopLocationInformation
                        sawLocationStopped = true
                        activeSentences.removeAll()
                        snapshot.updateSubscription([], acknowledgements: locationAcknowledgements)
                        onSnapshot(snapshot)
                        emitEvent("location_stopped")
                        onLocationStopped?()

                    default:
                        break
                    }
                }

                if configuration.mode == .send,
                   snapshot.identified,
                   snapshot.authenticated,
                   !activeSentences.isEmpty,
                   !isCancelled(forGeneration: generation) {
                    stateLock.lock()
                    let shouldResetKalman = pendingKalmanReset
                    pendingKalmanReset = false
                    stateLock.unlock()

                    if shouldResetKalman {
                        lastSent.removeAll()
                        telemetrySynthesizer.resetStationaryDrift()
                        let voidMap = NMEAGenerator.voidLocationSentences()
                        let voidOutgoing = activeSentences.sorted().compactMap { voidMap[$0] }
                        if !voidOutgoing.isEmpty, let voidMsg = try? NMEAGenerator.locationMessage(sentences: voidOutgoing) {
                            try link.send(voidMsg)
                            emitEvent("kalman_reset_void_sent")
                            Thread.sleep(forTimeInterval: 0.05)
                        }
                    }

                    let tickNow = Self.monotonicNow
                    let burstActive = isFastBurstActive(now: tickNow)
                    let effectiveInterval: TimeInterval
                    if let joy = joystickDriver {
                        effectiveInterval = joy.isActivelyMoving() ? min(configuration.intervalSeconds, 0.5) : min(configuration.intervalSeconds, 1.0)
                    } else if trajectoryDriver != nil {
                        effectiveInterval = min(configuration.intervalSeconds, 1.0)
                    } else {
                        effectiveInterval = configuration.intervalSeconds
                    }
                    let due = activeSentences.sorted().filter { id in
                        let last = lastSent[id] ?? -.infinity
                        let minReq = minIntervals[id] ?? 0.25
                        let required = burstActive ? max(0.25, minReq) : max(effectiveInterval, minReq)
                        return tickNow - last >= required
                    }
                    if !due.isEmpty {
                        // Capture before reading the target. A target change while send()
                        // waits for a reply must not credit the old packet to the new target.
                        let packetGeneration = locationAcknowledgements.generationForPacket()
                        let (confirmed, jitter) = isConfirmedAndJitter()
                        // Only apply stationary micro-jitter after CoreLocation confirms lock:
                        // applying ±0.6m random hops at 4 Hz during unconfirmed fastBurst creates
                        // unphysical 4–5 m/s jumps while claiming speedKnots = 0.0.
                        let effectiveStationaryJitter = confirmed && jitter
                        var target: TargetLocation
                        if let driver = trajectoryDriver {
                            let step = driver.advance(toMonotonicTime: tickNow, stationaryJitter: effectiveStationaryJitter)
                            target = step.location
                            locationBox.set(target)
                            if step.didTeleportLap {
                                telemetrySynthesizer.resetStationaryDrift()
                                let voidMap = NMEAGenerator.voidLocationSentences()
                                let voidOutgoing = activeSentences.sorted().compactMap { voidMap[$0] }
                                if !voidOutgoing.isEmpty, let voidMsg = try? NMEAGenerator.locationMessage(sentences: voidOutgoing) {
                                    try link.send(voidMsg)
                                    Thread.sleep(forTimeInterval: 0.04)
                                }
                            }
                            onTrajectoryProgress?(step.progress)
                        } else if let joy = joystickDriver {
                            let step = joy.advance(toMonotonicTime: tickNow, stationaryJitter: effectiveStationaryJitter)
                            target = step.location
                            locationBox.set(target)
                            onJoystickProgress?(step.progress)
                        } else {
                            target = locationBox.get()
                        }

                        stateLock.lock()
                        let cachedReal = fallbackRealLocation
                        stateLock.unlock()
                        let isDistantTarget: Bool = {
                            guard let real = cachedReal else { return false }
                            return RouteGeometry.distanceMeters(
                                lat1: real.latitude,
                                lon1: real.longitude,
                                lat2: target.latitude,
                                lon2: target.longitude
                            ) > 15_000.0
                        }()
                        let useSmoothStationaryJitter = effectiveStationaryJitter && target.speedKnots <= 0.01

                        var frame = telemetrySynthesizer.synthesize(
                            for: target,
                            confirmed: confirmed,
                            microJitterEnabled: jitter,
                            highAuthority: !confirmed || burstActive || isDistantTarget,
                            applySmoothStationaryJitter: useSmoothStationaryJitter
                        )

                        stateLock.lock()
                        if burstMotionPacketsRemaining > 0 {
                            burstMotionPacketsRemaining -= 1
                            if frame.location.speedKnots < 0.4 {
                                frame.location.speedKnots = 0.4
                            }
                        }
                        stateLock.unlock()

                        let sentenceMap = try NMEAGenerator.locationSentences(
                            for: frame.location,
                            hdop: frame.hdop,
                            fixQuality: 2,
                            satellites: frame.satellites,
                            geoidSeparation: frame.geoidSeparation
                        )
                        let outgoing = due.compactMap { sentenceMap[$0] }
                        let locMsg = try NMEAGenerator.locationMessage(sentences: outgoing)
                        activityDiagnostics.record(.send)
                        try link.send(locMsg)
                        snapshot.packetsAcknowledged = locationAcknowledgements.acknowledge(packetGeneration)
                        activityDiagnostics.record(.ack, acknowledged: snapshot.packetsAcknowledged)

                        for id in due {
                            lastSent[id] = tickNow
                        }
                        let hadError = snapshot.lastError != nil
                        snapshot.lastError = nil

                        // During acquisition (unconfirmed), push every ACK to update the live status pill.
                        // Once confirmed in steady state, throttle pure counter updates to reduce main-thread wakeups.
                        if !confirmed || hadError || snapshot.packetsAcknowledged == 1 || snapshot.packetsAcknowledged % 15 == 0 {
                            onSnapshot(snapshot)
                        }

                        if snapshot.packetsAcknowledged == 1
                            || snapshot.packetsAcknowledged == 10
                            || snapshot.packetsAcknowledged % 60 == 0 {
                            emitEvent("location_link_acknowledged", details: [
                                "count": snapshot.packetsAcknowledged,
                                "lat": String(format: "%.6f", frame.location.latitude),
                                "lon": String(format: "%.6f", frame.location.longitude),
                                "alt": String(format: "%.1f", frame.location.altitude),
                                "sats": frame.satellites,
                                "hdop": String(format: "%.1f", frame.hdop),
                                "geoid": String(format: "%.1f", frame.geoidSeparation),
                                "spd_kt": String(format: "%.1f", frame.location.speedKnots),
                                "crs": String(format: "%.1f", frame.location.courseDegrees),
                            ])
                        }
                    }
                }
            }

            if (isCancelled(forGeneration: generation) || reachedNaturalExpiry) && snapshot.authenticated {
                performGracefulTeardown(link: link, activeSentences: activeSentences)
            }

            emitEvent("finished", details: [
                "identified": snapshot.identified,
                "authenticated": snapshot.authenticated,
                "location_packets_acknowledged": snapshot.packetsAcknowledged,
            ])
            if !keepRunningOnExit {
                snapshot.isRunning = false
                onSnapshot(snapshot)
            }
            return .completed(packetCount: snapshot.packetsAcknowledged)
        } catch {
            if isCancelled(forGeneration: generation) {
                if snapshot.authenticated {
                    performGracefulTeardown(link: link, activeSentences: Set(snapshot.activeSentences))
                }
                emitEvent("stopped", details: ["reason": "user_cancelled"])
                if !keepRunningOnExit {
                    snapshot.isRunning = false
                    onSnapshot(snapshot)
                }
                return .completed(packetCount: snapshot.packetsAcknowledged)
            }
            if let reconnectReason = consumeReconnectReason() {
                if snapshot.authenticated {
                    link.sendReset()
                    emitEvent("iap2_link_reset_sent", details: ["reason": reconnectReason])
                    Thread.sleep(forTimeInterval: 0.04)
                }
                return .reconnectRequested(reconnectReason, packetCount: snapshot.packetsAcknowledged)
            }
            let isFatal: Bool = {
                if case IAP2LinkError.authenticationFailed = error { return true }
                if case IAP2LinkError.identificationRejected = error { return true }
                return false
            }()
            if isFatal || !keepRunningOnExit {
                let message = error.localizedDescription
                snapshot.lastError = message
                emitEvent("error", details: [
                    "detail": message,
                    "error_kind": ProtocolFailureKind(error).rawValue,
                ], isError: true)
                // The managed session publishes its final snapshot after the transport closes.
                if !keepRunningOnExit {
                    snapshot.isRunning = false
                    onSnapshot(snapshot)
                }
                if isFatal { return .fatalError(message) }
            }
            return .recoverableError(
                error,
                didSendPackets: snapshot.packetsAcknowledged > initialPacketCount,
                packetCount: snapshot.packetsAcknowledged
            )
        }
    }

    private func performGracefulTeardown(link: IAP2Link, activeSentences: Set<UInt16>) {
        // Step 1: Degrade cached accessory accuracy (HDOP 35.0) toward fallback real coordinate
        // so indoor Wi-Fi/Cell positioning immediately outranks the accessory cache.
        if !activeSentences.isEmpty {
            stateLock.lock()
            let degradeLoc = fallbackRealLocation ?? locationBox.get()
            stateLock.unlock()
            let degradeGeoid = NMEAGenerator.estimatedGeoidSeparation(
                latitude: degradeLoc.latitude,
                longitude: degradeLoc.longitude
            )
            if let degradedMap = try? NMEAGenerator.locationSentences(
                for: degradeLoc,
                hdop: 35.0,
                fixQuality: 1,
                satellites: 4,
                geoidSeparation: degradeGeoid
            ) {
                let degradedOutgoing = activeSentences.sorted().compactMap { degradedMap[$0] }
                if !degradedOutgoing.isEmpty,
                   let degradedMsg = try? NMEAGenerator.locationMessage(sentences: degradedOutgoing) {
                    link.sendBestEffort(degradedMsg, timeout: 0.2)
                    Thread.sleep(forTimeInterval: 0.04)
                }
            }

            // Step 2: Emit invalid/void NMEA fix (GGA quality=0 / RMC status=V).
            let voidMap = NMEAGenerator.voidLocationSentences()
            let voidOutgoing = activeSentences.sorted().compactMap { voidMap[$0] }
            if !voidOutgoing.isEmpty, let voidMsg = try? NMEAGenerator.locationMessage(sentences: voidOutgoing) {
                link.sendBestEffort(voidMsg, timeout: 0.2)
                emitEvent("location_void_sent", details: ["sentences": activeSentences.sorted().map(Int.init)])
                Thread.sleep(forTimeInterval: 0.04)
            }
        }
        // Step 3: Send iAP2 RST control packet so iOS detaches the accessory immediately.
        link.sendReset()
        emitEvent("iap2_link_reset_sent")
        Thread.sleep(forTimeInterval: 0.04)
    }
}
