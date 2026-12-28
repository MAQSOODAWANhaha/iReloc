import CoreLocation
import Foundation
import UIKit

/// Another location manager in this app can learn about a change first. A manager that
/// has not caught up must not report its unchanged value over the newer one.
struct AuthorizationReport {
    private var last: (status: CLAuthorizationStatus, accuracy: CLAccuracyAuthorization)?

    mutating func isNew(_ status: CLAuthorizationStatus, _ accuracy: CLAccuracyAuthorization) -> Bool {
        if let last, last.status == status, last.accuracy == accuracy { return false }
        last = (status, accuracy)
        return true
    }
}

extension CLAuthorizationStatus {
    var diagnosticName: String {
        switch self {
        case .authorizedAlways: return "always"
        case .authorizedWhenInUse: return "when_in_use"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not_determined"
        @unknown default: return "unknown"
        }
    }
}

/// Keeps iReloc alive in the background purely via native CoreLocation background execution
/// (`UIBackgroundModes: location` + `CLBackgroundActivitySession` on iOS 17+) without using any
/// silent audio playback or holding `AVAudioSession`, while keeping `locationd` subscribed (`0xFFFA`)
/// to the virtual external accessory GPS.
@MainActor
public final class BackgroundKeepAlive: NSObject, CLLocationManagerDelegate {
    private final class TaskIDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UIBackgroundTaskIdentifier = .invalid

        func set(_ id: UIBackgroundTaskIdentifier) {
            lock.lock()
            value = id
            lock.unlock()
        }

        func take() -> UIBackgroundTaskIdentifier {
            lock.lock()
            let current = value
            value = .invalid
            lock.unlock()
            return current
        }

