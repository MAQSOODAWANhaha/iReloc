import Foundation
import os

public typealias AppDataStore = CredentialStore

public final class CredentialStore {
    private static let logger = Logger(subsystem: "com.ireloc.ios", category: "storage")
    private let defaults: UserDefaults
    private let customSavedRoutesFileURL: URL?
    private let routesWriteQueue = DispatchQueue(label: "com.ireloc.storage.routes", qos: .utility)
    private let pendingRoutesLock = NSLock()
    private var pendingRoutesToSave: [SavedRoute]?
    private var inFlightRoutesToSave: [SavedRoute]?
    private var routeWriteScheduled = false

    public init(defaults: UserDefaults = .standard, savedRoutesFileURL: URL? = nil) {
        self.defaults = defaults
        self.customSavedRoutesFileURL = savedRoutesFileURL
    }

    private enum Keys {
        static let interval = "ireloc.interval"
        static let duration = "ireloc.duration"
        static let gcj02Correction = "ireloc.gcj02Correction"
        static let microJitter = "ireloc.microJitter"
        static let backgroundLocationIndicator = "ireloc.backgroundLocationIndicator"
        static let appearance = "ireloc.appearance"
        static let language = L10n.languageDefaultsKey
        static let mapStyle = "ireloc.mapStyle"
        static let mapSource = "ireloc.mapSource"
        static let favorites = "ireloc.favorites"
        static let recents = "ireloc.recents"
        static let recentSearches = "ireloc.recentSearches"
        static let savedRoutes = "ireloc.savedRoutes"
        static let routePreset = "ireloc.routePreset"
        static let routeSpeed = "ireloc.routeSpeed"
        static let routeLoopMode = "ireloc.routeLoopMode"
        static let routeRealisticMotion = "ireloc.routeRealisticMotion"
        static let routeStopGoalKind = "ireloc.routeStopGoalKind"
        static let routeTargetDistanceKm = "ireloc.routeTargetDistanceKm"
        static let routeTargetLaps = "ireloc.routeTargetLaps"
        static let routeBriefStops = "ireloc.routeBriefStops"
        static let joystickSpeed = "ireloc.joystickSpeed"
        static let refreshCountdownPreset = "ireloc.refreshCountdownPreset"
        static let interruptedSession = "ireloc.interruptedSession"
        static let lastRealLocation = "ireloc.lastRealLocation"
        static let lastLatitude = "ireloc.lastLat"
        static let lastLongitude = "ireloc.lastLon"
        static let lastAltitude = "ireloc.lastAlt"
    }

    public var intervalSeconds: Double {
        get {
            let v = defaults.double(forKey: Keys.interval)
            return v >= 1.0 ? v : 1.0
        }
        set { defaults.set(max(1.0, newValue), forKey: Keys.interval) }
    }

    public var durationSeconds: Double {
        get { max(0.0, defaults.double(forKey: Keys.duration)) }
        set { defaults.set(max(0.0, newValue), forKey: Keys.duration) }
    }

