import Combine
import CoreLocation
import Foundation
import GeoKit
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

@MainActor
public final class iRelocViewModel: ObservableObject {
    public static let shared = iRelocViewModel()

    public let store: AppDataStore
    public let coreLocation: LiveCoreLocationMonitor
    public let chromeState: AppChromeState
    public let logStore: ProtocolLogStore
    public let telemetryStore: LiveSessionTelemetryStore
    private let keepAlive: BackgroundKeepAlive
    let refreshPresenter: RefreshGuideCoordinator
    var strings: L10n.Resources { L10n.resources(for: appLanguage) }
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
            refreshPresenter.language = appLanguage
            if store.usesStandardDefaults { Self.applyLayoutDirection(isRTL: appLanguage.isRTL) }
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
    @Published public var selectedPlaceName: String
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
    public var trajectoryProgress: TrajectoryProgress? { telemetryStore.trajectoryProgress }
    public var isRouteSessionActive: Bool { sessions.activity == .route }

    // MARK: - Joystick (Free-Roam) Simulation State
    @Published public var joystickSpeedMps: Double {
        didSet {
            scheduleSpeedPersistence()
            session?.setJoystickSpeed(joystickSpeedMps)
        }
    }
    public var joystickCruiseLocked: Bool { sessions.activity == .joystick(cruiseLocked: true) }
    public var isJoystickSessionActive: Bool {
        if case .joystick = sessions.activity { return true }
        return false
    }
    public var joystickProgress: JoystickProgress? { telemetryStore.joystickProgress }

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
    public var isStoppingSession: Bool { telemetryStore.isStoppingSession }
    @Published public var needsLocationServiceRefresh = false
    private enum RestoreGuideOrigin { case idle, verifying, timedOut }
    private enum RefreshGuide {
        case injection(startedAt: Date)
        case restore(RestoreGuideOrigin)
    }
    @Published private var activeGuide: RefreshGuide?
    public var isLocationRefreshGuideActive: Bool {
        if case .injection = activeGuide { return true }
        return false
    }
    private var isRestoreRefreshGuideActive: Bool {
        if case .restore = activeGuide { return true }
        return false
    }
    private let realLocationRecovery: RealLocationRecovery
    public var isRestoringRealLocation: Bool { realLocationRecovery.isChecking }
    public var needsRestoreLocationRefresh: Bool { realLocationRecovery.needsGuide }
    public var realLocationRestoredNotice: Bool { realLocationRecovery.phase == .restored }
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

    /// The app layer refreshes its shortcut suggestions here.
    var onShortcutItemsChanged: (() -> Void)?

    private var mfiSigner: RLMFiSigner?
    private let sessions: LocationSessionController
    private var session: AccessoryLocationSession? { sessions.session }
    private var lastKnownRealLocation: TargetLocation?
    private var lastPersistedRealLocation: TargetLocation?
    private let networkPathMonitor = NWPathMonitor()
    private let networkPathQueue = DispatchQueue(label: "com.ireloc.netpath", qos: .utility)
    private var lastNetworkSatisfied: Bool?
    private var diagnostics = LocationSessionDiagnostics()
    private var isAppInForeground: Bool { sessions.isForeground }
    private var speedPersistTask: Task<Void, Never>?
    private var incomingURLTask: Task<Void, Never>?
    private let sessionCommands = SessionCommandCoordinator()
    private var inFlightImportPaths = Set<String>()
    private let confirmation: LocationConfirmationTracker
    private let linkRecovery: LocationLinkRecovery
    private let lossAlert: LocationLossAlert
    private(set) var completedRefreshGuideID: UUID?
    private var lastRealFixTimestamp: Date?

    var currentObservedFix: LiveLocationTelemetry? {
        snapshot.isRunning ? confirmation.trend.previous : nil
    }

    var locationSilenceLimit: TimeInterval { confirmation.filter.silenceLimit }
    var locationAwaitingUpdateThreshold: TimeInterval { confirmation.filter.awaitingUpdateThreshold }
    private var preciseLocationUnavailable: Bool {
        diagnostics.fixed && (isLocationReducedAccuracy || coreLocation.isReducedAccuracy)
    }

    private var isStrictlyConfirmed: Bool {
        guard diagnostics.fixed else { return isAccessoryLocationConfirmed }
        return !locationPermissionBlocked && !preciseLocationUnavailable && snapshot.authenticated
            && !snapshot.activeSentences.isEmpty && !linkRecovery.isReconnecting && confirmation.isConfirmed
    }
    private var rangeReferenceSource: String {
        guard lastKnownRealLocation != nil else { return "none" }
        return lastRealFixTimestamp == nil ? "cached" : "live"
    }
    private var loggedReducedAccuracyForSession = false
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
        if diagnostics.fixed, let locked = confirmation.lockedRange { return locked }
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

    /// Attach fresh, idle session dependencies only. Busy instances keep their current
    /// callbacks and state, and the new model gets its own replacement for each one.
    public convenience init(
        store: AppDataStore = AppDataStore(),
        coreLocation: LiveCoreLocationMonitor? = nil,
        logStore: ProtocolLogStore? = nil,
        telemetryStore: LiveSessionTelemetryStore? = nil,
        keepAlive: BackgroundKeepAlive? = nil,
        chromeState: AppChromeState? = nil,
        resolveInitialAddress: Bool = true
    ) {
        self.init(store: store, coreLocation: coreLocation, logStore: logStore,
                  telemetryStore: telemetryStore, keepAlive: keepAlive, chromeState: chromeState,
                  resolveInitialAddress: resolveInitialAddress,
                  refreshDisplay: LocationRefreshPresenter(language: store.appLanguage))
    }

