import Combine
import CoreLocation
import Foundation

/// Measured at delegate entry, before any hop to the main actor.
public struct LocationDelivery: Sendable {
    let receivedAt: TimeInterval
    let batchCount: Int
    var activity: LocationActivityDiagnostics.Snapshot? = nil
    var networkAtReceipt: DiagnosticNetwork? = nil
    var networkAtProcessing: DiagnosticNetwork? = nil

    func addDiagnosticFields(to fields: inout [String: Any], includeTiming: Bool) {
        if let networkAtReceipt { fields["network"] = networkAtReceipt.rawValue }
        if let networkAtProcessing { fields["network_at_processing"] = networkAtProcessing.rawValue }
        guard let activity else { return }
        if includeTiming {
            fields.merge(activity.fields) { current, _ in current }
        } else {
            fields["is_background"] = activity.isBackground
            fields["ack_count"] = activity.ackCount
        }
    }
}

/// The path monitor and the location delegates can run before their main-actor handlers.
/// Snapshot the last observed path and session at receipt, before either can change.
final class LocationDeliveryContext: @unchecked Sendable {
    private let lock = NSLock()
    private let deliverInlineOnMain: Bool
    private var network: DiagnosticNetwork = .unknown
    private var activity: LocationActivityDiagnostics?

    init(deliverInlineOnMain: Bool = true) {
        self.deliverInlineOnMain = deliverInlineOnMain
    }

    func runOnMainActor(_ work: @escaping @MainActor () -> Void) {
        if deliverInlineOnMain && Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated(work)
            }
        }
    }

    func updateNetwork(_ next: DiagnosticNetwork) {
        lock.lock()
        defer { lock.unlock() }
        network = next
    }

    func bind(_ recorder: LocationActivityDiagnostics?) {
        lock.lock()
        defer { lock.unlock() }
        activity = recorder
    }

    func capture(batchCount: Int, keepalive: Bool) -> LocationDelivery {
        lock.lock()
        defer { lock.unlock() }
        let snapshot = keepalive ? activity?.recordCallback() : nil
        return LocationDelivery(receivedAt: snapshot?.time ?? LocationDiagnosticClock.now,
                                batchCount: batchCount, activity: snapshot, networkAtReceipt: network)
    }

    func processing(_ delivery: LocationDelivery) -> LocationDelivery {
        lock.lock()
        defer { lock.unlock() }
        var result = delivery
        result.networkAtProcessing = network
        return result
    }
}

enum LocationDiagnosticSource: String {
    case keepalive, standalone

    /// Summarize the flags in delivery order. Only the final fix enters the live location pipeline.
    func reportBatch(_ locations: [CLLocation], delivery: LocationDelivery, processedAt: TimeInterval? = nil,
                     to emit: ((String, [String: Any]) -> Void)?) {
        guard locations.count > 1, let emit else { return }
        // The session still holds the previous delivery until the final fix is forwarded.
        let delay = max(0, (processedAt ?? LocationDiagnosticClock.now) - delivery.receivedAt)
        let now = Date()
        var firstAccessory: Bool?
        var lastAccessory: Bool?
        var changes = 0
        var nonAccessoryCount = 0
        var freshDeviceCount = 0
        var lastIsFreshDevice = false
        for location in locations {
            let fix = LiveCoreLocationMonitor.makeTelemetry(from: location)
            lastIsFreshDevice = fix.isUsableDeviceFix(at: now, maximumAge: LocationFixAssessment.maximumAge)
            if lastIsFreshDevice { freshDeviceCount += 1 }
            guard let accessory = fix.isProducedByAccessory else { continue }
            if firstAccessory == nil { firstAccessory = accessory }
            if let lastAccessory, lastAccessory != accessory { changes += 1 }
            lastAccessory = accessory
            if !accessory { nonAccessoryCount += 1 }
        }
        // A missing source on the final fix can hide a device fix, but cannot prove a switch.
        guard changes > 0 || (freshDeviceCount > 0 && !lastIsFreshDevice),
              let firstAccessory, let lastAccessory else { return }
        let event = changes > 0 ? "location_batch_source_changed" : "location_batch_device_observed"
        var fields: [String: Any] = [
            "source": rawValue, "batch_count": locations.count, "delivery_delay_ms": (delay * 1000).rounded(),
            "source_changes": changes,
            "first_known_accessory": firstAccessory, "last_known_accessory": lastAccessory,
            "non_accessory_count": nonAccessoryCount, "fresh_device_count": freshDeviceCount
        ]
        delivery.addDiagnosticFields(to: &fields, includeTiming: false)
        emit(event, fields)
    }
}

