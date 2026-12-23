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
    private var lastRefreshToggleAt: TimeInterval = 0
    private var lastLocationCallbackAt: TimeInterval = 0
    private var subscriptionActivatedAt: TimeInterval = 0
    private var sessionStartedAt: TimeInterval = 0
    private var errorDiagnostics = LocationErrorDiagnostics(source: .keepalive)
    public private(set) var showsBackgroundIndicator: Bool = true

    public var onDiagnostic: ((String, [String: Any]) -> Void)?
    /// Returns true when the session has already requested a listener restart.
    var onStallCheck: (() -> Bool)?
    /// Provides the unified prolonged-silence threshold so background and foreground recovery stay aligned.
    var stallThresholdProvider: (() -> TimeInterval)?
    /// True while CoreLocation updates and the external subscription are both active.
    var isActivelyListening: Bool { isLocationUpdating && locationSubscriptionActive }
    /// Scoped to the synchronous onLocationUpdate callback.
    private(set) var lastDelivery: LocationDelivery?
    public var onLocationUpdate: ((CLLocation) -> Void)?
    public var onAuthorizationChange: ((CLAuthorizationStatus, CLAccuracyAuthorization) -> Void)?

    var canBindToViewModel: Bool {
        !isActive && !locationSubscriptionActive && !isLocationUpdating
            && onLocationUpdate == nil && onDiagnostic == nil && onAuthorizationChange == nil
            && onStallCheck == nil && stallThresholdProvider == nil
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

    private static var monotonicNow: TimeInterval {
        ProcessInfo.processInfo.systemUptime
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
        lastLocationCallbackAt = 0
        subscriptionActivatedAt = 0
        installObserversIfNeeded()

        renewBackgroundTask(name: "iReloc.SessionStartup")
        startWatchdog()
        emitStatus("keepalive_prepared")
    }

    /// Activates the navigation-grade CoreLocation subscription to trigger iAP2 `0xFFFA` immediately
    /// and sustain multi-hour background execution without any audio playback.
    public func activateLocationSubscription(forceRestart: Bool = true) {
        guard isActive else { return }
        locationSubscriptionActive = true
        keepTransientTaskActive = false
        if subscriptionActivatedAt == 0 {
            subscriptionActivatedAt = Self.monotonicNow
        }
        let inBackground = UIApplication.shared.applicationState == .background
        // Never tear down an active CoreLocation assertion while in the background;
        // dropping it surrenders our only background execution grant and causes OS suspension.
        let safeForceRestart = forceRestart && !inBackground
        if inBackground && isLocationUpdating {
            nudgeLocationSubscription()
        } else {
            startBackgroundLocation(forceRestart: safeForceRestart)
        }
        emitStatus("keepalive_location_activated", forcedRestart: safeForceRestart)
    }

    /// Reapplies the accuracy request while the existing listener remains active.
    public func nudgeLocationSubscription() {
        nudgeLocationSubscription(onApplied: nil)
    }

    func nudgeLocationSubscription(onApplied: (@MainActor @Sendable () -> Void)?) {
        guard isActive else { return }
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
            self.locationManager.startUpdatingLocation()
            self.isLocationUpdating = true
            onApplied?()
            self.emitStatus("keepalive_location_nudged")
        }
    }

    /// Forces a hard restart of CoreLocation subscription in the foreground only.
    /// While in the background, degrades to a non-destructive accuracy nudge so iOS never
    /// suspends the process for dropping its sole background location assertion.
    public func pulseLocationSubscription() {
        guard isActive else { return }
        locationSubscriptionActive = true
        if UIApplication.shared.applicationState == .background {
            nudgeLocationSubscription()
            return
        }
        subscriptionGeneration &+= 1
        let gen = subscriptionGeneration
        renewBackgroundTask(name: "iReloc.LocationPulse")
        locationManager.stopUpdatingLocation()
        isLocationUpdating = false
        invalidateBackgroundActivitySession()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.isActive, self.locationSubscriptionActive, self.subscriptionGeneration == gen else { return }
            self.startBackgroundLocation(forceRestart: false)
            self.emitStatus("keepalive_location_pulsed")
        }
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
        subscriptionGeneration &+= 1
        isActive = false
        locationSubscriptionActive = false
        isLocationUpdating = false
        keepTransientTaskActive = false
        lastRefreshToggleAt = 0
        lastLocationCallbackAt = 0
        subscriptionActivatedAt = 0
        stopWatchdog()

        locationManager.stopUpdatingLocation()
        locationManager.allowsBackgroundLocationUpdates = false
        locationManager.showsBackgroundLocationIndicator = false

        invalidateBackgroundActivitySession()
        endBackgroundTask()
    }

    /// Call after global Location Services is toggled OFF -> ON (e.g. `0xFFFC` -> `0xFFFA`),
    /// because turning Location Services off invalidates the previous `CLBackgroundActivitySession`.
    public func refreshAfterLocationToggle() {
        guard isActive else { return }
        let status = locationManager.authorizationStatus
        // Ignore early 0xFFFA callbacks while CoreLocation still reports denied/restricted;
        // restarting CLBackgroundActivitySession before authorization recovers causes a 0xFFFC/0xFFFA bounce loop.
        guard status == .authorizedAlways || status == .authorizedWhenInUse else { return }
        let now = Self.monotonicNow
        guard !isLocationUpdating || now - lastRefreshToggleAt >= 1.5 else { return }
        lastRefreshToggleAt = now
        let inBackground = UIApplication.shared.applicationState == .background
        // Avoid tearing down an existing CLBackgroundActivitySession while in the background;
        // if Location Services was previously disabled, locationManagerDidChangeAuthorization
        // already invalidated it so startBackgroundActivitySessionIfAvailable() will recreate it cleanly.
        if !inBackground {
            invalidateBackgroundActivitySession()
        }
        startBackgroundActivitySessionIfAvailable()
        startBackgroundLocation(forceRestart: false)
        if isLocationUpdating {
            locationManager.startUpdatingLocation()
        }
        emitStatus("keepalive_refreshed")
    }

    /// Only allows hiding the Dynamic Island / status bar background pill (and dropping
    /// `CLBackgroundActivitySession`) when `Always` location authorization is granted;
    /// under `WhenInUse`, keeping `CLBackgroundActivitySession` alive prevents iOS from
    /// suspending the process in the background and causing real-location snapbacks.
    private var shouldHoldBackgroundActivitySession: Bool {
        showsBackgroundIndicator || locationManager.authorizationStatus != .authorizedAlways
    }

    /// Enables or disables the system Dynamic Island / status bar background location indicator.
    /// When disabled, avoids holding `CLBackgroundActivitySession` (which forces the blue pill on iOS 17+)
    /// only if Always permission is granted so background NMEA delivery never stalls.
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
        if shouldHoldBackgroundActivitySession {
            startBackgroundActivitySessionIfAvailable()
        } else {
            invalidateBackgroundActivitySession()
            let status = locationManager.authorizationStatus
            if status == .authorizedAlways || status == .authorizedWhenInUse {
                locationManager.allowsBackgroundLocationUpdates = true
                locationManager.pausesLocationUpdatesAutomatically = false
                locationManager.showsBackgroundLocationIndicator = false
                locationManager.startUpdatingLocation()
                isLocationUpdating = true
            }
        }
        emitStatus("keepalive_indicator_updated")
    }

    // MARK: - Background Location Keep-Alive

    private func startBackgroundActivitySessionIfAvailable() {
        guard shouldHoldBackgroundActivitySession else {
            invalidateBackgroundActivitySession()
            return
        }
        if #available(iOS 17.0, *), backgroundActivitySession == nil {
            backgroundActivitySession = CLBackgroundActivitySession()
        }
    }

    private func invalidateBackgroundActivitySession() {
        if #available(iOS 17.0, *) {
            (backgroundActivitySession as? CLBackgroundActivitySession)?.invalidate()
        }
        backgroundActivitySession = nil
    }

    private func startBackgroundLocation(forceRestart: Bool = false) {
        let status = locationManager.authorizationStatus
        if status == .notDetermined {
            locationManager.requestAlwaysAuthorization()
        } else if status == .authorizedWhenInUse, !hasRequestedAlwaysUpgrade {
            hasRequestedAlwaysUpgrade = true
            locationManager.requestAlwaysAuthorization()
        }

        if forceRestart {
            locationManager.stopUpdatingLocation()
            isLocationUpdating = false
            invalidateBackgroundActivitySession()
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
            if subscriptionActivatedAt == 0 {
                subscriptionActivatedAt = Self.monotonicNow
            }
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
    /// Only touches `CLLocationManager` if updates genuinely stalled for > 25s or stopped.
    private func startWatchdog() {
        stopWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 30.0, repeating: 30.0, leeway: .seconds(5))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isActive, self.locationSubscriptionActive else { return }
                let status = self.locationManager.authorizationStatus
                guard status == .authorizedAlways || status == .authorizedWhenInUse else { return }

                let referenceTime = self.lastLocationCallbackAt > 0
                    ? self.lastLocationCallbackAt
                    : self.subscriptionActivatedAt
                let threshold = self.stallThresholdProvider?() ?? LocationConfirmationFilter.stallTimeout
                let stalled = referenceTime > 0
                    && (Self.monotonicNow - referenceTime) >= threshold
                if !self.isLocationUpdating {
                    self.startBackgroundLocation(forceRestart: false)
                    self.emitStatus("keepalive_location_restarted")
                } else if self.onStallCheck?() == true {
                    // Replayed callbacks can mask an outage. Do not cancel the
                    // requested restart with a second nudge in the same tick.
                    return
                } else if stalled {
                    self.nudgeLocationSubscription()
                    self.emitStatus("keepalive_location_stalled_nudged")
                }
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
        if locationSubscriptionActive {
            startBackgroundLocation(forceRestart: false)
        } else {
            renewBackgroundTask(name: "iReloc.BackgroundTransition")
        }
        emitStatus("app_background", appStateOverride: "background")
    }

    @objc private func handleWillEnterForeground() {
        guard isActive else { return }
        // Settings may have changed before the authorization delegate is delivered.
        let status = locationManager.authorizationStatus
        let accuracy = locationManager.accuracyAuthorization
        if authorizationReport.isNew(status, accuracy) { onAuthorizationChange?(status, accuracy) }
        if locationSubscriptionActive {
            startBackgroundLocation(forceRestart: false)
            if !keepTransientTaskActive {
                endBackgroundTask()
            }
        }
        emitStatus("app_foreground", appStateOverride: "foreground")
    }

    // MARK: - CLLocationManagerDelegate

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let newStatus = manager.authorizationStatus
        let newAccuracy = manager.accuracyAuthorization
        deliveryContext.runOnMainActor { [weak self] in
            guard let self else { return }
            _ = self.authorizationReport.isNew(newStatus, newAccuracy)
            self.onAuthorizationChange?(newStatus, newAccuracy)
            guard self.isActive else { return }
            let recovered = (self.lastAuthStatus == .denied || self.lastAuthStatus == .restricted)
                && (newStatus == .authorizedAlways || newStatus == .authorizedWhenInUse)
            self.lastAuthStatus = newStatus
            if newStatus == .denied || newStatus == .restricted {
                self.isLocationUpdating = false
                self.invalidateBackgroundActivitySession()
            } else if recovered {
                self.refreshAfterLocationToggle()
            } else if self.locationSubscriptionActive {
                self.startBackgroundLocation(forceRestart: false)
            }
        }
    }

    public nonisolated func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        deliveryContext.runOnMainActor { [weak self] in
            guard let self, self.isActive, self.locationSubscriptionActive else { return }
            self.isLocationUpdating = false
            self.startBackgroundLocation(forceRestart: false)
            self.emitStatus("keepalive_location_resumed_after_pause")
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
            self.lastLocationCallbackAt = Self.monotonicNow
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
