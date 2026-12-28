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
    #if DEBUG
    static let allowsDriftNudges = !ProcessInfo.processInfo.arguments.contains("-iRelocDisableDriftNudges")
    #else
    static let allowsDriftNudges = true
    #endif
    @Published var driftNudgesEnabled: Bool {
        didSet { store.driftNudgesEnabled = driftNudgesEnabled }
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
    private var driftObservation: LocationDriftObservation?
    private var sessionDriftNudgesEnabled = false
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
            && !snapshot.activeSentences.isEmpty && linkRecovery.acceptsLocationAcknowledgements && confirmation.isConfirmed
    }
    private var canUseSubscriptionACKs: Bool {
        !diagnostics.fixed || (snapshot.authenticated && linkRecovery.acceptsLocationAcknowledgements)
    }
    private var hasCurrentAcknowledgements: Bool {
        canUseSubscriptionACKs && session?.hasCurrentLocationAcknowledgements(for: snapshot) == true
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
        let notifier = lossNotifier ?? SystemLocationLossNotifier()
        self.lossAlert = LocationLossAlert(notifier: notifier)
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
        self.driftNudgesEnabled = Self.allowsDriftNudges && store.driftNudgesEnabled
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

        self.confirmation.onEvidenceExpired = { [weak self] event in
            self?.checkFixFreshness(at: event)
        }
        self.linkRecovery.status = { [weak self] event in
            self?.linkStatus(at: event) ?? LocationLinkRecovery.Status()
        }
        self.linkRecovery.onUpdate = { [weak self] update in
            self?.handleLinkRecoveryUpdate(update)
        }

        self.linkRecovery.onStallReport = { [weak self] report, event in
            self?.recordStallReport(report, at: event)
        }

        self.refreshPresenter.onGuideClosed = { [weak self] reason in
            self?.handleRefreshGuideClosed(reason)
        }

        // An injected listener can have a distinct callback context.
        let context = monitor.deliveryContext
        let keepAliveContext = self.keepAlive.deliveryContext
        // A network transition alone says nothing about a fixed position. Motion
        // retains its existing offline acquisition boost.
        networkPathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            let network = DiagnosticNetwork(path)
            context.updateNetwork(network)
            if keepAliveContext !== context { keepAliveContext.updateNetwork(network) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let event = LocationEventTime.now
                let wasSatisfied = self.lastNetworkSatisfied
                self.lastNetworkSatisfied = satisfied
                if let previous = self.diagnostics.updateNetwork(network) {
                    self.recordDiagnostic("network_changed", ["previous_network": previous.rawValue], at: event)
                }
                if wasSatisfied == true && !satisfied,
                   self.snapshot.isRunning,
                   !self.diagnostics.fixed,
                   !self.isAccessoryLocationConfirmed, !self.linkRecovery.stall.isRecovering,
                   !self.preciseLocationUnavailable, !self.shouldObserveMissingSubscription(at: event.monotonic),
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
            guard let self, self.diagnostics.fixed else { return false }
            self.checkFixFreshness(at: .now)
            return true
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
                guard let self else { return }
                self.sessions.enterBackground()
                self.confirmation.noteCadenceBreak()
                if self.snapshot.isRunning && self.diagnostics.fixed { self.checkFixFreshness(at: .now) }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.handleAppEnteredForeground()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.snapshot.isRunning else { return }
                self.keepAlive.applicationDidBecomeActive()
                if self.diagnostics.fixed { self.checkFixFreshness(at: .now, trigger: .foreground) }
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

    /// Immutable input to the map, diagnostics, alerts and guide for one decision.
    private struct LocationSnapshot {
        let time: LocationEventTime
        let decision: ConfirmationDecision
        let rawCallbackCount: Int?
        let presentation: FixedLocationPresentation?
        let recovery: LocationLossRecovery?
        let hasRecoveryResult: Bool
        let guideActive: Bool
    }

    private func recordDiagnostic(_ name: String, _ fields: [String: Any] = [:], isError: Bool = false,
                                  isDeviationTransition: Bool = false, at time: LocationEventTime? = nil,
                                  location: LocationSnapshot? = nil, measurement: LocationFixAssessment? = nil) {
        let instant = location?.time ?? time ?? .now
        let payload = diagnosticPayload(name, fields, at: instant, location: location, measurement: measurement)
        appendDiagnostic(name, payload, at: instant.wall, isError: isError, isDeviationTransition: isDeviationTransition)
    }

    private func diagnosticPayload(_ name: String, _ fields: [String: Any] = [:], at instant: LocationEventTime,
                                   location: LocationSnapshot?, measurement: LocationFixAssessment? = nil) -> [String: Any] {
        let now = instant.monotonic
        switch name {
        case "network_changed", "location_quality_degraded", "accessory_lock_lost", "refresh_required", "session_stop_requested",
             "location_quality_recovered", "manual_retry", "location_update_silent", "location_observation_advisory":
            logStore.insertHistory(diagnostics.captureHistory(now: now, wallTime: instant.wall))
        default: break
        }
        if diagnostics.fixed, name == "location_sample" {
            // observe() has already captured this reading and its delivery context.
            var payload = fields
            if fields["is_background"] == nil, let session {
                payload.merge(session.activityDiagnostics.fields(for: name, now: now, includeTiming: false)) { current, _ in current }
            }
            payload["event"] = name
            payload["display_state"] = location?.presentation?.detail.rawValue
            if location?.guideActive == true { payload["is_guide_active"] = true }
            return payload
        }
        let incomingBatch = name.hasPrefix("location_batch_")
        let loss = location.map { $0.recovery } ?? linkRecovery.loss
        let detail = LocationDiagnosticDetail.event(name, fixed: diagnostics.fixed,
                                                    hasRecoveryResult: location?.hasRecoveryResult == true)
        let includesMeasurement = diagnostics.fixed && measurement != nil
        var payload = diagnostics.context(now: now, incomingBatch: incomingBatch,
                                          detail: detail, includesMeasurement: includesMeasurement)
        if diagnostics.sessionID != nil {
            let withEvidence = ProtocolLogExport.evidenceEvents.contains(name)
            // A batch and its final sample share a single delegate-entry snapshot.
            if let session, incomingBatch, let received = fields["ack_count"] as? Int {
                let processed = session.acknowledgedPacketCount
                if processed != received { payload["ack_count_at_processing"] = processed }
            } else if includesMeasurement, let receipt = coreLocation.lastDelivery?.activity {
                // The sample may have been throttled. Keep the link as it was at delegate entry.
                payload.merge(receipt.communicationFields) { _, new in new }
            } else if let session, name != "location_sample" || fields["is_background"] == nil {
                let timing = withEvidence && detail != .action
                    && (detail != .lifecycle || name != "app_background")
                payload.merge(session.activityDiagnostics.fields(for: name, now: now, includeTiming: timing)) { _, new in new }
            }
            // Queued batches may already have arrived. All rows from this
            // decision share the count observed during main-actor processing.
            if let count = location?.rawCallbackCount, LocationActivityDiagnostics.callbackCheckpoints.contains(name) {
                payload["raw_callback_count"] = count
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
            if location == nil, diagnostics.fixed {
                if logFilter.protocolLock && (locationPermissionBlocked || preciseLocationUnavailable) {
                    logFilter.interrupt(kind: .authorizationOrClock)
                } else if name == "app_foreground" {
                    _ = logFilter.checkFreshness(at: instant)
                }
            }
            let state = location?.decision.state ?? logFilter.state
            payload["state"] = state.rawValue
            if detail != .action {
                payload["confirmed"] = state == .confirmed
                payload["has_lock"] = location?.decision.protocolLock ?? logFilter.protocolLock
            }
            if withEvidence {
                if name == "app_foreground" { diagnostics.enteredForeground(at: now) }
                let lifecycle = name == "app_background" || name == "app_foreground"
                if lifecycle { payload["listener_active"] = keepAlive.isActivelyListening }
                if lifecycle || name == "location_recovery_result" {
                    payload["is_subscribed"] = !snapshot.activeSentences.isEmpty
                    payload["has_ack"] = hasCurrentAcknowledgements
                }
                let decision = location?.decision ?? logFilter.decision(at: instant)
                let evidence = diagnostics.evidenceFields(
                    silenceLimit: locationSilenceLimit, now: now, decision: decision, detail: detail,
                    includesMeasurement: includesMeasurement, stallThreshold: linkRecovery.stall.silenceThreshold(for: decision)
                )
                payload.merge(evidence) { _, new in new }
                if diagnostics.fixed, detail == .full || detail == .transition {
                    payload.merge(confirmation.trend.accuracyFields) { _, new in new }
                    payload["drift_nudge_count"] = linkRecovery.driftNudges
                }
                if ProtocolLogExport.sessionSummaryEvents.contains(name) {
                    payload.merge(diagnostics.sessionSummary(at: now, listenerStartedAt: keepAlive.listenerStartedAt)) { _, new in new }
                }
                if let loss, name != "location_recovery_result" {
                    if detail == .action {
                        payload["since_loss_s"] = loss.fields(at: now)["since_loss_s"]
                    } else {
                        payload.merge(loss.fields(at: now)) { _, new in new }
                    }
                }
                let presentation = location.map { $0.presentation } ?? currentFixedPresentation(decision: decision, evidenceTime: now)
                if let presentation { payload["display_state"] = presentation.detail.rawValue }
            }
            let guideActive = location?.guideActive ?? isLocationRefreshGuideActive
            if detail == .full || detail == .recovery || guideActive { payload["is_guide_active"] = guideActive }
        }
        if let measurement { payload.merge(measurement.fields) { _, updated in updated } }
        payload.merge(fields) { _, updated in updated }
        payload["event"] = name
        return payload
    }

    private func appendDiagnostic(_ name: String, _ payload: [String: Any], at date: Date,
                                  isError: Bool = false, isDeviationTransition: Bool = false) {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            appendEvent(ProtocolEvent(timestamp: date, name: name, detail: "{}", isError: isError))
            return
        }
        var event = ProtocolEvent(timestamp: date, name: name, detail: String(decoding: data, as: UTF8.self), isError: isError)
        event.isDeviationTransition = isDeviationTransition
        appendEvent(event)
    }

    private var diagnosticTargetRange: String {
        targetRange(for: session?.currentComparisonLocation() ?? targetLocation).rawValue
    }

    private func endDiagnostics(reason: String, at event: LocationEventTime = .now) {
        guard diagnostics.sessionID != nil else { return }
        recordDiagnostic("session_ended", [
            "reason": reason, "confirmations": diagnostics.confirmations, "losses": diagnostics.losses
        ], isError: reason == "error", at: event)
        diagnostics.end(willRecover: reason != "error")
    }

    private func requireLocationRefresh(reason: String, at event: LocationEventTime) {
        guard snapshot.isRunning, !isStoppingSession, !locationPermissionBlocked,
              !preciseLocationUnavailable, !isStrictlyConfirmed else { return }
        guard !linkRecovery.stall.isRecovering, !needsLocationServiceRefresh || reason == "post_refresh_timeout" else { return }
        if diagnostics.fixed {
            confirmation.requestReview(reason)
            syncConfirmationUI(at: event)
        } else {
            needsLocationServiceRefresh = true
            presentLocationReview(reason: reason, observe: false, at: event)
        }
    }

    private func presentLocationReview(reason: String, observe: Bool, at event: LocationEventTime,
                                       location: LocationSnapshot? = nil) {
        diagnostics.startIncident(reason)
        recordDiagnostic(observe ? "location_observation_advisory" : "refresh_required",
                         ["reason": reason, "advice": observe ? "observe" : "check"], at: event, location: location)
        if reason == "post_refresh_timeout", isLocationRefreshGuideActive, !observe {
            linkRecovery.endServiceWait()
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
        let event = LocationEventTime.now
        let hasNewSnapshot = sessions.enterForeground()
        confirmation.noteCadenceBreak()
        if hasNewSnapshot { updateInjectionPhase() }
        coreLocation.flushLatestToUI()
        if snapshot.isRunning {
            checkFixFreshness(at: event, trigger: .foreground)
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
        let event = LocationEventTime.now
        if snapshot.isRunning { sessionCommands.invalidate() }
        finishDriftObservation(.insufficient, at: event)
        targetLocation = pending
        pendingLocation = nil
        confirmation.lockRange(snapshot.isRunning && diagnostics.fixed ? computeTargetRange(for: targetLocation) : nil)
        resetLocationObservation(.targetChanged, at: event)
        recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: targetLocation)
        persistRecoveryRecord()
        if snapshot.isRunning {
            recordDiagnostic("target_changed", ["target_range": diagnosticTargetRange, "reference_source": rangeReferenceSource], at: event)
            updateInjectionPhase()
            if isLocationRefreshGuideActive {
                refreshPresenter.close() // Closing the guide resumes observation for the new target.
            } else {
                resumeSessionObservation(at: event)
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
        let event = LocationEventTime.now
        linkRecovery.reset(at: event)
        confirmation.lockRange(isFixedMode ? computeTargetRange(for: targetLocation) : nil)
        resetLocationObservation(.restart(expectedInterval: fixedTarget ? config.intervalSeconds : 1, fixed: isFixedMode), at: event)
        if isLocationRefreshGuideActive { endGuide() }
        loggedReducedAccuracyForSession = false
        cancelRealLocationRecovery(.superseded)
        injectionPhase = .connecting

        sessionCommands.invalidate()
        let sessionID = UUID()
        diagnostics.start(sessionID, now: event.monotonic, fixed: isFixedMode,
                          reference: locationPermissionBlocked ? nil : coreLocation.latestRaw, at: event.wall)
        sessionDriftNudgesEnabled = isFixedMode && Self.allowsDriftNudges && driftNudgesEnabled
        syncConfirmationUI(at: event)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        recordDiagnostic("session_started", [
            "control_mode": mode == .probe ? "probe" : controlMode.rawValue,
            "target_range": diagnosticTargetRange,
            "reference_source": rangeReferenceSource,
            "micro_jitter": microJitterEnabled,
            "drift_nudges_enabled": sessionDriftNudgesEnabled,
            "os_version": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "app_version": AppUpdateChecker.currentAppVersion,
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        ], at: event)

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
        syncConfirmationUI(at: event)
        newSession.start(configuration: config, mfiSigner: mfiSigner)
    }

    private func handleSessionEvent(_ incoming: LocationSessionController.Event) {
        let event = LocationEventTime.now
        switch incoming {
        case .snapshot(let update):
            handleSessionSnapshot(update, at: event)
        case .authenticated:
            handleSessionAuthenticated(at: event)
        case .subscribed:
            handleLocationSubscribed(at: event)
        case .subscriptionEnded(let explicitStop):
            handleLocationStoppedBySystem(explicitStop: explicitStop, at: event)
        case .subscriptionRestarted:
            if !canReuseLocationListener && !linkRecovery.stall.isRecovering { keepAlive.refreshAfterLocationToggle() }
        case .reconnecting(let hadSubscription):
            linkRecovery.linkDropped()
            if hadSubscription { diagnostics.subscriptionStopped(now: event.monotonic) }
            interruptLocationObservation(reason: "reconnecting", at: event)
            keepAlive.beginTransientBackgroundBridge(reason: "iReloc.Reconnect")
        }
    }

    private func handleSessionSnapshot(_ update: LocationSessionController.SnapshotUpdate, at event: LocationEventTime) {
        guard update.snapshot.isRunning else {
            handleSessionFinished(error: update.snapshot.lastError, at: event)
            return
        }
        if update.stateChanged, !update.snapshot.activeSentences.isEmpty {
            // The request notification arrives separately and may cross the reconnect deadline.
            let receivedAt = event.monotonic
            let cadenceChanged = confirmation.setSubscriptionInterval(update.snapshot.minimumUpdateInterval)
            if update.gainedSubscription {
                finishDriftObservation(.insufficient, at: event)
                confirmation.subscriptionGained(at: event)
                diagnostics.resetWindow(now: receivedAt)
                let gap = diagnostics.subscriptionResumed(now: receivedAt)
                linkRecovery.subscriptionResumed(at: event)
                if linkRecovery.loss?.phase != .failed { needsLocationServiceRefresh = false }
                if let gap {
                    recordDiagnostic("subscription_resumed", [
                        "subscription_gap_s": gap, "listener_active": keepAlive.isActivelyListening
                    ], at: event)
                }
            }
            if cadenceChanged && linkRecovery.loss == nil { linkRecovery.cancelLockWatch() }
            if cadenceChanged || (diagnostics.fixed && update.gainedSubscription) {
                checkFixFreshness(at: event)
            }
        }
        // Only revisit an overdue delivery outage on ACK-only snapshots. The
        // second ACK may arrive after the foreground or subscription callback.
        if diagnostics.fixed, !update.stateChanged, !isStrictlyConfirmed,
           !snapshot.activeSentences.isEmpty, UIApplication.shared.applicationState == .active,
           let deadline = linkRecovery.automaticListenerDeadline(for: confirmation.filter.decision(at: event)),
           event.monotonic >= deadline {
            checkFixFreshness(at: event)
        } else if !update.stateChanged, let shown = telemetryStore.fixedPresentation, shown.trafficHealthy != true,
                  shown.trafficHealthy == false || shown.recoveryHint == .awaitingAck
                    || linkRecovery.stall.isBackingOff || linkRecovery.stall.exhausted {
            // The second ACK can change the notice or reveal a hidden action.
            let decision = confirmation.filter.decision(at: event)
            if currentFixedPresentation(decision: decision, evidenceTime: event.monotonic) != shown {
                syncConfirmationUI(at: event, decision: decision)
            }
        }
        if update.isPublished {
            if update.lostSubscription, diagnostics.fixed {
                beginSubscriptionGap(at: event)
            } else {
                updateInjectionPhase()
                if update.stateChanged { syncConfirmationUI(at: event) }
            }
        }
    }

    /// The session reached its duration or failed. An explicit stop goes through `detachSession`.
    private func handleSessionFinished(error: String?, at event: LocationEventTime) {
        finishDriftObservation(.insufficient, at: event)
        linkRecovery.reset(at: event)
        endDiagnostics(reason: error == nil ? "completed" : "error", at: event)
        sessions.finish()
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
        resetLocationObservation(.restart(), at: event)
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
        let event = LocationEventTime.now
        let reason = forSwitch ? "switch" : "user_stop"
        recordDiagnostic("session_stop_requested", ["reason": reason], at: event)
        finishDriftObservation(.insufficient, at: event)
        linkRecovery.reset(at: event)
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
            endDiagnostics(reason: reason, at: event)
        }
        keepAlive.stop()
        coreLocation.setExternalFeedActive(false)
        snapshot.isRunning = false
        snapshot.activeSentences = []
        resetLocationObservation(.restart(), at: event)
        injectionPhase = .idle
        syncConfirmationUI(at: event)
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
    private func handleAccuracyChange(reduced: Bool, at event: LocationEventTime = .now) {
        guard isLocationReducedAccuracy != reduced else { return }
        isLocationReducedAccuracy = reduced
        guard snapshot.isRunning, diagnostics.fixed, !locationPermissionBlocked else { return }
        linkRecovery.cancelSubscriptionWait()
        refreshPresenter.cancel(.recovery)
        if !reduced { session?.resetLocationAcknowledgements() }
        interruptLocationObservation(reason: reduced ? "accuracy_reduced" : "accuracy_restored", at: event)
        guard !reduced else { return }
        noteServicesRestored(at: event)
        if isLocationRefreshGuideActive && refreshPresenter.sawServicesDisabled {
            schedulePostRefreshRecoveryWatchdog(at: event)
        } else {
            resumeSessionObservation(at: event)
        }
    }

    private func noteServicesRestored(at event: LocationEventTime) {
        diagnostics.servicesRestored(now: event.monotonic)
        guard diagnostics.fixed, !preciseLocationUnavailable else { return }
        linkRecovery.servicesRestored(at: event)
        scheduleEvidenceExpiry(at: event, decision: confirmation.filter.decision(at: event))
    }

    private func handleLocationAuthorizationChange(_ status: CLAuthorizationStatus) {
        let event = LocationEventTime.now
        let previous = locationAuthorizationStatus
        guard status != previous else { return }
        let regainedAccess = (locationPermissionBlocked || previous == .notDetermined)
            && (status == .authorizedAlways || status == .authorizedWhenInUse)
        locationAuthorizationStatus = status
        if locationPermissionBlocked || regainedAccess {
            isLocationReducedAccuracy = coreLocation.isReducedAccuracy
        } else {
            handleAccuracyChange(reduced: coreLocation.isReducedAccuracy, at: event)
        }
        // A subscription can end before permission changes, including before the first lock.
        recordDiagnostic("authorization_changed", [
            "previous_auth": previous.diagnosticName, "auth": status.diagnosticName
        ], at: event)

        if snapshot.isRunning {
            if locationPermissionBlocked {
                linkRecovery.cancelSubscriptionWait()
                interruptLocationObservation(reason: "authorization_lost", at: event)
            } else if regainedAccess {
                session?.resetLocationAcknowledgements()
                resetLocationObservation(.interrupted("authorization_regained"), at: event)
                noteServicesRestored(at: event)
                resumeSessionObservation(at: event)
            }
            guard isLocationRefreshGuideActive else { return }
            if locationPermissionBlocked {
                refreshPresenter.cancel(.stopDebounce)
                if !refreshPresenter.hasStarted(.countdown) {
                    refreshPresenter.sawServicesDisabled = true
                    startLocationRefreshCountdown(at: event)
                }
            } else if refreshPresenter.sawServicesDisabled && regainedAccess {
                refreshPresenter.cancel(.countdown)
                self.refreshPresenter.updateLocationRefresh(
                    step: 3,
                    headline: self.strings.tr("pip.step3.reopened.headline"),
                    subtitle: self.strings.tr("pip.step3.reopened.subtitle")
                )
                session?.triggerFastBurst(seconds: 25.0)
                schedulePostRefreshRecoveryWatchdog(at: event)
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

    private func linkStatus(at event: LocationEventTime) -> LocationLinkRecovery.Status {
        LocationLinkRecovery.Status(
            isRunning: snapshot.isRunning,
            isSubscribed: !snapshot.activeSentences.isEmpty,
            isConfirmed: isStrictlyConfirmed,
            isGuideActive: isLocationRefreshGuideActive,
            isPreciseLocationUnavailable: preciseLocationUnavailable,
            isStillMatching: shouldObserveMissingSubscription(at: event.monotonic),
            hasLeftTarget: diagnostics.hasLeftTarget(silenceLimit: locationSilenceLimit, now: event.monotonic)
        )
    }

    private func handleLinkRecoveryUpdate(_ update: LocationLinkRecovery.Update) {
        // Cancellation belongs to the outgoing window. Its owner performs the reset.
        if update.settlement?.outcome == .cancelled {
            applyRecoveryUpdate(update, location: nil)
            return
        }
        // A lock timeout and the delivery deadline can wake in either order.
        if case .review = update.step, diagnostics.fixed, update.settlement == nil {
            tryRecoverStalledLocation(.watchdog, at: update.time)
        }
        let location = syncConfirmationUI(at: update.time, recovery: update)
        applyRecoveryUpdate(update, location: location)
    }

    private func recordStallReport(_ report: LocationStallRecovery.Report, at event: LocationEventTime,
                                   location: LocationSnapshot? = nil) {
        var fields = diagnostics.stallFields(report, now: event.monotonic)
        fields["listener_active"] = keepAlive.isActivelyListening
        fields["background_session_status"] = keepAlive.backgroundStatus?.rawValue
        recordDiagnostic("location_stall_recovery", fields, at: event, location: location)
    }

    private func applyRecoveryUpdate(_ update: LocationLinkRecovery.Update, location: LocationSnapshot?) {
        if let result = update.settlement {
            recordDiagnostic("location_recovery_result", result.fields(at: update.time.monotonic),
                             at: update.time, location: location)
        }
        if let report = update.stallReport {
            recordStallReport(report, at: update.time, location: location)
            continueAfterDelivery(report, at: update.time)
        }
        guard let step = update.step else { return }
        switch step {
        case .wakeSubscription(let attempt):
            guard !linkRecovery.stall.isRecovering else { return }
            let isNudge = attempt < 3 || UIApplication.shared.applicationState != .active
            var restart: LocationStallRecovery.Request?
            if !isNudge && diagnostics.fixed && !linkRecovery.stall.isIdle {
                // Only cold starts and motion sessions use an untracked pulse.
                restart = linkRecovery.requestSubscriptionRestart(at: update.time)
                guard restart != nil else { return }
            }
            appendEvent(ProtocolEvent(
                name: "auto_subscription_pulse",
                detail: "{\"event\":\"auto_subscription_pulse\",\"attempt\":\(attempt),\"mode\":\"\(isNudge ? "nudge" : "pulse")\"}"
            ))
            if isNudge {
                nudgeForRecovery()
            } else if let restart {
                restartLocationListener(restart, at: update.time)
            } else {
                keepAlive.pulseLocationSubscription()
            }
        case .reconnect:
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
            resumeSessionObservation(at: update.time)
        case .boostLock, .retryLock:
            if diagnostics.fixed {
                let decision = location?.decision ?? confirmation.filter.decision(at: update.time)
                guard !linkRecovery.stall.isRecovering, !decision.isWaitingForEvidence,
                      !isStrictlyConfirmed, !shouldObservePosition(decision, at: update.time.monotonic) else { return }
                if linkRecovery.defersLockNudge(decision, at: update.time,
                                                healthy: hasRecentLocationTraffic(at: update.time)) {
                    checkFixFreshness(at: update.time)
                    return
                }
            }
            if step == .boostLock { recordDiagnostic("auto_lock_nudge", at: update.time, location: location) }
            session?.triggerFastBurst(seconds: step == .boostLock ? 12.0 : 10.0)
            nudgeForRecovery()
        case .reconnectLock:
            recordDiagnostic("auto_lock_reconnect", at: update.time, location: location)
            session?.triggerFastBurst(seconds: 15.0)
            session?.requestLinkReconnect(reason: "lock_recovery")
            if !linkRecovery.stall.isRecovering { nudgeForRecovery() }
        case .review(let reason):
            if !diagnostics.fixed { requireLocationRefresh(reason: reason, at: update.time) }
        }
    }

    private func continueAfterDelivery(_ report: LocationStallRecovery.Report, at event: LocationEventTime) {
        guard !isStrictlyConfirmed else { return }
        if isLocationRefreshGuideActive {
            // The listener may have started before the user opened the guide.
            guard isVerifyingRefresh, let deadline = report.verificationDeadline else { return }
            continueGuideVerification(until: deadline)
            return
        }
        guard linkRecovery.loss == nil else { return }
        if snapshot.activeSentences.isEmpty {
            resumeSessionObservation(at: event)
        } else if report.reason == .sampleReceived {
            linkRecovery.watchLock(includeNudges: false, at: event)
        }
    }

    /// An authenticated link can still be waiting for the first location request.
    private func resumeSessionObservation(at event: LocationEventTime) {
        guard snapshot.isRunning, snapshot.authenticated, !isStrictlyConfirmed,
              !locationPermissionBlocked, !preciseLocationUnavailable, !isLocationRefreshGuideActive else { return }
        if snapshot.activeSentences.isEmpty {
            if diagnostics.fixed && linkRecovery.isReconnecting { return }
            handleSessionAuthenticated(resuming: true, at: event)
        } else {
            scheduleLockWatchdog(at: event)
        }
    }

    private func handleSessionAuthenticated(resuming: Bool = false, at event: LocationEventTime) {
        guard snapshot.isRunning else { return }
        // Route LiveCoreLocationMonitor through BackgroundKeepAlive's single CLLocationManager
        // to avoid running two simultaneous navigation-grade CoreLocation consumers.
        coreLocation.setExternalFeedActive(true)
        // A target change or repeated authentication can re-enter this path.
        // The current link already owns the 8 s wait, including any listener pulse.
        if diagnostics.fixed && snapshot.activeSentences.isEmpty && linkRecovery.isWaitingForSubscription { return }
        let listening = keepAlive.isActivelyListening
        let activation = linkRecovery.listenerActivation(fixed: diagnostics.fixed, listening: listening, resuming: resuming)
        if activation != .skip && !(listening && shouldObserveMissingSubscription(at: event.monotonic)) {
            keepAlive.activateLocationSubscription(forceRestart: activation == .forceRestart, shouldNudge: recoveryNudgeGuard())
        }
        // Once authenticated, a missing subscription belongs to the bounded
        // subscription wait. It must not block manual retry as an ongoing reconnect.
        linkRecovery.linkRestored()
        updateInjectionPhase()
        syncConfirmationUI(at: event)
        guard !locationPermissionBlocked, !preciseLocationUnavailable, !isLocationRefreshGuideActive else { return }

        linkRecovery.waitForSubscription(at: event)
    }

    private func shouldObserveMissingSubscription(at now: TimeInterval) -> Bool {
        snapshot.activeSentences.isEmpty && !preciseLocationUnavailable
            && diagnostics.matchingWhileUnsubscribed(silenceLimit: locationSilenceLimit, now: now)
    }

    private func shouldObservePosition(_ decision: ConfirmationDecision, at now: TimeInterval) -> Bool {
        !snapshot.activeSentences.isEmpty && diagnostics.shouldObservePosition(decision, recovery: linkRecovery.loss, now: now)
    }

    private func shouldDeferRecovery(_ decision: ConfirmationDecision, at event: LocationEventTime) -> Bool {
        decision.isWaitingForEvidence || shouldObservePosition(decision, at: event.monotonic)
            || shouldObserveMissingSubscription(at: event.monotonic)
    }

    private func nudgeForRecovery() {
        keepAlive.nudgeLocationSubscription(shouldApply: recoveryNudgeGuard(), onApplied: nil)
    }

    // Background activation and direct retries share the same delayed accuracy request.
    private func recoveryNudgeGuard() -> (@MainActor @Sendable () -> Bool)? {
        guard diagnostics.fixed else { return nil }
        let missingSubscription = snapshot.activeSentences.isEmpty
        let guide = isLocationRefreshGuideActive
        return { [weak self] in
            guard let self, self.snapshot.isRunning, !self.isStoppingSession, !self.isStrictlyConfirmed,
                  self.hasPreciseListenerAuthorization, self.isLocationRefreshGuideActive == guide,
                  self.snapshot.activeSentences.isEmpty == missingSubscription else { return false }
            let event = LocationEventTime.now
            let decision = self.confirmation.filter.decision(at: event)
            return !self.shouldDeferRecovery(decision, at: event)
        }
    }

    private var canReuseLocationListener: Bool {
        snapshot.authenticated && !snapshot.activeSentences.isEmpty && !locationPermissionBlocked
            && diagnostics.canReuseListener(listening: keepAlive.isActivelyListening,
                                            guideActive: isLocationRefreshGuideActive)
    }

    private func handleLocationSubscribed(at event: LocationEventTime) {
        guard !snapshot.activeSentences.isEmpty else { return }
        linkRecovery.cancelSubscriptionWait()
        refreshPresenter.cancel(.stopDebounce)
        updateInjectionPhase()
        syncConfirmationUI(at: event)

        if isLocationRefreshGuideActive {
            if refreshPresenter.sawServicesDisabled && !locationPermissionBlocked {
                refreshPresenter.cancel(.countdown)
                self.refreshPresenter.updateLocationRefresh(
                    step: 3,
                    headline: self.strings.tr("pip.step3.subscribed.headline"),
                    subtitle: self.strings.tr("pip.step3.subscribed.subtitle")
                )
                session?.triggerFastBurst(seconds: 25.0)
                schedulePostRefreshRecoveryWatchdog(at: event)
            }
            return
        }
        scheduleLockWatchdog(at: event)
    }

    // Start the new window at the empty snapshot. A later stop notification
    // must not erase a measurement already received during the same gap.
    private func beginSubscriptionGap(explicitStop: Bool = true, at event: LocationEventTime) {
        guard diagnostics.subscriptionStopped(now: event.monotonic) || !diagnostics.fixed else { return }
        let reason = explicitStop ? "subscription_stopped" : "subscription_withdrawn"
        interruptLocationObservation(reason: diagnostics.fixed ? "no_subscription" : reason, at: event)
    }

    private func handleLocationStoppedBySystem(explicitStop: Bool, at event: LocationEventTime) {
        beginSubscriptionGap(explicitStop: explicitStop, at: event)

        // Debounce 0xFFFC by 0.9s during PiP refresh so transient app-switch hiccups never falsely
        // start the countdown before the user actually toggles Location Services off.
        if explicitStop && isLocationRefreshGuideActive && !refreshPresenter.sawServicesDisabled {
            refreshPresenter.run(.stopDebounce) { [weak self] in
                let deadline = event.monotonic + LocationSessionDiagnostics.stopDebounce
                guard let wake = await LocationEventTime.wait(until: deadline), !Task.isCancelled,
                      let self,
                      self.isLocationRefreshGuideActive,
                      !self.refreshPresenter.sawServicesDisabled,
                      self.snapshot.isRunning,
                      self.snapshot.activeSentences.isEmpty else { return }
                self.refreshPresenter.sawServicesDisabled = true
                self.startLocationRefreshCountdown(at: wake)
            }
            return
        }

        if !isLocationRefreshGuideActive && !locationPermissionBlocked && snapshot.isRunning {
            linkRecovery.recoverFromUnexpectedStop(at: event)
        }
    }

    /// ACK readiness is permanent within a generation. A listener restart also
    /// requires current traffic in both directions.
    private func hasRecentLocationTraffic(at event: LocationEventTime) -> Bool {
        locationTrafficDeadline(at: event.monotonic) != nil
    }

    private func locationTrafficDeadline(at now: TimeInterval) -> TimeInterval? {
        guard snapshot.authenticated, !snapshot.activeSentences.isEmpty, canUseSubscriptionACKs,
              let session else { return nil }
        return session.locationAcknowledgementStatus(for: snapshot).trafficDeadline(
            lastSendAt: session.activityDiagnostics.lastSendAt, at: now, within: confirmation.filter.awaitingUpdateThreshold
        )
    }

    private var listenerRetryLimited: Bool {
        linkRecovery.loss == nil && (linkRecovery.stall.exhausted || linkRecovery.stall.isBackingOff)
    }

    private var canRestartLocationListener: Bool {
        isAppInForeground && UIApplication.shared.applicationState == .active
    }

    // A service window may expire in Settings. Keep the review pending while
    // traffic is healthy and a listener restart must wait for the foreground.
    private func shouldDeferServiceReview(at event: LocationEventTime) -> Bool {
        linkRecovery.stall.awaitingServiceFix && !canRestartLocationListener && hasRecentLocationTraffic(at: event)
    }

    private var hasPreciseListenerAuthorization: Bool {
        !locationPermissionBlocked && !preciseLocationUnavailable && keepAlive.accuracyAuthorization == .fullAccuracy
            && (keepAlive.authorizationStatus == .authorizedAlways || keepAlive.authorizationStatus == .authorizedWhenInUse)
    }

    @discardableResult
    private func tryRecoverStalledLocation(_ trigger: LocationStallRecovery.Trigger, at event: LocationEventTime) -> Bool {
        guard snapshot.isRunning, !isStoppingSession, diagnostics.fixed,
              hasPreciseListenerAuthorization else { return false }
        let decision = confirmation.filter.decision(at: event)
        guard !shouldObservePosition(decision, at: event.monotonic),
              linkRecovery.stall.isDue(decision, at: event.monotonic, manual: trigger == .manual) else { return false }
        guard let request = linkRecovery.requestStallRecovery(trigger, at: event,
                                                              active: canRestartLocationListener,
                                                              healthy: hasRecentLocationTraffic(at: event)) else { return false }
        // A failed listener start can complete synchronously and enter backoff.
        if trigger == .manual { recordDiagnostic("manual_retry", ["is_subscribed": true], at: event) }
        restartLocationListener(request, at: event)
        return true
    }

    private func restartLocationListener(_ request: LocationStallRecovery.Request, at event: LocationEventTime) {
        // The applied listener now owns the next deadline, even if the original
        // guide task is still waiting to run on the main actor.
        if isLocationRefreshGuideActive { refreshPresenter.cancel(.recovery) }
        confirmation.clearReview()
        needsLocationServiceRefresh = false
        if request.trigger == .subscription { syncConfirmationUI(at: event) }
        keepAlive.pulseLocationSubscription { [weak self] started in
            guard let self, self.linkRecovery.stall.isPending(request) else { return }
            let applied = LocationEventTime.now
            self.rebaseLocationTimeIfNeeded(at: applied)
            guard self.linkRecovery.stall.isPending(request) else { return }
            guard self.hasPreciseListenerAuthorization else {
                self.linkRecovery.settleStall(at: applied, cancelling: true)
                self.syncConfirmationUI(at: applied)
                return
            }
            if started {
                self.confirmation.restartWindow(at: applied.wall)
                self.confirmation.noteCadenceBreak()
                self.diagnostics.listenerRestarted()
            }
            self.linkRecovery.completeStallRestart(request, started: started, at: applied)
            if !started { self.requestStallReview() }
            self.checkFixFreshness(at: applied)
        }
    }

    private var isVerifyingRefresh: Bool {
        isLocationRefreshGuideActive && refreshPresenter.sawServicesDisabled && !refreshPresenter.hasStarted(.countdown)
    }

    private func requestStallReview() {
        if isVerifyingRefresh {
            confirmation.requestReview("post_refresh_timeout")
        } else if !isLocationRefreshGuideActive && linkRecovery.loss == nil {
            confirmation.requestReview("recovery_timeout")
        }
    }

    private func scheduleLockWatchdog(at event: LocationEventTime) {
        guard snapshot.isRunning, !locationPermissionBlocked, !preciseLocationUnavailable,
              !snapshot.activeSentences.isEmpty, !isStrictlyConfirmed,
              !isLocationRefreshGuideActive else { return }
        linkRecovery.watchLock(at: event)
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

    private func resetLocationObservation(_ reset: ObservationReset, at event: LocationEventTime) {
        let now = event.wall
        finishDriftObservation(.insufficient, at: event)
        let softReconnect: Bool
        switch reset {
        case .interrupted(let reason): softReconnect = Self.interruptionKind(for: reason) == .softReconnect
        case .restart, .targetChanged: softReconnect = false
        }
        let preserveDelivery: Bool
        if case .targetChanged = reset {
            linkRecovery.allowReconnect(at: event)
            preserveDelivery = diagnostics.fixed
        } else {
            linkRecovery.observationInterrupted(softReconnect: softReconnect, at: event)
            preserveDelivery = diagnostics.fixed && softReconnect
        }
        if !softReconnect {
            if !preserveDelivery || !linkRecovery.stall.isRecovering {
                keepAlive.cancelPendingLocationOperation()
            }
            lossAlert.resolve()
        }
        if linkRecovery.loss?.phase != .failed && !(softReconnect && isLocationRefreshGuideActive) {
            needsLocationServiceRefresh = false
        }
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
            let hadLock = confirmation.filter.protocolLock
            confirmation.reset(.interrupted(kind), now: now)
            // Stamp the window that lost confirmation before clearing its last fix.
            if hadLock { recordLockLoss(reason: reason, at: event) }
            targetLock = confirmation.filter.protocolLock
            discardReference = kind == .authorizationOrClock
        case .targetChanged:
            confirmation.reset(.targetChanged, now: now)
        }
        if snapshot.isRunning {
            if case .targetChanged = reset {
                diagnostics.targetChanged(now: event.monotonic)
            } else {
                diagnostics.resetWindow(discardReference: discardReference, now: event.monotonic)
            }
        }
        setAccessoryLock(targetLock)
        if case .targetChanged = reset {
            // Retire the previous ACK generation before publishing the new target.
            session?.notifyLocationUpdated(resetKalman: false, burstSeconds: 12.0)
        }
        if preserveDelivery && linkRecovery.settleStall(at: event) == .noSample {
            requestStallReview()
        }
        let location = syncConfirmationUI(at: event)
        if preserveDelivery { scheduleEvidenceExpiry(at: event, decision: location.decision) }
    }

    /// The session paces its stream by the lock, so both change together.
    private func setAccessoryLock(_ locked: Bool) {
        guard isAccessoryLocationConfirmed != locked else { return }
        isAccessoryLocationConfirmed = locked
        session?.markCoreLocationConfirmed(locked)
    }

    private func interruptLocationObservation(reason: String, at event: LocationEventTime) {
        resetLocationObservation(.interrupted(reason), at: event)
        updateInjectionPhase()
    }

    /// Compare the device clock with our own baselines, never with a lone future fix.
    /// Rebase the active and restoration windows together after a backwards clock change.
    private func rebaseLocationTimeIfNeeded(at event: LocationEventTime) {
        let now = event.wall
        guard confirmation.clockMovedBack(at: now)
            || (lastRealFixTimestamp ?? .distantPast) > now
            || realLocationRecovery.isAhead(of: now) else { return }
        lastRealFixTimestamp = nil
        if isLocationRefreshGuideActive { activeGuide = .injection(startedAt: now) }
        realLocationRecovery.clockMovedBack(to: now)
        if snapshot.isRunning {
            interruptLocationObservation(reason: "clock_changed", at: event)
            // A deferred subscription wake has already finished. Re-arm the missing
            // subscription path instead of waiting for a fix watchdog that requires it.
            if diagnostics.fixed && snapshot.activeSentences.isEmpty && !linkRecovery.isReconnecting {
                resumeSessionObservation(at: event)
            } else {
                scheduleLockWatchdog(at: event)
            }
        } else {
            confirmation.restartWindow(at: now)
        }
    }

    private func restoringUpdates(at now: TimeInterval) -> Bool {
        linkRecovery.prioritizesListenerRecovery(
            guideActive: isLocationRefreshGuideActive, retryBlocked: listenerRetryLimited && locationTrafficDeadline(at: now) != nil
        )
    }

    private func currentFixedPresentation(decision: ConfirmationDecision, evidenceTime: TimeInterval,
                                          trafficHealthy: Bool? = nil) -> FixedLocationPresentation? {
        guard snapshot.isRunning, !isStoppingSession, diagnostics.fixed, snapshot.mode == .send else { return nil }
        let healthy = trafficHealthy ?? (locationTrafficDeadline(at: evidenceTime) != nil)
        let retryBlocked = listenerRetryLimited && healthy
        let restoring = linkRecovery.prioritizesListenerRecovery(guideActive: isLocationRefreshGuideActive,
                                                               retryBlocked: retryBlocked)
        return diagnostics.fixedPresentation(
            decision: decision,
            permissionBlocked: locationPermissionBlocked,
            reducedAccuracy: preciseLocationUnavailable,
            authenticated: snapshot.authenticated,
            subscribed: !snapshot.activeSentences.isEmpty,
            acknowledged: linkRecovery.loss?.phase != .failed || hasCurrentAcknowledgements,
            reconnecting: linkRecovery.isReconnecting,
            silenceLimit: locationSilenceLimit,
            refreshRequested: needsLocationServiceRefresh || (linkRecovery.stall.isBackingOff && !snapshot.activeSentences.isEmpty),
            guideActive: isLocationRefreshGuideActive,
            recovery: linkRecovery.loss,
            recoveringUpdates: restoring && !shouldObservePosition(decision, at: evidenceTime),
            stallRetryBlocked: retryBlocked,
            trafficHealthy: healthy,
            now: evidenceTime
        )
    }

    /// Settle the prompt before building the snapshot. Present the review only after publishing it.
    private func prepareLocationReview(
        for decision: ConfirmationDecision, recovery: LocationLinkRecovery.Update?, at event: LocationEventTime
    ) -> (reason: String, observe: Bool, resumeSubscriptionWait: Bool)? {
        guard !locationPermissionBlocked, !preciseLocationUnavailable else { return nil }
        let restoring = restoringUpdates(at: event.monotonic)
        // Only an established target without a loss can retire the review.
        // A temporary reading defers it until the evidence expires or changes.
        let observingPosition = !isLocationRefreshGuideActive && shouldObservePosition(decision, at: event.monotonic)
        let passive = observingPosition && decision.hasConfirmedTarget && linkRecovery.loss == nil
        if recovery?.startedLoss == true || restoring || passive {
            confirmation.clearReview()
            if needsLocationServiceRefresh { needsLocationServiceRefresh = false }
        }
        if case .review(let reason) = recovery?.step, !needsLocationServiceRefresh, !restoring, !passive {
            confirmation.requestReview(isLocationRefreshGuideActive ? "post_refresh_timeout" : reason)
        }

        let stillMatching = !isLocationRefreshGuideActive && shouldObserveMissingSubscription(at: event.monotonic)
        let notice = diagnostics.notice(silenceLimit: locationSilenceLimit, now: event.monotonic, decision: decision)
        if stillMatching && needsLocationServiceRefresh { confirmation.requestReview("subscription_timeout") }
        let observe = observingPosition || stillMatching || notice?.isQualityWarning == true
        let wasObservingSubscription = confirmation.isObservingSubscription

        var reason: String?
        if !shouldDeferServiceReview(at: event) {
            reason = confirmation.takeReview(decision, promptVisible: needsLocationServiceRefresh,
                                             observingQuality: observe)
        }
        if decision.state == .confirmed || decision.isWaitingForEvidence {
            if needsLocationServiceRefresh { needsLocationServiceRefresh = false }
            return nil
        }
        guard let reason else { return nil }
        needsLocationServiceRefresh = !observe
        let resumeWait = wasObservingSubscription && !observe && snapshot.authenticated && snapshot.activeSentences.isEmpty
            && !isLocationRefreshGuideActive && !linkRecovery.isReconnecting && linkRecovery.canReconnect(at: event)
        return (reason, observe, resumeWait)
    }

    @discardableResult
    private func syncConfirmationUI(at event: LocationEventTime, decision supplied: ConfirmationDecision? = nil,
                                    recovery: LocationLinkRecovery.Update? = nil) -> LocationSnapshot {
        let decision = supplied ?? confirmation.filter.decision(at: event)
        let fixed = snapshot.isRunning && !isStoppingSession && diagnostics.fixed
        let review = fixed ? prepareLocationReview(for: decision, recovery: recovery, at: event) : nil

        // Use the same traffic cutoff for the label and its expiry. A new ACK
        // can arrive on the session queue while this decision is being published.
        let trafficDeadline = fixed && decision.state != .confirmed ? locationTrafficDeadline(at: event.monotonic) : nil
        let location = LocationSnapshot(
            time: event, decision: decision,
            rawCallbackCount: fixed ? session?.activityDiagnostics.receivedCallbackCount : nil,
            presentation: currentFixedPresentation(decision: decision, evidenceTime: event.monotonic,
                                                   trafficHealthy: trafficDeadline != nil),
            recovery: recovery?.settlement?.recovery ?? linkRecovery.loss,
            hasRecoveryResult: recovery?.settlement != nil, guideActive: isLocationRefreshGuideActive
        )
        telemetryStore.fixedPresentation = location.presentation
        let expiringRetry = location.presentation?.action == .manualRefresh && listenerRetryLimited
        if let deadline = trafficDeadline, location.presentation?.trafficHealthy == true || expiringRetry {
            confirmation.scheduleExpiry(health: deadline - event.monotonic, evidence: nil, decision: nil, at: event)
        }
        telemetryStore.measuredSummary = fixed
            ? diagnostics.measuredSummary(decision: decision, accuracyDegrading: confirmation.trend.degrading) : nil
        if let review {
            presentLocationReview(reason: review.reason, observe: review.observe, at: event, location: location)
            if review.resumeSubscriptionWait { linkRecovery.waitForSubscription(at: event) }
        }
        updateLossAlert(for: location)
        return location
    }

    private func updateLossAlert(for location: LocationSnapshot) {
        switch location.presentation?.detail.status {
        case nil, .confirmed:
            lossAlert.resolve()
        case .deviated where !location.guideActive:
            guard lossAlert.shouldReportLoss(inForeground: isAppInForeground, at: location.time.monotonic) else { return }
            notifyLocationIssue(lossAlert, name: "location_loss_notified",
                                title: "map.fixed.sustained_deviation.title", body: "notification.location_lost.body",
                                location: location)
        default:
            break
        }
    }

    /// Notification delivery can finish after another fix has changed the evidence.
    private func notifyLocationIssue(_ alert: LocationLossAlert, name: String, title: String, body: String,
                                     location: LocationSnapshot) {
        let evidence = diagnosticPayload(name, at: location.time, location: location)
        alert.locationLost(inForeground: isAppInForeground, title: strings.tr(title), body: strings.tr(body),
                           at: location.time.monotonic) { [weak self] outcome in
            var payload = evidence
            payload["notification_outcome"] = outcome.rawValue
            self?.appendDiagnostic(name, payload, at: location.time.wall)
        }
    }

    /// Compare the next two readings after reapplying the accuracy request.
    private func refreshDriftingLocation(_ fix: LocationFixAssessment, location: LocationSnapshot) {
        guard sessionDriftNudgesEnabled, diagnostics.fixed, location.decision.state == .confirmed,
              location.presentation?.detail.status == .confirmed, confirmation.trend.degrading,
              !snapshot.activeSentences.isEmpty, !location.guideActive, !linkRecovery.isReconnecting,
              let attempt = linkRecovery.takeDriftNudge(at: location.time) else { return }
        driftObservation = LocationDriftObservation(fix: fix, attempt: attempt, now: location.time.monotonic)
        recordDiagnostic("location_drift_nudge", ["attempt": attempt], location: location)
        keepAlive.nudgeLocationSubscription(shouldApply: { [weak self] in
            guard let self else { return false }
            return self.driftObservation != nil && self.isStrictlyConfirmed && self.confirmation.trend.degrading
        }) { [weak self] in
            self?.driftObservation?.markApplied(at: LocationDiagnosticClock.now)
        }
    }

    private func finishDriftObservation(_ outcome: LocationDriftObservation.Outcome,
                                        location: LocationSnapshot? = nil, at time: LocationEventTime? = nil) {
        guard let observation = driftObservation else { return }
        driftObservation = nil
        recordDiagnostic("location_drift_result", observation.resultFields(outcome), at: time, location: location)
    }

    /// A session can start before any device reading. Measure the range and keep the
    /// reference point as soon as one arrives, as long as the target was never confirmed.
    private func adoptDeviceReference(_ telemetry: LiveLocationTelemetry, at event: LocationEventTime) {
        guard snapshot.isRunning, !confirmation.filter.hasConfirmedTarget,
              diagnostics.adoptReference(telemetry, at: event.wall, now: event.monotonic), confirmation.lockedRange == .unknown else { return }
        confirmation.lockRange(computeTargetRange(for: targetLocation))
    }

    /// A confirmed fix can expire even if link ACKs continue. One task sleeps until
    /// the next quality deadline and rechecks the most recent fix on wake.
    private func checkFixFreshness(at event: LocationEventTime, trigger: LocationStallRecovery.Trigger = .watchdog) {
        rebaseLocationTimeIfNeeded(at: event)
        guard snapshot.isRunning else { return }
        linkRecovery.checkLossDeadline(at: event)
        let previous = confirmation.state
        let delay = confirmation.checkFreshness(at: event)
        if diagnostics.fixed {
            if linkRecovery.settleStall(at: event) == .noSample {
                requestStallReview()
                if snapshot.activeSentences.isEmpty { resumeSessionObservation(at: event) }
            }
            tryRecoverStalledLocation(trigger, at: event)
        }
        let location = syncConfirmationUI(at: event)
        if let driftObservation, event.monotonic >= driftObservation.deadline {
            finishDriftObservation(.insufficient, location: location)
        }
        if previous != location.decision.state {
            let reason = diagnostics.timeoutReason(silenceLimit: locationSilenceLimit, now: event.monotonic)
            handleQualityTransition(from: previous, reason: reason, location: location)
        }
        scheduleEvidenceExpiry(at: event, decision: location.decision, health: delay)
    }

    private func scheduleEvidenceExpiry(at event: LocationEventTime, decision: ConfirmationDecision,
                                        health: TimeInterval? = nil) {
        guard snapshot.isRunning else { return }
        let driftRemaining = driftObservation.map { $0.deadline - event.monotonic }
        let nextStallCheck = linkRecovery.automaticListenerDeadline(for: decision).flatMap {
            $0 > event.monotonic ? $0 - event.monotonic : nil
        }
        confirmation.scheduleExpiry(
            health: [health, driftRemaining, nextStallCheck].compactMap { $0 }.min(),
            evidence: diagnostics.nextEvidenceExpiry(silenceLimit: locationSilenceLimit, now: event.monotonic),
            decision: diagnostics.fixed ? decision : nil, at: event
        )
    }

    private func evaluateCoreLocationConfirmation(_ telemetry: LiveLocationTelemetry?) {
        guard let telemetry else { return }
        let event = LocationEventTime.now
        let now = event.wall
        let delivery = coreLocation.lastDelivery
        let evidenceTime = event.monotonic
        rebaseLocationTimeIfNeeded(at: event)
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
            let rejection: LocationObservationWindow.Rejection?
            if !valid {
                rejection = .invalidCoordinate
            } else if diagnostics.fixed && !linkRecovery.stall.acceptsDelivery(receivedAt: delivery?.receivedAt ?? evidenceTime) {
                rejection = .beforeRestart
            } else {
                rejection = confirmation.admit(telemetry.timestamp, now: now, authorized: !locationPermissionBlocked,
                                                reducedAccuracy: preciseLocationUnavailable)
            }
            if let rejection {
                let gap = rejection == .beforeWindow ? confirmation.gapBeforeWindow(telemetry.timestamp) : nil
                diagnostics.recordIgnoredSample(rejection, delivery: delivery, beforeWindowGap: gap,
                                                location: telemetry, now: evidenceTime)
                checkFixFreshness(at: event)
                return
            }
        }
        // Motion must apply an expired lock before the next movement decision.
        if !diagnostics.fixed && isAccessoryLocationConfirmed { checkFixFreshness(at: event) }
        observeDeviceFix(telemetry, at: now)
        adoptDeviceReference(telemetry, at: event)

        guard snapshot.isRunning else { return }
        let expectedLoc = diagnostics.fixed ? targetLocation : (session?.currentComparisonLocation() ?? targetLocation)
        let targetCL = CLLocation(latitude: expectedLoc.latitude, longitude: expectedLoc.longitude)
        let reportedCL = CLLocation(latitude: telemetry.latitude, longitude: telemetry.longitude)
        let distance = targetCL.distance(from: reportedCL)

        confirmation.observeTrend(telemetry, fixed: diagnostics.fixed, receivedAt: delivery?.receivedAt ?? evidenceTime)

        let fixAge = now.timeIntervalSince(telemetry.timestamp)
        let ackStatus = session?.locationAcknowledgementStatus(for: snapshot)
        let eligibleACKs = canUseSubscriptionACKs ? ackStatus : nil
        let sample = LocationFixAssessment(
            range: targetRange(for: expectedLoc),
            accessory: telemetry.isProducedByAccessory, simulated: telemetry.isSimulatedBySoftware,
            horizontal: telemetry.horizontalAccuracy, vertical: telemetry.verticalAccuracy,
            age: fixAge, distance: distance, tolerance: sessions.matchTolerance,
            increases: confirmation.trend.increases, subscribed: !snapshot.activeSentences.isEmpty,
            hasAcknowledgement: eligibleACKs?.ready == true,
            frozen: confirmation.trend.frozen, fixed: diagnostics.fixed
        )
        // A delayed timer and this fix may describe the same gap. Age the old lock
        // before evaluating the fix, then publish only the resulting fixed position.
        let previous = confirmation.state
        let previousCheck = diagnostics.fixed && previous.hasLock ? confirmation.checkFreshness(at: event) : nil
        let timeout = previous.hasLock && !confirmation.state.hasLock
            ? diagnostics.timeoutReason(silenceLimit: locationSilenceLimit, now: evidenceTime) : nil
        let evidence = diagnostics.fixed
            ? diagnostics.positionEvidence(sample, location: telemetry, delivery: delivery, now: evidenceTime) : nil
        let resumingDuringBackoff = linkRecovery.stall.isBackingOff
        let (decision, recovery) = linkRecovery.evaluate(
            sample, measuredAt: telemetry.timestamp, evidence: evidence, ackGeneration: eligibleACKs?.generation, at: event
        )
        let afterStall = recovery.stallReport.flatMap { report in
            report.reason == .sampleReceived ? evidenceTime - report.request.requestedAt : nil
        }
        if recovery.stallReport?.reason == .noSample { requestStallReview() }
        let highlightDeviation = previous == decision.state && diagnostics.beginsDeviation(evidence)
        if decision.state == .confirmed && !previous.hasLock {
            diagnostics.recordConfirmation(now: evidenceTime)
        }
        let fields = diagnostics.observe(
            sample, state: decision.state, silenceLimit: locationSilenceLimit,
            location: telemetry,
            delivery: delivery, ackCountAtProcessing: ackStatus?.total,
            trend: confirmation.trend, now: evidenceTime, wallTime: event.wall,
            decision: decision, positionEvidence: evidence,
            recovery: recovery.settlement?.recovery ?? linkRecovery.loss, listenerStartedAt: keepAlive.listenerStartedAt,
            afterStallRequest: afterStall
        )

        let location = syncConfirmationUI(at: event, decision: decision, recovery: recovery)
        if let fields {
            recordDiagnostic("location_sample", fields, isDeviationTransition: highlightDeviation, location: location)
        }
        applyRecoveryUpdate(recovery, location: location)
        if resumingDuringBackoff && !linkRecovery.stall.isBackingOff && linkRecovery.loss == nil,
           !linkRecovery.isWaitingForSubscription && !linkRecovery.isReconnecting {
            resumeSessionObservation(at: event)
        }

        // An explicit guide may open while already confirmed. It still needs a new measurement.
        if location.guideActive, case .injection(let guideStartedAt) = activeGuide,
           telemetry.timestamp >= guideStartedAt, sample.reason == .matched,
           decision.state == .confirmed, !isLocationReducedAccuracy {
            finishConfirmedLocationGuide()
        }
        if timeout != nil {
            finishDriftObservation(.insufficient, location: location)
        } else if let outcome = driftObservation?.observe(sample, now: evidenceTime) {
            finishDriftObservation(outcome, location: location)
        }
        if previous != decision.state {
            handleQualityTransition(from: previous, reason: timeout ?? decision.decisionReason,
                                    location: location, measurement: sample)
        } else if diagnostics.fixed {
            // A contrary reading can end steady sending while verification is already pending.
            setAccessoryLock(decision.protocolLock)
        }
        refreshDriftingLocation(sample, location: location)
        // A faster cadence can shorten the next check without changing the display state.
        let nextCheck = decision.state == .confirmed ? decision.awaitingUpdateThreshold - fixAge : previousCheck
        scheduleEvidenceExpiry(at: event, decision: decision, health: decision.protocolLock ? nextCheck : nil)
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

    private func recordLockLoss(reason: String, at event: LocationEventTime,
                                location: LocationSnapshot? = nil, measurement: LocationFixAssessment? = nil) {
        diagnostics.startIncident(reason)
        diagnostics.recordLoss()
        let isError = Self.interruptionKind(for: reason) == .motionInterrupt
        recordDiagnostic("accessory_lock_lost", ["reason": reason], isError: isError,
                         at: event, location: location, measurement: measurement)
    }

    private func handleQualityTransition(
        from previous: LocationConfirmationFilter.State,
        reason: String,
        location: LocationSnapshot,
        measurement: LocationFixAssessment? = nil
    ) {
        let decision = location.decision
        let state = decision.state
        setAccessoryLock(decision.protocolLock)
        switch state {
        case .pending:
            break
        case .degraded:
            diagnostics.startIncident(reason)
            recordDiagnostic("location_quality_degraded", ["reason": reason], location: location, measurement: measurement)
        case .confirmed:
            confirmation.cancelExpiry()
            if diagnostics.fixed { keepAlive.cancelPendingLocationOperation() }
            if diagnostics.fixed && isAppInForeground { lossAlert.requestPermissionIfNeeded() }
            if needsLocationServiceRefresh { needsLocationServiceRefresh = false }
            // The guide owns its bridge until a measurement taken during the guide succeeds.
            if previous != .degraded && !location.guideActive {
                keepAlive.endTransientBackgroundBridge()
            }
            if previous == .degraded {
                recordDiagnostic("location_quality_recovered", location: location, measurement: measurement)
            } else {
                iRelocTheme.hapticSuccess()
                recordDiagnostic("accessory_location_confirmed", location: location, measurement: measurement)
            }
            diagnostics.endIncident()
        case .recovering:
            finishDriftObservation(.insufficient, location: location)
            if !diagnostics.fixed { confirmation.cancelExpiry() }
            if diagnostics.fixed && (reason == "callback_timeout" || reason == "fix_timeout") {
                diagnostics.startIncident(reason)
                recordDiagnostic("location_update_silent", ["reason": reason], location: location, measurement: measurement)
            } else {
                recordLockLoss(reason: reason, at: location.time, location: location, measurement: measurement)
            }
            scheduleLockWatchdog(at: location.time)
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

    /// Re-evaluate the same policy when PiP starts and just before opening Settings.
    private func shouldStartLocationGuide(_ request: LocationRefreshRequest, at event: LocationEventTime) -> Bool {
        let decision = confirmation.filter.decision(at: event)
        return request.shouldStart(decision, recoveringUpdates: restoringUpdates(at: event.monotonic),
                                   observingPosition: shouldObservePosition(decision, at: event.monotonic))
    }

    private func startLocationGuide(_ request: LocationRefreshRequest, skipAutoSettingsJump: Bool = false) {
        let event = LocationEventTime.now
        guard snapshot.isRunning, !isStoppingSession, !isLocationRefreshGuideActive,
              shouldStartLocationGuide(request, at: event) else { return }
        refreshGuideID = UUID()
        needsLocationServiceRefresh = false
        // Pause transport interventions while the guide is active. A listener
        // restart that is already in flight still owns its completion.
        finishDriftObservation(.insufficient, at: event)
        linkRecovery.pauseForGuide()
        confirmation.clearReview()
        let countdown = effectiveRefreshCountdownSeconds
        let distant = isDistantFromRealLocation || isInspectedLocationDistant
        // Acquire a temporary OS background task (~25–30s) paired with PiP to bridge the
        // Location Services OFF window without playing any silent audio.
        keepAlive.beginTransientBackgroundBridge(reason: "iReloc.LocationRefresh")
        activeGuide = .injection(startedAt: event.wall)
        syncConfirmationUI(at: event)
        recordDiagnostic("refresh_started", ["countdown_s": countdown, "target_range": diagnosticTargetRange], at: event)
        // The stronger signal helps with or without PiP, so a guide that cannot start keeps it.
        session?.triggerFastBurst(seconds: max(60.0, Double(countdown) + 40.0))
        refreshPresenter.startLocationRefreshGuide(id: refreshGuideID, countdownSeconds: countdown, isDistant: distant)
        guard isLocationRefreshGuideActive else { return }
        guard !skipAutoSettingsJump else { return }
        // Wait briefly for PiP to enter smoothly before switching to Settings (prevents stutter).
        let commandID = sessionCommandID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self, refreshGuideID] in
            guard let self, self.refreshGuideID == refreshGuideID, self.isLocationRefreshGuideActive else { return }
            guard self.shouldStartLocationGuide(request, at: .now) else {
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
        let event = LocationEventTime.now
        endGuide()
        switch guide {
        case .injection:
            confirmation.clearReview()
            if reason == .stopped { completedRefreshGuideID = refreshGuideID }
            guard snapshot.isRunning else { return }
            if diagnostics.fixed && !locationPermissionBlocked && !preciseLocationUnavailable {
                linkRecovery.resumeAfterGuide(at: event)
            }
            if diagnostics.fixed { checkFixFreshness(at: event) }
            resumeSessionObservation(at: event)
            syncConfirmationUI(at: event)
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

    /// Delivery resumed, but the guide still needs a confirmed location. Keep the
    /// listener's cutoff even if the subscription disappears or returns meanwhile.
    private func continueGuideVerification(until deadline: TimeInterval) {
        refreshPresenter.run(.recovery) { [weak self] in
            guard let wake = await self?.linkRecovery.waitForConfirmation(deadline: deadline),
                  !Task.isCancelled, let self, self.isLocationRefreshGuideActive,
                  self.refreshPresenter.sawServicesDisabled else { return }
            self.refreshPresenter.release(.recovery)
            self.requireLocationRefresh(reason: "post_refresh_timeout", at: wake)
        }
    }

    /// Actively monitors lock acquisition after the user re-enables Location Services inside the PiP guide.
    /// Wakes stalled 0xFFFA subscriptions after long 18–30s OFF windows, nudges CoreLocation, and allows
    /// an immediate in-place longer retry if distant cache still resisted the first toggle.
    private func schedulePostRefreshRecoveryWatchdog(at event: LocationEventTime) {
        // Authorization and repeated subscription callbacks can describe the same reopening.
        guard !refreshPresenter.hasStarted(.recovery), !locationPermissionBlocked, !preciseLocationUnavailable,
              !linkRecovery.stall.isRecovering else { return }
        let start = event.monotonic
        let deadline = start + max(12, confirmation.filter.confirmationTimeout)
        refreshPresenter.run(.recovery) { [weak self] in
            // An app returning from suspension skips earlier interventions.
            let offsets = [2.5, 4.5, 7.0]
            for (index, offset) in offsets.enumerated() {
                guard let wake = await LocationEventTime.wait(until: start + offset),
                      !Task.isCancelled, let self, self.snapshot.isRunning, self.isLocationRefreshGuideActive,
                      !self.isStrictlyConfirmed else { return }
                let now = wake.monotonic
                if now >= deadline { break }
                if index + 1 < offsets.count && now >= start + offsets[index + 1] { continue }
                let decision = self.confirmation.filter.decision(at: wake)
                if self.diagnostics.fixed && self.shouldDeferRecovery(decision, at: wake) { continue }
                let missing = self.snapshot.activeSentences.isEmpty
                if index == 0 {
                    guard missing else { continue }
                    self.appendEvent(ProtocolEvent(
                        name: "post_refresh_wake_subscription",
                        detail: #"{"event":"post_refresh_wake_subscription"}"#
                    ))
                    self.keepAlive.refreshAfterLocationToggle()
                } else if index == 1 {
                    self.session?.triggerFastBurst(seconds: 20)
                } else if missing {
                    self.appendEvent(ProtocolEvent(
                        name: "post_refresh_soft_reconnect",
                        detail: #"{"event":"post_refresh_soft_reconnect"}"#
                    ))
                    self.session?.requestLinkReconnect(reason: "post_refresh_sub_timeout")
                } else {
                    self.session?.triggerFastBurst(seconds: 15)
                }
                self.nudgeForRecovery()
            }

            guard let event = await self?.linkRecovery.waitForConfirmation(startedAt: start, deadline: deadline),
                  !Task.isCancelled, let self, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isStrictlyConfirmed { return }
            if self.diagnostics.fixed {
                self.checkFixFreshness(at: event, trigger: .postRefresh)
                if Task.isCancelled || self.linkRecovery.stall.isRecovering || self.isStrictlyConfirmed { return }
                if self.shouldDeferServiceReview(at: event) {
                    self.confirmation.requestReview("post_refresh_timeout")
                    return
                }
            }
            self.refreshPresenter.release(.recovery)
            self.requireLocationRefresh(reason: "post_refresh_timeout", at: event)
        }
    }

    /// Recover an overdue listener on a live link before considering a transport retry.
    public func retryAutoLock(force: Bool = false) {
        guard snapshot.isRunning, !isStoppingSession, !locationPermissionBlocked, !preciseLocationUnavailable else { return }
        let event = LocationEventTime.now
        func recordBlockedRetry(_ reason: String) {
            recordDiagnostic("manual_retry_blocked", ["retry_blocked_reason": reason], at: event)
        }

        if diagnostics.fixed && linkRecovery.stall.isRecovering {
            guard linkRecovery.settleStall(at: event) == .noSample else {
                recordBlockedRetry("recovery_in_progress")
                return
            }
            requestStallReview()
            syncConfirmationUI(at: event)
        }
        let decision = confirmation.filter.decision(at: event)
        if let reason = decision.retryBlockedReason(
            reconnecting: linkRecovery.isReconnecting || !snapshot.authenticated,
            guideActive: isLocationRefreshGuideActive,
            inCooldown: !force && linkRecovery.isManualRetryCoolingDown(at: event), fixed: diagnostics.fixed
        ) {
            recordBlockedRetry(reason)
            return
        }
        if diagnostics.fixed {
            if shouldDeferRecovery(decision, at: event) {
                recordBlockedRetry("observing_position")
                return
            }
            if tryRecoverStalledLocation(.manual, at: event) {
                syncConfirmationUI(at: event)
                return
            }
            if listenerRetryLimited && hasRecentLocationTraffic(at: event) {
                let backingOff = linkRecovery.stall.isBackingOff
                recordBlockedRetry(backingOff ? "recovery_in_progress" : "recovery_exhausted")
                if !backingOff { requireLocationRefresh(reason: "recovery_timeout", at: event) }
                return
            }
        }
        let reconnecting = !diagnostics.fixed || !snapshot.activeSentences.isEmpty
        guard linkRecovery.noteManualRetry(at: event, reconnecting: reconnecting) else {
            recordBlockedRetry(linkRecovery.loss?.retryBlockedReason ?? "recovery_in_progress")
            return
        }
        recordDiagnostic("manual_retry", ["is_subscribed": !snapshot.activeSentences.isEmpty], at: event)
        confirmation.clearReview()
        needsLocationServiceRefresh = false
        session?.triggerFastBurst(seconds: 15.0)
        if snapshot.activeSentences.isEmpty {
            let wasListening = keepAlive.isActivelyListening
            keepAlive.activateLocationSubscription(forceRestart: !wasListening, shouldNudge: recoveryNudgeGuard())
            if wasListening || !diagnostics.fixed { nudgeForRecovery() }
            linkRecovery.waitForSubscription(at: event)
        } else {
            linkRecovery.reconnectRequested()
            session?.requestLinkReconnect(reason: "manual_retry_soft_reconnect")
            nudgeForRecovery()
            scheduleLockWatchdog(at: event)
        }
        syncConfirmationUI(at: event)
    }

    private func startLocationRefreshCountdown(at event: LocationEventTime) {
        refreshPresenter.cancel(.recovery)
        keepAlive.beginTransientBackgroundBridge(reason: "iReloc.LocationRefreshCountdown")
        let baseCountdown = effectiveRefreshCountdownSeconds
        let rawCountdown = refreshPresenter.retryCount > 0 ? max(baseCountdown, 25) : baseCountdown
        let countdownTotal = max(5, min(30, rawCountdown))
        recordDiagnostic("refresh_countdown_started", ["countdown_s": countdownTotal], at: event)
        refreshPresenter.startCountdown(
            from: countdownTotal, startedAt: event.monotonic,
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