/// Each location manager owns a separate window for repeated errors between successful fixes.
struct LocationErrorDiagnostics {
    /// Only these two values cross from the delegate callback to the main actor.
    struct Failure: Hashable, Sendable {
        let domain: String
        let code: Int

        init(_ error: Error) {
            let error = error as NSError
            switch error.domain {
            case kCLErrorDomain: domain = kCLErrorDomain
            case NSURLErrorDomain: domain = NSURLErrorDomain
            default: domain = "other"
            }
            code = error.code
        }
    }

    private let source: LocationDiagnosticSource
    private var lastReported: [Failure: TimeInterval] = [:]

    init(source: LocationDiagnosticSource) {
        self.source = source
    }

    mutating func details(
        for failure: Failure,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> [String: Any]? {
        let interval: TimeInterval = 30
        if let last = lastReported[failure], now - last < interval { return nil }
        lastReported = lastReported.filter { now - $0.value < interval }
        lastReported[failure] = now
        return ["source": source.rawValue, "domain": failure.domain, "code": failure.code]
    }

    mutating func reset() {
        if !lastReported.isEmpty { lastReported.removeAll() }
    }
}

public struct LiveLocationTelemetry: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double
    public let altitude: Double
    public let horizontalAccuracy: Double
    public let verticalAccuracy: Double
    public let speed: Double
    public let isSimulatedBySoftware: Bool?
    public let isProducedByAccessory: Bool?
    public let timestamp: Date

    var hasDeviceSource: Bool {
        isProducedByAccessory == false && isSimulatedBySoftware != true
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    func isUsableDeviceFix(at now: Date = Date(), maximumAge: TimeInterval) -> Bool {
        let age = now.timeIntervalSince(timestamp)
        return hasDeviceSource && age >= 0 && age < maximumAge
            && horizontalAccuracy.isFinite && horizontalAccuracy >= 0
            && latitude.isFinite && longitude.isFinite && CLLocationCoordinate2DIsValid(coordinate)
    }
}

/// Lightweight CoreLocation observer used for "fly to current location", live inspection of
/// iOS `CLLocationSourceInformation` flags (`isSimulatedBySoftware` / `isProducedByAccessory`),
/// and sharing location callbacks from `BackgroundKeepAlive` during active sessions so iOS only
/// maintains a single `CLLocationManager` consumer.
@MainActor
public final class LiveCoreLocationMonitor: NSObject, ObservableObject, CLLocationManagerDelegate {
    nonisolated let deliveryContext: LocationDeliveryContext
    @Published public private(set) var latest: LiveLocationTelemetry?
    @Published public private(set) var isMonitoring = false
    @Published public private(set) var isRequestingOneShot = false
    @Published public private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published public private(set) var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy {
        didSet {
            guard oldValue != accuracyAuthorization,
                  authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse else { return }
            // Deliver each change after the new value is visible, even within one run-loop turn.
            onAccuracyChange?(isReducedAccuracy)
        }
    }
    var onAccuracyChange: ((Bool) -> Void)?

    /// Always holds the most recent telemetry even while UI publishing is throttled in the background.
    public private(set) var latestRaw: LiveLocationTelemetry?
    /// Scoped to the synchronous onTelemetryUpdate callback.
    private(set) var lastDelivery: LocationDelivery?
    public var onTelemetryUpdate: ((LiveLocationTelemetry) -> Void)?
    public var onDiagnostic: ((String, [String: Any]) -> Void)?

    private let manager = CLLocationManager()
    private var errorDiagnostics = LocationErrorDiagnostics(source: .standalone)
    private var externalFeedActive = false
    private var ownManagerRunning = false
    private var pendingOneShot = false
    private var lockGeneration: UInt64 = 0
    private var standaloneWindowStart: TimeInterval = 0

