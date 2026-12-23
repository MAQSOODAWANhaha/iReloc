import Foundation
import GeoKit
import os

/// App persistence store backing `UserDefaults` preferences, favorites/recents/search history,
/// interrupted-session and cached real-location records, coalesced async `saved_routes.json`
/// writes, and read-only access to the embedded `RLMFiSigner`.
///
/// UserDefaults holds app data only. The signer is loaded from the embedded vault.
public final class AppDataStore {
    private static let logger = Logger(subsystem: "com.ireloc.ios", category: "storage")
    private let defaults: UserDefaults
    let routesFileURL: URL?
    var usesStandardDefaults: Bool { defaults === UserDefaults.standard }
    private let encodeRoutes: @Sendable ([SavedRoute]) throws -> Data
    /// True once a load found saved favorites or routes it could not read. Loading never changes
    /// the original. The next save moves it aside instead of overwriting it.
    private(set) var foundUnreadableData = false

    /// The app and App Intents share the standard preferences and route file.
    public convenience init() {
        self.init(defaults: .standard, routesFileURL: Self.defaultRoutesFileURL)
    }

    /// Any other preferences domain must name its own route file, so the caller owns both lifetimes.
    convenience init(
        defaults: UserDefaults,
        savedRoutesFileURL: URL,
        encodeRoutes: @escaping @Sendable ([SavedRoute]) throws -> Data = { try JSONEncoder().encode($0) }
    ) {
        self.init(defaults: defaults, routesFileURL: savedRoutesFileURL, encodeRoutes: encodeRoutes)
    }

    private init(
        defaults: UserDefaults,
        routesFileURL: URL?,
        encodeRoutes: @escaping @Sendable ([SavedRoute]) throws -> Data = { try JSONEncoder().encode($0) }
    ) {
        self.defaults = defaults
        self.routesFileURL = routesFileURL?.standardizedFileURL
        self.encodeRoutes = encodeRoutes
    }

    private enum Keys {
        static let interval = "ireloc.interval"
        static let duration = "ireloc.duration"
        static let gcj02Correction = "ireloc.gcj02Correction"
        static let microJitter = "ireloc.microJitter"
        static let driftNudges = "ireloc.driftNudges"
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

    // MARK: - App Preferences & Appearance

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

    var driftNudgesEnabled: Bool {
        get { defaults.object(forKey: Keys.driftNudges) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.driftNudges) }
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
            if usesStandardDefaults { L10n.invalidateCache() }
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

    // MARK: - Last Target Location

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

    private static let defaultRoutesFileURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("iReloc", isDirectory: true)
        .appendingPathComponent("saved_routes.json", isDirectory: false)
    private static let savedRoutesLock = NSLock()
    private static let routeWrites = RouteWrites()

    /// Route files that failed to load in this process. Guarded by `savedRoutesLock`.
    private static var unreadableRouteFiles = Set<URL>()

    /// `<name>.corrupt.json`, then `<name>.corrupt-2.json` and so on. An earlier copy is never replaced.
    private static func unusedBackupURL(named name: String, in directory: URL) -> URL {
        var candidate = directory.appendingPathComponent("\(name).corrupt.json", isDirectory: false)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(name).corrupt-\(index).json", isDirectory: false)
            index += 1
        }
        return candidate
    }