    public var gcj02CorrectionEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.gcj02Correction) == nil { return true }
            return defaults.bool(forKey: Keys.gcj02Correction)
        }
        set { defaults.set(newValue, forKey: Keys.gcj02Correction) }
    }

    public var microJitterEnabled: Bool {
        get { defaults.bool(forKey: Keys.microJitter) }
        set { defaults.set(newValue, forKey: Keys.microJitter) }
    }

    public var backgroundLocationIndicatorEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.backgroundLocationIndicator) == nil { return true }
            return defaults.bool(forKey: Keys.backgroundLocationIndicator)
        }
        set { defaults.set(newValue, forKey: Keys.backgroundLocationIndicator) }
    }

    public var appearanceMode: AppAppearanceMode {
        get { defaults.string(forKey: Keys.appearance).flatMap(AppAppearanceMode.init) ?? .system }
        set { defaults.set(newValue.rawValue, forKey: Keys.appearance) }
    }

    public var appLanguage: AppLanguage {
        get { defaults.string(forKey: Keys.language).flatMap(AppLanguage.init) ?? .system }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.language)
            L10n.invalidateCache()
        }
    }

    public var mapStyle: MapDisplayStyle {
        get { defaults.string(forKey: Keys.mapStyle).flatMap(MapDisplayStyle.init) ?? .standard }
        set { defaults.set(newValue.rawValue, forKey: Keys.mapStyle) }
    }

    public var mapSource: MapSource {
        get { defaults.string(forKey: Keys.mapSource).flatMap(MapSource.init) ?? .appleNative }
        set { defaults.set(newValue.rawValue, forKey: Keys.mapSource) }
    }

    public var lastTargetLocation: TargetLocation {
        get {
            let fallback = TargetLocation(latitude: 37.334606, longitude: -122.009102, altitude: 20.0)
            guard defaults.object(forKey: Keys.lastLatitude) != nil,
                  defaults.object(forKey: Keys.lastLongitude) != nil else {
                return fallback
            }
            let lat = defaults.double(forKey: Keys.lastLatitude)
            let lon = defaults.double(forKey: Keys.lastLongitude)
            guard lat.isFinite, lon.isFinite,
                  (-90.0...90.0).contains(lat),
                  (-180.0...180.0).contains(lon) else {
                return fallback
            }
            let rawAlt = defaults.object(forKey: Keys.lastAltitude) != nil
                ? defaults.double(forKey: Keys.lastAltitude)
                : 10.0
            let safeAlt = rawAlt.isFinite ? min(50_000.0, max(-500.0, rawAlt)) : 10.0
            return TargetLocation(latitude: lat, longitude: lon, altitude: safeAlt)
        }
        set {
            guard newValue.latitude.isFinite, newValue.longitude.isFinite,
                  (-90.0...90.0).contains(newValue.latitude),
                  (-180.0...180.0).contains(newValue.longitude) else {
                return
            }
            let safeAlt = newValue.altitude.isFinite
                ? min(50_000.0, max(-500.0, newValue.altitude))
                : 10.0
            defaults.set(newValue.latitude, forKey: Keys.lastLatitude)
            defaults.set(newValue.longitude, forKey: Keys.lastLongitude)
            defaults.set(safeAlt, forKey: Keys.lastAltitude)
        }
    }

    // MARK: - Trajectory Settings & Saved Routes

    public var routePreset: RouteTransportPreset {
        get { defaults.string(forKey: Keys.routePreset).flatMap(RouteTransportPreset.init) ?? .walking }
        set { defaults.set(newValue.rawValue, forKey: Keys.routePreset) }
    }

    public var routeSpeedMps: Double {
        get {
            let v = defaults.double(forKey: Keys.routeSpeed)
            return v >= 0.3 ? v : routePreset.defaultSpeedMps
        }
        set { defaults.set(max(0.3, newValue), forKey: Keys.routeSpeed) }
    }

    public var routeLoopMode: RouteLoopMode {
        get { defaults.string(forKey: Keys.routeLoopMode).flatMap(RouteLoopMode.init) ?? .once }
        set { defaults.set(newValue.rawValue, forKey: Keys.routeLoopMode) }
    }

    public var routeRealisticMotionEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.routeRealisticMotion) == nil { return true }
            return defaults.bool(forKey: Keys.routeRealisticMotion)
        }
        set { defaults.set(newValue, forKey: Keys.routeRealisticMotion) }
    }

    public var routeStopGoalKind: RouteStopGoalKind {
        get { defaults.string(forKey: Keys.routeStopGoalKind).flatMap(RouteStopGoalKind.init) ?? .none }
        set { defaults.set(newValue.rawValue, forKey: Keys.routeStopGoalKind) }
    }

    public var routeTargetDistanceKm: Double {
        get {
            let v = defaults.double(forKey: Keys.routeTargetDistanceKm)
            return v >= 0.2 ? min(200.0, v) : 3.0
        }
        set { defaults.set(min(200.0, max(0.2, newValue)), forKey: Keys.routeTargetDistanceKm) }
    }

    public var routeTargetLaps: Int {
        get {
            let v = defaults.integer(forKey: Keys.routeTargetLaps)
            return v >= 1 ? min(200, v) : 5
        }
        set { defaults.set(min(200, max(1, newValue)), forKey: Keys.routeTargetLaps) }
    }

    public var routeBriefStopsEnabled: Bool {
        get { defaults.bool(forKey: Keys.routeBriefStops) }
        set { defaults.set(newValue, forKey: Keys.routeBriefStops) }
    }

    public var joystickSpeedMps: Double {
        get {
            let v = defaults.double(forKey: Keys.joystickSpeed)
            return v >= 0.3 ? min(35.0, v) : RouteTransportPreset.walking.defaultSpeedMps
        }
        set { defaults.set(min(35.0, max(0.3, newValue)), forKey: Keys.joystickSpeed) }
    }

    public var refreshCountdownPreset: RefreshCountdownPreset {
        get {
            guard defaults.object(forKey: Keys.refreshCountdownPreset) != nil else { return .auto }
            return RefreshCountdownPreset(rawValue: defaults.integer(forKey: Keys.refreshCountdownPreset)) ?? .auto
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.refreshCountdownPreset) }
    }

    private static let savedRoutesLock = NSLock()

    private static func savedRoutesFileURL() -> URL? {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport.appendingPathComponent("iReloc", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("saved_routes.json", isDirectory: false)
    }

    private func resolvedSavedRoutesFileURL() -> URL? {
        if let customSavedRoutesFileURL {
            let dir = customSavedRoutesFileURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: dir.path) {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            return customSavedRoutesFileURL
        }
        return Self.savedRoutesFileURL()
    }

    public func loadSavedRoutes() -> [SavedRoute] {
        pendingRoutesLock.lock()
        let current = pendingRoutesToSave ?? inFlightRoutesToSave
        pendingRoutesLock.unlock()
        if let current {
            return current
        }
        Self.savedRoutesLock.lock()
        defer { Self.savedRoutesLock.unlock() }
        let decoder = JSONDecoder()
        if let fileURL = resolvedSavedRoutesFileURL(),
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? decoder.decode([SavedRoute].self, from: data) {
            return decoded
        }
        // Seamless one-time migration from legacy UserDefaults storage to avoid the 4 MB cfprefsd cap.
        guard let legacyData = defaults.data(forKey: Keys.savedRoutes),
              let decoded = try? decoder.decode([SavedRoute].self, from: legacyData) else {
            return []
        }
        if let fileURL = resolvedSavedRoutesFileURL(),
           (try? legacyData.write(to: fileURL, options: .atomic)) != nil {
            defaults.removeObject(forKey: Keys.savedRoutes)
        }
        return decoded
    }

    public func saveSavedRoutes(_ routes: [SavedRoute]) {
        pendingRoutesLock.lock()
        pendingRoutesToSave = routes
        let shouldSchedule = !routeWriteScheduled
        if shouldSchedule {
            routeWriteScheduled = true
        }
        pendingRoutesLock.unlock()

        guard shouldSchedule else { return }
        routesWriteQueue.async { [weak self] in
            self?.drainPendingSavedRoutesWrite()
        }
    }

    /// Blocks until any queued background saved-routes write completes (for tests and graceful teardown).
    public func flushSavedRoutesSync() {
        routesWriteQueue.sync {
            self.drainPendingSavedRoutesWrite()
        }
    }

    private func drainPendingSavedRoutesWrite() {
        while true {
            pendingRoutesLock.lock()
            let snapshot = pendingRoutesToSave
            pendingRoutesToSave = nil
            if let snapshot {
                inFlightRoutesToSave = snapshot
            } else {
                inFlightRoutesToSave = nil
                routeWriteScheduled = false
                pendingRoutesLock.unlock()
                return
            }
            pendingRoutesLock.unlock()

            writeSavedRoutesToDisk(snapshot)
        }
    }

    private func writeSavedRoutesToDisk(_ routes: [SavedRoute]) {
        do {
            let encoded = try JSONEncoder().encode(routes)
            Self.savedRoutesLock.lock()
            defer { Self.savedRoutesLock.unlock() }
            guard let fileURL = resolvedSavedRoutesFileURL() else {
                Self.logger.error("Failed to resolve saved_routes.json destination URL")
                return
            }
            try encoded.write(to: fileURL, options: .atomic)
            if defaults.object(forKey: Keys.savedRoutes) != nil {
                defaults.removeObject(forKey: Keys.savedRoutes)
            }
        } catch {
            Self.logger.error("Failed to persist saved_routes.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Favorites, Recents (max 30), and Interrupted Session Recovery

    private static let starterAppleParkID = UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
    private static let starterTokyoStationID = UUID(uuidString: "10000000-0000-4000-8000-000000000002")!
    private static let starterTaipei101ID = UUID(uuidString: "10000000-0000-4000-8000-000000000003")!

    public func loadFavorites() -> [FavoriteLocation] {
        guard let data = defaults.data(forKey: Keys.favorites),
              let decoded = try? JSONDecoder().decode([FavoriteLocation].self, from: data) else {
            return [
                FavoriteLocation(
                    id: Self.starterAppleParkID,
                    name: "Apple Park",
                    subtitle: "Cupertino, CA",
                    latitude: 37.334606,
                    longitude: -122.009102,
                    altitude: 20.0
                ),
                FavoriteLocation(
                    id: Self.starterTokyoStationID,
                    name: L10n.tr("favorite.tokyo_station.name"),
                    subtitle: L10n.tr("favorite.tokyo_station.subtitle"),
                    latitude: 35.681236,
                    longitude: 139.767125,
                    altitude: 10.0
                ),
                FavoriteLocation(
                    id: Self.starterTaipei101ID,
                    name: L10n.tr("favorite.taipei_101.name"),
                    subtitle: L10n.tr("favorite.taipei_101.subtitle"),
                    latitude: 25.033964,
                    longitude: 121.564468,
                    altitude: 12.0
                ),
            ]
        }
        return decoded
    }

    public func saveFavorites(_ favorites: [FavoriteLocation]) {
        if let encoded = try? JSONEncoder().encode(favorites) {
            defaults.set(encoded, forKey: Keys.favorites)
        }
    }

    public func loadRecents() -> [RecentLocation] {
        guard let data = defaults.data(forKey: Keys.recents),
              let decoded = try? JSONDecoder().decode([RecentLocation].self, from: data) else {
            return []
        }
        return decoded
    }

    public func saveRecents(_ recents: [RecentLocation]) {
        let trimmed = Array(recents.prefix(30))
        if let encoded = try? JSONEncoder().encode(trimmed) {
            defaults.set(encoded, forKey: Keys.recents)
        }
    }

    public func loadRecentSearches() -> [String] {
        defaults.stringArray(forKey: Keys.recentSearches) ?? []
    }

    public func saveRecentSearches(_ queries: [String]) {
        defaults.set(Array(queries.prefix(12)), forKey: Keys.recentSearches)
    }

    public func loadInterruptedSession() -> InterruptedSessionRecord? {
        guard let data = defaults.data(forKey: Keys.interruptedSession) else { return nil }
        return try? JSONDecoder().decode(InterruptedSessionRecord.self, from: data)
    }

    public func saveInterruptedSession(_ record: InterruptedSessionRecord?) {
        guard let record else {
            defaults.removeObject(forKey: Keys.interruptedSession)
            return
        }
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: Keys.interruptedSession)
        }
    }

    public func loadCachedRealLocation(maxAgeSeconds: TimeInterval = 24 * 3600) -> TargetLocation? {
        guard let data = defaults.data(forKey: Keys.lastRealLocation),
              let rec = try? JSONDecoder().decode(CachedRealLocationRecord.self, from: data),
              rec.latitude.isFinite, rec.longitude.isFinite,
              abs(rec.savedAt.timeIntervalSinceNow) <= maxAgeSeconds else {
            return nil
        }
        return TargetLocation(latitude: rec.latitude, longitude: rec.longitude, altitude: rec.altitude)
    }

    public func saveCachedRealLocation(_ location: TargetLocation) {
        guard location.latitude.isFinite, location.longitude.isFinite else { return }
        let rec = CachedRealLocationRecord(
            latitude: location.latitude,
            longitude: location.longitude,
            altitude: location.altitude.isFinite ? location.altitude : 10.0
        )
        if let data = try? JSONEncoder().encode(rec) {
            defaults.set(data, forKey: Keys.lastRealLocation)
        }
    }

    // MARK: - Internal Embedded MFi Signer

    public func loadBundledMFiSigner() -> RLMFiSigner? {
        return try? RLMFiSigner.embeddedSigner()
    }
}