    /// A handoff must not redirect another owner's callbacks or accept queued fixes from before it.
    func prepareForViewModel() -> Bool {
        guard onTelemetryUpdate == nil, onDiagnostic == nil, onAccuracyChange == nil,
              !isMonitoring, !isRequestingOneShot, !pendingOneShot, !externalFeedActive,
              !ownManagerRunning, latestRaw == nil else { return false }
        standaloneWindowStart = LocationDiagnosticClock.now
        return true
    }

    public var isReducedAccuracy: Bool {
        (authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse)
            && accuracyAuthorization == .reducedAccuracy
    }

    public override convenience init() {
        self.init(deliveryContext: LocationDeliveryContext())
    }

    init(deliveryContext: LocationDeliveryContext) {
        self.deliveryContext = deliveryContext
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .otherNavigation
        manager.pausesLocationUpdatesAutomatically = false
        authorizationStatus = manager.authorizationStatus
        accuracyAuthorization = manager.accuracyAuthorization
    }

    deinit {
        manager.delegate = nil
        manager.stopUpdatingLocation()
    }

    /// Switches between consuming `BackgroundKeepAlive`'s single `CLLocationManager` feed
    /// (zero duplicate GPS consumer during active sessions) and running our own standalone manager.
    public func setExternalFeedActive(_ active: Bool) {
        guard externalFeedActive != active else { return }
        standaloneWindowStart = LocationDiagnosticClock.now
        lockGeneration &+= 1
        errorDiagnostics.reset()
        externalFeedActive = active
        if active {
            pendingOneShot = false
            isRequestingOneShot = false
            if ownManagerRunning {
                manager.stopUpdatingLocation()
                ownManagerRunning = false
            }
            isMonitoring = true
        } else {
            isMonitoring = ownManagerRunning
        }
    }

    /// Feeds a `CLLocation` delivered by `BackgroundKeepAlive` without running a second manager.
    public func ingestExternalLocation(_ loc: CLLocation, publishToUI: Bool, delivery: LocationDelivery? = nil) {
        let snap = Self.makeTelemetry(from: loc)
        latestRaw = snap
        let flagsChanged = latest?.isProducedByAccessory != snap.isProducedByAccessory
            || latest?.isSimulatedBySoftware != snap.isSimulatedBySoftware
        if publishToUI || latest == nil || flagsChanged {
            latest = snap
        }
        forwardTelemetry(snap, delivery: delivery)
    }

    private func forwardTelemetry(_ snap: LiveLocationTelemetry, delivery: LocationDelivery?) {
        let previous = lastDelivery
        lastDelivery = delivery
        defer { lastDelivery = previous }
        onTelemetryUpdate?(snap)
    }

    /// Syncs the most recent background telemetry into `@Published latest` when returning to foreground.
    public func flushLatestToUI() {
        if let raw = latestRaw, latest != raw {
            latest = raw
        }
    }

    public func syncAuthorization(status: CLAuthorizationStatus, accuracy: CLAccuracyAuthorization) {
        if authorizationStatus != status {
            authorizationStatus = status
        }
        if accuracyAuthorization != accuracy {
            accuracyAuthorization = accuracy
        }
    }

    public func requestAndStart() {
        let status = manager.authorizationStatus
        authorizationStatus = status
        accuracyAuthorization = manager.accuracyAuthorization
        if status == .notDetermined {
            manager.requestAlwaysAuthorization()
        }
        guard status != .denied && status != .restricted else {
            isMonitoring = externalFeedActive
            ownManagerRunning = false
            return
        }
        isMonitoring = true
        guard !externalFeedActive,
              status == .authorizedAlways || status == .authorizedWhenInUse else {
            return
        }
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.startUpdatingLocation()
        ownManagerRunning = true
    }