    init(
        store: AppDataStore,
        coreLocation: LiveCoreLocationMonitor? = nil,
        logStore: ProtocolLogStore? = nil,
        telemetryStore: LiveSessionTelemetryStore? = nil,
        keepAlive: BackgroundKeepAlive? = nil,
        chromeState: AppChromeState? = nil,
        resolveInitialAddress: Bool,
        refreshDisplay: RefreshGuideDisplay,
        lossNotifier: LocationLossNotifying? = nil
    ) {
        self.lossAlert = LocationLossAlert(notifier: lossNotifier ?? SystemLocationLossNotifier())
        let monitor = coreLocation.flatMap { $0.prepareForViewModel() ? $0 : nil } ?? LiveCoreLocationMonitor()
        self.store = store
        self.coreLocation = monitor
        self.realLocationRecovery = RealLocationRecovery(source: monitor)
        let confirmation = LocationConfirmationTracker()
        self.confirmation = confirmation
        self.linkRecovery = LocationLinkRecovery(confirmation: confirmation)
        self.logStore = logStore ?? ProtocolLogStore()
        let telemetry = telemetryStore.flatMap { $0.canBindToViewModel ? $0 : nil }
            ?? LiveSessionTelemetryStore()
        self.telemetryStore = telemetry
        self.sessions = LocationSessionController(
            telemetry: telemetry, isForeground: UIApplication.shared.applicationState != .background
        )
        self.keepAlive = keepAlive.flatMap { $0.canBindToViewModel ? $0 : nil }
            ?? BackgroundKeepAlive(deliveryContext: monitor.deliveryContext)
        let initialLanguage = store.appLanguage
        let initialAppearance = store.appearanceMode
        refreshDisplay.language = initialLanguage
        self.refreshPresenter = RefreshGuideCoordinator(display: refreshDisplay)
        self.selectedPlaceName = L10n.resources(for: initialLanguage).tr("map.selected_place")
        self.chromeState = AppChromeState.bind(chromeState, language: initialLanguage, appearance: initialAppearance)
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
        self.locationAuthorizationStatus = monitor.authorizationStatus
        self.isLocationReducedAccuracy = monitor.isReducedAccuracy

        let initialIntegrity = RLIntegrityGuard.verifyAll()
        self.isIntegrityCompromised = (initialIntegrity != [])
        self.mfiSigner = self.isIntegrityCompromised ? nil : store.loadBundledMFiSigner()
        self.lastKnownRealLocation = store.loadCachedRealLocation()
        self.lastPersistedRealLocation = self.lastKnownRealLocation
        self.keepAlive.setBackgroundIndicatorEnabled(self.backgroundLocationIndicatorEnabled)

        self.telemetryStore.onControlsWillChange = { [weak self] in
            self?.objectWillChange.send()
        }

        self.sessions.onActivityWillChange = { [weak self] in
            self?.objectWillChange.send()
        }
        self.sessions.onLog = { [weak self] event, sessionID in
            guard let self, let entry = self.diagnostics.transportEvent(event, from: sessionID) else { return }
            self.logStore.append(entry)
        }
        self.sessions.onEvent = { [weak self] event in
            self?.handleSessionEvent(event)
        }
        self.realLocationRecovery.onPhaseWillChange = { [weak self] in
            self?.objectWillChange.send()
        }
        self.realLocationRecovery.onEvent = { [weak self] event in
            self?.handleRecoveryEvent(event)
        }

        self.confirmation.onEvidenceExpired = { [weak self] in
            self?.checkFixFreshness()
        }
        self.linkRecovery.status = { [weak self] in
            self?.linkStatus ?? LocationLinkRecovery.Status()
        }
        self.linkRecovery.onStep = { [weak self] step in
            self?.handleLinkRecoveryStep(step)
        }

        self.refreshPresenter.onGuideClosed = { [weak self] reason in
            self?.handleRefreshGuideClosed(reason)
        }

        // An injected listener can have a distinct callback context.
        let context = monitor.deliveryContext
        let keepAliveContext = self.keepAlive.deliveryContext
        // Detect offline / Airplane Mode transitions so unconfirmed distant sessions immediately
        // boost NMEA acquisition and nudge CoreLocation without requiring manual retry.
        networkPathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            let network = DiagnosticNetwork(path)
            context.updateNetwork(network)
            if keepAliveContext !== context { keepAliveContext.updateNetwork(network) }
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
            guard let self, !self.linkRecovery.isWatchingLock else { return false }
            return self.tryRecoverStalledLocation()
        }
        self.keepAlive.stallThresholdProvider = { [weak self] in
            self?.confirmation.filter.prolongedSilenceThreshold ?? LocationConfirmationFilter.stallTimeout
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
                self?.sessions.enterBackground()
                self?.confirmation.noteCadenceBreak()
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

        // Bind the listeners before notifying observers of any injected chrome state.
        if self.chromeState.appLanguage != initialLanguage { self.chromeState.appLanguage = initialLanguage }
        if self.chromeState.appearanceMode != initialAppearance { self.chromeState.appearanceMode = initialAppearance }
        if store.foundUnreadableData { alertMessage = strings.tr("storage.unreadable.message") }
        if resolveInitialAddress { reverseGeocode(wgsLocation: targetLocation) }
    }

    deinit {
        networkPathMonitor.cancel()
        speedPersistTask?.cancel()
        incomingURLTask?.cancel()
        geocodeTask?.cancel()
        elevationTask?.cancel()
        Task { @MainActor [refreshPresenter] in refreshPresenter.teardown() }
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
            var logFilter = confirmation.filter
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
            confirmation.requestReview(reason)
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
            refreshPresenter.beginRetry()
            let nextSecs = min(30, max(effectiveRefreshCountdownSeconds, 25))
            self.refreshPresenter.updateLocationRefresh(
                step: 1,
                headline: self.strings.tr("pip.step3.retry_longer.headline"),
                subtitle: self.strings.format("pip.step3.retry_longer.subtitle", nextSecs)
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

    func handleAppEnteredForeground() {
        let hasNewSnapshot = sessions.enterForeground()
        confirmation.noteCadenceBreak()
        if hasNewSnapshot { updateInjectionPhase() }
        coreLocation.flushLatestToUI()
        if snapshot.isRunning {
            checkFixFreshness()
            syncConfirmationUI()
            session?.wakeForImmediateReconnect()
            if diagnostics.fixed && isStrictlyConfirmed { lossAlert.requestPermissionIfNeeded() }
        }
        lossAlert.dismiss()
        if let activeGuide {
            // Preserve the shortcut handoff rules for injection and restoration.
            switch activeGuide {
            case .injection: refreshPresenter.closeIfInactive(reason: .stopped)
            case .restore: refreshPresenter.closeIfInactive(reason: .failedToStart)
            }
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
            alertMessage = self.strings.tr("gpx.error.stop_session_first")
            return false
        }
        let defaultAlt = inspectedLocation.altitude
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try GPXCodec.parse(fileURL: url, defaultAltitude: defaultAlt)
            }.value
            return applyParsedGPXResult(result)
        } catch {
            alertMessage = (error as? GPXCodecError)?.message(in: strings) ?? error.localizedDescription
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
            alertMessage = self.strings.tr("gpx.error.stop_session_first")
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
            alertMessage = (error as? GPXCodecError)?.message(in: strings) ?? error.localizedDescription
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
            alertMessage = (error as? GPXCodecError)?.message(in: strings) ?? error.localizedDescription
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
            alertMessage = (error as? GPXCodecError)?.message(in: strings) ?? error.localizedDescription
            return nil
        }
    }

    // MARK: - Favorites & Routes Backup (JSON Import / Export)

    /// Exports all saved places and saved routes as a versioned iReloc JSON backup file.
    public func exportBackupArchive() -> URL? {
        guard !favorites.isEmpty || !savedRoutes.isEmpty else {
            alertMessage = self.strings.tr("backup.error.nothing_to_export")
            return nil
        }
        do {
            let data = try iRelocBackupCodec.encode(favorites: favorites, savedRoutes: savedRoutes)
            return try iRelocBackupCodec.writeTemporaryBackupFile(data: data)
        } catch {
            alertMessage = (error as? iRelocBackupError)?.message(in: strings) ?? error.localizedDescription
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
            alertMessage = (error as? iRelocBackupError)?.message(in: strings) ?? error.localizedDescription
            return nil
        }
    }

