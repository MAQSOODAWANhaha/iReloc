import Foundation
import GeoKit

/// Owns the running accessory session and everything that must not outlive it.
/// It drops callbacks from replaced sessions and holds back high-rate updates in the background.
@MainActor
final class LocationSessionController {
    enum Movement {
        case fixed
        case route(TrajectoryDriver)
        case joystick(JoystickDriver)
    }

    enum Activity: Equatable {
        case none, route
        case joystick(cruiseLocked: Bool)
    }

    struct SnapshotUpdate {
        let snapshot: SessionSnapshot
        let stateChanged: Bool
        let gainedSubscription: Bool
        let lostSubscription: Bool
        /// False while the update waits for the app to return to the foreground.
        let isPublished: Bool
    }

    enum Event {
        case snapshot(SnapshotUpdate)
        case authenticated
        case subscribed
        case subscriptionEnded(explicitStop: Bool)
        case subscriptionRestarted
        case reconnecting(hadSubscription: Bool)
    }

    private(set) var session: AccessoryLocationSession?
    private(set) var activity: Activity = .none {
        willSet { if activity != newValue { onActivityWillChange?() } }
    }
    private(set) var isForeground = true

    var onActivityWillChange: (() -> Void)?
    var onEvent: ((Event) -> Void)?
    /// Log entries carry their session, because cleanup is reported after it was replaced.
    var onLog: ((ProtocolEvent, UUID) -> Void)?

    private let telemetry: LiveSessionTelemetryStore
    private var heldSnapshot: SessionSnapshot?
    private var heldTrajectory: TrajectoryProgress?
    private var heldJoystick: JoystickProgress?

    init(telemetry: LiveSessionTelemetryStore, isForeground: Bool) {
        self.telemetry = telemetry
        self.isForeground = isForeground
    }

    deinit {
        session?.stop()
    }

    /// Include updates that the UI has not received yet.
    var liveTrajectory: TrajectoryProgress? { heldTrajectory ?? telemetry.trajectoryProgress }
    var liveJoystick: JoystickProgress? { heldJoystick ?? telemetry.joystickProgress }

    /// How far a fix may be from the expected position and still match it, in metres.
    /// Tight limits keep stale dead-reckoned pins from confirming a movement that has not begun.
    /// The live progress also covers the background, where the visible speed can be out of date.
    var matchTolerance: Double {
        let isWaiting = session?.isTrajectoryWaitingForLock() ?? true
        switch activity {
        case .none:
            return 80
        case .route:
            if isWaiting { return 25 }
            guard let progress = liveTrajectory, !progress.isPaused, !progress.isCompleted else { return 50 }
            return max(35, progress.currentSpeedMps * 3.5)
        case .joystick:
            if isWaiting { return 25 }
            guard let progress = liveJoystick, progress.isMoving else { return 55 }
            return max(40, progress.currentSpeedMps * 3.5)
        }
    }

    // MARK: - Lifetime

    /// Show the new activity before the transport exists. `start` follows in the same turn.
    func prepare(_ movement: Movement) {
        clear()
        switch movement {
        case .fixed:
            break
        case .route(let driver):
            activity = .route
            telemetry.trajectoryProgress = driver.initialProgress()
        case .joystick(let driver):
            activity = .joystick(cruiseLocked: false)
            telemetry.joystickProgress = driver.initialProgress()
        }
    }