    public func pulseForAccessoryLock(requestSingleFix: Bool = false) {
        let status = manager.authorizationStatus
        authorizationStatus = status
        accuracyAuthorization = manager.accuracyAuthorization
        guard !externalFeedActive,
              status == .authorizedAlways || status == .authorizedWhenInUse else { return }
        lockGeneration &+= 1
        let gen = lockGeneration
        manager.stopUpdatingLocation()
        ownManagerRunning = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.isMonitoring, !self.externalFeedActive, self.lockGeneration == gen else { return }
            self.manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            self.manager.startUpdatingLocation()
            self.ownManagerRunning = true
            if requestSingleFix {
                self.manager.requestLocation()
            }
        }
    }

    public func requestOneShot() {
        authorizationStatus = manager.authorizationStatus
        accuracyAuthorization = manager.accuracyAuthorization
        guard !externalFeedActive else {
            isRequestingOneShot = false
            return
        }
        let status = manager.authorizationStatus
        if status == .notDetermined {
            pendingOneShot = true
            isRequestingOneShot = true
            manager.requestWhenInUseAuthorization()
            return
        }
        guard status == .authorizedAlways || status == .authorizedWhenInUse else {
            isRequestingOneShot = false
            return
        }
        pendingOneShot = false
        isRequestingOneShot = true
        manager.requestLocation()
    }

    public func stop() {
        standaloneWindowStart = LocationDiagnosticClock.now
        lockGeneration &+= 1
        errorDiagnostics.reset()
        pendingOneShot = false
        isRequestingOneShot = false
        if ownManagerRunning {
            manager.stopUpdatingLocation()
            ownManagerRunning = false
        }
        if !externalFeedActive {
            isMonitoring = false
        }
    }

    fileprivate nonisolated static func makeTelemetry(from loc: CLLocation) -> LiveLocationTelemetry {
        let source = loc.sourceInformation
        return LiveLocationTelemetry(
            latitude: loc.coordinate.latitude,
            longitude: loc.coordinate.longitude,
            altitude: loc.altitude,
            horizontalAccuracy: loc.horizontalAccuracy,
            verticalAccuracy: loc.verticalAccuracy,
            speed: loc.speed,
            isSimulatedBySoftware: source?.isSimulatedBySoftware,
            isProducedByAccessory: source?.isProducedByAccessory,
            timestamp: loc.timestamp
        )
    }

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let accuracy = manager.accuracyAuthorization
        deliveryContext.runOnMainActor { [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            self.accuracyAuthorization = accuracy
            if status == .authorizedAlways || status == .authorizedWhenInUse {
                if self.isMonitoring, !self.externalFeedActive {
                    self.manager.startUpdatingLocation()
                    self.ownManagerRunning = true
                } else if self.pendingOneShot, !self.externalFeedActive {
                    self.pendingOneShot = false
                    self.manager.requestLocation()
                }
            } else if status == .denied || status == .restricted {
                self.pendingOneShot = false
                self.isRequestingOneShot = false
                if self.ownManagerRunning {
                    self.manager.stopUpdatingLocation()
                    self.ownManagerRunning = false
                }
                if !self.externalFeedActive {
                    self.isMonitoring = false
                }
            }
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let receipt = deliveryContext.capture(batchCount: locations.count, keepalive: false)
        let snap = Self.makeTelemetry(from: loc)
        deliveryContext.runOnMainActor { [weak self] in
            guard let self, !self.externalFeedActive, receipt.receivedAt >= self.standaloneWindowStart else { return }
            let delivery = self.deliveryContext.processing(receipt)
            LocationDiagnosticSource.standalone.reportBatch(locations, delivery: delivery, to: self.onDiagnostic)
            if snap.horizontalAccuracy >= 0 { self.errorDiagnostics.reset() }
            self.pendingOneShot = false
            self.latestRaw = snap
            self.latest = snap
            // A synchronous completion subscriber may immediately read the latest fix.
            self.isRequestingOneShot = false
            self.forwardTelemetry(snap, delivery: delivery)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let receivedAt = LocationDiagnosticClock.now
        let failure = LocationErrorDiagnostics.Failure(error)
        deliveryContext.runOnMainActor { [weak self] in
            guard let self, !self.externalFeedActive, receivedAt >= self.standaloneWindowStart else { return }
            self.pendingOneShot = false
            self.isRequestingOneShot = false
            if let details = self.errorDiagnostics.details(for: failure) {
                self.onDiagnostic?("location_error", details)
            }
        }
    }
}