    private func applyBackupArchive(_ archive: iRelocBackupArchive) -> iRelocBackupImportSummary {
        let mergedFavorites = BackupArchiveMerge.favorites(archive.favorites, into: favorites)
        let mergedRoutes = BackupArchiveMerge.routes(archive.savedRoutes, into: savedRoutes)
        favorites = mergedFavorites.items
        savedRoutes = mergedRoutes.items
        store.saveFavorites(favorites)
        persistSavedRoutes()

        let summary = iRelocBackupImportSummary(
            addedFavorites: mergedFavorites.added,
            updatedFavorites: mergedFavorites.updated,
            addedRoutes: mergedRoutes.added,
            updatedRoutes: mergedRoutes.updated
        )
        let updatedTotal = summary.updatedFavorites + summary.updatedRoutes
        if updatedTotal > 0 {
            alertMessage = self.strings.format("backup.import.success_with_updates", summary.addedFavorites, summary.addedRoutes, updatedTotal)
        } else {
            alertMessage = self.strings.format("backup.import.success", summary.addedFavorites, summary.addedRoutes)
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
        chromeState.enqueue(action)
    }

    public func confirmPendingExternalAction() {
        confirmPendingExternalAction(for: chromeState.promptID)
    }

    func confirmPendingExternalAction(for id: UUID) {
        guard let action = chromeState.takeAction(for: id) else { return }
        switch action {
        case .incomingFile(let url, _):
            importIncomingFile(from: url)
        case .command(let command, _):
            perform(command)
        }
    }

    public func cancelPendingExternalAction() {
        cancelPendingExternalAction(for: chromeState.promptID)
    }

    func cancelPendingExternalAction(for id: UUID) {
        guard let action = chromeState.takeAction(for: id) else { return }
        if case .incomingFile(let url, _) = action {
            cleanupImportedCopyIfOwned(url)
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
        sessions.toggleTrajectoryPause()
    }

    public var pendingMapCoordinate: CLLocationCoordinate2D? {
        guard let pending = pendingLocation else { return nil }
        return toMapCoordinate(CLLocationCoordinate2D(latitude: pending.latitude, longitude: pending.longitude))
    }

    /// Coordinate currently highlighted in the bottom card (pending selection if browsing, else active target).
    public var inspectedLocation: TargetLocation {
        pendingLocation ?? targetLocation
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
            selectedPlaceAddress = self.strings.tr("map.geocoding")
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
        selectedPlaceAddress = self.strings.tr("map.geocoding")
        reverseGeocode(wgsLocation: targetLocation)
    }

    public func applyPendingLocationUpdate() {
        guard let pending = pendingLocation else { return }
        if snapshot.isRunning { sessionCommands.invalidate() }
        targetLocation = pending
        pendingLocation = nil
        confirmation.lockRange(snapshot.isRunning && diagnostics.fixed ? computeTargetRange(for: targetLocation) : nil)
        resetLocationObservation(.targetChanged)
        linkRecovery.allowReconnect()
        // Keep external GPS stream unbroken (no void-fix gap) while bursting at 4 Hz.
        session?.notifyLocationUpdated(resetKalman: false, burstSeconds: 12.0)
        recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: targetLocation)
        persistRecoveryRecord()
        if snapshot.isRunning {
            recordDiagnostic("target_changed", ["target_range": diagnosticTargetRange, "reference_source": rangeReferenceSource])
            updateInjectionPhase()
            syncConfirmationUI()
            if isLocationRefreshGuideActive {
                refreshPresenter.close() // Closing the guide resumes observation for the new target.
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
                acceptLanguage: self.strings.nominatimAcceptLanguage,
                bigDataCloudLanguage: self.strings.bigDataCloudLanguage
            ) {
                guard !Task.isCancelled, self.geocodeGeneration == gen else { return }
                self.selectedPlaceName = resolved.title
                self.selectedPlaceAddress = resolved.address
                return
            }
            guard !Task.isCancelled, self.geocodeGeneration == gen else { return }

            // 3. Final fallback: never leave geocoding placeholder stuck on screen.
            self.selectedPlaceName = coordText
            self.selectedPlaceAddress = self.strings.tr("map.wgs84_coord")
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

            let preferredLocale: Locale? = self.appLanguage == .system ? nil : self.appLanguage.locale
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
            movement: .fixed,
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
            routeName = importedRouteTitle ?? "\(self.strings.tr("route.creation.freehand")) · \(RouteGeometry.formatDistance(plannedRouteDistanceMeters))"
        } else if let firstName = routeWaypoints.first?.name, let lastName = routeWaypoints.last?.name {
            routeName = "\(firstName) → \(lastName)"
        } else {
            routeName = self.strings.tr("route.saved.default_name")
        }
        selectWGSLocation(startLoc, name: routeName)
        recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: startLoc, kind: .route)
        startSessionInternal(
            mode: .send,
            movement: .route(driver),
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
        recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: targetLocation, kind: .joystick)
        startSessionInternal(
            mode: .send,
            movement: .joystick(driver),
            durationOverrideSeconds: durationOverrideSeconds
        )
    }

    public func updateJoystickInput(magnitude: Double, headingDegrees: Double?) {
        guard isJoystickSessionActive else { return }
        session?.setJoystickVector(magnitude: magnitude, headingDegrees: headingDegrees)
    }

    public func toggleJoystickCruiseLock() {
        sessions.toggleCruiseLock()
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
        movement: LocationSessionController.Movement,
        durationOverrideSeconds: TimeInterval? = nil
    ) {
        guard !snapshot.isRunning && !isStoppingSession else { return }
        guard refreshIntegrityState() else { return }
        guard let mfiSigner else {
            alertMessage = self.strings.tr("error.mfi_unavailable")
            return
        }

        sessions.prepare(movement)
        let fixedTarget: Bool
        switch movement {
        case .fixed:
            fixedTarget = true
            controlMode = .fixed
            isFreehandDrawing = false
            if let pending = pendingLocation {
                targetLocation = pending
                pendingLocation = nil
            }
            recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: targetLocation)
            persistRecoveryRecord()
        case .route:
            fixedTarget = false
            // Routes cannot be resumed. Without this, a failed route would offer an older fixed place.
            store.saveInterruptedSession(nil)
        case .joystick:
            fixedTarget = false
            persistRecoveryRecord()
        }
        interruptedSession = nil

        let effectiveDuration = durationOverrideSeconds ?? durationSeconds
        let config = SessionConfiguration(
            mode: mode,
            intervalSeconds: intervalSeconds,
            durationSeconds: mode == .probe ? max(20.0, effectiveDuration) : effectiveDuration
        )

