import CoreLocation
import Foundation
import GeoKit
import XCTest
@testable import iReloc

final class StorageAndSecurityTests: XCTestCase {

    func testAppUpdateCheckerValidatedReleaseURLAndIdentity() {
        let validTagURL = "https://github.com/MAQSOODAWANhaha/iReloc/releases/tag/v1.2.3"
        XCTAssertEqual(
            AppUpdateChecker.validatedReleasePageURL(from: validTagURL).absoluteString,
            validTagURL
        )

        let fallback = AppUpdateChecker.githubReleasesPageURL
        XCTAssertEqual(AppUpdateChecker.validatedReleasePageURL(from: "javascript:alert(1)"), fallback)
        XCTAssertEqual(AppUpdateChecker.validatedReleasePageURL(from: "http://github.com/MAQSOODAWANhaha/iReloc/releases"), fallback)
        XCTAssertEqual(AppUpdateChecker.validatedReleasePageURL(from: "https://evil.example.com/releases"), fallback)
        XCTAssertEqual(AppUpdateChecker.validatedReleasePageURL(from: "https://github.com/otheruser/iReloc/releases"), fallback)

        let a = AppReleaseInfo(
            version: "1.2.0",
            title: "v1.2.0",
            body: "Notes",
            releasePageURL: fallback,
            publishedAt: "2026-01-01T00:00:00Z",
            fileSizeBytes: 1024
        )
        let b = AppReleaseInfo(
            version: "1.2.0",
            title: "v1.2.0",
            body: "Notes",
            releasePageURL: fallback,
            publishedAt: "2026-01-01T00:00:00Z",
            fileSizeBytes: 1024
        )
        XCTAssertEqual(a.id, "1.2.0")
        XCTAssertEqual(a, b)
    }

