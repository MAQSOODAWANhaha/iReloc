import Combine
import CoreLocation
import Foundation
import MapKit
import Network
import SwiftUI
import UIKit

public enum InjectionPhase: Equatable, Sendable {
    case idle
    case connecting
    case waitingSubscription
    case injectingPendingLock
    case activeConfirmed
    case qualityDegraded
    case recovering
}

public enum PendingExternalAction: Identifiable, Equatable {
    case urlCommand(url: URL, summary: String)
    case incomingFile(url: URL, fileName: String)

    public var id: String {
        switch self {
        case .urlCommand(let url, _):
            return "url:\(url.absoluteString)"
        case .incomingFile(let url, _):
            return "file:\(url.resolvingSymlinksInPath().standardizedFileURL.path)"
        }
    }
}

@MainActor
public final class AppChromeState: ObservableObject {
    @Published public var appLanguage: AppLanguage
    @Published public var appearanceMode: AppAppearanceMode
    @Published public var alertMessage: String?
    @Published public var pendingExternalAction: PendingExternalAction?

    public init(appLanguage: AppLanguage, appearanceMode: AppAppearanceMode) {
        self.appLanguage = appLanguage
        self.appearanceMode = appearanceMode
    }
}

@MainActor
public final class ProtocolLogStore: ObservableObject {
    // The default timeline is a view only. Retention and full export are independent.
    static let businessEventNames: Set<String> = [
        "session_started", "session_stop_requested", "session_ended", "target_changed",
        "accessory_location_confirmed", "location_quality_degraded", "location_quality_recovered",
        "accessory_lock_lost", "location_update_silent", "location_observation_advisory",
        "authorization_changed", "reduced_accuracy_detected", "refresh_required", "refresh_started",
        "manual_retry", "manual_retry_blocked", "real_location_recovery_started",
        "real_location_restored", "real_location_recovery_ended",
        "trajectory_lock_released", "joystick_lock_released", "trajectory_held_for_relock", "joystick_held_for_relock",
        "error"
    ]

    static func isBusinessEvent(_ event: ProtocolEvent) -> Bool {
        businessEventNames.contains(event.name) || (event.name == "location_sample" && event.isDeviationTransition)
    }

    // Reserve space for decisions, measurements and user actions. Repeated transport
    // errors and reconnect handshakes use the transport budget even in the Diagnostics tab.
    private static let retainedDiagnosticNames = businessEventNames.union([
        "app_background", "app_foreground",
        "network_changed", "network_offline_lock_boost", "location_sample", "location_error",
        "location_batch_source_changed", "location_batch_device_observed", "accessory_screening_blocked",
        "refresh_countdown_started", "location_stall_recovery", "settings_url_opened", "finished", "stopped"
    ])

    public static let diagnosticEventNames = retainedDiagnosticNames.union([
        "subscription_resumed", "keepalive_prepared", "keepalive_location_activated",
        "post_refresh_wake_subscription", "post_refresh_soft_reconnect", "auto_lock_nudge",
        "auto_subscription_pulse", "auto_subscription_reconnect", "auto_subscription_recovery_after_stop",
        "keepalive_refreshed", "keepalive_location_stalled_nudged", "keepalive_location_restarted",
        "keepalive_location_pulsed", "keepalive_location_nudged",
        "keepalive_location_resumed_after_pause", "virtual_accessory_reconnecting",
        "virtual_accessory_error", "virtual_accessory_input_rejected", "virtual_accessory_output_failed",
        "virtual_accessory_closed", "virtual_accessory_cleanup_error", "iap2_link_reset_sent", "link_ready", "identification_accepted",
        "authentication_succeeded", "location_requested", "location_stopped"
    ])

    private static let diagnosticCapacity = 500
    private static let transportCapacity = 300

    @Published public private(set) var events: [ProtocolEvent] = []
    private var diagnosticCount = 0
    private(set) var droppedDiagnosticEvents = 0
    private(set) var droppedTransportEvents = 0
    var droppedEvents: Int { droppedDiagnosticEvents + droppedTransportEvents }

    public func append(_ event: ProtocolEvent) {
        insertHistory([event])
    }

    // Both channels share one chronological view. Insert after ties so a delayed
    // callback or a history flush cannot reorder same-time events across channels.
    func insertHistory(_ samples: [ProtocolEvent]) {
        guard !samples.isEmpty else { return }
        var ordered = events
        for sample in samples {
            let diagnostic = Self.retainedDiagnosticNames.contains(sample.name)
            let full = diagnostic ? diagnosticCount >= Self.diagnosticCapacity
                : ordered.count - diagnosticCount >= Self.transportCapacity
            let previous = ordered.lastIndex { $0.timestamp <= sample.timestamp }
            ordered.insert(sample, at: previous.map { $0 + 1 } ?? 0)
            if full, let oldest = ordered.firstIndex(where: { Self.retainedDiagnosticNames.contains($0.name) == diagnostic }) {
                ordered.remove(at: oldest)
                if diagnostic { droppedDiagnosticEvents += 1 }
                else { droppedTransportEvents += 1 }
            } else if diagnostic {
                diagnosticCount += 1
            }
        }
        events = ordered
    }

    public func clear() {
        droppedDiagnosticEvents = 0
        droppedTransportEvents = 0
        diagnosticCount = 0
        events.removeAll()
    }

    func export(_ entry: ProtocolEvent? = nil) -> String {
        let containsFirst = entry == nil || entry?.id == events.first?.id
        return ProtocolLogExport.text(
            for: entry.map { [$0] } ?? events,
            droppedDiagnosticEvents: containsFirst ? droppedDiagnosticEvents : 0,
            droppedTransportEvents: containsFirst ? droppedTransportEvents : 0
        )
    }
}

@MainActor
public final class iRelocViewModel: ObservableObject {
    public static let shared = iRelocViewModel()

    public let store = CredentialStore()
    public let coreLocation = LiveCoreLocationMonitor()
    public let chromeState: AppChromeState
    public let logStore = ProtocolLogStore()
    public let telemetryStore = LiveSessionTelemetryStore()
    private let keepAlive: BackgroundKeepAlive
    private let geocoder = CLGeocoder()
    private var cancellables = Set<AnyCancellable>()

    @Published public var intervalSeconds: Double {
        didSet { store.intervalSeconds = intervalSeconds }
    }
    @Published public var durationSeconds: Double {
        didSet { store.durationSeconds = durationSeconds }
    }
    @Published public var gcj02CorrectionEnabled: Bool {
        didSet {
            store.gcj02CorrectionEnabled = gcj02CorrectionEnabled
            rebuildCachedRouteMapCoordinates()
        }
    }
    @Published public var microJitterEnabled: Bool {
        didSet {
            store.microJitterEnabled = microJitterEnabled
            session?.setMicroJitterEnabled(microJitterEnabled)
        }
    }
    @Published public var backgroundLocationIndicatorEnabled: Bool {
        didSet {
            store.backgroundLocationIndicatorEnabled = backgroundLocationIndicatorEnabled
            keepAlive.setBackgroundIndicatorEnabled(backgroundLocationIndicatorEnabled)
        }
    }
    @Published public var appearanceMode: AppAppearanceMode {
        didSet {
            store.appearanceMode = appearanceMode
            chromeState.appearanceMode = appearanceMode
        }
    }
    @Published public var appLanguage: AppLanguage {
        didSet {
            store.appLanguage = appLanguage
            chromeState.appLanguage = appLanguage
            Self.applyLayoutDirection(isRTL: appLanguage.isRTL)
            if !isCurrentInspectedFavorite {
                reverseGeocode(wgsLocation: inspectedLocation)
            }
        }
    }