    private func backUpUndecodable<T: Decodable>(_ type: T.Type, forKey key: String, named name: String) throws {
        guard let data = defaults.data(forKey: key), (try? JSONDecoder().decode(type, from: data)) == nil else { return }
        guard let directory = routesFileURL?.deletingLastPathComponent() else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: Self.unusedBackupURL(named: name, in: directory), options: .atomic)
    }

    // App Intents create fresh stores. Share pending and encoding snapshots by destination
    // until disk catches up, then release the queue and its retained writer.
    private final class RouteWrites: @unchecked Sendable {
        private typealias Snapshot = (store: AppDataStore, routes: [SavedRoute])

        private struct FileWrites {
            let queue = DispatchQueue(label: "com.ireloc.storage.routes", qos: .utility)
            var pending: Snapshot?
            var inFlight: [SavedRoute]?
        }

        private let lock = NSLock()
        private var active: [URL: FileWrites] = [:]

        func current(at url: URL) -> [SavedRoute]? {
            lock.withLock {
                let writes = active[url]
                return writes?.pending?.routes ?? writes?.inFlight
            }
        }

        func enqueue(_ routes: [SavedRoute], from store: AppDataStore, at url: URL) {
            lock.withLock {
                let snapshot = (store: store, routes: routes)
                if active[url] != nil {
                    active[url]?.pending = snapshot
                    return
                }
                let writes = FileWrites(pending: snapshot)
                active[url] = writes
                writes.queue.async {
                    while let next = self.takeNext(at: url) {
                        next.store.writeSavedRoutesToDisk(next.routes, at: url)
                    }
                }
            }
        }

        private func takeNext(at url: URL) -> Snapshot? {
            lock.withLock {
                guard let snapshot = active[url]?.pending else {
                    active[url] = nil
                    return nil
                }
                active[url]?.pending = nil
                active[url]?.inFlight = snapshot.routes
                return snapshot
            }
        }

        func flush(at url: URL) {
            let queue = lock.withLock { active[url]?.queue }
            queue?.sync {}
        }
    }

    /// Call with `savedRoutesLock` held. A failure to keep the unreadable original aborts the write.
    private static func persistRoutesData(_ data: Data, at url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if unreadableRouteFiles.contains(url) {
            if FileManager.default.fileExists(atPath: url.path) {
                let name = url.deletingPathExtension().lastPathComponent
                try FileManager.default.moveItem(at: url, to: unusedBackupURL(named: name, in: directory))
            }
            unreadableRouteFiles.remove(url)
        }
        try data.write(to: url, options: .atomic)
    }

    public func loadSavedRoutes() -> [SavedRoute] {
        Self.savedRoutesLock.lock()
        defer { Self.savedRoutesLock.unlock() }
        if let routesFileURL, let current = Self.routeWrites.current(at: routesFileURL) {
            return current
        }
        let decoder = JSONDecoder()
        if let routesFileURL {
            do {
                let decoded = try decoder.decode([SavedRoute].self, from: Data(contentsOf: routesFileURL))
                return repairRouteIDs(decoded)
            } catch CocoaError.fileReadNoSuchFile {
                // Nothing has been saved yet, or the routes are still in UserDefaults.
            } catch {
                Self.logger.error("Failed to load saved_routes.json: \(error.localizedDescription, privacy: .private)")
                Self.unreadableRouteFiles.insert(routesFileURL)
                foundUnreadableData = true
            }
        }
        // Seamless one-time migration from legacy UserDefaults storage to avoid the 4 MB cfprefsd cap.
        guard let legacyData = defaults.data(forKey: Keys.savedRoutes) else { return [] }
        guard let decoded = try? decoder.decode([SavedRoute].self, from: legacyData) else {
            foundUnreadableData = true
            return []
        }
        if let routesFileURL,
           (try? Self.persistRoutesData(legacyData, at: routesFileURL)) != nil {
            defaults.removeObject(forKey: Keys.savedRoutes)
        }
        return repairRouteIDs(decoded)
    }

    /// Call with `savedRoutesLock` held. The repair is saved at once, so every store sees the same IDs.
    private func repairRouteIDs(_ routes: [SavedRoute]) -> [SavedRoute] {
        let repaired = BackupArchiveMerge.repairingIDs(routes)
        guard repaired != routes, let routesFileURL else { return repaired }
        do {
            try Self.persistRoutesData(encodeRoutes(repaired), at: routesFileURL)
        } catch {
            Self.logger.error("Failed to repair saved_routes.json: \(error.localizedDescription, privacy: .private)")
        }
        return repaired
    }

    public func saveSavedRoutes(_ routes: [SavedRoute]) {
        guard let routesFileURL else {
            Self.logger.error("Failed to resolve saved_routes.json destination URL")
            return
        }
        Self.routeWrites.enqueue(BackupArchiveMerge.repairingIDs(routes), from: self, at: routesFileURL)
    }

    /// Blocks until any queued background saved-routes write completes (for tests and graceful teardown).
    public func flushSavedRoutesSync() {
        if let routesFileURL {
            Self.routeWrites.flush(at: routesFileURL)
        }
    }

    private func writeSavedRoutesToDisk(_ routes: [SavedRoute], at fileURL: URL) {
        do {
            let encoded = try encodeRoutes(routes)
            Self.savedRoutesLock.lock()
            defer { Self.savedRoutesLock.unlock() }
            try Self.persistRoutesData(encoded, at: fileURL)
            if defaults.object(forKey: Keys.savedRoutes) != nil {
                try backUpUndecodable([SavedRoute].self, forKey: Keys.savedRoutes, named: "saved_routes_legacy")
                defaults.removeObject(forKey: Keys.savedRoutes)
            }
        } catch {
            Self.logger.error("Failed to persist saved_routes.json: \(error.localizedDescription, privacy: .private)")
        }
    }

    // MARK: - Favorites, Recents (max 30), and Interrupted Session Recovery

    private static let starterAppleParkID = UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
    private static let starterTokyoStationID = UUID(uuidString: "10000000-0000-4000-8000-000000000002")!
    private static let starterTaipei101ID = UUID(uuidString: "10000000-0000-4000-8000-000000000003")!

    private func decodeCodable<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            Self.logger.error("Failed to decode \(key, privacy: .public) (\(error.localizedDescription, privacy: .private))")
            return nil
        }
    }

    private func encodeCodable<T: Encodable>(_ value: T, forKey key: String) {
        do {
            let encoded = try JSONEncoder().encode(value)
            defaults.set(encoded, forKey: key)
        } catch {
            Self.logger.error("Failed to encode \(key, privacy: .public) (\(error.localizedDescription, privacy: .private))")
        }
    }

    private static let favoritesLock = NSLock()

    public func loadFavorites() -> [FavoriteLocation] {
        Self.favoritesLock.lock()
        defer { Self.favoritesLock.unlock() }
        guard let decoded = decodeCodable([FavoriteLocation].self, forKey: Keys.favorites) else {
            if defaults.object(forKey: Keys.favorites) != nil { foundUnreadableData = true }
            let strings = L10n.resources(for: appLanguage)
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
                    name: strings.tr("favorite.tokyo_station.name"),
                    subtitle: strings.tr("favorite.tokyo_station.subtitle"),
                    latitude: 35.681236,
                    longitude: 139.767125,
                    altitude: 10.0
                ),
                FavoriteLocation(
                    id: Self.starterTaipei101ID,
                    name: strings.tr("favorite.taipei_101.name"),
                    subtitle: strings.tr("favorite.taipei_101.subtitle"),
                    latitude: 25.033964,
                    longitude: 121.564468,
                    altitude: 12.0
                ),
            ]
        }
        // Saved at once, so a shortcut that loads its own store sees the same IDs.
        let repaired = BackupArchiveMerge.repairingIDs(decoded)
        if repaired != decoded { saveFavorites(repaired) }
        return repaired
    }

    public func saveFavorites(_ favorites: [FavoriteLocation]) {
        do {
            let repaired = BackupArchiveMerge.repairingIDs(favorites)
            let encoded = try JSONEncoder().encode(repaired)
            try backUpUndecodable([FavoriteLocation].self, forKey: Keys.favorites, named: "favorites")
            defaults.set(encoded, forKey: Keys.favorites)
        } catch {
            Self.logger.error("Failed to save favorites: \(error.localizedDescription, privacy: .private)")
        }
    }

    public func loadRecents() -> [RecentLocation] {
        decodeCodable([RecentLocation].self, forKey: Keys.recents) ?? []
    }

    public func saveRecents(_ recents: [RecentLocation]) {
        encodeCodable(Array(recents.prefix(30)), forKey: Keys.recents)
    }

    public func loadRecentSearches() -> [String] {
        defaults.stringArray(forKey: Keys.recentSearches) ?? []
    }

    public func saveRecentSearches(_ queries: [String]) {
        defaults.set(Array(queries.prefix(12)), forKey: Keys.recentSearches)
    }

    public func loadInterruptedSession() -> InterruptedSessionRecord? {
        decodeCodable(InterruptedSessionRecord.self, forKey: Keys.interruptedSession)
    }

    public func saveInterruptedSession(_ record: InterruptedSessionRecord?) {
        guard let record else {
            defaults.removeObject(forKey: Keys.interruptedSession)
            return
        }
        encodeCodable(record, forKey: Keys.interruptedSession)
    }

    public func loadCachedRealLocation(maxAgeSeconds: TimeInterval = 24 * 3600) -> TargetLocation? {
        guard let rec = decodeCodable(CachedRealLocationRecord.self, forKey: Keys.lastRealLocation),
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
        encodeCodable(rec, forKey: Keys.lastRealLocation)
    }

    // MARK: - Embedded MFi Signer (Read-Only)

    /// Loads the bundled signer without reading or writing credentials in UserDefaults.
    public func loadBundledMFiSigner() -> RLMFiSigner? {
        return try? RLMFiSigner.embeddedSigner()
    }
}