    /// The caller configures the returned session and then starts it.
    func makeSession(
        id: UUID,
        mode: SessionMode,
        movement: Movement,
        target: TargetLocation,
        microJitterEnabled: Bool
    ) -> AccessoryLocationSession {
        var trajectoryDriver: TrajectoryDriver?
        var joystickDriver: JoystickDriver?
        switch movement {
        case .fixed: break
        case .route(let driver): trajectoryDriver = driver
        case .joystick(let driver): joystickDriver = driver
        }
        let created = AccessoryLocationSession(
            id: id,
            initialLocation: target,
            microJitterEnabled: microJitterEnabled,
            trajectoryDriver: trajectoryDriver,
            joystickDriver: joystickDriver,
            onEvent: { [weak self] event in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.onLog?(event, id) }
                }
            },
            onSnapshot: { [weak self] snapshot in
                Self.deliver(to: self, from: id) { $0.receive(snapshot) }
            },
            onTrajectoryProgress: { [weak self] progress in
                Self.deliver(to: self, from: id) { $0.receive(progress) }
            },
            onJoystickProgress: { [weak self] progress in
                Self.deliver(to: self, from: id) { $0.receive(progress) }
            },
            onAuthenticated: { [weak self] in
                Self.deliver(to: self, from: id) { $0.onEvent?(.authenticated) }
            },
            onLocationRequested: { [weak self] in
                Self.deliver(to: self, from: id) { $0.onEvent?(.subscribed) }
            },
            onLocationStopped: { [weak self] in
                Self.deliver(to: self, from: id) { $0.onEvent?(.subscriptionEnded(explicitStop: true)) }
            },
            onLocationSubscriptionWithdrawn: { [weak self] in
                Self.deliver(to: self, from: id) { $0.onEvent?(.subscriptionEnded(explicitStop: false)) }
            },
            onSubscriptionRestarted: { [weak self] in
                Self.deliver(to: self, from: id) { $0.onEvent?(.subscriptionRestarted) }
            },
            onReconnecting: { [weak self] in
                Self.deliver(to: self, from: id) { $0.markDisconnected() }
            }
        )
        session = created
        var starting = SessionSnapshot()
        starting.isRunning = true
        starting.mode = mode
        telemetry.snapshot = starting
        return created
    }

    /// The session ended by itself. Its final snapshot is already visible.
    func finish() {
        session = nil
        clear()
    }

    /// Stops following the session and returns it, so the caller can wait for its teardown.
    func detach() -> AccessoryLocationSession? {
        let detached = session
        if detached != nil { telemetry.isStoppingSession = true }
        if let heldSnapshot { telemetry.snapshot = heldSnapshot }
        finish()
        return detached
    }

    /// The detached session has closed, so another one may start.
    func finishStopping() {
        telemetry.isStoppingSession = false
    }

    private func clear() {
        heldSnapshot = nil
        heldTrajectory = nil
        heldJoystick = nil
        activity = .none
        telemetry.trajectoryProgress = nil
        telemetry.joystickProgress = nil
    }

    // MARK: - Controls

    func toggleTrajectoryPause() {
        guard activity == .route, var progress = telemetry.trajectoryProgress else { return }
        progress.isPaused.toggle()
        session?.setTrajectoryPaused(progress.isPaused)
        telemetry.trajectoryProgress = progress
    }

    func toggleCruiseLock() {
        guard case .joystick(let wasLocked) = activity else { return }
        activity = .joystick(cruiseLocked: !wasLocked)
        session?.setJoystickCruiseLocked(!wasLocked)
        telemetry.joystickProgress?.isCruiseLocked = !wasLocked
    }

    // MARK: - Foreground

    func enterBackground() {
        isForeground = false
    }

    /// Returns true when a newer session snapshot became visible.
    func enterForeground() -> Bool {
        isForeground = true
        let pending = heldSnapshot
        if let pending { telemetry.snapshot = pending }
        if let heldTrajectory { telemetry.trajectoryProgress = heldTrajectory }
        if let heldJoystick { telemetry.joystickProgress = heldJoystick }
        heldSnapshot = nil
        heldTrajectory = nil
        heldJoystick = nil
        return pending != nil
    }

    // MARK: - Session callbacks (visible to tests, which have no transport)

    nonisolated static func deliver(
        to controller: LocationSessionController?,
        from id: UUID,
        _ action: @escaping @MainActor (LocationSessionController) -> Void
    ) {
        DispatchQueue.main.async { [weak controller] in
            MainActor.assumeIsolated {
                guard let controller, controller.session?.id == id else { return }
                action(controller)
            }
        }
    }

    func receive(_ next: SessionSnapshot) {
        let shown = telemetry.snapshot
        let stateChanged = shown.isRunning != next.isRunning
            || shown.linkReady != next.linkReady
            || shown.identified != next.identified
            || shown.authenticated != next.authenticated
            || shown.activeSentences != next.activeSentences
            || shown.minimumUpdateInterval != next.minimumUpdateInterval
            || shown.lastError != next.lastError
        let isPublished = isForeground || stateChanged || !telemetry.isAccessoryLocationConfirmed
        if isPublished {
            heldSnapshot = nil
            telemetry.snapshot = next
        } else {
            heldSnapshot = next
        }
        onEvent?(.snapshot(SnapshotUpdate(
            snapshot: next,
            stateChanged: stateChanged,
            gainedSubscription: shown.activeSentences.isEmpty && !next.activeSentences.isEmpty,
            lostSubscription: !shown.activeSentences.isEmpty && next.activeSentences.isEmpty,
            isPublished: isPublished
        )))
    }

    func receive(_ progress: TrajectoryProgress) {
        let shown = telemetry.trajectoryProgress
        let isTransition = shown?.isCompleted != progress.isCompleted
            || shown?.isWaitingForStartLock != progress.isWaitingForStartLock
            || shown?.lapCount != progress.lapCount
            || shown?.isPaused != progress.isPaused
            || shown?.isBriefStopping != progress.isBriefStopping
        if isForeground || isTransition {
            heldTrajectory = nil
            telemetry.trajectoryProgress = progress
        } else {
            heldTrajectory = progress
        }
    }

    func receive(_ progress: JoystickProgress) {
        let shown = telemetry.joystickProgress
        let isTransition = shown?.isWaitingForStartLock != progress.isWaitingForStartLock
            || shown?.isCruiseLocked != progress.isCruiseLocked
            || shown?.isMoving != progress.isMoving
        if isForeground || isTransition {
            heldJoystick = nil
            telemetry.joystickProgress = progress
        } else {
            heldJoystick = progress
        }
    }

    private func markDisconnected() {
        var disconnected = heldSnapshot ?? telemetry.snapshot
        let hadSubscription = !disconnected.activeSentences.isEmpty
        disconnected.activeSentences = []
        disconnected.authenticated = false
        disconnected.identified = false
        disconnected.linkReady = false
        heldSnapshot = nil
        telemetry.snapshot = disconnected
        onEvent?(.reconnecting(hadSubscription: hadSubscription))
    }
}