        var isValid: Bool {
            lock.lock()
            let valid = (value != .invalid)
            lock.unlock()
            return valid
        }
    }

    private nonisolated(unsafe) let locationManager = CLLocationManager()
    private nonisolated(unsafe) var backgroundActivitySession: AnyObject?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private nonisolated(unsafe) var backgroundTaskBox: TaskIDBox?
    private nonisolated(unsafe) var watchdogTimer: DispatchSourceTimer?
    nonisolated let deliveryContext: LocationDeliveryContext
    private var subscriptionGeneration: UInt64 = 0
    private var pendingPulse: (@MainActor (Bool) -> Void)?
    private var backgroundDiagnostics: Task<Void, Never>?
    private(set) var backgroundStatus: BackgroundSessionStatus?
    private var isActive = false
    private var locationSubscriptionActive = false
    private(set) var listenerStartedAt: TimeInterval?
    private var isLocationUpdating = false {
        didSet {
            if oldValue != isLocationUpdating {
                listenerStartedAt = isLocationUpdating ? LocationDiagnosticClock.now : nil
            }
        }
    }
    private var keepTransientTaskActive = false
    private var observersInstalled = false
    private var hasRequestedAlwaysUpgrade = false
    private var lastAuthStatus: CLAuthorizationStatus?
    private var authorizationReport = AuthorizationReport()
    private var lastRefreshToggleAt: TimeInterval?
    private var lastLocationCallbackAt: TimeInterval?
    private var subscriptionActivatedAt: TimeInterval?
    private var sessionStartedAt: TimeInterval = 0
    private var errorDiagnostics = LocationErrorDiagnostics(source: .keepalive)
    public private(set) var showsBackgroundIndicator: Bool = true

    public var onDiagnostic: ((String, [String: Any]) -> Void)?
    /// Fixed sessions own all silence decisions, including deliberately waiting.
    var onStallCheck: (() -> Bool)?
    /// True while CoreLocation updates and the external subscription are both active.
    var isActivelyListening: Bool { isLocationUpdating && locationSubscriptionActive }
    /// Scoped to the synchronous onLocationUpdate callback.
    private(set) var lastDelivery: LocationDelivery?
    public var onLocationUpdate: ((CLLocation) -> Void)?
    public var onAuthorizationChange: ((CLAuthorizationStatus, CLAccuracyAuthorization) -> Void)?

    var canBindToViewModel: Bool {
        !isActive && !locationSubscriptionActive && !isLocationUpdating
            && onLocationUpdate == nil && onDiagnostic == nil && onAuthorizationChange == nil
            && onStallCheck == nil
    }

    public var authorizationStatus: CLAuthorizationStatus {
        locationManager.authorizationStatus
    }

    public var accuracyAuthorization: CLAccuracyAuthorization {
        locationManager.accuracyAuthorization
    }

    public override convenience init() {
        self.init(deliveryContext: LocationDeliveryContext())
    }

    init(deliveryContext: LocationDeliveryContext) {
        self.deliveryContext = deliveryContext
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.activityType = .otherNavigation
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        watchdogTimer?.cancel()
        backgroundDiagnostics?.cancel()
        locationManager.delegate = nil
        if #available(iOS 17.0, *) {
            (backgroundActivitySession as? CLBackgroundActivitySession)?.invalidate()
        }
        backgroundActivitySession = nil
        if let box = backgroundTaskBox {
            let oldID = box.take()
            if oldID != .invalid {
                DispatchQueue.main.async {
                    UIApplication.shared.endBackgroundTask(oldID)
                }
            }
        }
    }

    /// Arms a short-lived OS background task before iAP2 auth completes so we don't wake internal GPS
    /// early and poison `locationd`'s fusion cache, while still surviving an immediate app switch.
    public func prepareForSession() {
        sessionStartedAt = LocationDiagnosticClock.now
        subscriptionGeneration &+= 1
        errorDiagnostics.reset()
        isActive = true
        locationSubscriptionActive = false
        keepTransientTaskActive = true
        lastAuthStatus = locationManager.authorizationStatus
        _ = authorizationReport.isNew(locationManager.authorizationStatus, locationManager.accuracyAuthorization)
        lastLocationCallbackAt = nil
        subscriptionActivatedAt = nil
        backgroundStatus = nil
        installObserversIfNeeded()

        renewBackgroundTask(name: "iReloc.SessionStartup")
        startWatchdog()
        emitStatus("keepalive_prepared")
    }

    /// Activates the navigation-grade CoreLocation subscription to trigger iAP2 `0xFFFA` immediately
    /// and sustain multi-hour background execution without any audio playback.
    public func activateLocationSubscription(forceRestart: Bool = true) {
        activateLocationSubscription(forceRestart: forceRestart, shouldNudge: nil)
    }

    func activateLocationSubscription(forceRestart: Bool, shouldNudge: (@MainActor @Sendable () -> Bool)?) {
        guard isActive, pendingPulse == nil else { return }
        locationSubscriptionActive = true
        keepTransientTaskActive = false
        let active = UIApplication.shared.applicationState == .active
        let safeForceRestart = forceRestart && active
        if !active && isLocationUpdating {
            nudgeLocationSubscription(shouldApply: shouldNudge, onApplied: nil)
        } else {
            startBackgroundLocation(forceRestart: safeForceRestart)
        }
        emitStatus("keepalive_location_activated", forcedRestart: safeForceRestart)
    }

    /// Reapplies the accuracy request while the existing listener remains active.
    public func nudgeLocationSubscription() {
        nudgeLocationSubscription(onApplied: nil)
    }

    func nudgeLocationSubscription(shouldApply: (@MainActor @Sendable () -> Bool)? = nil,
                                   onApplied: (@MainActor @Sendable () -> Void)?) {
        guard isActive, pendingPulse == nil else { return }
        locationSubscriptionActive = true
        subscriptionGeneration &+= 1
        let gen = subscriptionGeneration
        let status = locationManager.authorizationStatus
        guard status == .authorizedAlways || status == .authorizedWhenInUse else {
            startBackgroundLocation(forceRestart: false)
            return
        }
        startBackgroundActivitySessionIfAvailable()
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.showsBackgroundLocationIndicator = showsBackgroundIndicator
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.isActive, self.locationSubscriptionActive, self.subscriptionGeneration == gen else { return }
            let currentStatus = self.locationManager.authorizationStatus
            guard currentStatus == .authorizedAlways || currentStatus == .authorizedWhenInUse else { return }
            self.locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            // A measurement or subscription can arrive during the 150 ms delay.
            guard shouldApply?() != false else { return }
            self.locationManager.startUpdatingLocation()
            self.isLocationUpdating = true
            if self.subscriptionActivatedAt == nil { self.subscriptionActivatedAt = LocationDiagnosticClock.now }
            onApplied?()
            self.emitStatus("keepalive_location_nudged")
        }
    }

    /// A missing subscription can also be nudged from the background.
    public func pulseLocationSubscription() {
        guard UIApplication.shared.applicationState == .active else {
            nudgeLocationSubscription()
            return
        }
        pulseLocationSubscription { _ in }
    }

    /// Own the stop/start gap until the listener is running again. Preserve the
    /// background activity in case the user leaves during the 250 ms delay.
    func pulseLocationSubscription(completion: @escaping @MainActor (Bool) -> Void) {
        guard isActive, pendingPulse == nil, UIApplication.shared.applicationState == .active,
              isAuthorized else {
            completion(false)
            return
        }
        locationSubscriptionActive = true
        subscriptionGeneration &+= 1
        let generation = subscriptionGeneration
        pendingPulse = completion
        startBackgroundActivitySessionIfAvailable()
        renewBackgroundTask(name: "iReloc.LocationPulse")
        locationManager.stopUpdatingLocation()
        isLocationUpdating = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.subscriptionGeneration == generation else { return }
            self.finishPulse()
        }
    }

    private func finishPulse() {
        guard let completion = pendingPulse else { return }
        pendingPulse = nil
        if isActive && locationSubscriptionActive && isAuthorized {
            startBackgroundLocation()
        }
        let started = isLocationUpdating
        completion(started)
        if started { emitStatus("keepalive_location_pulsed") }
    }

    /// A new target or permission window retires old delayed nudges as well.
    func cancelPendingLocationOperation() {
        subscriptionGeneration &+= 1
        if isLocationUpdating && locationManager.desiredAccuracy == kCLLocationAccuracyBest {
            locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        }
        guard let completion = pendingPulse else { return }
        pendingPulse = nil
        if isActive && locationSubscriptionActive && isAuthorized { startBackgroundLocation() }
        completion(false)
    }

    /// Acquires a bounded OS background task (~25–30s) before jumping to iOS Settings to toggle
    /// global Location Services OFF for 7 seconds (coupled with active PiP, this bridges the brief
    /// window where Location Services is disabled without ever playing silent audio).
    public func beginTransientBackgroundBridge(reason: String = "iReloc.LocationRefresh") {
        guard isActive else { return }
        keepTransientTaskActive = true
        renewBackgroundTask(name: reason)
        emitStatus("keepalive_bridge_armed")
    }

    /// Releases any temporary background task bridge once Location Services & accessory lock recover.
    public func endTransientBackgroundBridge() {
        keepTransientTaskActive = false
        if isLocationUpdating {
            endBackgroundTask()
        }
    }

    public func stop() {
        deliveryContext.bind(nil)
        isActive = false
        cancelPendingLocationOperation()
        locationSubscriptionActive = false
        isLocationUpdating = false
        keepTransientTaskActive = false
        lastRefreshToggleAt = nil
        lastLocationCallbackAt = nil
        subscriptionActivatedAt = nil
        stopWatchdog()

        locationManager.stopUpdatingLocation()
        locationManager.allowsBackgroundLocationUpdates = false
        locationManager.showsBackgroundLocationIndicator = false

        invalidateBackgroundActivitySession()
        endBackgroundTask()
    }

    /// Reapply an authorized request after a settings change. A valid background
    /// activity can outlive multiple transport subscriptions.
    public func refreshAfterLocationToggle() {
        guard isActive, pendingPulse == nil, isAuthorized else { return }
        let now = LocationDiagnosticClock.now
        if isLocationUpdating, let lastRefreshToggleAt, now - lastRefreshToggleAt < 1.5 { return }
        lastRefreshToggleAt = now
        let wasUpdating = isLocationUpdating
        startBackgroundLocation()
        if wasUpdating { locationManager.startUpdatingLocation() }
        emitStatus("keepalive_refreshed")
    }

    private var isAuthorized: Bool {
        authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse
    }

    /// When In Use needs the activity even when the user hides the optional indicator.
    private var shouldHoldBackgroundActivitySession: Bool {
        showsBackgroundIndicator || locationManager.authorizationStatus != .authorizedAlways
    }

    /// Apply the new indicator policy without restarting the listener.
    public func setBackgroundIndicatorEnabled(_ enabled: Bool) {
        guard showsBackgroundIndicator != enabled else { return }
        showsBackgroundIndicator = enabled
        guard isActive, locationSubscriptionActive else {
            if !enabled {
                locationManager.showsBackgroundLocationIndicator = false
                if !shouldHoldBackgroundActivitySession {
                    invalidateBackgroundActivitySession()
                }
            }
            return
        }
        locationManager.showsBackgroundLocationIndicator = enabled
        startBackgroundActivitySessionIfAvailable()
        emitStatus("keepalive_indicator_updated")
    }

    // MARK: - Background Location Keep-Alive

    private func reportBackgroundStatus(_ status: BackgroundSessionStatus) {
        guard backgroundStatus != status else { return }
        backgroundStatus = status
        onDiagnostic?("keepalive_background_session", ["background_session_status": status.rawValue])
    }

    private func startBackgroundActivitySessionIfAvailable() {
        guard #available(iOS 17.0, *) else {
            reportBackgroundStatus(.unsupported)
            return
        }
        guard isAuthorized else { return }
        guard shouldHoldBackgroundActivitySession else {
            invalidateBackgroundActivitySession()
            reportBackgroundStatus(.disabled)
            return
        }
        guard backgroundActivitySession == nil else { return }
        guard UIApplication.shared.applicationState == .active else {
            reportBackgroundStatus(.awaitingForeground)
            return
        }
        let session = CLBackgroundActivitySession()
        backgroundActivitySession = session
        guard #available(iOS 18.0, *) else {
            reportBackgroundStatus(.diagnosticsUnavailable)
            return
        }
        reportBackgroundStatus(.pending)
        backgroundDiagnostics = Task { @MainActor [weak self] in
            do {
                for try await diagnostic in session.diagnostics {
                    guard !Task.isCancelled, let self, self.backgroundActivitySession === session else { return }
                    self.reportBackgroundStatus(Self.status(for: diagnostic))
                }
            } catch {
                // A failed stream and a normally finished one both stop reporting.
            }
            guard !Task.isCancelled, let self, self.backgroundActivitySession === session else { return }
            self.backgroundDiagnostics = nil
            self.reportBackgroundStatus(.diagnosticsUnavailable)
        }
    }

    @available(iOS 18.0, *)
    private static func status(for diagnostic: CLBackgroundActivitySession.Diagnostic) -> BackgroundSessionStatus {
        if diagnostic.authorizationDeniedGlobally { return .globallyDenied }
        if diagnostic.authorizationRestricted { return .restricted }
        if diagnostic.authorizationDenied { return .denied }
        if diagnostic.authorizationRequestInProgress { return .authorizing }
        if diagnostic.serviceSessionRequired { return .serviceSessionRequired }
        if diagnostic.insufficientlyInUse { return .insufficientlyInUse }
        return .nominal
    }

    private func invalidateBackgroundActivitySession() {
        backgroundDiagnostics?.cancel()
        backgroundDiagnostics = nil
        if #available(iOS 17.0, *) {
            (backgroundActivitySession as? CLBackgroundActivitySession)?.invalidate()
        }
        backgroundActivitySession = nil
    }

    private func startBackgroundLocation(forceRestart: Bool = false) {
        guard pendingPulse == nil else { return }
        let status = locationManager.authorizationStatus
        if status == .notDetermined {
            locationManager.requestAlwaysAuthorization()
        } else if status == .authorizedWhenInUse, !hasRequestedAlwaysUpgrade {
            hasRequestedAlwaysUpgrade = true
            locationManager.requestAlwaysAuthorization()
        }

        if forceRestart {
            subscriptionGeneration &+= 1
            locationManager.stopUpdatingLocation()
            isLocationUpdating = false
        }

        guard status == .authorizedWhenInUse || status == .authorizedAlways else {
            return
        }

        startBackgroundActivitySessionIfAvailable()
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.activityType = .otherNavigation
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.showsBackgroundLocationIndicator = showsBackgroundIndicator
        if !isLocationUpdating {
            locationManager.startUpdatingLocation()
            isLocationUpdating = true
            subscriptionActivatedAt = LocationDiagnosticClock.now
            lastLocationCallbackAt = nil
        }
    }

    private func emitStatus(_ event: String, appStateOverride: String? = nil, forcedRestart: Bool? = nil) {
        let appState = appStateOverride ?? (UIApplication.shared.applicationState == .background ? "background" : "foreground")
        var details: [String: Any] = [
            "auth": locationManager.authorizationStatus.diagnosticName,
            "accuracy": locationManager.accuracyAuthorization == .fullAccuracy ? "full" : "reduced",
            "mode": "location_only",
            "indicator": showsBackgroundIndicator,
            "app_state": appState,
        ]
        if let forcedRestart { details["forced_restart"] = forcedRestart }
        onDiagnostic?(event, details)
    }

    // MARK: - Transient Background Task & Low-Wakeup Health Watchdog

    private func renewBackgroundTask(name: String) {
        let previousBox = backgroundTaskBox
        let newBox = TaskIDBox()
        let newID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            // UIKit invokes the expiration handler synchronously on the main thread.
            MainActor.assumeIsolated {
                let expiredID = newBox.take()
                guard expiredID != .invalid else { return }
                UIApplication.shared.endBackgroundTask(expiredID)
                if self?.backgroundTaskID == expiredID {
                    self?.backgroundTaskID = .invalid
                    self?.backgroundTaskBox = nil
                }
            }
        }
        if newID != .invalid {
            newBox.set(newID)
            backgroundTaskID = newID
            backgroundTaskBox = newBox
            if let previousBox {
                let oldID = previousBox.take()
                if oldID != .invalid && oldID != newID {
                    UIApplication.shared.endBackgroundTask(oldID)
                }
            }
        }
    }

    private func endBackgroundTask() {
        if let box = backgroundTaskBox {
            let oldID = box.take()
            if oldID != .invalid {
                UIApplication.shared.endBackgroundTask(oldID)
            }
        } else if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
        }
        backgroundTaskBox = nil
        backgroundTaskID = .invalid
    }

    /// Low-wakeup 30s health check with generous 5s timer leeway so iOS coalesces CPU wakeups.
    /// Fixed mode uses accepted measurements. Motion retains its raw callback timeout.
    private func startWatchdog() {
        stopWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 30.0, repeating: 30.0, leeway: .seconds(5))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isActive, self.locationSubscriptionActive else { return }
                let status = self.locationManager.authorizationStatus
                guard status == .authorizedAlways || status == .authorizedWhenInUse else { return }

                guard self.pendingPulse == nil else { return }
                if !self.isLocationUpdating {
                    self.startBackgroundLocation()
                    if self.isLocationUpdating { self.emitStatus("keepalive_location_restarted") }
                }
                guard LocationStallRecovery.needsFallbackNudge(
                    handled: self.onStallCheck?(),
                    reference: self.lastLocationCallbackAt ?? self.subscriptionActivatedAt,
                    now: LocationDiagnosticClock.now
                ) else { return }
                self.nudgeLocationSubscription()
                self.emitStatus("keepalive_location_stalled_nudged")
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    @objc private func handleDidEnterBackground() {
        guard isActive else { return }
        if pendingPulse != nil {
            finishPulse()
        } else if locationSubscriptionActive {
            startBackgroundLocation()
        } else {
            renewBackgroundTask(name: "iReloc.BackgroundTransition")
        }
        emitStatus("app_background", appStateOverride: "background")
    }

    @objc private func handleWillEnterForeground() {
        guard isActive else { return }
        reconcileAuthorization(authorizationStatus, accuracyAuthorization)
        if locationSubscriptionActive && !keepTransientTaskActive && pendingPulse == nil {
            endBackgroundTask()
        }
        emitStatus("app_foreground", appStateOverride: "foreground")
    }

    /// Called once the app is actually active, after willEnterForeground.
    func applicationDidBecomeActive() {
        guard isActive else { return }
        reconcileAuthorization(authorizationStatus, accuracyAuthorization)
    }

    /// Settings can change before the delegate runs. Apply the same resource
    /// policy on activation, without replaying the other manager's old status.
    private func reconcileAuthorization(_ status: CLAuthorizationStatus, _ accuracy: CLAccuracyAuthorization) {
        if authorizationReport.isNew(status, accuracy) { onAuthorizationChange?(status, accuracy) }
        guard isActive else { return }
        let wasBlocked = lastAuthStatus == .denied || lastAuthStatus == .restricted
        lastAuthStatus = status
        if status == .denied || status == .restricted {
            isLocationUpdating = false
            cancelPendingLocationOperation()
            invalidateBackgroundActivitySession()
            reportBackgroundStatus(status == .denied ? .denied : .restricted)
        } else if locationSubscriptionActive {
            if wasBlocked && isAuthorized {
                refreshAfterLocationToggle()
            } else {
                startBackgroundLocation()
            }
        }
    }

    // MARK: - CLLocationManagerDelegate

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let newStatus = manager.authorizationStatus
        let newAccuracy = manager.accuracyAuthorization
        deliveryContext.runOnMainActor { [weak self] in
            self?.reconcileAuthorization(newStatus, newAccuracy)
        }
    }

    public nonisolated func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        deliveryContext.runOnMainActor { [weak self] in
            guard let self, self.isActive, self.locationSubscriptionActive, self.pendingPulse == nil else { return }
            self.isLocationUpdating = false
            self.startBackgroundLocation()
            if self.isLocationUpdating { self.emitStatus("keepalive_location_resumed_after_pause") }
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let receipt = deliveryContext.capture(batchCount: locations.count, keepalive: true)
        deliveryContext.runOnMainActor { [weak self] in
            guard let self, self.isActive, receipt.receivedAt >= self.sessionStartedAt else { return }
            let delivery = self.deliveryContext.processing(receipt)
            LocationDiagnosticSource.keepalive.reportBatch(locations, delivery: delivery, to: self.onDiagnostic)
            if loc.horizontalAccuracy >= 0 { self.errorDiagnostics.reset() }
            let reference = self.lastLocationCallbackAt ?? self.subscriptionActivatedAt ?? receipt.receivedAt
            self.lastLocationCallbackAt = max(reference, receipt.receivedAt)
            if !self.keepTransientTaskActive && self.backgroundTaskID != .invalid {
                self.endBackgroundTask()
            }
            let previous = self.lastDelivery
            self.lastDelivery = delivery
            defer { self.lastDelivery = previous }
            self.onLocationUpdate?(loc)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let receivedAt = LocationDiagnosticClock.now
        let failure = LocationErrorDiagnostics.Failure(error)
        deliveryContext.runOnMainActor { [weak self] in
            guard let self, self.isActive, receivedAt >= self.sessionStartedAt,
                  let details = self.errorDiagnostics.details(for: failure) else { return }
            self.onDiagnostic?("location_error", details)
        }
    }
}