        let isFixedMode = fixedTarget && mode == .send
        linkRecovery.reset()
        confirmation.lockRange(isFixedMode ? computeTargetRange(for: targetLocation) : nil)
        resetLocationObservation(.restart(expectedInterval: fixedTarget ? config.intervalSeconds : 1, fixed: isFixedMode))
        if isLocationRefreshGuideActive { endGuide() }
        loggedReducedAccuracyForSession = false
        cancelRealLocationRecovery(.superseded)
        injectionPhase = .connecting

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
            "micro_jitter": microJitterEnabled,
            "os_version": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "app_version": AppUpdateChecker.currentAppVersion,
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        ])

        // Arm a temporary OS background task until iAP2 auth completes and activates pure CoreLocation
        // background keep-alive (no silent audio playback, no internal GPS wake before auth).
        keepAlive.prepareForSession()

        let newSession = sessions.makeSession(
            id: sessionID, mode: mode, movement: movement,
            target: targetLocation, microJitterEnabled: microJitterEnabled
        )
        newSession.setFallbackRealLocation(lastKnownRealLocation)
        // A session started by a shortcut may never receive a background transition.
        if UIApplication.shared.applicationState == .background {
            newSession.activityDiagnostics.beginBackground()
        }
        keepAlive.deliveryContext.bind(newSession.activityDiagnostics)
        syncConfirmationUI()
        newSession.start(configuration: config, mfiSigner: mfiSigner)
    }

    private func handleSessionEvent(_ event: LocationSessionController.Event) {
        switch event {
        case .snapshot(let update):
            handleSessionSnapshot(update)
        case .authenticated:
            handleSessionAuthenticated()
        case .subscribed:
            handleLocationSubscribed()
        case .subscriptionEnded(let explicitStop):
            handleLocationStoppedBySystem(explicitStop: explicitStop)
        case .subscriptionRestarted:
            if !canReuseLocationListener { keepAlive.refreshAfterLocationToggle() }
        case .reconnecting(let hadSubscription):
            linkRecovery.linkDropped()
            if hadSubscription { diagnostics.subscriptionStopped() }
            interruptLocationObservation(reason: "reconnecting")
            keepAlive.beginTransientBackgroundBridge(reason: "iReloc.Reconnect")
        }
    }

    private func handleSessionSnapshot(_ update: LocationSessionController.SnapshotUpdate) {
        if update.gainedSubscription {
            confirmation.subscriptionGained()
            diagnostics.resetWindow()
            linkRecovery.linkRestored()
            needsLocationServiceRefresh = false
        }
        if update.isPublished {
            if update.lostSubscription, update.snapshot.isRunning, diagnostics.fixed {
                beginSubscriptionGap()
            } else {
                updateInjectionPhase()
                if update.stateChanged { syncConfirmationUI() }
            }
        }
        if !update.snapshot.isRunning { handleSessionFinished(error: update.snapshot.lastError) }
    }

    /// The session reached its duration or failed. An explicit stop goes through `detachSession`.
    private func handleSessionFinished(error: String?) {
        endDiagnostics(reason: error == nil ? "completed" : "error")
        sessions.finish()
        linkRecovery.reset()
        confirmation.lockRange(nil)
        keepAlive.stop()
        coreLocation.setExternalFeedActive(false)
        if error == nil {
            store.saveInterruptedSession(nil)
            interruptedSession = nil
        } else {
            interruptedSession = store.loadInterruptedSession()
        }
        if !isRestoringRealLocation {
            if error == nil {
                beginRealLocationRecovery()
            } else {
                coreLocation.stop()
            }
        }
        resetLocationObservation(.restart())
        injectionPhase = .idle
        if isLocationRefreshGuideActive {
            endGuide(succeeded: false, message: strings.tr("pip.finish.stopped.message"))
        }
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
            if isRestoreRefreshGuideActive { refreshPresenter.close() }
            return
        }
        beginRealLocationRecovery()
    }

    private func detachSession(forSwitch: Bool) {
        let reason = forSwitch ? "switch" : "user_stop"
        recordDiagnostic("session_stop_requested", ["reason": reason])
        linkRecovery.reset()
        confirmation.lockRange(nil)
        let activeSession = sessions.detach()
        if let activeSession {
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
                self.sessions.finishStopping()
                self.verifyRealLocation()
            }, recoverIfAbandoned: recovery)
        } else {
            endDiagnostics(reason: reason)
        }
        keepAlive.stop()
        coreLocation.setExternalFeedActive(false)
        snapshot.isRunning = false
        snapshot.activeSentences = []
        resetLocationObservation(.restart())
        injectionPhase = .idle
        syncConfirmationUI()
        endGuide()
        store.saveInterruptedSession(nil)
        interruptedSession = nil
    }

    // MARK: - Post-Stop Real GPS Recovery

    private func handleRecoveryEvent(_ event: RealLocationRecovery.Event) {
        switch event {
        case .started:
            let attempt = diagnostics.beginRecoveryAttempt()
            recordDiagnostic("real_location_recovery_started", ["recovery_attempt": attempt])
        case .ended(let result):
            if let fields = diagnostics.finishRecoveryAttempt(result) {
                recordDiagnostic("real_location_recovery_ended", fields)
            }
            if result == .timeout, isRestoreRefreshGuideActive { endGuide() }
        case .closed:
            diagnostics.finishRecovery()
        }
    }

    private func cancelRealLocationRecovery(_ result: LocationSessionDiagnostics.RecoveryResult = .cancelled) {
        realLocationRecovery.cancel(result)
        if isRestoreRefreshGuideActive { endGuide() }
    }

    private func beginRealLocationRecovery() {
        realLocationRecovery.begin()
        verifyRealLocation()
    }

    // The UI can show restoration in progress while stopAndWait is still draining.
    // Only a fix generated after teardown can confirm that restoration succeeded.
    private func verifyRealLocation() {
        guard !isStoppingSession else { return }
        realLocationRecovery.verify(permissionBlocked: locationPermissionBlocked, guided: isRestoreRefreshGuideActive)
    }

    /// A precision-only change does not necessarily change CLAuthorizationStatus.
    /// Never let a candidate or confirmation span a reduced-accuracy interval.
    private func handleAccuracyChange(reduced: Bool) {
        guard isLocationReducedAccuracy != reduced else { return }
        isLocationReducedAccuracy = reduced
        guard snapshot.isRunning, diagnostics.fixed, !locationPermissionBlocked else { return }
        linkRecovery.cancelSubscriptionWait()
        refreshPresenter.cancel(.recovery)
        if !reduced { session?.resetLocationAcknowledgements() }
        interruptLocationObservation(reason: reduced ? "accuracy_reduced" : "accuracy_restored")
        guard !reduced else { return }
        if isLocationRefreshGuideActive && refreshPresenter.sawServicesDisabled {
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
                linkRecovery.cancelSubscriptionWait()
                interruptLocationObservation(reason: "authorization_lost")
            } else if regainedAccess {
                session?.resetLocationAcknowledgements()
                resetLocationObservation(.interrupted("authorization_regained"))
                resumeSessionObservation()
            }
            guard isLocationRefreshGuideActive else { return }
            if locationPermissionBlocked {
                refreshPresenter.cancel(.stopDebounce)
                if !refreshPresenter.sawServicesDisabled || refreshPresenter.hasStarted(.recovery) {
                    refreshPresenter.sawServicesDisabled = true
                    startLocationRefreshCountdown()
                }
            } else if refreshPresenter.sawServicesDisabled && regainedAccess {
                refreshPresenter.cancel(.countdown)
                self.refreshPresenter.updateLocationRefresh(
                    step: 3,
                    headline: self.strings.tr("pip.step3.reopened.headline"),
                    subtitle: self.strings.tr("pip.step3.reopened.subtitle")
                )
                session?.triggerFastBurst(seconds: 25.0)
                schedulePostRefreshRecoveryWatchdog()
            }
            return
        }

        guard isRestoringRealLocation else { return }
        if locationPermissionBlocked {
            realLocationRecovery.suspendForPermission()
            if isRestoreRefreshGuideActive { startRestoreRefreshCountdown() }
        } else if regainedAccess {
            // The guide may already be closed. Resume the normal verification window
            // only after the previous session finishes and permission is available.
            guard isRestoreRefreshGuideActive else {
                if !isStoppingSession { beginRealLocationRecovery() }
                return
            }
            verifyRealLocation()
            refreshPresenter.cancel(.countdown)
            self.refreshPresenter.updateLocationRefresh(
                step: 3,
                headline: self.strings.tr("pip.step3.restoring.headline"),
                subtitle: self.strings.tr("pip.step3.restoring.subtitle")
            )
            coreLocation.requestAndStart()
            coreLocation.pulseForAccessoryLock(requestSingleFix: true)
        }
    }

    public func launchOneTapRestoreRefresh(skipAutoSettingsJump: Bool = false) {
        guard !snapshot.isRunning else { return }
        refreshGuideID = UUID()
        let origin: RestoreGuideOrigin
        if case .restore(let original) = activeGuide {
            origin = original
        } else {
            origin = isRestoringRealLocation ? .verifying : (realLocationRecovery.hasTimedOut ? .timedOut : .idle)
        }
        activeGuide = .restore(origin)
        beginRealLocationRecovery()
        refreshPresenter.startLocationRefreshGuide(id: refreshGuideID, countdownSeconds: 7, isDistant: false)
        guard isRestoreRefreshGuideActive else { return }
        self.refreshPresenter.updateLocationRefresh(
            step: 1,
            headline: self.strings.tr("pip.step1.headline"),
            subtitle: self.strings.tr("pip.step1.restore.subtitle")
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
        refreshPresenter.startCountdown(
            from: 7,
            headline: strings.tr("pip.step2.restore.headline"),
            subtitle: strings.tr("pip.step2.subtitle")
        ) { [weak self] in
            self?.promptToEnableServices(subtitleKey: "pip.step3.restore.subtitle")
        }
    }

    private func promptToEnableServices(subtitleKey: String) {
        iRelocTheme.hapticMedium()
        refreshPresenter.updateLocationRefresh(
            step: 3,
            headline: strings.tr("pip.step3.enable.headline"),
            subtitle: strings.tr(subtitleKey),
            countdown: 0
        )
    }

    // MARK: - Fast-Lock Auto-Trigger & One-Tap PiP Location Refresh

    private var linkStatus: LocationLinkRecovery.Status {
        LocationLinkRecovery.Status(
            isRunning: snapshot.isRunning,
            isSubscribed: !snapshot.activeSentences.isEmpty,
            isConfirmed: isStrictlyConfirmed,
            isGuideActive: isLocationRefreshGuideActive,
            isPreciseLocationUnavailable: preciseLocationUnavailable,
            isStillMatching: shouldObserveMissingSubscription(),
            hasLeftTarget: diagnostics.hasLeftTarget(silenceLimit: locationSilenceLimit)
        )
    }

    private func handleLinkRecoveryStep(_ step: LocationLinkRecovery.Step) {
        switch step {
        case .wakeSubscription(let attempt):
            let isNudge = attempt < 3
            appendEvent(ProtocolEvent(
                name: "auto_subscription_pulse",
                detail: "{\"event\":\"auto_subscription_pulse\",\"attempt\":\(attempt),\"mode\":\"\(isNudge ? "nudge" : "pulse")\"}"
            ))
            if isNudge {
                keepAlive.nudgeLocationSubscription()
            } else {
                keepAlive.pulseLocationSubscription()
            }
        case .reconnect:
            syncConfirmationUI()
            appendEvent(ProtocolEvent(
                name: "auto_subscription_reconnect",
                detail: "{\"event\":\"auto_subscription_reconnect\"}"
            ))
            session?.requestLinkReconnect(reason: "waiting_subscription_timeout")
        case .resumeAfterStop:
            appendEvent(ProtocolEvent(
                name: "auto_subscription_recovery_after_stop",
                detail: "{\"event\":\"auto_subscription_recovery_after_stop\"}"
            ))
            resumeSessionObservation()
        case .boostLock:
            recordDiagnostic("auto_lock_nudge")
            session?.triggerFastBurst(seconds: 12.0)
            keepAlive.nudgeLocationSubscription()
        case .retryLock:
            // Prefer a nudge while new positions are arriving.
            session?.triggerFastBurst(seconds: 10.0)
            if !tryRecoverStalledLocation() { keepAlive.nudgeLocationSubscription() }
        case .reconnectLock:
            recordDiagnostic("auto_lock_reconnect")
            session?.triggerFastBurst(seconds: 15.0)
            session?.requestLinkReconnect(reason: "lock_recovery")
            keepAlive.nudgeLocationSubscription()
            syncConfirmationUI()
        case .review(let reason):
            requireLocationRefresh(reason: reason)
        }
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
        // Route LiveCoreLocationMonitor through BackgroundKeepAlive's single CLLocationManager
        // to avoid running two simultaneous navigation-grade CoreLocation consumers.
        coreLocation.setExternalFeedActive(true)
        // Avoid tearing down an already-active CoreLocation listener during a soft link reconnect,
        // while keeping full cold-start restarts intact when initializing a new session.
        let shouldForceRestart = forceRestartLocation && !(linkRecovery.isReconnecting && keepAlive.isActivelyListening)
        keepAlive.activateLocationSubscription(forceRestart: shouldForceRestart)
        // Once authenticated, a missing subscription belongs to the bounded
        // subscription wait. It must not block manual retry as an ongoing reconnect.
        linkRecovery.linkRestored()
        updateInjectionPhase()
        syncConfirmationUI()
        guard !locationPermissionBlocked, !preciseLocationUnavailable, !isLocationRefreshGuideActive else { return }

        linkRecovery.waitForSubscription()
    }

    private func shouldObserveMissingSubscription(at now: TimeInterval = LocationDiagnosticClock.now) -> Bool {
        snapshot.activeSentences.isEmpty && !preciseLocationUnavailable
            && diagnostics.matchingWhileUnsubscribed(silenceLimit: locationSilenceLimit, now: now)
    }

    private var canReuseLocationListener: Bool {
        snapshot.authenticated && !snapshot.activeSentences.isEmpty && !locationPermissionBlocked
            && diagnostics.canReuseListener(listening: keepAlive.isActivelyListening,
                                            guideActive: isLocationRefreshGuideActive)
    }

    private func handleLocationSubscribed() {
        guard !snapshot.activeSentences.isEmpty else { return }
        linkRecovery.linkRestored()
        if confirmation.setSubscriptionInterval(snapshot.minimumUpdateInterval) {
            linkRecovery.cancelLockWatch()
            checkFixFreshness()
        }
        if let gap = diagnostics.subscriptionResumed() {
            recordDiagnostic("subscription_resumed", ["subscription_gap_s": gap, "listener_active": keepAlive.isActivelyListening])
        }
        refreshPresenter.cancel(.stopDebounce)
        updateInjectionPhase()
        syncConfirmationUI()

        if isLocationRefreshGuideActive {
            if refreshPresenter.sawServicesDisabled && !locationPermissionBlocked {
                refreshPresenter.cancel(.countdown)
                self.refreshPresenter.updateLocationRefresh(
                    step: 3,
                    headline: self.strings.tr("pip.step3.subscribed.headline"),
                    subtitle: self.strings.tr("pip.step3.subscribed.subtitle")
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
        if explicitStop && isLocationRefreshGuideActive && !refreshPresenter.sawServicesDisabled {
            refreshPresenter.run(.stopDebounce) { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(LocationSessionDiagnostics.stopDebounce * 1_000_000_000))
                guard !Task.isCancelled,
                      let self,
                      self.isLocationRefreshGuideActive,
                      !self.refreshPresenter.sawServicesDisabled,
                      self.snapshot.isRunning,
                      self.snapshot.activeSentences.isEmpty else { return }
                self.refreshPresenter.sawServicesDisabled = true
                self.startLocationRefreshCountdown()
            }
            return
        }

        if !isLocationRefreshGuideActive && !locationPermissionBlocked && snapshot.isRunning {
            linkRecovery.recoverFromUnexpectedStop()
        }
    }

    /// The first recovery check may precede the last incoming fix. The existing
    /// keep-alive tick also checks for a later gap without starting a polling task.
    private func tryRecoverStalledLocation() -> Bool {
        guard snapshot.isRunning, !isStoppingSession, diagnostics.fixed else { return false }
        let stallThreshold = confirmation.filter.prolongedSilenceThreshold
        if diagnostics.expireStallRecovery(stallThreshold: stallThreshold) {
            recordDiagnostic("location_stall_recovery", ["reason": "no_sample"])
        }
        guard confirmation.state == .recovering || confirmation.state == .degraded, snapshot.authenticated,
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
              !isLocationRefreshGuideActive else { return }
        linkRecovery.watchLock()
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

    private enum ObservationReset {
        case restart(expectedInterval: TimeInterval? = nil, fixed: Bool? = nil)
        case interrupted(String)
        case targetChanged
    }

    private func resetLocationObservation(_ reset: ObservationReset, now: Date = Date()) {
        linkRecovery.cancelLockWatch()
        needsLocationServiceRefresh = false
        var targetLock = false
        var discardReference = false
        switch reset {
        case .restart(let expectedInterval, let fixed):
            confirmation.reset(.restart(
                expectedInterval: expectedInterval, fixed: fixed ?? diagnostics.fixed,
                subscribedInterval: snapshot.activeSentences.isEmpty ? nil : snapshot.minimumUpdateInterval
            ), now: now)
        case .interrupted(let reason):
            let kind = Self.interruptionKind(for: reason)
            let hadLock = confirmation.state.hasLock
            confirmation.reset(.interrupted(kind), now: now)
            // Stamp the window that lost confirmation before clearing its last fix.
            if hadLock { recordLockLoss(reason: reason) }
            targetLock = confirmation.state.hasLock
            discardReference = kind == .authorizationOrClock
        case .targetChanged:
            confirmation.reset(.targetChanged, now: now)
        }
        if snapshot.isRunning {
            if case .targetChanged = reset {
                diagnostics.targetChanged()
            } else {
                diagnostics.resetWindow(discardReference: discardReference)
            }
        }
        setAccessoryLock(targetLock)
        syncConfirmationUI(now: now)
    }

    /// The session paces its stream by the lock, so both change together.
    private func setAccessoryLock(_ locked: Bool) {
        guard isAccessoryLocationConfirmed != locked else { return }
        isAccessoryLocationConfirmed = locked
        session?.markCoreLocationConfirmed(locked)
    }

    private func interruptLocationObservation(reason: String, now: Date = Date()) {
        resetLocationObservation(.interrupted(reason), now: now)
        updateInjectionPhase()
    }

    /// Compare the device clock with our own baselines, never with a lone future fix.
    /// Rebase the active and restoration windows together after a backwards clock change.
    private func rebaseLocationTimeIfNeeded(at now: Date) {
        guard confirmation.clockMovedBack(at: now)
            || (lastRealFixTimestamp ?? .distantPast) > now
            || realLocationRecovery.isAhead(of: now) else { return }
        lastRealFixTimestamp = nil
        if isLocationRefreshGuideActive { activeGuide = .injection(startedAt: now) }
        realLocationRecovery.clockMovedBack(to: now)
        if snapshot.isRunning {
            interruptLocationObservation(reason: "clock_changed", now: now)
            // A deferred subscription wake has already finished. Re-arm the missing
            // subscription path instead of waiting for a fix watchdog that requires it.
            if diagnostics.fixed && snapshot.activeSentences.isEmpty && !linkRecovery.isReconnecting {
                resumeSessionObservation()
            } else {
                scheduleLockWatchdog()
            }
        } else {
            confirmation.restartWindow(at: now)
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
            reconnecting: linkRecovery.isReconnecting,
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
            lossAlert.resolve()
            return
        }
        let decision = confirmation.filter.decision(at: now)
        if !locationPermissionBlocked && !preciseLocationUnavailable {
            let stillMatching = !isLocationRefreshGuideActive && shouldObserveMissingSubscription(at: evidenceTime)
            let notice = diagnostics.notice(silenceLimit: locationSilenceLimit, now: evidenceTime, decision: decision)
            // A late match can supersede a visible timeout. The existing evidence expiry
            // or a contradictory reading will re-evaluate the deferred recovery once.
            if stillMatching && needsLocationServiceRefresh { confirmation.requestReview("subscription_timeout") }
            let observe = stillMatching || notice?.isQualityWarning == true
            let deferred = confirmation.isObservingSubscription
            let reason = confirmation.takeReview(decision, promptVisible: needsLocationServiceRefresh,
                                                 observingQuality: observe)
            if decision.state == .confirmed || decision.isWaitingForEvidence {
                if needsLocationServiceRefresh { needsLocationServiceRefresh = false }
            } else if let reason {
                presentLocationReview(reason: reason, observe: observe)
                if deferred && !observe && snapshot.authenticated && snapshot.activeSentences.isEmpty
                    && !isLocationRefreshGuideActive && !linkRecovery.isReconnecting && linkRecovery.canReconnect {
                    linkRecovery.waitForSubscription()
                }
            }
        }
        telemetryStore.fixedPresentation = currentFixedPresentation(decision: decision, evidenceTime: evidenceTime)
        telemetryStore.measuredSummary = diagnostics.measuredSummary(decision: decision, accuracyDegrading: confirmation.trend.degrading)
        updateLossAlert()
    }

    private func updateLossAlert() {
        switch telemetryStore.fixedPresentation?.detail.status {
        case .confirmed:
            lossAlert.resolve()
        case .deviated where !isLocationRefreshGuideActive:
            lossAlert.locationLost(
                inForeground: isAppInForeground,
                title: strings.tr("map.fixed.sustained_deviation.title"),
                body: strings.tr("notification.location_lost.body")
            ) { [weak self] outcome in
                self?.recordDiagnostic("location_loss_notified", ["notification_outcome": outcome.rawValue])
            }
        default:
            break
        }
    }

    /// The position still matches while its error estimates grow. Ask the system to look at
    /// the accessory again before it falls back to its own fix. This never releases the lock.
    private func refreshDriftingLocation() {
        guard diagnostics.fixed, confirmation.isConfirmed, confirmation.trend.degrading,
              !snapshot.activeSentences.isEmpty, !isLocationRefreshGuideActive, !linkRecovery.isReconnecting,
              let attempt = linkRecovery.takeDriftNudge() else { return }
        recordDiagnostic("location_drift_nudge", ["attempt": attempt])
        keepAlive.nudgeLocationSubscription()
    }

    /// A session can start before any device reading. Measure the range and keep the
    /// reference point as soon as one arrives, as long as the target was never confirmed.
    private func adoptDeviceReference(_ telemetry: LiveLocationTelemetry, at now: Date) {
        guard snapshot.isRunning, !confirmation.filter.hasConfirmedTarget,
              diagnostics.adoptReference(telemetry, at: now), confirmation.lockedRange == .unknown else { return }
        confirmation.lockRange(computeTargetRange(for: targetLocation))
    }

    /// A confirmed fix can expire even if link ACKs continue. One task sleeps until
    /// the next quality deadline and rechecks the most recent fix on wake.
    private func checkFixFreshness(at now: Date = Date()) {
        rebaseLocationTimeIfNeeded(at: now)
        guard snapshot.isRunning else { return }
        let previous = confirmation.state
        let previousLock = previous.hasLock
        let delay = confirmation.checkFreshness(at: now)
        let decision = confirmation.filter.decision(at: now)
        syncConfirmationUI(now: now)
        if previous != confirmation.state || previousLock != decision.protocolLock {
            let reason = diagnostics.timeoutReason(silenceLimit: locationSilenceLimit)
            handleQualityTransition(from: previous, reason: reason, fields: [:], decision: decision)
        }
        scheduleEvidenceExpiry(healthDeadline: delay)
    }

    private func scheduleEvidenceExpiry(healthDeadline: TimeInterval? = nil) {
        guard snapshot.isRunning else { return }
        confirmation.scheduleExpiry(
            health: healthDeadline,
            evidence: diagnostics.nextEvidenceExpiry(silenceLimit: locationSilenceLimit),
            fixed: diagnostics.fixed
        )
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
                ? confirmation.admit(telemetry.timestamp, now: now, authorized: !locationPermissionBlocked,
                                     reducedAccuracy: preciseLocationUnavailable)
                : .invalidCoordinate
            if let rejection {
                diagnostics.recordIgnoredSample(rejection, delivery: delivery, now: evidenceTime)
                syncConfirmationUI(now: now, evidenceTime: evidenceTime)
                scheduleEvidenceExpiry()
                return
            }
        }
        observeDeviceFix(telemetry, at: now)
        adoptDeviceReference(telemetry, at: now)

        guard snapshot.isRunning else { return }
        let expectedLoc = diagnostics.fixed ? targetLocation : (session?.currentComparisonLocation() ?? targetLocation)
        let targetCL = CLLocation(latitude: expectedLoc.latitude, longitude: expectedLoc.longitude)
        let reportedCL = CLLocation(latitude: telemetry.latitude, longitude: telemetry.longitude)
        let distance = targetCL.distance(from: reportedCL)

        confirmation.observeTrend(telemetry, fixed: diagnostics.fixed, receivedAt: delivery?.receivedAt ?? evidenceTime)

        let fixAge = now.timeIntervalSince(telemetry.timestamp)
        let ackStatus = session?.locationAcknowledgementStatus(for: snapshot)
        let sample = LocationFixAssessment(
            range: targetRange(for: expectedLoc),
            accessory: telemetry.isProducedByAccessory, simulated: telemetry.isSimulatedBySoftware,
            horizontal: telemetry.horizontalAccuracy, vertical: telemetry.verticalAccuracy,
            age: fixAge, distance: distance, tolerance: sessions.matchTolerance,
            increases: confirmation.trend.increases, subscribed: !snapshot.activeSentences.isEmpty,
            hasAcknowledgement: ackStatus?.ready == true, frozen: confirmation.trend.frozen, fixed: diagnostics.fixed
        )
        let previous = confirmation.state
        let previousLock = previous.hasLock
        let evidence = diagnostics.fixed
            ? diagnostics.positionEvidence(sample, location: telemetry, delivery: delivery, now: evidenceTime) : nil
        confirmation.evaluate(sample, at: telemetry.timestamp, sustainedDeviation: evidence?.sustainedDeviation == true)
        let decision = confirmation.filter.decision(at: now)
        // A change in lock state already produces a business event with this evidence.
        let highlightDeviation = previous == decision.state && diagnostics.beginsDeviation(evidence)
        if let fields = diagnostics.observe(
            sample, state: confirmation.state, silenceLimit: locationSilenceLimit,
            location: telemetry,
            delivery: delivery, ackCountAtProcessing: ackStatus?.total,
            movementBand: confirmation.trend.movementBand, now: evidenceTime,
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
        if case .injection(let guideStartedAt) = activeGuide, telemetry.timestamp >= guideStartedAt,
           sample.reason == .matched, decision.state == .confirmed, !isLocationReducedAccuracy {
            finishConfirmedLocationGuide()
        }
        refreshDriftingLocation()
        guard previous != confirmation.state || previousLock != decision.protocolLock else { return }
        handleQualityTransition(
            from: previous,
            reason: decision.decisionReason,
            fields: sample.fields,
            decision: decision
        )
    }

    /// Remembers where the device really is, and completes a pending return to it.
    private func observeDeviceFix(_ telemetry: LiveLocationTelemetry, at now: Date) {
        guard !locationPermissionBlocked && telemetry.isUsableDeviceFix(at: now, maximumAge: 15)
            && telemetry.timestamp > (lastRealFixTimestamp ?? .distantPast) else { return }
        lastRealFixTimestamp = telemetry.timestamp
        let real = TargetLocation(latitude: telemetry.latitude, longitude: telemetry.longitude, altitude: telemetry.altitude)
        lastKnownRealLocation = real
        session?.setFallbackRealLocation(real)
        let moved = lastPersistedRealLocation.map {
            RouteGeometry.distanceMeters(lat1: $0.latitude, lon1: $0.longitude, lat2: real.latitude, lon2: real.longitude)
        }
        if (moved ?? .infinity) > 50 {
            lastPersistedRealLocation = real
            store.saveCachedRealLocation(real)
        }
        // Post-stop recovery check: wait until `locationd` delivers a fresh internal (non-accessory) fix.
        guard !snapshot.isRunning, !isStoppingSession,
              realLocationRecovery.accept(fixAt: telemetry.timestamp) else { return }
        iRelocTheme.hapticSuccess()
        var fields = diagnostics.finishRecoveryAttempt(.restored) ?? [:]
        fields["accuracy_m"] = telemetry.horizontalAccuracy
        recordDiagnostic("real_location_restored", fields)
        diagnostics.finishRecovery()
        if isRestoreRefreshGuideActive {
            endGuide(
                succeeded: true,
                message: self.strings.tr("pip.finish.restored.message"),
                headline: self.strings.tr("pip.finish.restored.headline")
            )
        }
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
        let state = confirmation.state
        setAccessoryLock(decision?.protocolLock ?? state.hasLock)
        switch state {
        case .pending:
            break
        case .degraded:
            diagnostics.startIncident(reason)
            var detail = fields
            detail["reason"] = reason
            recordDiagnostic("location_quality_degraded", detail)
        case .confirmed:
            confirmation.cancelExpiry()
            // A short quality dip belongs to the same lock and must not renew its limited attempts.
            if previous == .degraded { linkRecovery.cancelLockWatch() } else { linkRecovery.lockConfirmed() }
            if diagnostics.fixed && isAppInForeground { lossAlert.requestPermissionIfNeeded() }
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
            confirmation.cancelExpiry()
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
        switch confirmation.state {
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
        endGuide(
            succeeded: true,
            message: pendingLocation == nil
                ? self.strings.format("pip.finish.succeeded.message", selectedPlaceName)
                : self.strings.tr("map.live.confirmed.subtitle")
        )
    }

    public func launchOneTapLocationRefresh(skipAutoSettingsJump: Bool = false) {
        startLocationGuide(.explicit, skipAutoSettingsJump: skipAutoSettingsJump)
    }

    private func startLocationGuide(_ request: LocationRefreshRequest, skipAutoSettingsJump: Bool = false) {
        guard snapshot.isRunning, !isStoppingSession, !isLocationRefreshGuideActive,
              request.shouldStart(confirmation.filter.decision()) else { return }
        refreshGuideID = UUID()
        needsLocationServiceRefresh = false
        // Cancel background pulse/watchdog tasks immediately so they never stop CLLocationManager
        // and falsely trigger a 0xFFFC countdown before the user touches Location Services.
        linkRecovery.cancel()
        confirmation.clearReview()
        let countdown = effectiveRefreshCountdownSeconds
        let distant = isDistantFromRealLocation || isInspectedLocationDistant
        // Acquire a temporary OS background task (~25–30s) paired with PiP to bridge the
        // Location Services OFF window without playing any silent audio.
        keepAlive.beginTransientBackgroundBridge(reason: "iReloc.LocationRefresh")
        activeGuide = .injection(startedAt: Date())
        syncConfirmationUI()
        recordDiagnostic("refresh_started", ["countdown_s": countdown, "target_range": diagnosticTargetRange])
        // The stronger signal helps with or without PiP, so a guide that cannot start keeps it.
        session?.triggerFastBurst(seconds: max(60.0, Double(countdown) + 40.0))
        refreshPresenter.startLocationRefreshGuide(id: refreshGuideID, countdownSeconds: countdown, isDistant: distant)
        guard isLocationRefreshGuideActive else { return }
        guard !skipAutoSettingsJump else { return }
        // Wait briefly for PiP to enter smoothly before switching to Settings (prevents stutter).
        let commandID = sessionCommandID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self, refreshGuideID] in
            guard let self, self.refreshGuideID == refreshGuideID, self.isLocationRefreshGuideActive else { return }
            guard request.shouldStart(self.confirmation.filter.decision()) else {
                self.refreshPresenter.close()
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
        refreshPresenter.close()
    }

    /// The only exit for an active guide. The coordinator cancels the guide's work with it,
    /// and only a visible result may outlive that.
    private func endGuide(succeeded: Bool? = nil, message: String = "", headline: String? = nil) {
        guard let guide = activeGuide else { return }
        activeGuide = nil
        if case .injection = guide { keepAlive.endTransientBackgroundBridge() }
        if let succeeded {
            refreshPresenter.finishLocationRefresh(succeeded: succeeded, message: message, headline: headline)
        } else {
            refreshPresenter.teardown()
        }
    }

    private func handleRefreshGuideClosed(_ reason: RefreshGuideCoordinator.CloseReason) {
        guard let guide = activeGuide else { return }
        endGuide()
        switch guide {
        case .injection:
            confirmation.clearReview()
            if reason == .stopped { completedRefreshGuideID = refreshGuideID }
            guard snapshot.isRunning else { return }
            resumeSessionObservation()
            syncConfirmationUI()
        case .restore(let restoreGuideOrigin):
            guard !snapshot.isRunning else { return }
            // Continue an interrupted check, or fall back to one normal check
            // if a retry couldn't start PiP. An idle guide never starts a monitor.
            if restoreGuideOrigin == .verifying || (restoreGuideOrigin == .timedOut && reason == .failedToStart) {
                beginRealLocationRecovery()
            } else {
                cancelRealLocationRecovery()
                coreLocation.stop()
            }
        }
    }

    /// Actively monitors lock acquisition after the user re-enables Location Services inside the PiP guide.
    /// Wakes stalled 0xFFFA subscriptions after long 18–30s OFF windows, nudges CoreLocation, and allows
    /// an immediate in-place longer retry if distant cache still resisted the first toggle.
    private func schedulePostRefreshRecoveryWatchdog() {
        // Authorization and repeated subscription callbacks can describe the same reopening.
        guard !refreshPresenter.hasStarted(.recovery), !locationPermissionBlocked, !preciseLocationUnavailable else { return }
        refreshPresenter.run(.recovery) { [weak self] in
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

            await self.linkRecovery.waitForConfirmation(elapsed: 7, minimumWait: 5)
            guard !Task.isCancelled, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isStrictlyConfirmed { return }
            self.refreshPresenter.release(.recovery)
            self.requireLocationRefresh(reason: "post_refresh_timeout")
        }
    }

    /// Manually triggers a zero-click iAP2 soft-reconnect + fast NMEA burst without leaving iReloc,
    /// guarded against already-confirmed locks, active reconnects, pending pairs, and rapid taps.
    public func retryAutoLock(force: Bool = false) {
        guard snapshot.isRunning, !isStoppingSession, !locationPermissionBlocked, !preciseLocationUnavailable else { return }
        if let reason = confirmation.filter.decision().retryBlockedReason(
            reconnecting: linkRecovery.isReconnecting || !snapshot.authenticated,
            guideActive: isLocationRefreshGuideActive,
            inCooldown: !force && linkRecovery.isManualRetryCoolingDown, fixed: diagnostics.fixed
        ) {
            recordDiagnostic("manual_retry_blocked", ["retry_blocked_reason": reason])
            return
        }
        linkRecovery.noteManualRetry()
        recordDiagnostic("manual_retry", ["is_subscribed": !snapshot.activeSentences.isEmpty])
        confirmation.clearReview()
        needsLocationServiceRefresh = false
        session?.triggerFastBurst(seconds: 15.0)
        if snapshot.activeSentences.isEmpty {
            keepAlive.activateLocationSubscription(forceRestart: !keepAlive.isActivelyListening)
            keepAlive.nudgeLocationSubscription()
            linkRecovery.waitForSubscription()
        } else {
            linkRecovery.reconnectRequested()
            session?.requestLinkReconnect(reason: "manual_retry_soft_reconnect")
            keepAlive.nudgeLocationSubscription()
            scheduleLockWatchdog()
        }
        syncConfirmationUI()
    }

    private func startLocationRefreshCountdown() {
        refreshPresenter.cancel(.recovery)
        keepAlive.beginTransientBackgroundBridge(reason: "iReloc.LocationRefreshCountdown")
        let baseCountdown = effectiveRefreshCountdownSeconds
        let rawCountdown = refreshPresenter.retryCount > 0 ? max(baseCountdown, 25) : baseCountdown
        let countdownTotal = max(5, min(30, rawCountdown))
        recordDiagnostic("refresh_countdown_started", ["countdown_s": countdownTotal])
        refreshPresenter.startCountdown(
            from: countdownTotal,
            headline: strings.tr("pip.step2.headline"),
            subtitle: strings.tr("pip.step2.subtitle")
        ) { [weak self] in
            self?.promptToEnableServices(subtitleKey: "pip.step3.enable.subtitle")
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

    public func clearLogs() {
        diagnostics.clearHistory()
        logStore.clear()
    }

    // MARK: - Shortcuts (App Intents) & URL Scheme Helpers

    public var isMFiSignerReady: Bool {
        mfiSigner != nil
    }

    var sessionCommandID: UUID { sessionCommands.currentID }

    func ownsSessionCommand(_ id: UUID, restoring: Bool) -> Bool {
        guard sessionCommands.owns(id) else { return false }
        return restoring ? !snapshot.isRunning : session != nil && snapshot.isRunning
    }

    private func replaceSession(_ start: () -> Bool) async -> SessionCommandCoordinator.StartResult {
        await sessionCommands.replace(prepare: {
            if self.session != nil || self.snapshot.isRunning {
                self.detachSession(forSwitch: true)
            }
        }, start: start)
    }

    func startFixedLocationCommand(
        wgsLocation: TargetLocation, name: String?, subtitle: String? = nil, resolveAltitude: Bool = false
    ) async -> SessionCommandCoordinator.StartResult {
        guard !Task.isCancelled else { return .superseded }
        let coordinate = String(format: "%.5f, %.5f", wgsLocation.latitude, wgsLocation.longitude)
        let displayName = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? coordinate
        let displaySubtitle = (subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? coordinate

        if snapshot.isRunning && !isStoppingSession && !isRouteSessionActive && !isJoystickSessionActive {
            guard session != nil else { return .failed }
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

    func startSavedRouteCommand(
        routeID: String? = nil, routeName: String? = nil, speedOverrideMps: Double? = nil
    ) async -> SessionCommandCoordinator.StartResult {
        guard !Task.isCancelled else { return .superseded }
        guard let route = savedRouteForCommand(id: routeID, name: routeName) else { return .routeNotFound }
        return await startSavedRouteCommand(route: route, speedOverrideMps: speedOverrideMps)
    }

    private func favorite(for item: SavedItemReference) -> FavoriteLocation? {
        if let id = item.id { return UUID(uuidString: id).flatMap { uuid in favorites.first { $0.id == uuid } } }
        guard let name = item.name else { return favorites.first }
        return favorites.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            ?? favorites.first { $0.name.localizedCaseInsensitiveContains(name) }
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
            alertMessage = self.strings.tr("intent.error.route_not_found")
        case .failed:
            if alertMessage == nil { alertMessage = self.strings.tr("intent.error.session_start_failed") }
        case .started(let id):
            guard refresh != .disabled, ownsSessionCommand(id, restoring: false) else { return }
            let guideID = refreshGuideID
            await waitForShortcutAuthReady()
            guard ownsSessionCommand(id, restoring: false), refreshGuideID == guideID else { return }
            startLocationGuide(refresh)
        }
    }

    /// Handles `.gpx` and `.json` backup files (from Files, AirDrop or "Open in iReloc") and
    /// `ireloc://` commands. Both wait for the user's confirmation.
    public func handleIncomingURL(_ url: URL) {
        if url.isFileURL {
            enqueueIncomingFileConfirmation(from: url)
        } else if let command = ExternalCommand(url: url) {
            let resolvedLabel: String?
            switch command {
            case .route(let item, _, _):
                resolvedLabel = savedRouteForCommand(id: item.id, name: item.name)?.name
            case .favorite(let item, _):
                resolvedLabel = favorite(for: item)?.name
            case .start, .stop, .refresh:
                resolvedLabel = nil
            }
            chromeState.enqueue(.command(
                command,
                summary: command.summary(in: strings, resolvedLabel: resolvedLabel)
            ))
        }
    }

    private func perform(_ command: ExternalCommand) {
        // Only a valid replacement takes ownership, before its task gets a turn.
        switch command {
        case .stop(let refresh):
            incomingURLTask?.cancel()
            stopAndRestore()
            if refresh { launchOneTapRestoreRefresh() }
        case .refresh:
            if snapshot.isRunning {
                launchOneTapLocationRefresh()
            } else {
                launchOneTapRestoreRefresh()
            }
        case .start(let request, let name, _, let refresh):
            guard let location = request.location(defaultAltitude: inspectedLocation.altitude) else {
                alertMessage = strings.tr("intent.error.invalid_coordinate")
                return
            }
            replaceSession(refresh: refresh) {
                await $0.startFixedLocationCommand(
                    wgsLocation: location, name: name, resolveAltitude: request.needsAltitude
                )
            }
        case .route(let item, let speed, let refresh):
            guard let route = savedRouteForCommand(id: item.id, name: item.name) else {
                alertMessage = strings.tr("intent.error.route_not_found")
                return
            }
            replaceSession(refresh: refresh) {
                await $0.startSavedRouteCommand(route: route, speedOverrideMps: speed)
            }
        case .favorite(let item, let refresh):
            guard let favorite = favorite(for: item) else {
                if item.label != nil { alertMessage = strings.tr("places.search.empty") }
                return
            }
            let location = TargetLocation(
                latitude: favorite.latitude, longitude: favorite.longitude, altitude: favorite.altitude
            )
            replaceSession(refresh: refresh) {
                await $0.startFixedLocationCommand(
                    wgsLocation: location, name: favorite.name, subtitle: favorite.subtitle
                )
            }
        }
    }

    private func replaceSession(
        refresh: LocationRefreshRequest,
        start: @escaping @MainActor (iRelocViewModel) async -> SessionCommandCoordinator.StartResult
    ) {
        incomingURLTask?.cancel()
        incomingURLTask = sessionCommands.enqueueReplacement { [weak self] in
            guard let self else { return }
            let result = await start(self)
            await self.finishURLCommand(result, refresh: refresh)
        }
    }
}