    func testBackupArchiveRejectsMissingSchemaOrVersionAndCapsRouteVertices() throws {
        let missingSchema = Data(#"{"version":1,"favorites":[],"savedRoutes":[]}"#.utf8)
        XCTAssertThrowsError(try iRelocBackupCodec.decode(data: missingSchema))

        let missingVersion = Data(#"{"schema":"ireloc.backup","favorites":[],"savedRoutes":[]}"#.utf8)
        XCTAssertThrowsError(try iRelocBackupCodec.decode(data: missingVersion))

        // Encode a route exceeding maxRouteVertices (2000) and verify import simplifies it
        var points: [RoutePoint] = []
        points.reserveCapacity(2_500)
        for i in 0..<2_500 {
            let t = Double(i) * 0.0001
            points.append(RoutePoint(latitude: 37.33 + t * 0.1, longitude: -122.01 + sin(t * 20.0) * 0.001))
        }
        let largeRoute = SavedRoute(
            name: "Dense Track",
            waypoints: [
                RouteWaypoint(name: "Start", latitude: points.first!.latitude, longitude: points.first!.longitude),
                RouteWaypoint(name: "End", latitude: points.last!.latitude, longitude: points.last!.longitude),
            ],
            points: points,
            preset: .cycling,
            speedMetersPerSecond: 6.0,
            loopMode: .once,
            totalDistanceMeters: RouteGeometry.totalDistance(of: points)
        )
        let encoded = try iRelocBackupCodec.encode(favorites: [], savedRoutes: [largeRoute])
        let decoded = try iRelocBackupCodec.decode(data: encoded)
        XCTAssertEqual(decoded.savedRoutes.count, 1)
        XCTAssertLessThanOrEqual(decoded.savedRoutes[0].points.count, iRelocBackupCodec.maxRouteVertices)
        XCTAssertGreaterThanOrEqual(decoded.savedRoutes[0].points.count, 2)
    }

    func testCoordinateTransformBD09AndGCJ02SymmetryAcrossRegions() {
        // Mainland China (Beijing)
        let bjWGS = CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074)
        let bjBD = CoordinateTransform.wgs84ToBD09(lat: bjWGS.latitude, lon: bjWGS.longitude)
        let bjBack = CoordinateTransform.bd09ToWGS84(lat: bjBD.latitude, lon: bjBD.longitude)
        XCTAssertEqual(bjBack.latitude, bjWGS.latitude, accuracy: 1e-4)
        XCTAssertEqual(bjBack.longitude, bjWGS.longitude, accuracy: 1e-4)

        let bjGCJ = CoordinateTransform.wgs84ToGCJ02(lat: bjWGS.latitude, lon: bjWGS.longitude)
        let bjBDFromGCJ = CoordinateTransform.gcj02ToBD09(lat: bjGCJ.latitude, lon: bjGCJ.longitude)
        let bjGCJBack = CoordinateTransform.bd09ToGCJ02(lat: bjBDFromGCJ.latitude, lon: bjBDFromGCJ.longitude)
        XCTAssertEqual(bjGCJBack.latitude, bjGCJ.latitude, accuracy: 1e-4)
        XCTAssertEqual(bjGCJBack.longitude, bjGCJ.longitude, accuracy: 1e-4)

        // Exempt / Overseas regions must remain symmetric under BD09 <-> GCJ02 <-> WGS84
        let outsidePoints: [(Double, Double)] = [
            (22.3193, 114.1694),  // Hong Kong
            (22.1987, 113.5439),  // Macau
            (35.6812, 139.7671),  // Tokyo
            (37.3346, -122.0091), // Cupertino
        ]
        for (lat, lon) in outsidePoints {
            let bd = CoordinateTransform.wgs84ToBD09(lat: lat, lon: lon)
            let wgs = CoordinateTransform.bd09ToWGS84(lat: bd.latitude, lon: bd.longitude)
            XCTAssertEqual(wgs.latitude, lat, accuracy: 1e-5)
            XCTAssertEqual(wgs.longitude, lon, accuracy: 1e-5)

            let gcjFromBD = CoordinateTransform.bd09ToGCJ02(lat: bd.latitude, lon: bd.longitude)
            let bdAgain = CoordinateTransform.gcj02ToBD09(lat: gcjFromBD.latitude, lon: gcjFromBD.longitude)
            XCTAssertEqual(bdAgain.latitude, bd.latitude, accuracy: 1e-5)
            XCTAssertEqual(bdAgain.longitude, bd.longitude, accuracy: 1e-5)
        }
    }

    private func makeStoreLocation() throws -> (suite: UserDefaults, routes: URL) {
        let name = "com.ireloc.tests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        return (suite, directory.appendingPathComponent("saved_routes.json"))
    }

    private func makeEmptyRoute(_ name: String) -> SavedRoute {
        SavedRoute(name: name, waypoints: [], points: [], preset: .walking,
                   speedMetersPerSecond: 1.5, loopMode: .once, totalDistanceMeters: 0)
    }

    func testDriftNudgePreferenceDefaultsOffAndPersistsInItsOwnSuite() throws {
        let (suite, routes) = try makeStoreLocation()
        let store = AppDataStore(defaults: suite, savedRoutesFileURL: routes)
        XCTAssertFalse(store.driftNudgesEnabled)
        store.driftNudgesEnabled = false
        XCTAssertFalse(AppDataStore(defaults: suite, savedRoutesFileURL: routes).driftNudgesEnabled)
        XCTAssertFalse(store.microJitterEnabled)
        store.driftNudgesEnabled = true
        XCTAssertTrue(AppDataStore(defaults: suite, savedRoutesFileURL: routes).driftNudgesEnabled)
    }

    func testUnreadableFavoritesAreBackedUpBeforeTheNextSave() throws {
        let (suite, routes) = try makeStoreLocation()
        let backup = routes.deletingLastPathComponent().appendingPathComponent("favorites.corrupt.json")
        let store = AppDataStore(defaults: suite, savedRoutesFileURL: routes)
        let starters = store.loadFavorites()
        XCTAssertFalse(store.foundUnreadableData)
        let favorite = FavoriteLocation(name: "Saved", latitude: 1, longitude: 2)
        store.saveFavorites([favorite])

        var invalid = favorite
        invalid.altitude = .nan
        store.saveFavorites([invalid])
        XCTAssertEqual(store.loadFavorites(), [favorite])
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))