    public static func applyLayoutDirection(isRTL: Bool) {
        let semantic: UISemanticContentAttribute = isRTL ? .forceRightToLeft : .forceLeftToRight
        UIView.appearance().semanticContentAttribute = semantic
        UINavigationBar.appearance().semanticContentAttribute = semantic
        UITabBar.appearance().semanticContentAttribute = semantic
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.semanticContentAttribute = semantic
                window.rootViewController?.view.semanticContentAttribute = semantic
            }
        }
    }
    @Published public var mapStyle: MapDisplayStyle {
        didSet { store.mapStyle = mapStyle }
    }
    @Published public var mapSource: MapSource {
        didSet {
            store.mapSource = mapSource
            rebuildCachedRouteMapCoordinates()
        }
    }
    @Published public var refreshCountdownPreset: RefreshCountdownPreset {
        didSet { store.refreshCountdownPreset = refreshCountdownPreset }
    }

    // MARK: - Target & Selected Location (WGS-84)
    /// The location currently being sent to the iPhone (or ready to send).
    @Published public var targetLocation: TargetLocation {
        didSet {
            store.lastTargetLocation = targetLocation
            pushLocationToSession()
        }
    }
    /// Candidate pin dropped on the map while a session is already active (allows browsing before tapping Update).
    @Published public var pendingLocation: TargetLocation?
    @Published public var selectedPlaceName: String = L10n.tr("map.selected_place")
    @Published public var selectedPlaceAddress: String = ""

    // MARK: - Favorites, Recents (30), Saved Routes, & Recovery
    @Published public var favorites: [FavoriteLocation] = []
    @Published public var recents: [RecentLocation] = []
    @Published public var recentSearchQueries: [String] = []
    @Published public var savedRoutes: [SavedRoute] = []
    @Published public var interruptedSession: InterruptedSessionRecord?

    // MARK: - Trajectory / Route Simulation State
    @Published public var controlMode: LocationControlMode = .fixed {
        didSet {
            if controlMode != .route {
                isFreehandDrawing = false
            }
        }
    }
    @Published public var routeCreationMode: RouteCreationMode = .road {
        didSet {
            if routeCreationMode == .road {
                isFreehandDrawing = false
            } else if routeCreationMode == .freehand && !isRouteSessionActive && plannedRoutePoints.count < 2 {
                isFreehandDrawing = true
            }
        }
    }
    @Published public var isFreehandDrawing = false {
        didSet {
            if !isFreehandDrawing {
                isFreehandAppending = false
            }
        }
    }
    @Published public var isFreehandAppending = false
    @Published public var activeSavedRouteID: UUID? = nil
    @Published public var routeWaypoints: [RouteWaypoint] = [] {
        didSet { rebuildCachedRouteMapCoordinates() }
    }
    @Published public var plannedRoutePoints: [RoutePoint] = [] {
        didSet { rebuildCachedRouteMapCoordinates() }
    }
    @Published public var plannedRouteDistanceMeters: Double = 0
    @Published public var isPlanningRoute = false
    @Published public var routePlanningNotice: String?
    @Published public var importedRouteTitle: String?
    @Published public var pendingCameraFocus: CLLocationCoordinate2D?
    let routeEditor = RouteEditorStore()
    private var cachedRouteMapPolyline: [CLLocationCoordinate2D] = []
    private var cachedRouteMapWaypoints: [CLLocationCoordinate2D] = []
    public var isCurrentRouteFreehand: Bool {
        routeCreationMode == .freehand || routeEditor.hasTrack
    }
    public var canUndoFreehandRoute: Bool {
        routeEditor.canUndo
    }
    public var canContinueFreehandRoute: Bool {
        !isRouteSessionActive && routeEditor.hasTrack
    }
    public var freehandContinuationHeadMapCoordinate: CLLocationCoordinate2D? {
        guard isFreehandDrawing, isFreehandAppending else { return nil }
        return routeEditor.head.map { toMapCoordinate($0.coordinate) }
    }
    public var freehandContinuationTailMapCoordinate: CLLocationCoordinate2D? {
        guard isFreehandDrawing, isFreehandAppending else { return nil }
        return routeEditor.continuationTail.map { toMapCoordinate($0.coordinate) }
    }
    @Published public var routePreset: RouteTransportPreset {
        didSet {
            store.routePreset = routePreset
            if oldValue != routePreset {
                if !routeEditor.suppressReplan {
                    routeSpeedMps = routePreset.defaultSpeedMps
                }
                session?.setTrajectoryPreset(routePreset)
                if !routeEditor.suppressReplan && !isRouteSessionActive && !routeEditor.hasTrack && routeWaypoints.count >= 2 && !oldValue.hasSameRoadTopology(as: routePreset) {
                    replanCurrentRoute()
                }
            }
        }
    }
    @Published public var routeSpeedMps: Double {
        didSet {
            scheduleSpeedPersistence()
            session?.setTrajectorySpeed(routeSpeedMps)
        }
    }
    @Published public var routeLoopMode: RouteLoopMode {
        didSet {
            store.routeLoopMode = routeLoopMode
            session?.setTrajectoryLoopMode(routeLoopMode)
            if !routeEditor.suppressReplan && !isRouteSessionActive {
                if routeEditor.hasTrack {
                    rebuildFreehandRouteForLoopMode()
                } else if routeWaypoints.count >= 3 && (oldValue == .loop || routeLoopMode == .loop) {
                    replanCurrentRoute()
                }
            }
        }
    }
    @Published public var routeRealisticMotionEnabled: Bool {
        didSet {
            store.routeRealisticMotionEnabled = routeRealisticMotionEnabled
            session?.setTrajectoryRealisticMotion(routeRealisticMotionEnabled)
        }
    }
    @Published public var routeStopGoalKind: RouteStopGoalKind {
        didSet { store.routeStopGoalKind = routeStopGoalKind }
    }
    @Published public var routeTargetDistanceKm: Double {
        didSet { store.routeTargetDistanceKm = routeTargetDistanceKm }
    }
    @Published public var routeTargetLaps: Int {
        didSet { store.routeTargetLaps = routeTargetLaps }
    }
    @Published public var routeBriefStopsEnabled: Bool {
        didSet {
            store.routeBriefStopsEnabled = routeBriefStopsEnabled
            session?.setTrajectoryBriefStops(routeBriefStopsEnabled)
        }
    }
    @Published public var routeStartProgress: Double = 0.0
    @Published public private(set) var routeRevision: UInt64 = 0
    public var trajectoryProgress: TrajectoryProgress? {
        get { telemetryStore.trajectoryProgress }
        set { telemetryStore.trajectoryProgress = newValue }
    }
    @Published public var isRouteSessionActive = false

    // MARK: - Joystick (Free-Roam) Simulation State
    @Published public var joystickSpeedMps: Double {
        didSet {
            scheduleSpeedPersistence()
            session?.setJoystickSpeed(joystickSpeedMps)
        }
    }
    @Published public var joystickCruiseLocked = false
    @Published public var isJoystickSessionActive = false
    public var joystickProgress: JoystickProgress? {
        get { telemetryStore.joystickProgress }
        set { telemetryStore.joystickProgress = newValue }
    }

    // MARK: - Altitude Resolution
    @Published public var isResolvingAltitude = false

    // MARK: - Session & Diagnostics (Forwarded to LiveSessionTelemetryStore)
    public var snapshot: SessionSnapshot {
        get { telemetryStore.snapshot }
        set { telemetryStore.snapshot = newValue }
    }
    public var injectionPhase: InjectionPhase {
        get { telemetryStore.injectionPhase }
        set {
            guard telemetryStore.injectionPhase != newValue else { return }
            telemetryStore.injectionPhase = newValue
        }
    }
    public var isAccessoryLocationConfirmed: Bool {
        get { telemetryStore.isAccessoryLocationConfirmed }
        set { telemetryStore.isAccessoryLocationConfirmed = newValue }
    }
    public var isStoppingSession: Bool {
        get { telemetryStore.isStoppingSession }
        set { telemetryStore.isStoppingSession = newValue }
    }
    @Published public var needsLocationServiceRefresh = false
    @Published public var isLocationRefreshGuideActive = false
    @Published public var isRestoringRealLocation = false
    @Published public var needsRestoreLocationRefresh = false
    @Published public var realLocationRestoredNotice = false
    @Published public private(set) var locationAuthorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published public private(set) var isLocationReducedAccuracy = false
    @Published public var isIntegrityCompromised = false

    public var events: [ProtocolEvent] {
        logStore.events
    }

    public var alertMessage: String? {
        get { chromeState.alertMessage }
        set { chromeState.alertMessage = newValue }
    }

    private var mfiSigner: RLMFiSigner?
    private var session: AccessoryLocationSession?
    private var lastKnownRealLocation: TargetLocation?
    private var lastPersistedRealLocation: TargetLocation?
    private let networkPathMonitor = NWPathMonitor()
    private let networkPathQueue = DispatchQueue(label: "com.ireloc.netpath", qos: .utility)
    private var lastNetworkSatisfied: Bool?
    private var diagnostics = LocationSessionDiagnostics()
    private var isAppInForeground = true
    private var pendingBackgroundSnapshot: SessionSnapshot?
    private var pendingBackgroundTrajectoryProgress: TrajectoryProgress?
    private var pendingBackgroundJoystickProgress: JoystickProgress?
    private var speedPersistTask: Task<Void, Never>?
    private var incomingURLTask: Task<Void, Never>?
    private let sessionCommands = SessionCommandCoordinator()
    private var inFlightImportPaths = Set<String>()
    private var pendingExternalQueue: [PendingExternalAction] = []
    private var subscriptionPulseTask: Task<Void, Never>?
    private var lockWatchdogTask: Task<Void, Never>?
    private var fixExpiryTask: Task<Void, Never>?
    private var fixExpiryDeadline: TimeInterval = 0
    private var postRefreshRecoveryTask: Task<Void, Never>?
    private var unexpectedStopRecoveryTask: Task<Void, Never>?
    private var refreshCountdownTask: Task<Void, Never>?
    private var locationStopDebounceTask: Task<Void, Never>?
    private var locationRefreshSawDisabled = false
    private var locationRefreshRetryCount = 0
    private var refreshReview = LocationRefreshReview()
    private var guideStartedAt: Date?
    private(set) var completedRefreshGuideID: UUID?
    private var confirmationFilter = LocationConfirmationFilter()
    private var observationWindow = LocationObservationWindow()
    private var lastRealFixTimestamp: Date?
    private var restoreStartedAt: Date?
    private var verticalTrend = LocationVerticalTrend()

    var currentObservedFix: LiveLocationTelemetry? {
        snapshot.isRunning ? verticalTrend.previous : nil
    }

    var locationSilenceLimit: TimeInterval { confirmationFilter.silenceLimit }
    var locationAwaitingUpdateThreshold: TimeInterval { confirmationFilter.awaitingUpdateThreshold }
    private var preciseLocationUnavailable: Bool {
        diagnostics.fixed && (isLocationReducedAccuracy || coreLocation.isReducedAccuracy)
    }

    private var isStrictlyConfirmed: Bool {
        guard diagnostics.fixed else { return isAccessoryLocationConfirmed }
        return !locationPermissionBlocked && !preciseLocationUnavailable && snapshot.authenticated
            && !snapshot.activeSentences.isEmpty && !isReconnectingLink && confirmationFilter.state == .confirmed
    }
    private var lockedFixedTargetRange: LocationTargetRange?
    private var rangeReferenceSource: String {
        guard lastKnownRealLocation != nil else { return "none" }
        return lastRealFixTimestamp == nil ? "cached" : "live"
    }
    private var isReconnectingLink = false
    private var lastAutoReconnectAt: TimeInterval = 0
    private let autoReconnectCooldownSeconds: TimeInterval = 90.0
    private var lastManualRetryAt: TimeInterval = 0
    private let manualRetryCooldownSeconds: TimeInterval = 4.0
    private var subscriptionWakeGeneration: UInt64 = 0
    private var loggedReducedAccuracyForSession = false
    private var restoreTask: Task<Void, Never>?
    private var restoreNoticeTask: Task<Void, Never>?
    private var isRestoreRefreshGuideActive = false
    private enum RestoreGuideOrigin { case idle, verifying, timedOut }
    private var restoreGuideOrigin: RestoreGuideOrigin = .idle
    private(set) var refreshGuideID = UUID()
    private var geocodeTask: Task<Void, Never>?
    private var geocodeGeneration: Int = 0
    private var elevationTask: Task<Void, Never>?
    private var elevationGeneration: Int = 0

    public var isAlwaysLocationAuthorized: Bool {
        locationAuthorizationStatus == .authorizedAlways
    }

    private var locationPermissionBlocked: Bool {
        locationAuthorizationStatus == .denied || locationAuthorizationStatus == .restricted
    }

    /// Distance in meters between the device's last known real location and the inspected/active target.
    public var distanceFromRealLocationMeters: Double? {
        let real: TargetLocation?
        if let cached = lastKnownRealLocation {
            real = cached
        } else if let latest = coreLocation.latest, latest.isUsableDeviceFix(maximumAge: 15) {
            real = TargetLocation(latitude: latest.latitude, longitude: latest.longitude, altitude: latest.altitude)
        } else {
            real = nil
        }
        guard let real else { return nil }
        let target: TargetLocation
        if snapshot.isRunning {
            target = session?.currentComparisonLocation() ?? targetLocation
        } else if controlMode == .route, let startPt = RouteGeometry.samplePoint(along: plannedRoutePoints, atProgress: routeStartProgress) {
            target = TargetLocation(latitude: startPt.latitude, longitude: startPt.longitude, altitude: startPt.altitude)
        } else {
            target = inspectedLocation
        }
        return RouteGeometry.distanceMeters(
            lat1: real.latitude,
            lon1: real.longitude,
            lat2: target.latitude,
            lon2: target.longitude
        )
    }

    /// True when the inspected pre-start target is > 15 km from the device's known real location.
    public var isInspectedLocationDistant: Bool {
        (distanceFromRealLocationMeters ?? 0) > 15_000.0
    }

    public var isDistantFromRealLocation: Bool {
        targetRange(for: session?.currentComparisonLocation() ?? targetLocation) == .far
    }

    private func computeTargetRange(for expected: TargetLocation) -> LocationTargetRange {
        guard let real = lastKnownRealLocation else { return .unknown }
        return LocationTargetRange(distance: RouteGeometry.distanceMeters(
            lat1: real.latitude, lon1: real.longitude,
            lat2: expected.latitude, lon2: expected.longitude
        ))
    }

    private func targetRange(for expected: TargetLocation) -> LocationTargetRange {
        if diagnostics.fixed, let lockedFixedTargetRange {
            return lockedFixedTargetRange
        }
        return computeTargetRange(for: expected)
    }

    /// Effective PiP refresh countdown seconds (honoring Auto distant escalation or user override).
    public var effectiveRefreshCountdownSeconds: Int {
        refreshCountdownPreset.effectiveSeconds(isDistant: isDistantFromRealLocation || isInspectedLocationDistant)
    }

    public var effectiveRouteTargetDistanceMeters: Double? {
        routeStopGoalKind == .distance ? max(200.0, routeTargetDistanceKm * 1000.0) : nil
    }

    public var effectiveRouteTargetLaps: Int? {
        routeStopGoalKind == .laps && routeLoopMode != .once ? max(1, routeTargetLaps) : nil
    }

    public init() {
        self.keepAlive = BackgroundKeepAlive(deliveryContext: coreLocation.deliveryContext)
        let initialLanguage = store.appLanguage
        let initialAppearance = store.appearanceMode
        self.chromeState = AppChromeState(appLanguage: initialLanguage, appearanceMode: initialAppearance)
        self.intervalSeconds = store.intervalSeconds
        self.durationSeconds = store.durationSeconds
        self.gcj02CorrectionEnabled = store.gcj02CorrectionEnabled
        self.microJitterEnabled = store.microJitterEnabled
        self.backgroundLocationIndicatorEnabled = store.backgroundLocationIndicatorEnabled
        self.appearanceMode = initialAppearance
        self.appLanguage = initialLanguage
        self.mapStyle = store.mapStyle
        self.mapSource = store.mapSource
        self.refreshCountdownPreset = store.refreshCountdownPreset
        self.targetLocation = store.lastTargetLocation
        let initialPreset = store.routePreset
        self.routePreset = initialPreset
        self.routeSpeedMps = store.routeSpeedMps
        self.routeLoopMode = store.routeLoopMode
        self.routeRealisticMotionEnabled = store.routeRealisticMotionEnabled
        self.routeStopGoalKind = store.routeStopGoalKind
        self.routeTargetDistanceKm = store.routeTargetDistanceKm
        self.routeTargetLaps = store.routeTargetLaps
        self.routeBriefStopsEnabled = store.routeBriefStopsEnabled
        self.joystickSpeedMps = store.joystickSpeedMps
        self.favorites = store.loadFavorites()
        self.recents = store.loadRecents()
        self.recentSearchQueries = store.loadRecentSearches()
        self.savedRoutes = store.loadSavedRoutes()
        self.interruptedSession = store.loadInterruptedSession()
        self.locationAuthorizationStatus = coreLocation.authorizationStatus
        self.isLocationReducedAccuracy = coreLocation.isReducedAccuracy
        self.isAppInForeground = UIApplication.shared.applicationState != .background

        let initialIntegrity = RLIntegrityGuard.verifyAll()
        self.isIntegrityCompromised = (initialIntegrity != [])
        self.mfiSigner = self.isIntegrityCompromised ? nil : store.loadBundledMFiSigner()
        self.lastKnownRealLocation = store.loadCachedRealLocation()
        self.lastPersistedRealLocation = self.lastKnownRealLocation
        self.keepAlive.setBackgroundIndicatorEnabled(self.backgroundLocationIndicatorEnabled)

        telemetryStore.onControlsWillChange = { [weak self] in
            self?.objectWillChange.send()
        }

        LocationRefreshPresenter.shared.onGuideClosed = { [weak self] reason in
            self?.handleRefreshGuideClosed(reason)
        }

        // Detect offline / Airplane Mode transitions so unconfirmed distant sessions immediately
        // boost NMEA acquisition and nudge CoreLocation without requiring manual retry.
        networkPathMonitor.pathUpdateHandler = { [weak self, context = coreLocation.deliveryContext] path in
            let satisfied = (path.status == .satisfied)
            let network = DiagnosticNetwork(path)
            context.updateNetwork(network)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasSatisfied = self.lastNetworkSatisfied
                self.lastNetworkSatisfied = satisfied
                if let previous = self.diagnostics.updateNetwork(network) {
                    self.recordDiagnostic("network_changed", ["previous_network": previous.rawValue])
                }
                if wasSatisfied == true && !satisfied,
                   self.snapshot.isRunning,
                   !self.isAccessoryLocationConfirmed,
                   !self.preciseLocationUnavailable, !self.shouldObserveMissingSubscription(),
                   !self.isLocationRefreshGuideActive {
                    self.appendEvent(ProtocolEvent(
                        name: "network_offline_lock_boost",
                        detail: "{\"event\":\"network_offline_lock_boost\"}"
                    ))
                    self.session?.triggerFastBurst(seconds: 15.0)
                    if self.snapshot.activeSentences.isEmpty {
                        self.keepAlive.refreshAfterLocationToggle()
                    } else {
                        self.keepAlive.nudgeLocationSubscription()
                    }
                }
            }
        }
        networkPathMonitor.start(queue: networkPathQueue)

        self.keepAlive.onDiagnostic = { [weak self] event, details in
            self?.recordDiagnostic(event, details, isError: event == "location_error")
        }
        self.keepAlive.onStallCheck = { [weak self] in
            // The short watchdog owns its first recovery attempt. A periodic
            // restart just before its nudge would be cancelled by that nudge.
            guard let self, self.lockWatchdogTask == nil else { return false }
            return self.tryRecoverStalledLocation()
        }
        self.keepAlive.stallThresholdProvider = { [weak self] in
            self?.confirmationFilter.prolongedSilenceThreshold ?? LocationConfirmationFilter.stallTimeout
        }
        self.coreLocation.onDiagnostic = self.keepAlive.onDiagnostic

        self.keepAlive.onLocationUpdate = { [weak self] loc in
            guard let self else { return }
            self.coreLocation.ingestExternalLocation(loc, publishToUI: self.isAppInForeground,
                                                     delivery: self.keepAlive.lastDelivery)
        }

        self.keepAlive.onAuthorizationChange = { [weak self] status, accuracy in
            guard let self else { return }
            self.coreLocation.syncAuthorization(status: status, accuracy: accuracy)
        }

        self.coreLocation.onTelemetryUpdate = { [weak self] telemetry in
            self?.evaluateCoreLocationConfirmation(telemetry)
        }

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isAppInForeground = false
                self?.confirmationFilter.noteCadenceBreak()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.handleAppEnteredForeground()
            }
            .store(in: &cancellables)

        self.coreLocation.$authorizationStatus
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                self?.handleLocationAuthorizationChange(status)
            }
            .store(in: &cancellables)

        self.coreLocation.onAccuracyChange = { [weak self] reduced in
            self?.handleAccuracyChange(reduced: reduced)
        }

        reverseGeocode(wgsLocation: targetLocation)
    }

    deinit {
        networkPathMonitor.cancel()
        fixExpiryTask?.cancel()
    }

    private func appendEvent(_ event: ProtocolEvent) {
        var event = event
        let recovery = isRestoringRealLocation || event.name.hasPrefix("real_location_")
        event.sessionID = diagnostics.sessionID ?? (recovery ? diagnostics.recoverySessionID : nil)
        logStore.append(event)
    }

    private func recordDiagnostic(_ name: String, _ fields: [String: Any] = [:], isError: Bool = false,
                                  isDeviationTransition: Bool = false) {
        let now = LocationDiagnosticClock.now
        switch name {
        case "network_changed", "location_quality_degraded", "accessory_lock_lost", "refresh_required", "session_stop_requested",
             "location_quality_recovered", "manual_retry", "location_update_silent", "location_observation_advisory":
            logStore.insertHistory(diagnostics.captureHistory(now: now))
        default: break
        }
        let incomingBatch = name.hasPrefix("location_batch_")
        var payload = diagnostics.context(now: now, incomingBatch: incomingBatch)
        if diagnostics.sessionID != nil {
            let withEvidence = ProtocolLogExport.evidenceEvents.contains(name)
            // A batch and its final sample share a single delegate-entry snapshot.
            if let session, incomingBatch, let received = fields["ack_count"] as? Int {
                let processed = session.acknowledgedPacketCount
                if processed != received { payload["ack_count_at_processing"] = processed }
            } else if let session, name != "location_sample" || fields["is_background"] == nil {
                payload.merge(session.activityDiagnostics.fields(for: name, includeTiming: withEvidence)) { _, new in new }
            }
            payload["is_background"] = LocationSessionDiagnostics.isBackground(
                appState: fields["app_state"] as? String, fallback: payload["is_background"] as? Bool ?? !isAppInForeground
            )
            if payload["ack_count"] == nil && fields["ack_count"] == nil {
                payload["ack_count"] = isStoppingSession ? snapshot.packetsAcknowledged : 0
            }
            // The lifecycle notification can precede the UI's foreground check.
            // Project that check without consuming the real transition or its watchdog.
            var logFilter = confirmationFilter
            if diagnostics.fixed && logFilter.state.hasLock && (locationPermissionBlocked || preciseLocationUnavailable) {
                logFilter.interrupt(kind: .authorizationOrClock)
            } else if name == "app_foreground", diagnostics.fixed {
                _ = logFilter.checkFreshness(at: Date())
            }
            payload["state"] = logFilter.state.rawValue
            payload["confirmed"] = logFilter.state == .confirmed
            payload["has_lock"] = logFilter.state.hasLock
            if withEvidence {
                if name == "app_foreground" { diagnostics.enteredForeground(at: now) }
                if name == "app_background" || name == "app_foreground" {
                    payload["listener_active"] = keepAlive.isActivelyListening
                    payload["is_subscribed"] = !snapshot.activeSentences.isEmpty
                    payload["has_ack"] = session?.hasCurrentLocationAcknowledgements(for: snapshot) == true
                }
                let decision = logFilter.decision()
                payload.merge(diagnostics.evidenceFields(silenceLimit: locationSilenceLimit, now: now,
                                                         decision: decision)) { _, new in new }
                if let presentation = currentFixedPresentation(decision: decision, evidenceTime: now) {
                    payload["display_state"] = presentation.detail.rawValue
                }
            }
            payload["is_guide_active"] = isLocationRefreshGuideActive
        }
        payload.merge(fields) { _, updated in updated }
        payload["event"] = name
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            appendEvent(ProtocolEvent(name: name, detail: "{}", isError: isError))
            return
        }
        var event = ProtocolEvent(name: name, detail: String(decoding: data, as: UTF8.self), isError: isError)
        event.isDeviationTransition = isDeviationTransition
        appendEvent(event)
    }

    private var diagnosticTargetRange: String {
        targetRange(for: session?.currentComparisonLocation() ?? targetLocation).rawValue
    }

    private func endDiagnostics(reason: String) {
        guard diagnostics.sessionID != nil else { return }
        recordDiagnostic("session_ended", [
            "reason": reason, "confirmations": diagnostics.confirmations, "losses": diagnostics.losses
        ], isError: reason == "error")
        diagnostics.end(willRecover: reason != "error")
    }

    private func requireLocationRefresh(reason: String) {
        guard snapshot.isRunning, !isStoppingSession, !locationPermissionBlocked,
              !preciseLocationUnavailable, !isStrictlyConfirmed else { return }
        guard !needsLocationServiceRefresh || reason == "post_refresh_timeout" else { return }
        if diagnostics.fixed {
            refreshReview.request(reason)
            syncConfirmationUI()
        } else {
            presentLocationReview(reason: reason, observe: false)
        }
    }

    private func presentLocationReview(reason: String, observe: Bool) {
        diagnostics.startIncident(reason)
        needsLocationServiceRefresh = !observe
        recordDiagnostic(observe ? "location_observation_advisory" : "refresh_required",
                         ["reason": reason, "advice": observe ? "observe" : "check"])
        if reason == "post_refresh_timeout", isLocationRefreshGuideActive, !observe {
            locationRefreshRetryCount += 1
            locationRefreshSawDisabled = false
            let nextSecs = min(30, max(effectiveRefreshCountdownSeconds, 25))
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 1,
                headline: L10n.tr("pip.step3.retry_longer.headline"),
                subtitle: L10n.format("pip.step3.retry_longer.subtitle", nextSecs)
            )
        }
    }

    private func scheduleSpeedPersistence() {
        speedPersistTask?.cancel()
        let routeSpeed = routeSpeedMps
        let joySpeed = joystickSpeedMps
        speedPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }
            self.store.routeSpeedMps = routeSpeed
            self.store.joystickSpeedMps = joySpeed
        }
    }

    private func handleAppEnteredForeground() {
        isAppInForeground = true
        confirmationFilter.noteCadenceBreak()
        if let pending = pendingBackgroundSnapshot {
            pendingBackgroundSnapshot = nil
            snapshot = pending
            updateInjectionPhase()
        }
        if let pendingProg = pendingBackgroundTrajectoryProgress {
            pendingBackgroundTrajectoryProgress = nil
            trajectoryProgress = pendingProg
        }
        if let pendingJoy = pendingBackgroundJoystickProgress {
            pendingBackgroundJoystickProgress = nil
            joystickProgress = pendingJoy
        }
        coreLocation.flushLatestToUI()
        if snapshot.isRunning {
            checkFixFreshness()
            syncConfirmationUI()
            session?.wakeForImmediateReconnect()
            if isLocationRefreshGuideActive && !LocationRefreshPresenter.shared.isActive {
                handleRefreshGuideClosed()
            }
        } else if isRestoreRefreshGuideActive && !LocationRefreshPresenter.shared.isActive {
            // PiP may never have become possible, with no delegate failure callback.
            LocationRefreshPresenter.shared.teardown()
            handleRefreshGuideClosed(.failedToStart)
        }
    }

    // MARK: - Coordinate Mapping Helpers

    /// True only when displaying Apple's native MapKit with Mainland China GCJ-02 correction enabled.
    /// Pure WGS-84 tile sources (CARTO / OSM / Esri) never apply GCJ-02 display shift.
    public var usesGCJ02MapCoordinates: Bool {
        !mapSource.isPureWGS84 && gcj02CorrectionEnabled
    }

    public func toMapCoordinate(_ wgs: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        if usesGCJ02MapCoordinates {
            return CoordinateTransform.wgs84ToGCJ02(lat: wgs.latitude, lon: wgs.longitude)
        }
        return wgs
    }

    public func fromMapCoordinate(_ mapCoord: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        if usesGCJ02MapCoordinates {
            return CoordinateTransform.gcj02ToWGS84(lat: mapCoord.latitude, lon: mapCoord.longitude)
        }
        return mapCoord
    }

    /// Converts a search result coordinate into canonical WGS-84.
    /// Apple's `MKLocalSearch` returns GCJ-02 for Mainland China POIs regardless of custom tile overlays,
    /// while Hong Kong, Macau, Taiwan, Japan, Korea, all overseas POIs, and OSM Nominatim results are pure WGS-84.
    public func selectSearchResultCoordinate(
        _ searchCoord: CLLocationCoordinate2D,
        isoCountryCode: String? = nil,
        isPureWGS84: Bool = false,
        name: String? = nil,
        address: String? = nil
    ) {
        let wgs = resolveSearchCoordinateToWGS84(
            searchCoord,
            isoCountryCode: isoCountryCode,
            isPureWGS84: isPureWGS84
        )
        selectWGSLocation(
            TargetLocation(latitude: wgs.latitude, longitude: wgs.longitude, altitude: inspectedLocation.altitude),
            name: name,
            address: address,
            resolveAltitude: true
        )
    }

    public func resolveSearchCoordinateToWGS84(
        _ searchCoord: CLLocationCoordinate2D,
        isoCountryCode: String?,
        isPureWGS84: Bool
    ) -> CLLocationCoordinate2D {
        guard !isPureWGS84 && gcj02CorrectionEnabled else { return searchCoord }
        if let code = isoCountryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
           !code.isEmpty,
           code != "CN" {
            return searchCoord
        }
        // Let gcj02ToWGS84 validate Mainland China membership in canonical WGS-84 space so
        // border POIs near Shenzhen/HK or Zhuhai/Macau whose GCJ-02 shift crosses a polygon edge invert cleanly.
        return CoordinateTransform.gcj02ToWGS84(lat: searchCoord.latitude, lon: searchCoord.longitude)
    }

    private func rebuildCachedRouteMapCoordinates() {
        cachedRouteMapPolyline = plannedRoutePoints.map { toMapCoordinate($0.coordinate) }
        cachedRouteMapWaypoints = routeWaypoints.map { toMapCoordinate($0.coordinate) }
        routeRevision &+= 1
    }

    public var activeMapCoordinate: CLLocationCoordinate2D {
        if isRouteSessionActive, let loc = trajectoryProgress?.currentLocation {
            return toMapCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude))
        }
        if isJoystickSessionActive, let loc = joystickProgress?.currentLocation {
            return toMapCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude))
        }
        if controlMode == .route {
            if let preview = routeStartPreviewCoordinate {
                return preview
            }
            if let first = routeWaypoints.first {
                return toMapCoordinate(first.coordinate)
            }
        }
        return toMapCoordinate(CLLocationCoordinate2D(latitude: targetLocation.latitude, longitude: targetLocation.longitude))
    }

    /// Forward movement heading (0° = North, clockwise) for rotating the internal map arrow
    /// during trajectory simulation, joystick motion, or route start preview.
    public var activeHeadingDegrees: Double? {
        if isRouteSessionActive, let prog = trajectoryProgress {
            return prog.bearingDegrees
        }
        if isJoystickSessionActive, let prog = joystickProgress {
            return prog.headingDegrees
        }
        if controlMode == .route, routeStartPreviewCoordinate != nil, plannedRoutePoints.count >= 2 {
            return RouteGeometry.sampleBearing(along: plannedRoutePoints, atProgress: routeStartProgress)
        }
        return nil
    }

    /// Preview pin coordinate along the planned polyline when starting from mid-route (`routeStartProgress > 0`).
    public var routeStartPreviewCoordinate: CLLocationCoordinate2D? {
        guard controlMode == .route,
              !isRouteSessionActive,
              plannedRoutePoints.count >= 2,
              routeStartProgress > 0.005,
              let pt = RouteGeometry.samplePoint(along: plannedRoutePoints, atProgress: routeStartProgress) else {
            return nil
        }
        return toMapCoordinate(pt.coordinate)
    }

    public var routeMapPolylineCoordinates: [CLLocationCoordinate2D] {
        guard controlMode == .route || isRouteSessionActive else { return [] }
        return cachedRouteMapPolyline
    }

    public var routeMapWaypointCoordinates: [CLLocationCoordinate2D] {
        guard controlMode == .route || isRouteSessionActive else { return [] }
        return cachedRouteMapWaypoints
    }

    public var canDragRouteWaypoints: Bool {
        controlMode == .route && !isRouteSessionActive && !isFreehandDrawing && !routeEditor.hasTrack && !routeWaypoints.isEmpty
    }

    public var canStartRouteSession: Bool {
        !isIntegrityCompromised
            && mfiSigner != nil
            && !snapshot.isRunning
            && !isStoppingSession
            && !isPlanningRoute
            && plannedRoutePoints.count >= 2
            && plannedRouteDistanceMeters >= 1.0
    }

    public var currentLiveCoordinateSummary: TargetLocation {
        if isRouteSessionActive, let loc = trajectoryProgress?.currentLocation {
            return loc
        }
        if isJoystickSessionActive, let loc = joystickProgress?.currentLocation {
            return loc
        }
        return targetLocation
    }

    // MARK: - GPX Import & Export

    @discardableResult
    public func importGPXFileAsync(from url: URL) async -> Bool {
        defer { cleanupImportedCopyIfOwned(url) }
        guard !isRouteSessionActive && !isJoystickSessionActive else {
            alertMessage = L10n.tr("gpx.error.stop_session_first")
            return false
        }
        let defaultAlt = inspectedLocation.altitude
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try GPXCodec.parse(fileURL: url, defaultAltitude: defaultAlt)
            }.value
            return applyParsedGPXResult(result)
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    private func applyParsedGPXResult(_ result: GPXImportResult) -> Bool {
        if result.isSinglePoint, let pt = result.points.first {
            controlMode = .fixed
            isFreehandDrawing = false
            selectWGSLocation(
                TargetLocation(latitude: pt.latitude, longitude: pt.longitude, altitude: pt.altitude),
                name: result.name,
                resolveAltitude: !result.hasElevation
            )
            pendingCameraFocus = pendingMapCoordinate ?? activeMapCoordinate
            return true
        }

        guard !snapshot.isRunning else {
            alertMessage = L10n.tr("gpx.error.stop_session_first")
            return false
        }

        applyImportedTrack(result)
        return true
    }

    /// Exports the currently planned route (road, freehand, or imported GPX) to a temporary `.gpx` file URL.
    public func exportCurrentRouteToGPX(suggestedName: String) -> URL? {
        guard plannedRoutePoints.count >= 2 else { return nil }
        let data = GPXCodec.exportRoute(
            name: suggestedName,
            points: plannedRoutePoints,
            waypoints: routeWaypoints,
            speedMetersPerSecond: routeSpeedMps
        )
        do {
            return try GPXCodec.writeTemporaryFile(name: suggestedName, data: data)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    /// Exports a saved route to a temporary `.gpx` file URL.
    public func exportSavedRouteToGPX(_ route: SavedRoute) -> URL? {
        guard route.points.count >= 2 else { return nil }
        let data = GPXCodec.exportRoute(
            name: route.name,
            points: route.points,
            waypoints: route.waypoints,
            speedMetersPerSecond: route.speedMetersPerSecond,
            startDate: route.createdAt
        )
        do {
            return try GPXCodec.writeTemporaryFile(name: route.name, data: data)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    /// Exports the currently inspected fixed pin as a GPX 1.1 waypoint file.
    public func exportCurrentPinToGPX() -> URL? {
        let loc = inspectedLocation
        let name = selectedPlaceName.isEmpty ? "iReloc_Pin" : selectedPlaceName
        let data = GPXCodec.exportWaypoint(name: name, location: loc)
        do {
            return try GPXCodec.writeTemporaryFile(name: name, data: data)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    /// Exports a specific favorite place as a GPX 1.1 waypoint file.
    public func exportFavoriteToGPX(_ favorite: FavoriteLocation) -> URL? {
        let loc = TargetLocation(latitude: favorite.latitude, longitude: favorite.longitude, altitude: favorite.altitude)
        let data = GPXCodec.exportWaypoint(name: favorite.name, location: loc)
        do {
            return try GPXCodec.writeTemporaryFile(name: favorite.name, data: data)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    // MARK: - Favorites & Routes Backup (JSON Import / Export)

    /// Exports all saved places and saved routes as a versioned iReloc JSON backup file.
    public func exportBackupArchive() -> URL? {
        guard !favorites.isEmpty || !savedRoutes.isEmpty else {
            alertMessage = L10n.tr("backup.error.nothing_to_export")
            return nil
        }
        do {
            let data = try iRelocBackupCodec.encode(favorites: favorites, savedRoutes: savedRoutes)
            return try iRelocBackupCodec.writeTemporaryBackupFile(data: data)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func importBackupArchiveAsync(from url: URL) async -> iRelocBackupImportSummary? {
        defer { cleanupImportedCopyIfOwned(url) }
        do {
            let archive = try await Task.detached(priority: .userInitiated) {
                try iRelocBackupCodec.decode(fileURL: url)
            }.value
            return applyBackupArchive(archive)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    private func applyBackupArchive(_ archive: iRelocBackupArchive) -> iRelocBackupImportSummary {
        var addedFavorites = 0
        var updatedFavorites = 0
        var mergedFavorites = favorites

        for incoming in archive.favorites {
            if let idx = mergedFavorites.firstIndex(where: { existing in
                existing.id == incoming.id || (
                    existing.name == incoming.name
                    && RouteGeometry.distanceMeters(
                        lat1: existing.latitude, lon1: existing.longitude,
                        lat2: incoming.latitude, lon2: incoming.longitude
                    ) < 10.0
                )
            }) {
                if mergedFavorites[idx] != incoming {
                    mergedFavorites[idx] = incoming
                    updatedFavorites += 1
                }
            } else {
                mergedFavorites.append(incoming)
                addedFavorites += 1
            }
        }

        var addedRoutes = 0
        var updatedRoutes = 0
        var mergedRoutes = savedRoutes

        for incoming in archive.savedRoutes {
            if let idx = mergedRoutes.firstIndex(where: { existing in
                if existing.id == incoming.id { return true }
                guard existing.name == incoming.name,
                      let eFirst = existing.points.first, let eLast = existing.points.last,
                      let iFirst = incoming.points.first, let iLast = incoming.points.last else {
                    return false
                }
                return abs(existing.totalDistanceMeters - incoming.totalDistanceMeters) < 5.0
                    && RouteGeometry.distanceMeters(from: eFirst, to: iFirst) < 10.0
                    && RouteGeometry.distanceMeters(from: eLast, to: iLast) < 10.0
            }) {
                if mergedRoutes[idx] != incoming {
                    mergedRoutes[idx] = incoming
                    updatedRoutes += 1
                }
            } else {
                mergedRoutes.append(incoming)
                addedRoutes += 1
            }
        }

        favorites = mergedFavorites
        savedRoutes = mergedRoutes
        store.saveFavorites(favorites)
        store.saveSavedRoutes(savedRoutes)
        iRelocAppShortcuts.updateAppShortcutParameters()

        let summary = iRelocBackupImportSummary(
            addedFavorites: addedFavorites,
            updatedFavorites: updatedFavorites,
            addedRoutes: addedRoutes,
            updatedRoutes: updatedRoutes
        )
        let updatedTotal = updatedFavorites + updatedRoutes
        if updatedTotal > 0 {
            alertMessage = L10n.format("backup.import.success_with_updates", addedFavorites, addedRoutes, updatedTotal)
        } else {
            alertMessage = L10n.format("backup.import.success", addedFavorites, addedRoutes)
        }
        return summary
    }

    @discardableResult
    public func importDataFileAsync(from url: URL) async -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "json" {
            return await importBackupArchiveAsync(from: url) != nil
        }
        if ext == "gpx" {
            return await importGPXFileAsync(from: url)
        }
        let isJSON = await Task.detached(priority: .userInitiated) {
            Self.looksLikeJSONFile(url)
        }.value
        if isJSON {
            return await importBackupArchiveAsync(from: url) != nil
        }
        return await importGPXFileAsync(from: url)
    }

    /// Queues any pending files that iOS copied into `Documents/Inbox` (e.g. via Share Sheet / "Open in iReloc")
    /// through the user-confirmed import flow, deduplicating against `.onOpenURL`.
    public func processPendingInboxFiles() {
        let fm = FileManager.default
        guard let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let inboxDir = docsDir.appendingPathComponent("Inbox", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: inboxDir,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), !items.isEmpty else {
            return
        }
        let files = items
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }
        for fileURL in files {
            enqueueIncomingFileConfirmation(from: fileURL)
        }
    }

    private func canonicalImportPath(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func enqueueIncomingFileConfirmation(from url: URL) {
        let stdPath = canonicalImportPath(for: url)
        guard !inFlightImportPaths.contains(stdPath) else { return }
        if isOwnedInboxOrStagingFile(url) && !FileManager.default.fileExists(atPath: url.path) {
            return
        }
        let action = PendingExternalAction.incomingFile(url: url, fileName: url.lastPathComponent)
        enqueueExternalAction(action)
    }

    private func enqueueExternalAction(_ action: PendingExternalAction) {
        if chromeState.pendingExternalAction?.id == action.id ||
            pendingExternalQueue.contains(where: { $0.id == action.id }) {
            return
        }
        if chromeState.pendingExternalAction == nil {
            chromeState.pendingExternalAction = action
        } else {
            pendingExternalQueue.append(action)
        }
    }

    public func confirmPendingExternalAction() {
        guard let action = chromeState.pendingExternalAction else { return }
        advancePendingExternalActionQueue()
        switch action {
        case .incomingFile(let url, _):
            importIncomingFile(from: url)
        case .urlCommand(let url, _):
            executeConfirmedIncomingURL(url)
        }
    }

    public func cancelPendingExternalAction() {
        guard let action = chromeState.pendingExternalAction else { return }
        advancePendingExternalActionQueue()
        if case .incomingFile(let url, _) = action {
            cleanupImportedCopyIfOwned(url)
        }
    }

    private func advancePendingExternalActionQueue() {
        if pendingExternalQueue.isEmpty {
            chromeState.pendingExternalAction = nil
        } else {
            chromeState.pendingExternalAction = pendingExternalQueue.removeFirst()
        }
    }

    private func importIncomingFileAsync(from url: URL) async {
        let stdPath = canonicalImportPath(for: url)
        guard !inFlightImportPaths.contains(stdPath) else { return }
        if isOwnedInboxOrStagingFile(url) && !FileManager.default.fileExists(atPath: url.path) {
            return
        }
        inFlightImportPaths.insert(stdPath)
        defer { inFlightImportPaths.remove(stdPath) }
        if await importDataFileAsync(from: url) {
            iRelocTheme.hapticSuccess()
        }
    }

    private func importIncomingFile(from url: URL) {
        Task { @MainActor [weak self] in
            await self?.importIncomingFileAsync(from: url)
        }
    }

    private func isOwnedInboxOrStagingFile(_ url: URL) -> Bool {
        let stdPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let fm = FileManager.default
        let stagingPrefix = fm.temporaryDirectory
            .appendingPathComponent("iRelocImport", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        if stdPath.hasPrefix(stagingPrefix + "/") {
            return true
        }
        if let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let inboxPrefix = docsDir
                .appendingPathComponent("Inbox", isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            if stdPath.hasPrefix(inboxPrefix + "/") {
                return true
            }
        }
        return false
    }

    private func cleanupImportedCopyIfOwned(_ url: URL) {
        guard isOwnedInboxOrStagingFile(url) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private nonisolated static func looksLikeJSONFile(_ url: URL) -> Bool {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let prefix = (try? handle.read(upToCount: 64)) ?? Data()
        var idx = prefix.startIndex
        // Skip optional UTF-8 BOM (EF BB BF)
        if prefix.count >= 3,
           prefix[idx] == 0xEF,
           prefix[prefix.index(idx, offsetBy: 1)] == 0xBB,
           prefix[prefix.index(idx, offsetBy: 2)] == 0xBF {
            idx = prefix.index(idx, offsetBy: 3)
        }
        while idx < prefix.endIndex {
            let b = prefix[idx]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                idx = prefix.index(after: idx)
                continue
            }
            return b == UInt8(ascii: "{") || b == UInt8(ascii: "[")
        }
        return false
    }

    public func toggleTrajectoryPause() {
        guard isRouteSessionActive, let current = trajectoryProgress else { return }
        let nextPaused = !current.isPaused
        session?.setTrajectoryPaused(nextPaused)
        var updated = current
        updated.isPaused = nextPaused
        if nextPaused {
            updated.currentSpeedMps = 0
        }
        trajectoryProgress = updated
    }

    public var pendingMapCoordinate: CLLocationCoordinate2D? {
        guard let pending = pendingLocation else { return nil }
        return toMapCoordinate(CLLocationCoordinate2D(latitude: pending.latitude, longitude: pending.longitude))
    }

    /// Coordinate currently highlighted in the bottom card (pending selection if browsing, else active target).
    public var inspectedLocation: TargetLocation {
        pendingLocation ?? targetLocation
    }

    public var isCurrentInspectedFavorite: Bool {
        let loc = inspectedLocation
        return favorites.contains {
            abs($0.latitude - loc.latitude) < 1e-4 && abs($0.longitude - loc.longitude) < 1e-4
        }
    }

    public func selectLocationFromMap(_ mapCoord: CLLocationCoordinate2D, name: String? = nil, address: String? = nil) {
        let wgs = fromMapCoordinate(mapCoord)
        selectWGSLocation(
            TargetLocation(latitude: wgs.latitude, longitude: wgs.longitude, altitude: inspectedLocation.altitude),
            name: name,
            address: address,
            resolveAltitude: true
        )
    }

    public func selectWGSLocation(
        _ wgsLoc: TargetLocation,
        name: String? = nil,
        address: String? = nil,
        resolveAltitude: Bool = false
    ) {
        if snapshot.isRunning {
            // Keep active reported location unchanged until user taps "Update Here".
            pendingLocation = wgsLoc
        } else {
            pendingLocation = nil
            targetLocation = wgsLoc
        }

        if let name, !name.isEmpty {
            geocodeTask?.cancel()
            selectedPlaceName = name
            selectedPlaceAddress = address ?? String(format: "%.5f, %.5f", wgsLoc.latitude, wgsLoc.longitude)
        } else {
            selectedPlaceName = String(format: "%.5f, %.5f", wgsLoc.latitude, wgsLoc.longitude)
            selectedPlaceAddress = L10n.tr("map.geocoding")
            reverseGeocode(wgsLocation: wgsLoc)
        }

        if resolveAltitude {
            resolveElevation(for: wgsLoc)
        } else {
            cancelElevationResolution()
        }
    }

    public func clearPendingSelection() {
        pendingLocation = nil
        cancelElevationResolution()
        // Don't display the discarded name while the applied point is being resolved.
        selectedPlaceName = String(format: "%.5f, %.5f", targetLocation.latitude, targetLocation.longitude)
        selectedPlaceAddress = L10n.tr("map.geocoding")
        reverseGeocode(wgsLocation: targetLocation)
    }

    public func applyPendingLocationUpdate() {
        guard let pending = pendingLocation else { return }
        if snapshot.isRunning { sessionCommands.invalidate() }
        targetLocation = pending
        pendingLocation = nil
        if snapshot.isRunning && diagnostics.fixed {
            lockedFixedTargetRange = computeTargetRange(for: targetLocation)
        } else {
            lockedFixedTargetRange = nil
        }
        resetLocationObservation(changingTarget: true)
        needsLocationServiceRefresh = false
        lastAutoReconnectAt = 0
        // Keep external GPS stream unbroken (no void-fix gap) while bursting at 4 Hz.
        session?.notifyLocationUpdated(resetKalman: false, burstSeconds: 12.0)
        recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: targetLocation)
        persistRecoveryRecord()
        if snapshot.isRunning {
            recordDiagnostic("target_changed", ["target_range": diagnosticTargetRange, "reference_source": rangeReferenceSource])
            updateInjectionPhase()
            syncConfirmationUI()
            if isLocationRefreshGuideActive {
                dismissRefreshGuide() // Closing the guide resumes observation for the new target.
            } else {
                resumeSessionObservation()
            }
        }
    }

    // MARK: - Automatic Terrain Elevation Lookup

    private func cancelElevationResolution() {
        elevationTask?.cancel()
        elevationTask = nil
        elevationGeneration += 1
        isResolvingAltitude = false
    }

    private func resolveElevation(for wgsLocation: TargetLocation) {
        elevationTask?.cancel()
        elevationGeneration += 1
        let gen = elevationGeneration
        let lat = wgsLocation.latitude
        let lon = wgsLocation.longitude
        isResolvingAltitude = true

        elevationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.elevationGeneration == gen {
                    self.isResolvingAltitude = false
                }
            }

            let resolved = await ElevationService.fetchSingleElevation(latitude: lat, longitude: lon)
            guard !Task.isCancelled, self.elevationGeneration == gen, let altitude = resolved else { return }
            let rounded = (min(50_000.0, max(-500.0, altitude)) * 10.0).rounded() / 10.0
            self.applyResolvedAltitude(rounded, forLatitude: lat, longitude: lon)
        }
    }

    private func applyResolvedAltitude(_ altitude: Double, forLatitude lat: Double, longitude lon: Double) {
        if var pending = pendingLocation,
           abs(pending.latitude - lat) < 1e-6,
           abs(pending.longitude - lon) < 1e-6 {
            pending.altitude = altitude
            pendingLocation = pending
            return
        }
        if abs(targetLocation.latitude - lat) < 1e-6,
           abs(targetLocation.longitude - lon) < 1e-6 {
            var updated = targetLocation
            updated.altitude = altitude
            targetLocation = updated
            if isJoystickSessionActive {
                session?.updateJoystickAltitude(altitude)
            }
            if snapshot.isRunning {
                persistRecoveryRecord()
            }
        }
    }

    private func reverseGeocode(wgsLocation: TargetLocation) {
        geocoder.cancelGeocode()
        geocodeTask?.cancel()
        geocodeGeneration += 1
        let gen = geocodeGeneration
        let coordText = String(format: "%.5f, %.5f", wgsLocation.latitude, wgsLocation.longitude)

        geocodeTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }

            // 1. Try system CLGeocoder first (strict 2.0s non-blocking timeout so China GeoServices never hangs on overseas coords).
            if let resolved = await self.reverseGeocodeWithCLGeocoder(wgsLocation: wgsLocation, timeoutSeconds: 2.0, generation: gen) {
                guard !Task.isCancelled, self.geocodeGeneration == gen else { return }
                self.selectedPlaceName = resolved.title
                self.selectedPlaceAddress = resolved.address
                return
            }
            guard !Task.isCancelled, self.geocodeGeneration == gen else { return }

            // 2. Fallback to shared rate-limited OSM Nominatim + BigDataCloud reverse geocoder.
            if let resolved = await ReverseGeocodingService.reverseGeocodeFallback(
                latitude: wgsLocation.latitude,
                longitude: wgsLocation.longitude,
                acceptLanguage: L10n.nominatimAcceptLanguage,
                bigDataCloudLanguage: L10n.bigDataCloudLanguage
            ) {
                guard !Task.isCancelled, self.geocodeGeneration == gen else { return }
                self.selectedPlaceName = resolved.title
                self.selectedPlaceAddress = resolved.address
                return
            }
            guard !Task.isCancelled, self.geocodeGeneration == gen else { return }

            // 3. Final fallback: never leave geocoding placeholder stuck on screen.
            self.selectedPlaceName = coordText
            self.selectedPlaceAddress = L10n.tr("map.wgs84_coord")
        }
    }

    private func reverseGeocodeWithCLGeocoder(
        wgsLocation: TargetLocation,
        timeoutSeconds: TimeInterval,
        generation: Int
    ) async -> (title: String, address: String)? {
        let clLoc = CLLocation(latitude: wgsLocation.latitude, longitude: wgsLocation.longitude)
        let geocoder = self.geocoder
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func finish(_ value: (String, String)?) {
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                lock.unlock()
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                lock.lock()
                let stillPending = !resumed
                lock.unlock()
                if stillPending {
                    if self?.geocodeGeneration == generation {
                        geocoder.cancelGeocode()
                    }
                    finish(nil)
                }
            }

            let preferredLocale: Locale? = L10n.currentLanguage == .system ? nil : L10n.currentLanguage.locale
            geocoder.reverseGeocodeLocation(clLoc, preferredLocale: preferredLocale) { placemarks, _ in
                guard let pm = placemarks?.first else {
                    finish(nil)
                    return
                }
                let title = pm.name ?? pm.locality ?? pm.administrativeArea
                    ?? String(format: "%.5f, %.5f", wgsLocation.latitude, wgsLocation.longitude)
                let parts = [pm.country, pm.administrativeArea, pm.locality, pm.subLocality, pm.thoroughfare, pm.subThoroughfare]
                    .compactMap { $0 }
                    .reduce(into: [String]()) { acc, item in
                        if !acc.contains(item) { acc.append(item) }
                    }
                let addr = parts.isEmpty
                    ? String(format: "%.5f, %.5f", wgsLocation.latitude, wgsLocation.longitude)
                    : parts.joined(separator: " ")
                finish((title, addr))
            }
        }
    }

    // MARK: - Live Coordinate Sync

    private func pushLocationToSession() {
        session?.locationBox.set(targetLocation)
    }

    // MARK: - Interrupted Session Recovery

    public func resumeInterruptedSession() {
        guard let record = interruptedSession, !snapshot.isRunning else { return }
        controlMode = .fixed
        isFreehandDrawing = false
        selectWGSLocation(
            TargetLocation(latitude: record.latitude, longitude: record.longitude, altitude: record.altitude),
            name: record.placeName
        )
        start(mode: .send)
    }

    public func dismissInterruptedSession() {
        interruptedSession = nil
        store.saveInterruptedSession(nil)
    }

    private func persistRecoveryRecord() {
        let rec = InterruptedSessionRecord(
            placeName: selectedPlaceName,
            latitude: targetLocation.latitude,
            longitude: targetLocation.longitude,
            altitude: targetLocation.altitude
        )
        store.saveInterruptedSession(rec)
    }

    // MARK: - Session Readiness

    public var canStartSession: Bool {
        !isIntegrityCompromised && mfiSigner != nil && !snapshot.isRunning && !isStoppingSession
    }

    // MARK: - Location Injection Session

    public func start(mode: SessionMode, durationOverrideSeconds: TimeInterval? = nil) {
        startSessionInternal(
            mode: mode,
            trajectoryDriver: nil,
            joystickDriver: nil,
            durationOverrideSeconds: durationOverrideSeconds
        )
    }

    public func startRouteSession(durationOverrideSeconds: TimeInterval? = nil) {
        guard !snapshot.isRunning, !isStoppingSession, plannedRoutePoints.count >= 2 else { return }
        controlMode = .route
        isFreehandDrawing = false
        guard let driver = TrajectoryDriver(
            points: plannedRoutePoints,
            preset: routePreset,
            speedMetersPerSecond: routeSpeedMps,
            loopMode: routeLoopMode,
            realisticMotionEnabled: routeRealisticMotionEnabled,
            waitForStartLock: true,
            initialProgress: routeStartProgress,
            targetTotalDistanceMeters: effectiveRouteTargetDistanceMeters,
            targetLaps: effectiveRouteTargetLaps,
            briefStopsEnabled: routeBriefStopsEnabled
        ) else { return }

        let startLoc = driver.currentTargetLocation()
        let routeName: String
        if routeEditor.hasTrack {
            routeName = importedRouteTitle ?? "\(L10n.tr("route.creation.freehand")) · \(RouteGeometry.formatDistance(plannedRouteDistanceMeters))"
        } else if let firstName = routeWaypoints.first?.name, let lastName = routeWaypoints.last?.name {
            routeName = "\(firstName) → \(lastName)"
        } else {
            routeName = L10n.tr("route.saved.default_name")
        }
        selectWGSLocation(startLoc, name: routeName)
        isRouteSessionActive = true
        isJoystickSessionActive = false
        joystickProgress = nil
        joystickCruiseLocked = false
        pendingBackgroundJoystickProgress = nil
        trajectoryProgress = driver.initialProgress()
        pendingBackgroundTrajectoryProgress = nil
        recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: startLoc, kind: .route)
        startSessionInternal(
            mode: .send,
            trajectoryDriver: driver,
            joystickDriver: nil,
            durationOverrideSeconds: durationOverrideSeconds
        )
    }

    public func startJoystickSession(durationOverrideSeconds: TimeInterval? = nil) {
        guard !snapshot.isRunning, !isStoppingSession else { return }
        isFreehandDrawing = false
        if let pending = pendingLocation {
            targetLocation = pending
            pendingLocation = nil
        }
        let driver = JoystickDriver(
            initialLocation: targetLocation,
            maxSpeedMps: joystickSpeedMps,
            realisticMotionEnabled: routeRealisticMotionEnabled,
            waitForStartLock: true
        )
        controlMode = .joystick
        isRouteSessionActive = false
        trajectoryProgress = nil
        pendingBackgroundTrajectoryProgress = nil
        isJoystickSessionActive = true
        joystickCruiseLocked = false
        joystickProgress = driver.initialProgress()
        pendingBackgroundJoystickProgress = nil
        recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: targetLocation, kind: .joystick)
        persistRecoveryRecord()
        startSessionInternal(
            mode: .send,
            trajectoryDriver: nil,
            joystickDriver: driver,
            durationOverrideSeconds: durationOverrideSeconds
        )
    }

    public func updateJoystickInput(magnitude: Double, headingDegrees: Double?) {
        guard isJoystickSessionActive else { return }
        session?.setJoystickVector(magnitude: magnitude, headingDegrees: headingDegrees)
    }

    public func toggleJoystickCruiseLock() {
        guard isJoystickSessionActive else { return }
        joystickCruiseLocked.toggle()
        session?.setJoystickCruiseLocked(joystickCruiseLocked)
        if var prog = joystickProgress {
            prog.isCruiseLocked = joystickCruiseLocked
            joystickProgress = prog
        }
    }

    @discardableResult
    public func refreshIntegrityState() -> Bool {
        let violations = RLIntegrityGuard.verifyAll()
        let compromised = (violations != [])
        if compromised {
            isIntegrityCompromised = true
            mfiSigner = nil
        }
        return !compromised
    }

    private func startSessionInternal(
        mode: SessionMode,
        trajectoryDriver: TrajectoryDriver?,
        joystickDriver: JoystickDriver?,
        durationOverrideSeconds: TimeInterval? = nil
    ) {
        guard !snapshot.isRunning && !isStoppingSession else { return }
        guard refreshIntegrityState() else {
            isRouteSessionActive = false
            trajectoryProgress = nil
            isJoystickSessionActive = false
            joystickProgress = nil
            return
        }
        guard let mfiSigner else {
            alertMessage = L10n.tr("error.mfi_unavailable")
            isRouteSessionActive = false
            trajectoryProgress = nil
            isJoystickSessionActive = false
            joystickProgress = nil
            return
        }

        if trajectoryDriver == nil && joystickDriver == nil {
            controlMode = .fixed
            isFreehandDrawing = false
            isRouteSessionActive = false
            trajectoryProgress = nil
            pendingBackgroundTrajectoryProgress = nil
            isJoystickSessionActive = false
            joystickProgress = nil
            joystickCruiseLocked = false
            pendingBackgroundJoystickProgress = nil
            if let pending = pendingLocation {
                targetLocation = pending
                pendingLocation = nil
            }
            recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: targetLocation)
            persistRecoveryRecord()
        }
        interruptedSession = nil

        let effectiveDuration = durationOverrideSeconds ?? durationSeconds
        let config = SessionConfiguration(
            mode: mode,
            intervalSeconds: intervalSeconds,
            durationSeconds: mode == .probe ? max(20.0, effectiveDuration) : effectiveDuration
        )

        let fixedTarget = trajectoryDriver == nil && joystickDriver == nil
        let isFixedMode = fixedTarget && mode == .send
        lockedFixedTargetRange = isFixedMode ? computeTargetRange(for: targetLocation) : nil
        isReconnectingLink = false
        lastManualRetryAt = 0
        resetLocationObservation(expectedInterval: fixedTarget ? config.intervalSeconds : 1, fixedMode: isFixedMode)
        needsLocationServiceRefresh = false
        isLocationRefreshGuideActive = false
        lastAutoReconnectAt = 0
        pendingBackgroundSnapshot = nil
        loggedReducedAccuracyForSession = false
        cancelRestoreRecovery(result: .superseded)
        injectionPhase = .connecting
        cancelTriggerTasks()

        sessionCommands.invalidate()
        let sessionID = UUID()
        diagnostics.start(sessionID, fixed: isFixedMode,
                          reference: locationPermissionBlocked ? nil : coreLocation.latestRaw)
        syncConfirmationUI()
        let os = ProcessInfo.processInfo.operatingSystemVersion
        recordDiagnostic("session_started", [
            "control_mode": mode == .probe ? "probe" : controlMode.rawValue,
            "target_range": diagnosticTargetRange,
            "reference_source": rangeReferenceSource,
            "os_version": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "app_version": AppUpdateChecker.currentAppVersion,
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        ])

        // Arm a temporary OS background task until iAP2 auth completes and activates pure CoreLocation
        // background keep-alive (no silent audio playback, no internal GPS wake before auth).
        keepAlive.prepareForSession()

        let newSession = AccessoryLocationSession(
            id: sessionID,
            initialLocation: targetLocation,
            microJitterEnabled: microJitterEnabled,
            trajectoryDriver: trajectoryDriver,
            joystickDriver: joystickDriver,
            onEvent: { [weak self] event in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let entry = self.diagnostics.transportEvent(event, from: sessionID) else { return }
                        self.logStore.append(entry)
                    }
                }
            },
            onSnapshot: { [weak self] snap in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.session?.id == sessionID else { return }
                        let stateChanged = self.snapshot.isRunning != snap.isRunning
                            || self.snapshot.linkReady != snap.linkReady
                            || self.snapshot.identified != snap.identified
                            || self.snapshot.authenticated != snap.authenticated
                            || self.snapshot.activeSentences != snap.activeSentences
                            || self.snapshot.minimumUpdateInterval != snap.minimumUpdateInterval
                            || self.snapshot.lastError != snap.lastError

                        let lostSubscription = self.diagnostics.fixed && snap.isRunning
                            && !self.snapshot.activeSentences.isEmpty && snap.activeSentences.isEmpty
                        if self.snapshot.activeSentences.isEmpty && !snap.activeSentences.isEmpty {
                            self.observationWindow = LocationObservationWindow()
                            self.verticalTrend = LocationVerticalTrend()
                            self.confirmationFilter.noteCadenceBreak()
                            self.diagnostics.resetWindow()
                            self.isReconnectingLink = false
                            self.needsLocationServiceRefresh = false
                            self.refreshReview = LocationRefreshReview()
                        }
                        if self.isAppInForeground || stateChanged || !self.isAccessoryLocationConfirmed {
                            self.pendingBackgroundSnapshot = nil
                            self.snapshot = snap
                            if lostSubscription {
                                self.beginSubscriptionGap()
                            } else {
                                self.updateInjectionPhase()
                                if stateChanged { self.syncConfirmationUI() }
                            }
                        } else {
                            self.pendingBackgroundSnapshot = snap
                        }

                        if !snap.isRunning {
                            self.endDiagnostics(reason: snap.lastError == nil ? "completed" : "error")
                            self.session = nil
                            self.isReconnectingLink = false
                            self.lockedFixedTargetRange = nil
                            self.pendingBackgroundSnapshot = nil
                            self.pendingBackgroundTrajectoryProgress = nil
                            self.pendingBackgroundJoystickProgress = nil
                            self.isRouteSessionActive = false
                            self.trajectoryProgress = nil
                            self.isJoystickSessionActive = false
                            self.joystickProgress = nil
                            self.joystickCruiseLocked = false
                            self.cancelTriggerTasks()
                            self.keepAlive.stop()
                            self.coreLocation.setExternalFeedActive(false)
                            if snap.lastError == nil {
                                self.store.saveInterruptedSession(nil)
                                self.interruptedSession = nil
                            } else {
                                self.interruptedSession = self.store.loadInterruptedSession()
                            }
                            if !self.isRestoringRealLocation {
                                if snap.lastError == nil {
                                    self.beginRealLocationRecovery()
                                } else {
                                    self.coreLocation.stop()
                                }
                            }
                            self.resetLocationObservation()
                            self.needsLocationServiceRefresh = false
                            self.injectionPhase = .idle
                            if self.isLocationRefreshGuideActive {
                                self.isLocationRefreshGuideActive = false
                                LocationRefreshPresenter.shared.finishLocationRefresh(succeeded: false, message: L10n.tr("pip.finish.stopped.message"))
                            }
                        }
                    }
                }
            },
            onTrajectoryProgress: { [weak self] progress in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.session?.id == sessionID else { return }
                        let importantTransition = self.trajectoryProgress?.isCompleted != progress.isCompleted
                            || self.trajectoryProgress?.isWaitingForStartLock != progress.isWaitingForStartLock
                            || self.trajectoryProgress?.lapCount != progress.lapCount
                            || self.trajectoryProgress?.isPaused != progress.isPaused
                            || self.trajectoryProgress?.isBriefStopping != progress.isBriefStopping
                        if self.isAppInForeground || importantTransition {
                            self.pendingBackgroundTrajectoryProgress = nil
                            self.trajectoryProgress = progress
                        } else {
                            self.pendingBackgroundTrajectoryProgress = progress
                        }
                    }
                }
            },
            onJoystickProgress: { [weak self] progress in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.session?.id == sessionID else { return }
                        let importantTransition = self.joystickProgress?.isWaitingForStartLock != progress.isWaitingForStartLock
                            || self.joystickProgress?.isCruiseLocked != progress.isCruiseLocked
                            || self.joystickProgress?.isMoving != progress.isMoving
                        if self.isAppInForeground || importantTransition {
                            self.pendingBackgroundJoystickProgress = nil
                            self.joystickProgress = progress
                        } else {
                            self.pendingBackgroundJoystickProgress = progress
                        }
                    }
                }
            },
            onAuthenticated: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.session?.id == sessionID else { return }
                        self.handleSessionAuthenticated()
                    }
                }
            },
            onLocationRequested: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.session?.id == sessionID else { return }
                        self.handleLocationSubscribed()
                    }
                }
            },
            onLocationStopped: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.session?.id == sessionID else { return }
                        self.handleLocationStoppedBySystem()
                    }
                }
            },
            onLocationSubscriptionWithdrawn: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.session?.id == sessionID else { return }
                        self.handleLocationStoppedBySystem(explicitStop: false)
                    }
                }
            },
            onSubscriptionRestarted: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.session?.id == sessionID else { return }
                        if self.canReuseLocationListener { return }
                        self.keepAlive.refreshAfterLocationToggle()
                    }
                }
            },
            onReconnecting: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.session?.id == sessionID else { return }
                        self.cancelSubscriptionWait()
                        self.isReconnectingLink = true
                        var disconnected = self.pendingBackgroundSnapshot ?? self.snapshot
                        if !disconnected.activeSentences.isEmpty {
                            self.diagnostics.subscriptionStopped()
                        }
                        disconnected.activeSentences = []
                        disconnected.authenticated = false
                        disconnected.identified = false
                        disconnected.linkReady = false
                        self.pendingBackgroundSnapshot = nil
                        self.snapshot = disconnected
                        self.interruptLocationObservation(reason: "reconnecting")
                        self.keepAlive.beginTransientBackgroundBridge(reason: "iReloc.Reconnect")
                    }
                }
            }
        )
        newSession.setFallbackRealLocation(lastKnownRealLocation)
        // A session started by a shortcut may never receive a background transition.
        if UIApplication.shared.applicationState == .background {
            newSession.activityDiagnostics.beginBackground()
        }
        keepAlive.deliveryContext.bind(newSession.activityDiagnostics)
        self.session = newSession
        var starting = SessionSnapshot()
        starting.isRunning = true
        starting.mode = mode
        snapshot = starting
        syncConfirmationUI()
        newSession.start(configuration: config, mfiSigner: mfiSigner)
    }

    public func stopAndRestore() {
        // Explicit stop supersedes waiting starts, even when the previous session is
        // already detached and its last snapshot reports that it isn't running.
        let interruptedSwitch = sessionCommands.hasDeferredRecovery
        sessionCommands.invalidate()
        if session != nil || snapshot.isRunning {
            detachSession(forSwitch: false)
        } else if interruptedSwitch && isStoppingSession {
            recordDiagnostic("session_stop_requested", ["reason": "user_stop"])
        } else if !interruptedSwitch {
            if isRestoreRefreshGuideActive { dismissRefreshGuide() }
            return
        }
        beginRealLocationRecovery()
    }

    private func detachSession(forSwitch: Bool) {
        let reason = forSwitch ? "switch" : "user_stop"
        recordDiagnostic("session_stop_requested", ["reason": reason])
        cancelTriggerTasks()
        let activeSession = session
        session = nil
        if let pendingBackgroundSnapshot { snapshot = pendingBackgroundSnapshot }
        pendingBackgroundSnapshot = nil
        pendingBackgroundTrajectoryProgress = nil
        pendingBackgroundJoystickProgress = nil
        isRouteSessionActive = false
        trajectoryProgress = nil
        isJoystickSessionActive = false
        joystickProgress = nil
        joystickCruiseLocked = false
        if let activeSession {
            isStoppingSession = true
            snapshot.packetsAcknowledged = activeSession.acknowledgedPacketCount
            let recovery: (() -> Void)? = forSwitch ? { [weak self] in
                self?.beginRealLocationRecovery()
            } : nil
            sessionCommands.drain({
                await activeSession.stopAndWait()
            }, finished: { [weak self] in
                guard let self else { return }
                self.snapshot.packetsAcknowledged = activeSession.acknowledgedPacketCount
                // Explicit stop can supersede a switch while teardown is in progress.
                let stoppedDuringSwitch = forSwitch && !self.sessionCommands.hasDeferredRecovery
                self.endDiagnostics(reason: stoppedDuringSwitch ? "user_stop" : reason)
                self.isStoppingSession = false
                if self.isRestoringRealLocation {
                    self.startRealLocationVerification()
                }
            }, recoverIfAbandoned: recovery)
        } else {
            endDiagnostics(reason: reason)
        }
        keepAlive.stop()
        coreLocation.setExternalFeedActive(false)
        isReconnectingLink = false
        lockedFixedTargetRange = nil
        snapshot.isRunning = false
        snapshot.activeSentences = []
        resetLocationObservation()
        needsLocationServiceRefresh = false
        injectionPhase = .idle
        syncConfirmationUI()
        if isLocationRefreshGuideActive || isRestoreRefreshGuideActive {
            isLocationRefreshGuideActive = false
            isRestoreRefreshGuideActive = false
            LocationRefreshPresenter.shared.teardown()
        }
        store.saveInterruptedSession(nil)
        interruptedSession = nil
    }

    // MARK: - Post-Stop Real GPS Recovery

    private func finishVerification(_ result: LocationSessionDiagnostics.RecoveryResult) {
        guard let fields = diagnostics.finishRecoveryAttempt(result) else { return }
        recordDiagnostic("real_location_recovery_ended", fields)
    }

    private func expireVerification(_ attempt: Int) {
        guard diagnostics.activeRecovery == attempt, !snapshot.isRunning else { return }
        coreLocation.stop()
        cancelRestoreRecovery(result: .timeout)
    }

    private func cancelRestoreRecovery(result: LocationSessionDiagnostics.RecoveryResult = .cancelled) {
        finishVerification(result)
        // A timeout ends this attempt. Keep its session for an explicit retry,
        // and only let a newer device reading dismiss the outstanding notice.
        if result != .timeout { diagnostics.finishRecovery() }
        restoreStartedAt = result == .timeout ? Date() : nil
        restoreTask?.cancel()
        restoreTask = nil
        restoreNoticeTask?.cancel()
        restoreNoticeTask = nil
        isRestoringRealLocation = false
        needsRestoreLocationRefresh = result == .timeout
        realLocationRestoredNotice = false
        if isRestoreRefreshGuideActive {
            isRestoreRefreshGuideActive = false
            refreshCountdownTask?.cancel()
            refreshCountdownTask = nil
            LocationRefreshPresenter.shared.teardown()
        }
    }

    private func beginRealLocationRecovery() {
        restoreStartedAt = nil
        restoreTask?.cancel()
        restoreTask = nil
        restoreNoticeTask?.cancel()
        restoreNoticeTask = nil
        isRestoringRealLocation = true
        needsRestoreLocationRefresh = false
        realLocationRestoredNotice = false
        if !isStoppingSession { startRealLocationVerification() }
    }

    // The UI can show restoration in progress while stopAndWait is still draining.
    // Only a fix generated after teardown can confirm that restoration succeeded.
    private func startRealLocationVerification() {
        finishVerification(.cancelled)
        let attempt = diagnostics.beginRecoveryAttempt()
        recordDiagnostic("real_location_recovery_started", ["recovery_attempt": attempt])
        guard !locationPermissionBlocked else {
            finishVerification(.restricted)
            return
        }
        restoreStartedAt = Date()
        if isRestoreRefreshGuideActive {
            scheduleRestoreGuideExpiry(attempt: attempt)
            return
        }
        restoreTask = Task { @MainActor [weak self] in
            // Wait briefly for Void NMEA (GGA quality=0 / RMC status=V) + iAP2 RST + tunnel close to flush.
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled, let self, !self.snapshot.isRunning,
                  self.diagnostics.activeRecovery == attempt else { return }

            // Actively request fresh internal GNSS/Wi-Fi/Cell fix so `locationd` flushes the cached accessory fix.
            self.coreLocation.requestAndStart()
            self.coreLocation.pulseForAccessoryLock(requestSingleFix: true)
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, self.isRestoringRealLocation, !self.snapshot.isRunning else { return }
            self.coreLocation.pulseForAccessoryLock(requestSingleFix: true)

            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, self.isRestoringRealLocation, !self.snapshot.isRunning else { return }
            // Offer the guide while still waiting for a fresh non-accessory reading.
            self.needsRestoreLocationRefresh = true

            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled, self.isRestoringRealLocation, !self.snapshot.isRunning else { return }
            if !self.isRestoreRefreshGuideActive { self.expireVerification(attempt) }
        }
    }

    private func scheduleRestoreGuideExpiry(attempt: Int) {
        restoreTask?.cancel()
        restoreTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard !Task.isCancelled, let self, self.isRestoreRefreshGuideActive,
                  self.diagnostics.activeRecovery == attempt, !self.snapshot.isRunning else { return }
            self.expireVerification(attempt)
        }
    }

    /// A precision-only change does not necessarily change CLAuthorizationStatus.
    /// Never let a candidate or confirmation span a reduced-accuracy interval.
    private func handleAccuracyChange(reduced: Bool) {
        guard isLocationReducedAccuracy != reduced else { return }
        isLocationReducedAccuracy = reduced
        guard snapshot.isRunning, diagnostics.fixed, !locationPermissionBlocked else { return }
        cancelSubscriptionWait()
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        if !reduced { session?.resetLocationAcknowledgements() }
        interruptLocationObservation(reason: reduced ? "accuracy_reduced" : "accuracy_restored")
        guard !reduced else { return }
        if isLocationRefreshGuideActive && locationRefreshSawDisabled {
            schedulePostRefreshRecoveryWatchdog()
        } else {
            resumeSessionObservation()
        }
    }

    private func handleLocationAuthorizationChange(_ status: CLAuthorizationStatus) {
        let previous = locationAuthorizationStatus
        guard status != previous else { return }
        let regainedAccess = (locationPermissionBlocked || previous == .notDetermined)
            && (status == .authorizedAlways || status == .authorizedWhenInUse)
        locationAuthorizationStatus = status
        if locationPermissionBlocked || regainedAccess {
            isLocationReducedAccuracy = coreLocation.isReducedAccuracy
        } else {
            handleAccuracyChange(reduced: coreLocation.isReducedAccuracy)
        }
        // A subscription can end before permission changes, including before the first lock.
        recordDiagnostic("authorization_changed", [
            "previous_auth": previous.diagnosticName, "auth": status.diagnosticName
        ])

        if snapshot.isRunning {
            if locationPermissionBlocked {
                cancelSubscriptionWait()
                needsLocationServiceRefresh = false
                interruptLocationObservation(reason: "authorization_lost")
            } else if regainedAccess {
                session?.resetLocationAcknowledgements()
                resetLocationObservation(interrupted: true, interruptionReason: "authorization_regained")
                needsLocationServiceRefresh = false
                resumeSessionObservation()
            }
            guard isLocationRefreshGuideActive else { return }
            if locationPermissionBlocked {
                locationStopDebounceTask?.cancel()
                locationStopDebounceTask = nil
                if !locationRefreshSawDisabled || postRefreshRecoveryTask != nil {
                    locationRefreshSawDisabled = true
                    startLocationRefreshCountdown()
                }
            } else if locationRefreshSawDisabled && regainedAccess {
                refreshCountdownTask?.cancel()
                refreshCountdownTask = nil
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 3,
                    headline: L10n.tr("pip.step3.reopened.headline"),
                    subtitle: L10n.tr("pip.step3.reopened.subtitle")
                )
                session?.triggerFastBurst(seconds: 25.0)
                schedulePostRefreshRecoveryWatchdog()
            }
            return
        }

        guard isRestoringRealLocation else { return }
        if locationPermissionBlocked {
            finishVerification(.restricted)
            restoreTask?.cancel()
            restoreTask = nil
            restoreStartedAt = nil
            needsRestoreLocationRefresh = false
            if isRestoreRefreshGuideActive { startRestoreRefreshCountdown() }
        } else if regainedAccess {
            // The guide may already be closed. Resume the normal verification window
            // only after the previous session finishes and permission is available.
            guard isRestoreRefreshGuideActive else {
                if !isStoppingSession { beginRealLocationRecovery() }
                return
            }
            if !isStoppingSession { startRealLocationVerification() }
            refreshCountdownTask?.cancel()
            refreshCountdownTask = nil
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 3,
                headline: L10n.tr("pip.step3.restoring.headline"),
                subtitle: L10n.tr("pip.step3.restoring.subtitle")
            )
            coreLocation.requestAndStart()
            coreLocation.pulseForAccessoryLock(requestSingleFix: true)
        }
    }

    public func launchOneTapRestoreRefresh(skipAutoSettingsJump: Bool = false) {
        guard !snapshot.isRunning else { return }
        refreshGuideID = UUID()
        if !isRestoreRefreshGuideActive {
            restoreGuideOrigin = isRestoringRealLocation ? .verifying : (needsRestoreLocationRefresh ? .timedOut : .idle)
        }
        restoreTask?.cancel()
        finishVerification(.cancelled)
        restoreStartedAt = nil
        restoreTask = nil
        refreshCountdownTask?.cancel()
        refreshCountdownTask = nil
        isRestoreRefreshGuideActive = true
        isRestoringRealLocation = true
        needsRestoreLocationRefresh = false
        if !isStoppingSession { startRealLocationVerification() }
        LocationRefreshPresenter.shared.startLocationRefreshGuide(countdownSeconds: 7, isDistant: false)
        guard isRestoreRefreshGuideActive else { return }
        LocationRefreshPresenter.shared.updateLocationRefresh(
            step: 1,
            headline: L10n.tr("pip.step1.headline"),
            subtitle: L10n.tr("pip.step1.restore.subtitle")
        )
        guard !skipAutoSettingsJump else { return }
        // Let PiP enter smoothly before switching apps to Settings (avoids transition stutter).
        let commandID = sessionCommandID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self, refreshGuideID] in
            guard let self, self.refreshGuideID == refreshGuideID, self.isRestoreRefreshGuideActive else { return }
            self.openLocationServicesSettings(for: commandID, restoring: true)
        }
    }

    private func startRestoreRefreshCountdown() {
        refreshCountdownTask?.cancel()
        let countdownTotal = 7
        refreshCountdownTask = Task { @MainActor [weak self] in
            for remaining in stride(from: countdownTotal, through: 1, by: -1) {
                guard !Task.isCancelled, let self, self.isRestoreRefreshGuideActive else { return }
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 2,
                    headline: L10n.tr("pip.step2.restore.headline"),
                    subtitle: L10n.tr("pip.step2.subtitle"),
                    countdown: remaining
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled, let self, self.isRestoreRefreshGuideActive else { return }
            iRelocTheme.hapticMedium()
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 3,
                headline: L10n.tr("pip.step3.enable.headline"),
                subtitle: L10n.tr("pip.step3.restore.subtitle"),
                countdown: 0
            )
        }
    }

    // MARK: - Fast-Lock Auto-Trigger & One-Tap PiP Location Refresh

    private func cancelSubscriptionWait() {
        subscriptionPulseTask?.cancel()
        subscriptionPulseTask = nil
        unexpectedStopRecoveryTask?.cancel()
        unexpectedStopRecoveryTask = nil
    }

    private func cancelTriggerTasks() {
        cancelSubscriptionWait()
        refreshReview = LocationRefreshReview()
        lockWatchdogTask?.cancel()
        lockWatchdogTask = nil
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        refreshCountdownTask?.cancel()
        refreshCountdownTask = nil
        locationStopDebounceTask?.cancel()
        locationStopDebounceTask = nil
        locationRefreshSawDisabled = false
    }

    private func canTriggerAutoReconnect() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return lastAutoReconnectAt == 0 || (now - lastAutoReconnectAt) >= autoReconnectCooldownSeconds
    }

    /// An authenticated link can still be waiting for the first location request.
    private func resumeSessionObservation() {
        guard snapshot.isRunning, snapshot.authenticated, !isStrictlyConfirmed,
              !locationPermissionBlocked, !preciseLocationUnavailable, !isLocationRefreshGuideActive else { return }
        if snapshot.activeSentences.isEmpty {
            handleSessionAuthenticated(forceRestartLocation: false)
        } else {
            scheduleLockWatchdog()
        }
    }

    private func handleSessionAuthenticated(forceRestartLocation: Bool = true) {
        guard snapshot.isRunning else { return }
        cancelSubscriptionWait()
        // Route LiveCoreLocationMonitor through BackgroundKeepAlive's single CLLocationManager
        // to avoid running two simultaneous navigation-grade CoreLocation consumers.
        coreLocation.setExternalFeedActive(true)
        // Avoid tearing down an already-active CoreLocation listener during a soft link reconnect,
        // while keeping full cold-start restarts intact when initializing a new session.
        let shouldForceRestart = forceRestartLocation && !(isReconnectingLink && keepAlive.isActivelyListening)
        keepAlive.activateLocationSubscription(forceRestart: shouldForceRestart)
        // Once authenticated, a missing subscription belongs to the bounded
        // subscription wait. It must not block manual retry as an ongoing reconnect.
        isReconnectingLink = false
        updateInjectionPhase()
        syncConfirmationUI()
        guard !locationPermissionBlocked, !preciseLocationUnavailable, !isLocationRefreshGuideActive else { return }

        coordinateSubscriptionWake()
    }

    private func shouldObserveMissingSubscription(at now: TimeInterval = LocationDiagnosticClock.now) -> Bool {
        snapshot.activeSentences.isEmpty && !preciseLocationUnavailable
            && diagnostics.matchingWhileUnsubscribed(silenceLimit: locationSilenceLimit, now: now)
    }

    /// Serialized subscription wake-up escalation if `locationd` doesn't dispatch 0xFFFA promptly.
    private func coordinateSubscriptionWake() {
        subscriptionWakeGeneration &+= 1
        let wakeGeneration = subscriptionWakeGeneration
        cancelSubscriptionWait()

        // Escalating wake-up strategy if `locationd` doesn't dispatch 0xFFFA promptly:
        // 1–2: non-destructive accuracy-tier nudge (avoids dropping active consumers to 0)
        // 3: hard CoreLocation pulse
        // 4: cooldown-guarded iAP2 link reconnect to clear stale `iap2d` state, then surface 1-tap refresh.
        subscriptionPulseTask = Task { @MainActor [weak self] in
            for attempt in 1...3 {
                let delayNs: UInt64 = attempt == 1 ? 1_500_000_000 : 2_000_000_000
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self, self.snapshot.isRunning,
                      self.subscriptionWakeGeneration == wakeGeneration else { return }
                if !self.snapshot.activeSentences.isEmpty || self.preciseLocationUnavailable { return }
                // Preserve the listener while the system is still delivering matching fixes.
                if attempt == 3 && self.shouldObserveMissingSubscription() { continue }
                self.appendEvent(ProtocolEvent(
                    name: "auto_subscription_pulse",
                    detail: "{\"event\":\"auto_subscription_pulse\",\"attempt\":\(attempt),\"mode\":\"\(attempt < 3 ? "nudge" : "pulse")\"}"
                ))
                if attempt < 3 {
                    self.keepAlive.nudgeLocationSubscription()
                } else {
                    self.keepAlive.pulseLocationSubscription()
                }
            }

            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, self.snapshot.isRunning,
                  self.subscriptionWakeGeneration == wakeGeneration else { return }
            if !self.snapshot.activeSentences.isEmpty || self.preciseLocationUnavailable { return }

            if self.canTriggerAutoReconnect() && !self.shouldObserveMissingSubscription() {
                self.lastAutoReconnectAt = ProcessInfo.processInfo.systemUptime
                self.isReconnectingLink = true
                self.syncConfirmationUI()
                self.appendEvent(ProtocolEvent(
                    name: "auto_subscription_reconnect",
                    detail: "{\"event\":\"auto_subscription_reconnect\"}"
                ))
                self.session?.requestLinkReconnect(reason: "waiting_subscription_timeout")
            } else {
                self.isReconnectingLink = false
                self.requireLocationRefresh(reason: "subscription_timeout")
            }
        }
    }

    private var canReuseLocationListener: Bool {
        snapshot.authenticated && !snapshot.activeSentences.isEmpty && !locationPermissionBlocked
            && diagnostics.canReuseListener(listening: keepAlive.isActivelyListening,
                                            guideActive: isLocationRefreshGuideActive)
    }

    private func handleLocationSubscribed() {
        guard !snapshot.activeSentences.isEmpty else { return }
        isReconnectingLink = false
        let oldInterval = confirmationFilter.expectedInterval
        confirmationFilter.setSubscriptionInterval(snapshot.minimumUpdateInterval)
        if confirmationFilter.expectedInterval != oldInterval {
            lockWatchdogTask?.cancel()
            lockWatchdogTask = nil
            fixExpiryTask?.cancel()
            fixExpiryTask = nil
            checkFixFreshness()
        }
        if let gap = diagnostics.subscriptionResumed() {
            recordDiagnostic("subscription_resumed", ["subscription_gap_s": gap, "listener_active": keepAlive.isActivelyListening])
        }
        cancelSubscriptionWait()
        locationStopDebounceTask?.cancel()
        locationStopDebounceTask = nil
        updateInjectionPhase()
        syncConfirmationUI()

        if isLocationRefreshGuideActive {
            if locationRefreshSawDisabled && !locationPermissionBlocked {
                refreshCountdownTask?.cancel()
                refreshCountdownTask = nil
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 3,
                    headline: L10n.tr("pip.step3.subscribed.headline"),
                    subtitle: L10n.tr("pip.step3.subscribed.subtitle")
                )
                session?.triggerFastBurst(seconds: 25.0)
                schedulePostRefreshRecoveryWatchdog()
            }
            return
        }
        scheduleLockWatchdog()
    }

    // Start the new window at the empty snapshot. A later stop notification
    // must not erase a measurement already received during the same gap.
    private func beginSubscriptionGap(explicitStop: Bool = true) {
        guard diagnostics.subscriptionStopped() || !diagnostics.fixed else { return }
        let reason = explicitStop ? "subscription_stopped" : "subscription_withdrawn"
        interruptLocationObservation(reason: diagnostics.fixed ? "no_subscription" : reason)
    }

    private func handleLocationStoppedBySystem(explicitStop: Bool = true) {
        beginSubscriptionGap(explicitStop: explicitStop)

        // Debounce 0xFFFC by 0.9s during PiP refresh so transient app-switch hiccups never falsely
        // start the countdown before the user actually toggles Location Services off.
        if explicitStop && isLocationRefreshGuideActive && !locationRefreshSawDisabled {
            locationStopDebounceTask?.cancel()
            locationStopDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(LocationSessionDiagnostics.stopDebounce * 1_000_000_000))
                guard !Task.isCancelled,
                      let self,
                      self.isLocationRefreshGuideActive,
                      !self.locationRefreshSawDisabled,
                      self.snapshot.isRunning,
                      self.snapshot.activeSentences.isEmpty else { return }
                self.locationRefreshSawDisabled = true
                self.startLocationRefreshCountdown()
            }
            return
        }

        // Unexpected 0xFFFC during a multi-hour background session: debounce briefly, then
        // wake 0xFFFA non-destructively (never dropping the background location assertion).
        if !isLocationRefreshGuideActive && !locationPermissionBlocked && snapshot.isRunning {
            unexpectedStopRecoveryTask?.cancel()
            unexpectedStopRecoveryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled,
                      let self,
                      self.snapshot.isRunning,
                      !self.isLocationRefreshGuideActive,
                      self.snapshot.activeSentences.isEmpty else { return }
                self.appendEvent(ProtocolEvent(
                    name: "auto_subscription_recovery_after_stop",
                    detail: "{\"event\":\"auto_subscription_recovery_after_stop\"}"
                ))
                self.unexpectedStopRecoveryTask = nil
                self.resumeSessionObservation()
            }
        }
    }

    /// Wait once for a second good fix if the first one arrived near the deadline.
    /// Further callbacks cannot keep moving a pending refresh into the future.
    private func waitForConfirmationDeadline(elapsed: TimeInterval, minimumWait: TimeInterval = 0) async {
        let remaining = max(minimumWait, confirmationFilter.confirmationTimeout - elapsed)
        try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
        guard !Task.isCancelled, snapshot.isRunning, !isStrictlyConfirmed else { return }
        // PiP can start before the first subscription announces a slower cadence.
        // Adjust the original deadline once without restarting the recovery cycle.
        let adjustment = confirmationFilter.confirmationTimeout - elapsed - remaining
        if adjustment > 0 {
            try? await Task.sleep(nanoseconds: UInt64(adjustment * 1_000_000_000))
            guard !Task.isCancelled, snapshot.isRunning, !isStrictlyConfirmed else { return }
        }
        let grace = confirmationFilter.candidateGraceRemaining()
        if grace > 0 {
            try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
        }
    }

    /// The first recovery check may precede the last incoming fix. The existing
    /// keep-alive tick also checks for a later gap without starting a polling task.
    private func tryRecoverStalledLocation() -> Bool {
        guard snapshot.isRunning, !isStoppingSession, diagnostics.fixed else { return false }
        let stallThreshold = confirmationFilter.prolongedSilenceThreshold
        if diagnostics.expireStallRecovery(stallThreshold: stallThreshold) {
            recordDiagnostic("location_stall_recovery", ["reason": "no_sample"])
        }
        let eligibleState = confirmationFilter.state == .recovering
            || (diagnostics.fixed && confirmationFilter.state == .degraded)
        guard eligibleState, snapshot.authenticated,
              !isLocationRefreshGuideActive, !locationPermissionBlocked, !isLocationReducedAccuracy,
              keepAlive.authorizationStatus == .authorizedAlways || keepAlive.authorizationStatus == .authorizedWhenInUse,
              diagnostics.takeStallRecovery(
                  foreground: isAppInForeground && UIApplication.shared.applicationState == .active,
                  currentSubscription: session?.hasCurrentLocationAcknowledgements(for: snapshot) == true,
                  stallThreshold: stallThreshold
              ) else { return false }
        recordDiagnostic("location_stall_recovery", ["reason": "requested"])
        keepAlive.pulseLocationSubscription()
        return true
    }

    private func scheduleLockWatchdog() {
        guard snapshot.isRunning, !locationPermissionBlocked, !preciseLocationUnavailable,
              !snapshot.activeSentences.isEmpty, !isStrictlyConfirmed,
              !isLocationRefreshGuideActive, lockWatchdogTask == nil else { return }
        lockWatchdogTask = Task { @MainActor [weak self] in
            // Stage 1 (2.0s): boost valid NMEA stream to 5 Hz + non-destructive CoreLocation nudge.
            // Never emit void NMEA (quality=0) or tear down an active 0xFFFA endpoint here, as doing so
            // drops external GPS authority and causes CLNMEAScreener to lock onto real Wi-Fi/Cell fixes.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self, self.snapshot.isRunning else { return }
            if !self.isStrictlyConfirmed {
                self.recordDiagnostic("auto_lock_nudge")
                self.session?.triggerFastBurst(seconds: 12.0)
                self.keepAlive.nudgeLocationSubscription()
            }

            // Stage 2 (5.0s): prefer a nudge while new positions are arriving.
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, self.snapshot.isRunning else { return }
            if !self.isStrictlyConfirmed {
                self.session?.triggerFastBurst(seconds: 10.0)
                if !self.tryRecoverStalledLocation() {
                    self.keepAlive.nudgeLocationSubscription()
                }
            }

            await self.waitForConfirmationDeadline(elapsed: 5)
            guard !Task.isCancelled, self.snapshot.isRunning else { return }
            self.lockWatchdogTask = nil
            if !self.isStrictlyConfirmed {
                let reason = self.confirmationFilter.state == .recovering ? "recovery_timeout" : "confirmation_timeout"
                self.requireLocationRefresh(reason: reason)
            }
        }
    }

    private static func interruptionKind(for reason: String?) -> LocationConfirmationFilter.InterruptionKind {
        switch reason {
        case "reconnecting", "subscription_stopped", "subscription_withdrawn", "no_subscription":
            return .softReconnect
        case "authorization_lost", "authorization_regained", "clock_changed", "accuracy_reduced", "accuracy_restored":
            return .authorizationOrClock
        default:
            return .motionInterrupt
        }
    }

    private func resetLocationObservation(
        interrupted: Bool = false,
        expectedInterval: TimeInterval? = nil,
        fixedMode: Bool? = nil,
        changingTarget: Bool = false,
        interruptionReason: String? = nil,
        now: Date = Date()
    ) {
        fixExpiryTask?.cancel()
        fixExpiryTask = nil
        lockWatchdogTask?.cancel()
        lockWatchdogTask = nil
        refreshReview = LocationRefreshReview()
        needsLocationServiceRefresh = false
        observationWindow = LocationObservationWindow(start: now)
        if changingTarget {
            confirmationFilter.interrupt(kind: .targetChanged)
        } else if interrupted {
            let hadLock = confirmationFilter.state.hasLock
            confirmationFilter.interrupt(kind: Self.interruptionKind(for: interruptionReason))
            if hadLock, let interruptionReason {
                // Stamp the window that lost confirmation before clearing its last fix.
                recordLockLoss(reason: interruptionReason)
            }
        } else {
            let effectiveFixed = fixedMode ?? diagnostics.fixed
            confirmationFilter = LocationConfirmationFilter(
                expectedInterval: expectedInterval ?? confirmationFilter.configuredInterval,
                fixed: effectiveFixed
            )
            if expectedInterval == nil && !snapshot.activeSentences.isEmpty {
                confirmationFilter.setSubscriptionInterval(snapshot.minimumUpdateInterval)
            }
        }
        if let lockedFixedTargetRange { confirmationFilter.setTargetRange(lockedFixedTargetRange) }
        verticalTrend = LocationVerticalTrend()
        if snapshot.isRunning {
            if changingTarget { diagnostics.targetChanged() }
            else {
                diagnostics.resetWindow(discardReference: Self.interruptionKind(for: interruptionReason) == .authorizationOrClock)
            }
        }
        let targetLock = interrupted ? confirmationFilter.state.hasLock : false
        if isAccessoryLocationConfirmed != targetLock {
            isAccessoryLocationConfirmed = targetLock
            session?.markCoreLocationConfirmed(targetLock)
        }
        syncConfirmationUI(now: now)
    }

    private func interruptLocationObservation(reason: String, now: Date = Date()) {
        resetLocationObservation(interrupted: true, interruptionReason: reason, now: now)
        updateInjectionPhase()
    }

    /// Compare the device clock with our own baselines, never with a lone future fix.
    /// Rebase the active and restoration windows together after a backwards clock change.
    private func rebaseLocationTimeIfNeeded(at now: Date) {
        guard observationWindow.clockMovedBack(at: now)
            || (lastRealFixTimestamp ?? .distantPast) > now
            || (restoreStartedAt ?? .distantPast) > now else { return }
        lastRealFixTimestamp = nil
        if isLocationRefreshGuideActive { guideStartedAt = now }
        let checkingRestore = diagnostics.activeRecovery != nil || needsRestoreLocationRefresh
        restoreStartedAt = checkingRestore && !isStoppingSession ? now : nil
        if snapshot.isRunning {
            interruptLocationObservation(reason: "clock_changed", now: now)
            // A deferred subscription wake has already finished. Re-arm the missing
            // subscription path instead of waiting for a fix watchdog that requires it.
            if diagnostics.fixed && snapshot.activeSentences.isEmpty && !isReconnectingLink {
                resumeSessionObservation()
            } else {
                scheduleLockWatchdog()
            }
        } else {
            observationWindow = LocationObservationWindow(start: now)
        }
    }

    private func currentFixedPresentation(decision: ConfirmationDecision, evidenceTime: TimeInterval) -> FixedLocationPresentation? {
        guard snapshot.isRunning, !isStoppingSession, diagnostics.fixed, snapshot.mode == .send else { return nil }
        return diagnostics.fixedPresentation(
            decision: decision,
            permissionBlocked: locationPermissionBlocked,
            reducedAccuracy: preciseLocationUnavailable,
            authenticated: snapshot.authenticated,
            subscribed: !snapshot.activeSentences.isEmpty,
            reconnecting: isReconnectingLink,
            silenceLimit: locationSilenceLimit,
            refreshRequested: needsLocationServiceRefresh,
            guideActive: isLocationRefreshGuideActive,
            now: evidenceTime
        )
    }

    private func syncConfirmationUI(now: Date = Date(), evidenceTime: TimeInterval = LocationDiagnosticClock.now) {
        guard snapshot.isRunning, !isStoppingSession, diagnostics.fixed else {
            telemetryStore.fixedPresentation = nil
            telemetryStore.measuredSummary = nil
            return
        }
        let decision = confirmationFilter.decision(at: now)
        if !locationPermissionBlocked && !preciseLocationUnavailable {
            let stillMatching = !isLocationRefreshGuideActive && shouldObserveMissingSubscription(at: evidenceTime)
            let notice = diagnostics.notice(silenceLimit: locationSilenceLimit, now: evidenceTime, decision: decision)
            // A late match can supersede a visible timeout. The existing evidence expiry
            // or a contradictory reading will re-evaluate the deferred recovery once.
            if stillMatching && needsLocationServiceRefresh { refreshReview.request("subscription_timeout") }
            let observe = stillMatching || notice?.isQualityWarning == true
            let deferred = refreshReview.observingSubscription
            let reason = refreshReview.takeIfReady(decision, promptVisible: needsLocationServiceRefresh,
                                                   observingQuality: observe)
            if decision.state == .confirmed || decision.isWaitingForEvidence {
                if needsLocationServiceRefresh { needsLocationServiceRefresh = false }
            } else if let reason {
                presentLocationReview(reason: reason, observe: observe)
                if deferred && !observe && snapshot.authenticated && snapshot.activeSentences.isEmpty
                    && !isLocationRefreshGuideActive && !isReconnectingLink && canTriggerAutoReconnect() {
                    coordinateSubscriptionWake()
                }
            }
        }
        telemetryStore.fixedPresentation = currentFixedPresentation(decision: decision, evidenceTime: evidenceTime)
        telemetryStore.measuredSummary = diagnostics.measuredSummary(decision: decision)
    }

    /// A confirmed fix can expire even if link ACKs continue. One task sleeps until
    /// the next quality deadline and rechecks the most recent fix on wake.
    private func checkFixFreshness(at now: Date = Date()) {
        rebaseLocationTimeIfNeeded(at: now)
        guard snapshot.isRunning else { return }
        let previous = confirmationFilter.state
        let previousLock = previous.hasLock
        let delay = confirmationFilter.checkFreshness(at: now)
        let decision = confirmationFilter.decision(at: now)
        syncConfirmationUI(now: now)
        if previous != confirmationFilter.state || previousLock != decision.protocolLock {
            let reason = diagnostics.timeoutReason(silenceLimit: confirmationFilter.silenceLimit)
            handleQualityTransition(from: previous, reason: reason, fields: [:], decision: decision)
        }
        scheduleEvidenceExpiry(healthDeadline: delay)
    }

    private func scheduleEvidenceExpiry(healthDeadline: TimeInterval? = nil) {
        guard snapshot.isRunning else { return }
        var delay = healthDeadline
        if diagnostics.fixed && confirmationFilter.state != .confirmed {
            let decision = confirmationFilter.decision()
            for remaining in [decision.dwellRemainingSeconds, decision.candidateRemainingSeconds].compactMap({ $0 }) {
                delay = min(delay ?? remaining, remaining)
            }
        }
        if confirmationFilter.state != .confirmed,
           let remaining = diagnostics.nextEvidenceExpiry(silenceLimit: locationSilenceLimit) {
            delay = min(delay ?? remaining, remaining)
        }
        guard let delay else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + delay
        if fixExpiryTask != nil, fixExpiryDeadline <= deadline + 0.05 { return }
        fixExpiryTask?.cancel()
        fixExpiryDeadline = deadline
        fixExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, delay) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.fixExpiryTask = nil
            self.checkFixFreshness()
        }
    }

    private func evaluateCoreLocationConfirmation(_ telemetry: LiveLocationTelemetry?) {
        guard let telemetry else { return }
        let now = Date()
        let delivery = coreLocation.lastDelivery
        let evidenceTime = LocationDiagnosticClock.now
        if isAccessoryLocationConfirmed { checkFixFreshness(at: now) }
        else { rebaseLocationTimeIfNeeded(at: now) }
        // Do not let an old target's queued device fix change the range used to
        // confirm the new target, even indirectly via the last-known cache.
        if snapshot.isRunning {
            if coreLocation.isReducedAccuracy && !loggedReducedAccuracyForSession {
                loggedReducedAccuracyForSession = true
                appendEvent(ProtocolEvent(
                    name: "reduced_accuracy_detected",
                    detail: "{\"event\":\"reduced_accuracy_detected\"}",
                    isError: true
                ))
            }
            let valid = telemetry.latitude.isFinite && telemetry.longitude.isFinite
                && CLLocationCoordinate2DIsValid(telemetry.coordinate)
            let rejection = valid
                ? observationWindow.ingest(timestamp: telemetry.timestamp, now: now, authorized: !locationPermissionBlocked,
                                           reducedAccuracy: preciseLocationUnavailable)
                : .invalidCoordinate
            if let rejection {
                diagnostics.recordIgnoredSample(rejection, delivery: delivery, now: evidenceTime)
                syncConfirmationUI(now: now, evidenceTime: evidenceTime)
                scheduleEvidenceExpiry()
                return
            }
        }
        let fixAge = now.timeIntervalSince(telemetry.timestamp)
        let isRecentRealFix = !locationPermissionBlocked && telemetry.isUsableDeviceFix(at: now, maximumAge: 15)
            && telemetry.timestamp > (lastRealFixTimestamp ?? .distantPast)
        if isRecentRealFix {
            lastRealFixTimestamp = telemetry.timestamp
            if !snapshot.isRunning, !isStoppingSession, !isRestoringRealLocation,
               needsRestoreLocationRefresh, let restoreStartedAt, telemetry.timestamp >= restoreStartedAt {
                // Independent measurements must not rewrite the timeout as a success
                // or stop a monitor the user started from the diagnostics screen.
                needsRestoreLocationRefresh = false
                self.restoreStartedAt = nil
                diagnostics.finishRecovery()
            }
            let real = TargetLocation(latitude: telemetry.latitude, longitude: telemetry.longitude, altitude: telemetry.altitude)
            lastKnownRealLocation = real
            session?.setFallbackRealLocation(real)
            let shouldPersist: Bool
            if let prev = lastPersistedRealLocation {
                shouldPersist = RouteGeometry.distanceMeters(
                    lat1: prev.latitude,
                    lon1: prev.longitude,
                    lat2: real.latitude,
                    lon2: real.longitude
                ) > 50.0
            } else {
                shouldPersist = true
            }
            if shouldPersist {
                lastPersistedRealLocation = real
                store.saveCachedRealLocation(real)
            }
        }
        // Post-stop recovery check: wait until `locationd` delivers a fresh internal (non-accessory) fix.
        if isRestoringRealLocation && !snapshot.isRunning {
            if !isStoppingSession, isRecentRealFix, let restoreStartedAt, telemetry.timestamp >= restoreStartedAt,
               var fields = diagnostics.finishRecoveryAttempt(.restored) {
                self.restoreStartedAt = nil
                restoreTask?.cancel()
                restoreTask = nil
                isRestoringRealLocation = false
                needsRestoreLocationRefresh = false
                realLocationRestoredNotice = true
                coreLocation.stop()
                iRelocTheme.hapticSuccess()
                fields["accuracy_m"] = telemetry.horizontalAccuracy
                recordDiagnostic("real_location_restored", fields)
                diagnostics.finishRecovery()
                if isRestoreRefreshGuideActive {
                    isRestoreRefreshGuideActive = false
                    refreshCountdownTask?.cancel()
                    refreshCountdownTask = nil
                    LocationRefreshPresenter.shared.finishLocationRefresh(
                        succeeded: true,
                        message: L10n.tr("pip.finish.restored.message"),
                        headline: L10n.tr("pip.finish.restored.headline")
                    )
                }
                restoreNoticeTask?.cancel()
                restoreNoticeTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.realLocationRestoredNotice = false
                }
            }
            return
        }

        guard snapshot.isRunning else { return }
        let expectedLoc = diagnostics.fixed ? targetLocation : (session?.currentComparisonLocation() ?? targetLocation)
        let targetCL = CLLocation(latitude: expectedLoc.latitude, longitude: expectedLoc.longitude)
        let reportedCL = CLLocation(latitude: telemetry.latitude, longitude: telemetry.longitude)
        let distance = targetCL.distance(from: reportedCL)

        verticalTrend.observe(
            telemetry,
            fixed: diagnostics.fixed,
            silenceLimit: diagnostics.fixed ? confirmationFilter.candidatePairingWindow : locationSilenceLimit,
            receivedAt: delivery?.receivedAt ?? evidenceTime
        )

        // Tight distance thresholds prevent stale dead-reckoned pins from falsely confirming a route.
        // Use the live (unthrottled) progress while backgrounded so high-speed driving/cycling
        // doesn't fall back to a stale foreground speed and falsely trigger lock loss.
        let maxDistanceMeters: Double
        if isRouteSessionActive {
            let waitingForLock = session?.isTrajectoryWaitingForLock() ?? true
            let liveProg = pendingBackgroundTrajectoryProgress ?? trajectoryProgress
            if waitingForLock {
                maxDistanceMeters = 25.0
            } else if let prog = liveProg, !prog.isPaused && !prog.isCompleted {
                maxDistanceMeters = max(35.0, prog.currentSpeedMps * 3.5)
            } else {
                maxDistanceMeters = 50.0
            }
        } else if isJoystickSessionActive {
            let waitingForLock = session?.isTrajectoryWaitingForLock() ?? true
            let liveJoy = pendingBackgroundJoystickProgress ?? joystickProgress
            if waitingForLock {
                maxDistanceMeters = 25.0
            } else if let joy = liveJoy, joy.isMoving {
                maxDistanceMeters = max(40.0, joy.currentSpeedMps * 3.5)
            } else {
                maxDistanceMeters = 55.0
            }
        } else {
            maxDistanceMeters = 80.0
        }

        let ackStatus = session?.locationAcknowledgementStatus(for: snapshot)
        let sample = LocationFixAssessment(
            range: targetRange(for: expectedLoc),
            accessory: telemetry.isProducedByAccessory, simulated: telemetry.isSimulatedBySoftware,
            horizontal: telemetry.horizontalAccuracy, vertical: telemetry.verticalAccuracy,
            age: fixAge, distance: distance, tolerance: maxDistanceMeters,
            increases: verticalTrend.increases, subscribed: !snapshot.activeSentences.isEmpty,
            hasAcknowledgement: ackStatus?.ready == true, frozen: verticalTrend.frozen, fixed: diagnostics.fixed
        )
        let previous = confirmationFilter.state
        let previousLock = previous.hasLock
        let evidence = diagnostics.fixed
            ? diagnostics.positionEvidence(sample, location: telemetry, delivery: delivery, now: evidenceTime) : nil
        confirmationFilter.evaluate(sample, at: telemetry.timestamp, sustainedDeviation: evidence?.sustainedDeviation == true)
        let decision = confirmationFilter.decision(at: now)
        // A change in lock state already produces a business event with this evidence.
        let highlightDeviation = previous == decision.state && diagnostics.beginsDeviation(evidence)
        if let fields = diagnostics.observe(
            sample, state: confirmationFilter.state, silenceLimit: locationSilenceLimit,
            location: telemetry,
            delivery: delivery, ackCountAtProcessing: ackStatus?.total,
            movementBand: verticalTrend.movementBand, now: evidenceTime,
            decision: decision, positionEvidence: evidence
        ) {
            recordDiagnostic("location_sample", fields, isDeviationTransition: highlightDeviation)
        }

        syncConfirmationUI(now: now, evidenceTime: evidenceTime)
        // Learning a faster cadence can shorten an existing deadline even when
        // the new sample leaves the state unchanged.
        let freshFor = diagnostics.fixed && decision.state == .confirmed
            ? decision.awaitingUpdateThreshold - fixAge : nil
        scheduleEvidenceExpiry(healthDeadline: freshFor)
        // An explicit guide may start while already confirmed. Only a new
        // measurement for this guide can finish it, even without a phase change.
        if isLocationRefreshGuideActive, let guideStartedAt, telemetry.timestamp >= guideStartedAt,
           sample.reason == .matched, decision.state == .confirmed, !isLocationReducedAccuracy {
            finishConfirmedLocationGuide()
        }
        guard previous != confirmationFilter.state || previousLock != decision.protocolLock else { return }
        handleQualityTransition(
            from: previous,
            reason: decision.decisionReason,
            fields: sample.fields,
            decision: decision
        )
    }

    private func recordLockLoss(reason: String, fields: [String: Any] = [:]) {
        var detail = fields
        detail["reason"] = reason
        diagnostics.startIncident(reason)
        diagnostics.recordLoss()
        let isError = Self.interruptionKind(for: reason) == .motionInterrupt
        recordDiagnostic("accessory_lock_lost", detail, isError: isError)
    }

    private func handleQualityTransition(
        from previous: LocationConfirmationFilter.State,
        reason: String,
        fields: [String: Any],
        decision: ConfirmationDecision? = nil
    ) {
        let state = confirmationFilter.state
        let targetLock = decision?.protocolLock ?? state.hasLock
        if isAccessoryLocationConfirmed != targetLock {
            isAccessoryLocationConfirmed = targetLock
            session?.markCoreLocationConfirmed(targetLock)
        }
        switch state {
        case .pending:
            break
        case .degraded:
            diagnostics.startIncident(reason)
            var detail = fields
            detail["reason"] = reason
            recordDiagnostic("location_quality_degraded", detail)
        case .confirmed:
            fixExpiryTask?.cancel()
            fixExpiryTask = nil
            lockWatchdogTask?.cancel()
            lockWatchdogTask = nil
            if needsLocationServiceRefresh { needsLocationServiceRefresh = false }
            if previous != .degraded || isLocationRefreshGuideActive {
                keepAlive.endTransientBackgroundBridge()
            }
            if previous == .degraded {
                recordDiagnostic("location_quality_recovered", fields)
            } else {
                iRelocTheme.hapticSuccess()
                diagnostics.recordConfirmation()
                recordDiagnostic("accessory_location_confirmed", fields)
            }
            diagnostics.endIncident()
            checkFixFreshness()
        case .recovering:
            fixExpiryTask?.cancel()
            fixExpiryTask = nil
            if diagnostics.fixed && (reason == "callback_timeout" || reason == "fix_timeout") {
                diagnostics.startIncident(reason)
                var detail = fields
                detail["reason"] = reason
                recordDiagnostic("location_update_silent", detail)
            } else {
                recordLockLoss(reason: reason, fields: fields)
            }
            scheduleEvidenceExpiry()
            // Withdraw confirmation immediately. Allow a bounded recovery window
            // before asking the user to refresh, even on a frozen fix.
            scheduleLockWatchdog()
        }
        updateInjectionPhase()
    }

    private func updateInjectionPhase() {
        guard snapshot.isRunning else {
            injectionPhase = .idle
            return
        }
        guard snapshot.authenticated else {
            injectionPhase = .connecting
            return
        }
        guard !snapshot.activeSentences.isEmpty else {
            injectionPhase = .waitingSubscription
            return
        }
        switch confirmationFilter.state {
        case .pending: injectionPhase = .injectingPendingLock
        case .confirmed: injectionPhase = .activeConfirmed
        case .degraded: injectionPhase = .qualityDegraded
        case .recovering: injectionPhase = .recovering
        }
    }

    func hasConfirmedLocation(since start: Date) -> Bool {
        isStrictlyConfirmed && (diagnostics.lastMatchWallClockDate ?? .distantPast) >= start
    }

    private func finishConfirmedLocationGuide() {
        completedRefreshGuideID = refreshGuideID
        isLocationRefreshGuideActive = false
        guideStartedAt = nil
        locationRefreshRetryCount = 0
        locationRefreshSawDisabled = false
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        refreshCountdownTask?.cancel()
        refreshCountdownTask = nil
        locationStopDebounceTask?.cancel()
        locationStopDebounceTask = nil
        keepAlive.endTransientBackgroundBridge()
        LocationRefreshPresenter.shared.finishLocationRefresh(
            succeeded: true,
            message: pendingLocation == nil
                ? L10n.format("pip.finish.succeeded.message", selectedPlaceName)
                : L10n.tr("map.live.confirmed.subtitle")
        )
    }

    public func launchOneTapLocationRefresh(skipAutoSettingsJump: Bool = false) {
        startLocationGuide(.explicit, skipAutoSettingsJump: skipAutoSettingsJump)
    }

    private func startLocationGuide(_ request: LocationRefreshRequest, skipAutoSettingsJump: Bool = false) {
        guard snapshot.isRunning, !isStoppingSession, !isLocationRefreshGuideActive,
              request.shouldStart(confirmationFilter.decision()) else { return }
        refreshGuideID = UUID()
        guideStartedAt = Date()
        needsLocationServiceRefresh = false
        // Cancel background pulse/watchdog tasks immediately so they never stop CLLocationManager
        // and falsely trigger a 0xFFFC countdown before the user touches Location Services.
        cancelTriggerTasks()
        let countdown = effectiveRefreshCountdownSeconds
        let distant = isDistantFromRealLocation || isInspectedLocationDistant
        // Acquire a temporary OS background task (~25–30s) paired with PiP to bridge the
        // Location Services OFF window without playing any silent audio.
        keepAlive.beginTransientBackgroundBridge(reason: "iReloc.LocationRefresh")
        isLocationRefreshGuideActive = true
        syncConfirmationUI()
        locationRefreshSawDisabled = false
        locationRefreshRetryCount = 0
        recordDiagnostic("refresh_started", ["countdown_s": countdown, "target_range": diagnosticTargetRange])
        LocationRefreshPresenter.shared.startLocationRefreshGuide(countdownSeconds: countdown, isDistant: distant)
        session?.triggerFastBurst(seconds: max(60.0, Double(countdown) + 40.0))
        guard !skipAutoSettingsJump else { return }
        // Wait briefly for PiP to enter smoothly before switching to Settings (prevents stutter).
        let commandID = sessionCommandID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self, refreshGuideID] in
            guard let self, self.refreshGuideID == refreshGuideID, self.isLocationRefreshGuideActive else { return }
            guard request.shouldStart(self.confirmationFilter.decision()) else {
                self.dismissRefreshGuide()
                return
            }
            self.openLocationServicesSettings(for: commandID, restoring: false, guideID: refreshGuideID)
        }
    }

    func cancelShortcutRefresh(commandID: UUID, guideID: UUID, restoring: Bool) {
        // The caller's task is cancelled. Match identities directly so an old
        // shortcut cannot dismiss a newer guide on the same session.
        guard sessionCommandID == commandID, refreshGuideID == guideID,
              restoring ? isRestoreRefreshGuideActive : isLocationRefreshGuideActive else { return }
        dismissRefreshGuide()
    }

    private func dismissRefreshGuide() {
        LocationRefreshPresenter.shared.teardown()
        handleRefreshGuideClosed()
    }

    private func handleRefreshGuideClosed(_ reason: LocationRefreshPresenter.CloseReason = .stopped) {
        let wasInjectionGuide = isLocationRefreshGuideActive
        let wasRestoreGuide = isRestoreRefreshGuideActive
        guideStartedAt = nil
        if wasInjectionGuide {
            refreshReview = LocationRefreshReview()
            if reason == .stopped { completedRefreshGuideID = refreshGuideID }
        }
        isLocationRefreshGuideActive = false
        isRestoreRefreshGuideActive = false
        locationRefreshSawDisabled = false
        locationStopDebounceTask?.cancel()
        locationStopDebounceTask = nil
        refreshCountdownTask?.cancel()
        refreshCountdownTask = nil
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        if wasInjectionGuide && snapshot.isRunning {
            keepAlive.endTransientBackgroundBridge()
            resumeSessionObservation()
            syncConfirmationUI()
        }
        if wasRestoreGuide && !snapshot.isRunning {
            // Continue an interrupted check, or fall back to one normal check
            // if a retry couldn't start PiP. An idle guide never starts a monitor.
            if restoreGuideOrigin == .verifying || (restoreGuideOrigin == .timedOut && reason == .failedToStart) {
                beginRealLocationRecovery()
            } else {
                cancelRestoreRecovery()
                coreLocation.stop()
            }
        }
    }

    /// Actively monitors lock acquisition after the user re-enables Location Services inside the PiP guide.
    /// Wakes stalled 0xFFFA subscriptions after long 18–30s OFF windows, nudges CoreLocation, and allows
    /// an immediate in-place longer retry if distant cache still resisted the first toggle.
    private func schedulePostRefreshRecoveryWatchdog() {
        // Authorization and repeated subscription callbacks can describe the same reopening.
        guard postRefreshRecoveryTask == nil, !locationPermissionBlocked, !preciseLocationUnavailable else { return }
        postRefreshRecoveryTask = Task { @MainActor [weak self] in
            // 2.5s: if 0xFFFA hasn't returned yet after a long Location Services OFF window, wake it.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isStrictlyConfirmed { return }
            if self.snapshot.activeSentences.isEmpty && !self.shouldObserveMissingSubscription() {
                self.appendEvent(ProtocolEvent(
                    name: "post_refresh_wake_subscription",
                    detail: "{\"event\":\"post_refresh_wake_subscription\"}"
                ))
                self.keepAlive.refreshAfterLocationToggle()
                self.keepAlive.nudgeLocationSubscription()
            }

            // 4.5s: if subscribed but still unconfirmed, reinforce fast burst + non-destructive nudge.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isStrictlyConfirmed { return }
            self.session?.triggerFastBurst(seconds: 20.0)
            self.keepAlive.nudgeLocationSubscription()

            // 7.0s: if 0xFFFA is STILL missing, soft-reconnect the virtual iAP2 link.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isStrictlyConfirmed { return }
            if self.snapshot.activeSentences.isEmpty && !self.shouldObserveMissingSubscription() {
                self.appendEvent(ProtocolEvent(
                    name: "post_refresh_soft_reconnect",
                    detail: "{\"event\":\"post_refresh_soft_reconnect\"}"
                ))
                self.session?.requestLinkReconnect(reason: "post_refresh_sub_timeout")
                self.keepAlive.nudgeLocationSubscription()
            } else {
                self.session?.triggerFastBurst(seconds: 15.0)
                self.keepAlive.nudgeLocationSubscription()
            }

            await self.waitForConfirmationDeadline(elapsed: 7, minimumWait: 5)
            guard !Task.isCancelled, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isStrictlyConfirmed { return }
            self.postRefreshRecoveryTask = nil
            self.requireLocationRefresh(reason: "post_refresh_timeout")
        }
    }

    /// Manually triggers a zero-click iAP2 soft-reconnect + fast NMEA burst without leaving iReloc,
    /// guarded against already-confirmed locks, active reconnects, pending pairs, and rapid taps.
    public func retryAutoLock(force: Bool = false) {
        guard snapshot.isRunning, !isStoppingSession, !locationPermissionBlocked, !preciseLocationUnavailable else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let coolingDown = lastManualRetryAt > 0 && uptime - lastManualRetryAt < manualRetryCooldownSeconds
        if let reason = confirmationFilter.decision().retryBlockedReason(
            reconnecting: isReconnectingLink || !snapshot.authenticated,
            guideActive: isLocationRefreshGuideActive,
            inCooldown: !force && coolingDown, fixed: diagnostics.fixed
        ) {
            recordDiagnostic("manual_retry_blocked", ["retry_blocked_reason": reason])
            return
        }
        lastManualRetryAt = uptime
        recordDiagnostic("manual_retry", ["is_subscribed": !snapshot.activeSentences.isEmpty])
        refreshReview = LocationRefreshReview()
        needsLocationServiceRefresh = false
        lastAutoReconnectAt = uptime
        session?.triggerFastBurst(seconds: 15.0)
        if snapshot.activeSentences.isEmpty {
            keepAlive.activateLocationSubscription(forceRestart: !keepAlive.isActivelyListening)
            keepAlive.nudgeLocationSubscription()
            coordinateSubscriptionWake()
        } else {
            isReconnectingLink = true
            session?.requestLinkReconnect(reason: "manual_retry_soft_reconnect")
            keepAlive.nudgeLocationSubscription()
            scheduleLockWatchdog()
        }
        syncConfirmationUI()
    }

    private func startLocationRefreshCountdown() {
        refreshCountdownTask?.cancel()
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        keepAlive.beginTransientBackgroundBridge(reason: "iReloc.LocationRefreshCountdown")
        let baseCountdown = effectiveRefreshCountdownSeconds
        let rawCountdown = locationRefreshRetryCount > 0 ? max(baseCountdown, 25) : baseCountdown
        let countdownTotal = max(5, min(30, rawCountdown))
        recordDiagnostic("refresh_countdown_started", ["countdown_s": countdownTotal])
        refreshCountdownTask = Task { @MainActor [weak self] in
            for remaining in stride(from: countdownTotal, through: 1, by: -1) {
                guard !Task.isCancelled, let self, self.isLocationRefreshGuideActive else { return }
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 2,
                    headline: L10n.tr("pip.step2.headline"),
                    subtitle: L10n.tr("pip.step2.subtitle"),
                    countdown: remaining
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled, let self, self.isLocationRefreshGuideActive else { return }
            iRelocTheme.hapticMedium()
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 3,
                headline: L10n.tr("pip.step3.enable.headline"),
                subtitle: L10n.tr("pip.step3.enable.subtitle"),
                countdown: 0
            )
        }
    }

    public func openLocationServicesSettings() {
        openLocationServicesSettings(for: nil, restoring: false)
    }

    func openLocationServicesSettings(for commandID: UUID?, restoring: Bool, guideID: UUID? = nil) {
        // Prioritize App-Prefs first: on iOS 16–18 it deep-links directly to Location Services,
        // whereas `settings-navigation://` opens Settings root on iOS 18 and returns `success = true`,
        // blocking fallback. Keep `settings-navigation://` as a fallback for future iOS versions if
        // Apple retires `App-Prefs:`.
        let candidates = [
            "App-Prefs:root=Privacy&path=LOCATION",
            "prefs:root=Privacy&path=LOCATION",
            "settings-navigation://com.apple.Settings.PrivacyAndSecurity/LOCATION",
            UIApplication.openSettingsURLString,
        ]
        openFirstSupportedURL(candidates, commandID: commandID, restoring: restoring, guideID: guideID)
    }

    public func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func openFirstSupportedURL(_ strings: [String], index: Int = 0, commandID: UUID?, restoring: Bool,
                                       guideID: UUID? = nil) {
        if let commandID, !ownsSessionCommand(commandID, restoring: restoring) { return }
        if let guideID, refreshGuideID != guideID || completedRefreshGuideID == guideID { return }
        guard index < strings.count, let url = URL(string: strings[index]) else { return }
        let scheme = url.scheme ?? "unknown"
        UIApplication.shared.open(url, options: [:]) { [weak self] success in
            Task { @MainActor in
                guard let self else { return }
                if let commandID, !self.ownsSessionCommand(commandID, restoring: restoring) { return }
                if success {
                    self.appendEvent(ProtocolEvent(
                        name: "settings_url_opened",
                        detail: "{\"event\":\"settings_url_opened\",\"scheme\":\"\(scheme)\",\"index\":\(index)}"
                    ))
                } else {
                    self.openFirstSupportedURL(strings, index: index + 1, commandID: commandID,
                                               restoring: restoring, guideID: guideID)
                }
            }
        }
    }

    // MARK: - Places Management

    public var favoriteGroups: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for fav in favorites {
            if let grp = fav.group?.trimmingCharacters(in: .whitespacesAndNewlines), !grp.isEmpty, seen.insert(grp).inserted {
                result.append(grp)
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public func toggleFavoriteForInspected() {
        let loc = inspectedLocation
        if let idx = favorites.firstIndex(where: { abs($0.latitude - loc.latitude) < 1e-4 && abs($0.longitude - loc.longitude) < 1e-4 }) {
            favorites.remove(at: idx)
        } else {
            favorites.insert(
                FavoriteLocation(
                    name: selectedPlaceName,
                    subtitle: selectedPlaceAddress,
                    latitude: loc.latitude,
                    longitude: loc.longitude,
                    altitude: loc.altitude
                ),
                at: 0
            )
        }
        store.saveFavorites(favorites)
        iRelocAppShortcuts.updateAppShortcutParameters()
    }

    public func toggleFavorite(forRecent recent: RecentLocation) {
        if let idx = favorites.firstIndex(where: { abs($0.latitude - recent.latitude) < 1e-4 && abs($0.longitude - recent.longitude) < 1e-4 }) {
            favorites.remove(at: idx)
        } else {
            favorites.insert(
                FavoriteLocation(
                    name: recent.name,
                    subtitle: recent.subtitle,
                    latitude: recent.latitude,
                    longitude: recent.longitude,
                    altitude: recent.altitude
                ),
                at: 0
            )
        }
        store.saveFavorites(favorites)
        iRelocAppShortcuts.updateAppShortcutParameters()
    }

    public func addFavorite(
        name: String,
        subtitle: String? = nil,
        group: String? = nil,
        note: String? = nil,
        location: TargetLocation
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              location.latitude.isFinite, location.longitude.isFinite,
              (-90.0...90.0).contains(location.latitude),
              (-180.0...180.0).contains(location.longitude) else {
            return
        }
        let cleanAlt = location.altitude.isFinite ? min(50_000.0, max(-500.0, location.altitude)) : 10.0
        let cleanSub = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanGrp = group?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existingIdx = favorites.firstIndex(where: {
            abs($0.latitude - location.latitude) < 1e-4 && abs($0.longitude - location.longitude) < 1e-4
        }) {
            favorites.remove(at: existingIdx)
        }
        favorites.insert(
            FavoriteLocation(
                name: trimmed,
                subtitle: (cleanSub?.isEmpty == false) ? cleanSub : nil,
                group: (cleanGrp?.isEmpty == false) ? cleanGrp : nil,
                note: (cleanNote?.isEmpty == false) ? cleanNote : nil,
                latitude: location.latitude,
                longitude: location.longitude,
                altitude: cleanAlt
            ),
            at: 0
        )
        store.saveFavorites(favorites)
        iRelocAppShortcuts.updateAppShortcutParameters()
    }

    public func saveCurrentAsFavorite(name: String, group: String? = nil, note: String? = nil) {
        addFavorite(
            name: name,
            subtitle: selectedPlaceAddress,
            group: group,
            note: note,
            location: inspectedLocation
        )
    }

    public func updateFavorite(
        id: UUID,
        name: String,
        subtitle: String?,
        group: String?,
        note: String?,
        latitude: Double,
        longitude: Double,
        altitude: Double
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              latitude.isFinite, longitude.isFinite, altitude.isFinite,
              (-90.0...90.0).contains(latitude),
              (-180.0...180.0).contains(longitude),
              let idx = favorites.firstIndex(where: { $0.id == id }) else { return }
        let cleanSubtitle = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanGroup = group?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        favorites[idx] = FavoriteLocation(
            id: id,
            name: trimmed,
            subtitle: (cleanSubtitle?.isEmpty == false) ? cleanSubtitle : nil,
            group: (cleanGroup?.isEmpty == false) ? cleanGroup : nil,
            note: (cleanNote?.isEmpty == false) ? cleanNote : nil,
            latitude: latitude,
            longitude: longitude,
            altitude: min(50_000.0, max(-500.0, altitude))
        )
        store.saveFavorites(favorites)
        iRelocAppShortcuts.updateAppShortcutParameters()
    }

    public func renameFavorite(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = favorites.firstIndex(where: { $0.id == id }) else { return }
        favorites[idx].name = trimmed
        store.saveFavorites(favorites)
        iRelocAppShortcuts.updateAppShortcutParameters()
    }

    public func deleteFavorite(at offsets: IndexSet) {
        favorites.remove(atOffsets: offsets)
        store.saveFavorites(favorites)
        iRelocAppShortcuts.updateAppShortcutParameters()
    }

    public func deleteFavorite(id: UUID) {
        favorites.removeAll { $0.id == id }
        store.saveFavorites(favorites)
        iRelocAppShortcuts.updateAppShortcutParameters()
    }

    public func recordRecent(
        name: String,
        subtitle: String?,
        location: TargetLocation,
        kind: RecentSimulationKind = .fixed
    ) {
        recents.removeAll {
            $0.kind == kind && abs($0.latitude - location.latitude) < 1e-4 && abs($0.longitude - location.longitude) < 1e-4
        }
        recents.insert(
            RecentLocation(
                name: name.isEmpty ? String(format: "%.5f, %.5f", location.latitude, location.longitude) : name,
                subtitle: subtitle,
                latitude: location.latitude,
                longitude: location.longitude,
                altitude: location.altitude,
                kind: kind
            ),
            at: 0
        )
        if recents.count > 30 {
            recents = Array(recents.prefix(30))
        }
        store.saveRecents(recents)
    }

    public func recordSearchQuery(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recentSearchQueries.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        recentSearchQueries.insert(trimmed, at: 0)
        if recentSearchQueries.count > 12 {
            recentSearchQueries = Array(recentSearchQueries.prefix(12))
        }
        store.saveRecentSearches(recentSearchQueries)
    }

    public func clearSearchQueries() {
        recentSearchQueries.removeAll()
        store.saveRecentSearches([])
    }

    public func deleteRecent(id: UUID) {
        recents.removeAll { $0.id == id }
        store.saveRecents(recents)
    }

    public func clearRecents() {
        recents.removeAll()
        store.saveRecents([])
    }

    public func clearLogs() {
        diagnostics.clearHistory()
        logStore.clear()
    }

    public func exportedLogsText() -> String {
        logStore.export()
    }

    // MARK: - Shortcuts (App Intents) & URL Scheme Helpers

    public var isMFiSignerReady: Bool {
        mfiSigner != nil
    }

    var sessionCommandID: UUID { sessionCommands.currentID }

    func ownsSessionCommand(_ id: UUID, restoring: Bool) -> Bool {
        sessionCommands.owns(id) && snapshot.isRunning != restoring
    }

    private func replaceSession(_ start: () -> Bool) async -> SessionCommandCoordinator.StartResult {
        await sessionCommands.replace(prepare: {
            if self.session != nil || self.snapshot.isRunning {
                self.detachSession(forSwitch: true)
            }
        }, start: start)
    }

    public func startFixedLocationFromShortcut(
        wgsLocation: TargetLocation, name: String?, subtitle: String? = nil, resolveAltitude: Bool = false
    ) async {
        _ = await startFixedLocationCommand(
            wgsLocation: wgsLocation, name: name, subtitle: subtitle, resolveAltitude: resolveAltitude
        )
    }

    func startFixedLocationCommand(
        wgsLocation: TargetLocation, name: String?, subtitle: String? = nil, resolveAltitude: Bool = false
    ) async -> SessionCommandCoordinator.StartResult {
        guard !Task.isCancelled else { return .superseded }
        let coordinate = String(format: "%.5f, %.5f", wgsLocation.latitude, wgsLocation.longitude)
        let displayName = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? coordinate
        let displaySubtitle = (subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? coordinate

        if snapshot.isRunning && !isStoppingSession && !isRouteSessionActive && !isJoystickSessionActive {
            geocodeTask?.cancel()
            selectedPlaceName = displayName
            selectedPlaceAddress = displaySubtitle
            pendingLocation = wgsLocation
            applyPendingLocationUpdate()
            if resolveAltitude { resolveElevation(for: wgsLocation) }
            return .started(sessionCommandID)
        }

        return await replaceSession {
            controlMode = .fixed
            geocodeTask?.cancel()
            pendingLocation = nil
            targetLocation = wgsLocation
            selectedPlaceName = displayName
            selectedPlaceAddress = displaySubtitle
            if resolveAltitude { resolveElevation(for: wgsLocation) }
            pendingCameraFocus = activeMapCoordinate
            start(mode: .send)
            return snapshot.isRunning
        }
    }

    @discardableResult
    public func startSavedRouteFromShortcut(
        routeID: String? = nil, routeName: String? = nil, speedOverrideMps: Double? = nil
    ) async -> Bool {
        let result = await startSavedRouteCommand(
            routeID: routeID, routeName: routeName, speedOverrideMps: speedOverrideMps
        )
        guard case .started(let id) = result else { return false }
        return ownsSessionCommand(id, restoring: false)
    }

    func startSavedRouteCommand(
        routeID: String? = nil, routeName: String? = nil, speedOverrideMps: Double? = nil
    ) async -> SessionCommandCoordinator.StartResult {
        guard !Task.isCancelled else { return .superseded }
        guard let route = savedRouteForCommand(id: routeID, name: routeName) else { return .routeNotFound }
        return await startSavedRouteCommand(route: route, speedOverrideMps: speedOverrideMps)
    }

    private func savedRouteForCommand(id: String?, name: String?) -> SavedRoute? {
        if let id, let uuid = UUID(uuidString: id),
           let found = savedRoutes.first(where: { $0.id == uuid }) {
            return found
        }
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return savedRoutes.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            ?? savedRoutes.first { $0.name.localizedCaseInsensitiveContains(name) }
    }

    private func startSavedRouteCommand(
        route: SavedRoute, speedOverrideMps: Double?
    ) async -> SessionCommandCoordinator.StartResult {
        return await replaceSession {
            loadSavedRoute(route)
            if let overrideSpeed = speedOverrideMps, overrideSpeed.isFinite, overrideSpeed >= 0.3 {
                routeSpeedMps = min(35.0, overrideSpeed)
            }
            if let first = routeMapWaypointCoordinates.first {
                pendingCameraFocus = first
            }
            startRouteSession()
            return snapshot.isRunning && isRouteSessionActive
        }
    }

    public func waitForShortcutAuthReady(timeoutSeconds: TimeInterval = 2.5) async {
        let command = sessionCommandID
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.2, timeoutSeconds)
        while ownsSessionCommand(command, restoring: false), ProcessInfo.processInfo.systemUptime < deadline {
            if snapshot.lastError != nil || snapshot.authenticated { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func finishURLCommand(_ result: SessionCommandCoordinator.StartResult, refresh: LocationRefreshRequest) async {
        guard !Task.isCancelled else { return }
        switch result {
        case .superseded:
            return
        case .routeNotFound:
            alertMessage = L10n.tr("intent.error.route_not_found")
        case .failed:
            if alertMessage == nil { alertMessage = L10n.tr("intent.error.session_start_failed") }
        case .started(let id):
            guard refresh != .disabled, ownsSessionCommand(id, restoring: false) else { return }
            let guideID = refreshGuideID
            await waitForShortcutAuthReady()
            guard ownsSessionCommand(id, restoring: false), refreshGuideID == guideID else { return }
            startLocationGuide(refresh)
        }
    }

    /// Handles incoming `.gpx` / `.json` backup files (from Files / AirDrop / "Open in iReloc") as well as
    /// `ireloc://` URL commands:
    /// - `ireloc://start?lat=...&lon=...&alt=...&name=...&gcj02=0|1&refresh=0|1`
    /// - `ireloc://route?id=...&name=...&speed=...&refresh=0|1`
    /// - `ireloc://favorite?id=...&name=...&refresh=0|1`
    /// - `ireloc://stop?refresh=0|1`
    /// - `ireloc://refresh`
    public func handleIncomingURL(_ url: URL) {
        if url.isFileURL {
            enqueueIncomingFileConfirmation(from: url)
            return
        }
        guard url.scheme?.lowercased() == "ireloc" else { return }
        let action = (url.host ?? "").lowercased()
        let allowedActions: Set<String> = ["start", "stop", "route", "favorite", "refresh"]
        guard allowedActions.contains(action) else { return }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []
        func param(_ key: String) -> String? {
            queryItems.first(where: { $0.name.lowercased() == key })?.value
        }

        let summary: String
        switch action {
        case "stop":
            summary = L10n.tr("external.confirm.url_stop")
        case "refresh":
            summary = L10n.tr("external.confirm.url_refresh")
        case "start":
            let label = param("name")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let coord = "\(param("lat") ?? "?"), \(param("lon") ?? "?")"
            let targetDesc = (label?.isEmpty == false) ? "\(label!) (\(coord))" : coord
            summary = L10n.format("external.confirm.url_start", targetDesc)
        case "route":
            let targetDesc = param("name") ?? param("id") ?? L10n.tr("route.saved.default_name")
            summary = L10n.format("external.confirm.url_route", targetDesc)
        case "favorite":
            let targetDesc = param("name") ?? param("id") ?? L10n.tr("places.tab.favorites")
            summary = L10n.format("external.confirm.url_favorite", targetDesc)
        default:
            return
        }
        enqueueExternalAction(.urlCommand(url: url, summary: summary))
    }

    private func executeConfirmedIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "ireloc" else { return }
        let action = (url.host ?? "").lowercased()
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []
        func param(_ key: String) -> String? {
            queryItems.first(where: { $0.name.lowercased() == key })?.value
        }
        let autoRefresh = LocationRefreshRequest(parameter: param("refresh"))

        // Only a valid replacement takes ownership, before its task gets a turn.
        let start: @MainActor (iRelocViewModel) async -> SessionCommandCoordinator.StartResult
        switch action {
        case "stop":
            incomingURLTask?.cancel()
            stopAndRestore()
            if param("refresh")?.lowercased() == "1" {
                launchOneTapRestoreRefresh()
            }
            return
        case "refresh":
            if snapshot.isRunning {
                launchOneTapLocationRefresh()
            } else {
                launchOneTapRestoreRefresh()
            }
            return
        case "start":
            guard let latStr = param("lat"), let lonStr = param("lon"),
                  let rawLat = Double(latStr), let rawLon = Double(lonStr),
                  rawLat.isFinite, rawLon.isFinite,
                  (-90.0...90.0).contains(rawLat),
                  (-180.0...180.0).contains(rawLon) else {
                alertMessage = L10n.tr("intent.error.invalid_coordinate")
                return
            }
            let isGCJ02 = param("gcj02")?.lowercased() == "1" || param("gcj02")?.lowercased() == "true"
            let wgs = isGCJ02
                ? CoordinateTransform.gcj02ToWGS84(lat: rawLat, lon: rawLon)
                : CLLocationCoordinate2D(latitude: rawLat, longitude: rawLon)
            let parsedAlt = param("alt").flatMap(Double.init).flatMap { $0.isFinite ? min(50_000.0, max(-500.0, $0)) : nil }
            let location = TargetLocation(
                latitude: wgs.latitude, longitude: wgs.longitude, altitude: parsedAlt ?? inspectedLocation.altitude
            )
            let name = param("name")
            start = { await $0.startFixedLocationCommand(wgsLocation: location, name: name, resolveAltitude: parsedAlt == nil) }
        case "route":
            guard let route = savedRouteForCommand(id: param("id"), name: param("name")) else {
                alertMessage = L10n.tr("intent.error.route_not_found")
                return
            }
            let speed = param("speed").flatMap(Double.init)
            start = { await $0.startSavedRouteCommand(route: route, speedOverrideMps: speed) }
        case "favorite":
            let id = param("id")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = param("name")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let favorite: FavoriteLocation?
            if let id, !id.isEmpty {
                favorite = UUID(uuidString: id).flatMap { uuid in favorites.first { $0.id == uuid } }
            } else if let name, !name.isEmpty {
                favorite = favorites.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                    ?? favorites.first { $0.name.localizedCaseInsensitiveContains(name) }
            } else {
                favorite = favorites.first
            }
            guard let favorite else {
                if id?.isEmpty == false || name?.isEmpty == false { alertMessage = L10n.tr("places.search.empty") }
                return
            }
            let location = TargetLocation(latitude: favorite.latitude, longitude: favorite.longitude, altitude: favorite.altitude)
            start = { await $0.startFixedLocationCommand(wgsLocation: location, name: favorite.name, subtitle: favorite.subtitle) }
        default:
            return
        }
        incomingURLTask?.cancel()
        incomingURLTask = sessionCommands.enqueueReplacement { [weak self] in
            guard let self else { return }
            let result = await start(self)
            await self.finishURLCommand(result, refresh: autoRefresh)
        }
    }
}