        let corrupt = Data("invalid JSON".utf8)
        suite.set(corrupt, forKey: "ireloc.favorites")
        XCTAssertEqual(store.loadFavorites(), starters)
        XCTAssertTrue(store.foundUnreadableData)
        XCTAssertEqual(suite.data(forKey: "ireloc.favorites"), corrupt)
        store.saveFavorites([])
        XCTAssertTrue(store.loadFavorites().isEmpty)
        XCTAssertEqual(try Data(contentsOf: backup), corrupt)
    }

    func testRepeatedIDsAreRepairedOnceWhenLoading() throws {
        let (suite, routes) = try makeStoreLocation()
        let route = makeEmptyRoute("Home")
        var otherRoute = route
        otherRoute.name = "Work"
        let place = FavoriteLocation(name: "Home", latitude: 1, longitude: 1, altitude: 0)
        var otherPlace = place
        otherPlace.name = "Work"
        try FileManager.default.createDirectory(
            at: routes.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try JSONEncoder().encode([route, route, otherRoute]).write(to: routes)
        suite.set(try JSONEncoder().encode([place, place, otherPlace]), forKey: "ireloc.favorites")

        let store = AppDataStore(defaults: suite, savedRoutesFileURL: routes)
        let loadedRoutes = store.loadSavedRoutes(), loadedPlaces = store.loadFavorites()
        XCTAssertEqual(loadedRoutes.map(\.name), ["Home", "Work"])
        XCTAssertEqual(loadedRoutes.first?.id, route.id)
        XCTAssertNotEqual(loadedRoutes.last?.id, route.id)
        XCTAssertEqual(loadedPlaces.map(\.name), ["Home", "Work"])
        XCTAssertEqual(loadedPlaces.first?.id, place.id)
        XCTAssertNotEqual(loadedPlaces.last?.id, place.id)
        XCTAssertFalse(store.foundUnreadableData)

        // The new IDs were saved, so another store agrees.
        let reloaded = AppDataStore(defaults: suite, savedRoutesFileURL: routes)
        XCTAssertEqual(reloaded.loadSavedRoutes(), loadedRoutes)
        XCTAssertEqual(reloaded.loadFavorites(), loadedPlaces)
    }

    func testSaveRepairsRepeatedIDsBeforeWriting() throws {
        let (suite, routes) = try makeStoreLocation()
        let route = makeEmptyRoute("Home")
        var otherRoute = route
        otherRoute.name = "Work"
        let favorite = FavoriteLocation(name: "Home", latitude: 1, longitude: 1, altitude: 0)
        var otherFavorite = favorite
        otherFavorite.name = "Work"
        let store = AppDataStore(defaults: suite, savedRoutesFileURL: routes)

        store.saveSavedRoutes([route, route, otherRoute])
        store.flushSavedRoutesSync()
        XCTAssertEqual(store.loadSavedRoutes().map(\.name), ["Home", "Work"])
        XCTAssertEqual(Set(store.loadSavedRoutes().map(\.id)).count, 2)

        store.saveFavorites([favorite, favorite, otherFavorite])
        XCTAssertEqual(store.loadFavorites().map(\.name), ["Home", "Work"])
        XCTAssertEqual(Set(store.loadFavorites().map(\.id)).count, 2)
    }

    func testFavoritesAreNotOverwrittenWhenTheBackupFails() throws {
        let (suite, routes) = try makeStoreLocation()
        // A file where the directory should be makes every backup fail.
        let blocked = routes.deletingLastPathComponent()
        try Data().write(to: blocked)
        let store = AppDataStore(defaults: suite, savedRoutesFileURL: routes)
        let corrupt = Data("invalid JSON".utf8)
        suite.set(corrupt, forKey: "ireloc.favorites")
        store.saveFavorites([])
        XCTAssertEqual(suite.data(forKey: "ireloc.favorites"), corrupt)
    }

    func testUnreadableRouteFilesAreKeptSeparatelyAndNeverReplaced() throws {
        let (suite, routes) = try makeStoreLocation()
        let directory = routes.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (index, name) in ["saved_routes.corrupt.json", "saved_routes.corrupt-2.json"].enumerated() {
            let corrupt = Data("damaged \(index)".utf8)
            try corrupt.write(to: routes)
            let store = AppDataStore(defaults: suite, savedRoutesFileURL: routes)
            XCTAssertTrue(store.loadSavedRoutes().isEmpty)
            XCTAssertTrue(store.foundUnreadableData)
            XCTAssertEqual(try Data(contentsOf: routes), corrupt)

            // Another store in the process can be the one that saves next.
            let route = makeEmptyRoute("New")
            let writer = AppDataStore(defaults: suite, savedRoutesFileURL: routes)
            writer.saveSavedRoutes([route])
            writer.flushSavedRoutesSync()
            XCTAssertEqual(writer.loadSavedRoutes().map(\.id), [route.id])
            XCTAssertFalse(writer.foundUnreadableData)
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(name)), corrupt)
        }
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("saved_routes.corrupt.json")),
                       Data("damaged 0".utf8))
    }

    func testLegacyRoutesMigrateWithoutReplacingAnUnreadableFile() throws {
        let (suite, routes) = try makeStoreLocation()
        let directory = routes.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let corrupt = Data("damaged".utf8)
        try corrupt.write(to: routes)
        let route = makeEmptyRoute("Legacy")
        suite.set(try JSONEncoder().encode([route]), forKey: "ireloc.savedRoutes")
        let store = AppDataStore(defaults: suite, savedRoutesFileURL: routes)
        XCTAssertEqual(store.loadSavedRoutes().map(\.id), [route.id])
        XCTAssertNil(suite.data(forKey: "ireloc.savedRoutes"))
        XCTAssertEqual(store.loadSavedRoutes().map(\.id), [route.id])
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("saved_routes.corrupt.json")), corrupt)

        let damagedLegacy = Data("damaged legacy".utf8)
        suite.set(damagedLegacy, forKey: "ireloc.savedRoutes")
        store.saveSavedRoutes([])
        store.flushSavedRoutesSync()
        XCTAssertNil(suite.data(forKey: "ireloc.savedRoutes"))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("saved_routes_legacy.corrupt.json")), damagedLegacy)
    }

    func testStoresKeepSeparateRouteFilesAndLanguages() throws {
        let (first, firstURL) = try makeStoreLocation()
        let (second, secondURL) = try makeStoreLocation()
        XCTAssertEqual(AppDataStore().routesFileURL?.lastPathComponent, "saved_routes.json")
        let a = AppDataStore(defaults: first, savedRoutesFileURL: firstURL)
        let b = AppDataStore(defaults: second, savedRoutesFileURL: secondURL)
        let route = makeEmptyRoute("Private route")
        a.saveSavedRoutes([route])
        a.flushSavedRoutesSync()
        XCTAssertEqual(a.loadSavedRoutes().map(\.id), [route.id])
        XCTAssertTrue(b.loadSavedRoutes().isEmpty)

        let standardLanguage = L10n.currentLanguage
        a.appLanguage = .ja
        b.appLanguage = .en
        XCTAssertEqual(a.loadFavorites().dropFirst().first?.name, "東京駅")
        XCTAssertEqual(b.loadFavorites().dropFirst().first?.name, "Tokyo Station")
        XCTAssertEqual(L10n.currentLanguage, standardLanguage)
    }

    func testAppDataStoreValidatesTargetLocationAndPersistsSavedRoutesAsync() throws {
        let suiteName = "com.ireloc.tests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let routesURL = tempDir.appendingPathComponent("saved_routes.json", isDirectory: false)
        addTeardownBlock {
            suite.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let store = AppDataStore(defaults: suite, savedRoutesFileURL: routesURL)
        let validLoc = TargetLocation(latitude: 51.3721, longitude: -0.0728, altitude: 42.0)
        store.lastTargetLocation = validLoc

        // Invalid NaN or out-of-range assignment must be ignored
        store.lastTargetLocation = TargetLocation(latitude: .nan, longitude: 0, altitude: 10)
        store.lastTargetLocation = TargetLocation(latitude: 95.0, longitude: 185.0, altitude: 10)
        XCTAssertEqual(store.lastTargetLocation.latitude, validLoc.latitude, accuracy: 1e-6)
        XCTAssertEqual(store.lastTargetLocation.longitude, validLoc.longitude, accuracy: 1e-6)

        let route = SavedRoute(
            name: "Isolated Test Route",
            waypoints: [
                RouteWaypoint(name: "A", latitude: 37.3346, longitude: -122.0090),
                RouteWaypoint(name: "B", latitude: 37.3360, longitude: -122.0070),
            ],
            points: [
                RoutePoint(latitude: 37.3346, longitude: -122.0090),
                RoutePoint(latitude: 37.3360, longitude: -122.0070),
            ],
            preset: .walking,
            speedMetersPerSecond: 1.5,
            loopMode: .once,
            totalDistanceMeters: 235.0
        )
        store.saveSavedRoutes([route])
        store.flushSavedRoutesSync()

        let reloaded = AppDataStore(defaults: suite, savedRoutesFileURL: routesURL).loadSavedRoutes()
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded.first?.name, "Isolated Test Route")
    }

    func testSavedRoutesShareInFlightAndPendingWritesOnlyForTheSameFile() throws {
        let suiteName = "com.ireloc.tests.race.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let routesURL = tempDir.appendingPathComponent("saved_routes.json", isDirectory: false)
        addTeardownBlock {
            suite.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        func makeRoute(index: Int) -> SavedRoute {
            let offset = Double(index) * 0.001
            return SavedRoute(
                name: "Route \(index)",
                waypoints: [
                    RouteWaypoint(name: "A", latitude: 37.33 + offset, longitude: -122.01),
                    RouteWaypoint(name: "B", latitude: 37.34 + offset, longitude: -122.00),
                ],
                points: [
                    RoutePoint(latitude: 37.33 + offset, longitude: -122.01),
                    RoutePoint(latitude: 37.34 + offset, longitude: -122.00),
                ],
                preset: .running,
                speedMetersPerSecond: 3.0,
                loopMode: .once,
                totalDistanceMeters: 1500.0
            )
        }

        let reader = AppDataStore(defaults: suite, savedRoutesFileURL: routesURL)
        let initial = makeRoute(index: 0)
        reader.saveSavedRoutes([initial])
        reader.flushSavedRoutesSync()

        let encoding = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let writer = AppDataStore(defaults: suite, savedRoutesFileURL: routesURL) { routes in
            encoding.signal()
            guard resume.wait(timeout: .now() + 10) == .success else {
                XCTFail("Timed out waiting to resume route encoding")
                throw CocoaError(.fileWriteUnknown)
            }
            return try JSONEncoder().encode(routes)
        }
        // Pause after the queue has claimed its snapshot but before it can update the file.
        // Wait on the same utility QoS as the route writer so the test thread does not invert priority.
        let inFlight = makeRoute(index: 1)
        writer.saveSavedRoutes([inFlight])
        let pausedChecks = expectation(description: "paused route encoding checks")
        DispatchQueue.global(qos: .utility).async {
            defer {
                resume.signal()
                pausedChecks.fulfill()
            }
            XCTAssertEqual(encoding.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(writer.loadSavedRoutes().map(\.id), [inFlight.id])
            XCTAssertEqual(reader.loadSavedRoutes().map(\.id), [inFlight.id])

            let otherURL = tempDir.appendingPathComponent("other.json")
            let other = AppDataStore(defaults: suite, savedRoutesFileURL: otherURL)
            XCTAssertTrue(other.loadSavedRoutes().isEmpty)

            let newer = makeRoute(index: 2)
            reader.saveSavedRoutes([newer])
            XCTAssertEqual(writer.loadSavedRoutes().map(\.id), [newer.id])
            let shortcutReader = AppDataStore(defaults: suite, savedRoutesFileURL: routesURL)
            XCTAssertEqual(shortcutReader.loadSavedRoutes().map(\.id), [newer.id])
            AppDataStore(defaults: suite, savedRoutesFileURL: routesURL).saveSavedRoutes([])
            XCTAssertTrue(reader.loadSavedRoutes().isEmpty)
            XCTAssertTrue(writer.loadSavedRoutes().isEmpty)
            do {
                let onDisk = try JSONDecoder().decode([SavedRoute].self, from: Data(contentsOf: routesURL))
                XCTAssertEqual(onDisk.map(\.id), [initial.id])
            } catch {
                XCTFail("Failed to read paused route file: \(error)")
            }
        }
        wait(for: [pausedChecks], timeout: 15)

        reader.flushSavedRoutesSync()
        let onDisk = try JSONDecoder().decode([SavedRoute].self, from: Data(contentsOf: routesURL))
        XCTAssertTrue(onDisk.isEmpty)
        XCTAssertTrue(AppDataStore(defaults: suite, savedRoutesFileURL: routesURL).loadSavedRoutes().isEmpty)
    }

    func testSearchResponseCacheLRUPromotion() async {
        let cache = SearchResponseCache(maxEntries: 2, ttl: 60.0)
        func makeResult(_ name: String) -> [PlaceSearchResult] {
            [PlaceSearchResult(
                id: name,
                name: name,
                address: nil,
                latitude: 37.33,
                longitude: -122.01,
                isoCountryCode: "US",
                isPureWGS84: true,
                isOSMResult: false
            )]
        }

        await cache.set("k1", results: makeResult("Place 1"))
        await cache.set("k2", results: makeResult("Place 2"))
        // Access k1 so k2 becomes least-recently-used
        let hit1 = await cache.get("k1")
        XCTAssertEqual(hit1?.first?.name, "Place 1")

        await cache.set("k3", results: makeResult("Place 3"))
        let k1After = await cache.get("k1")
        let k2After = await cache.get("k2")
        let k3After = await cache.get("k3")
        XCTAssertNotNil(k1After)
        XCTAssertNil(k2After)
        XCTAssertNotNil(k3After)
    }

    func testSearchQueryNormalizerPreservesEmbeddedCountryNames() {
        let preserved = SearchQueryNormalizer.normalizeForGlobalSearch("ICBC 中国银行")
        XCTAssertTrue(preserved.contains("中国银行"))

        let normalized = SearchQueryNormalizer.normalizeForGlobalSearch("85 Westcombe Ave, Croydon 英国")
        XCTAssertTrue(normalized.contains("United Kingdom"))
    }

    func testGPXExportFiltersNonFiniteAndOutOfRangePoints() throws {
        let points = [
            RoutePoint(latitude: 51.3721, longitude: -0.0728, altitude: 40.0),
            RoutePoint(latitude: .nan, longitude: -0.0700, altitude: 40.0),
            RoutePoint(latitude: 95.0, longitude: -0.0700, altitude: 40.0),
            RoutePoint(latitude: 51.3750, longitude: 185.0, altitude: 40.0),
            RoutePoint(latitude: 51.3750, longitude: -0.0695, altitude: 45.0),
        ]
        let gpx = GPXCodec.exportRoute(name: "Filtered Track", points: points)
        let parsed = try GPXCodec.parse(data: gpx)
        XCTAssertEqual(parsed.points.count, 2)
        XCTAssertEqual(parsed.points[0].latitude, 51.3721, accuracy: 1e-5)
        XCTAssertEqual(parsed.points[1].longitude, -0.0695, accuracy: 1e-5)
    }
}
