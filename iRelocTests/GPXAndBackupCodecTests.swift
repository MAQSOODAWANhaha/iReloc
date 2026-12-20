import GeoKit
import XCTest
@testable import iReloc

final class GPXAndBackupCodecTests: XCTestCase {

    func testGPXExportAndImportRoundTrip() throws {
        let points = [
            RoutePoint(latitude: 51.3721, longitude: -0.0728, altitude: 45.0),
            RoutePoint(latitude: 51.3735, longitude: -0.0710, altitude: 47.0),
            RoutePoint(latitude: 51.3750, longitude: -0.0695, altitude: 50.0)
        ]
        let waypoints = [
            RouteWaypoint(name: "Start", latitude: 51.3721, longitude: -0.0728, altitude: 45.0),
            RouteWaypoint(name: "Finish", latitude: 51.3750, longitude: -0.0695, altitude: 50.0)
        ]

        let data = GPXCodec.exportRoute(
            name: "Croydon Loop",
            points: points,
            waypoints: waypoints,
            speedMetersPerSecond: 3.0
        )
        let imported = try GPXCodec.parse(data: data)

        XCTAssertEqual(imported.name, "Croydon Loop")
        XCTAssertEqual(imported.points.count, 3)
        XCTAssertEqual(imported.waypoints.count, 2)
        XCTAssertTrue(imported.hasElevation)
        XCTAssertEqual(imported.points[0].latitude, 51.3721, accuracy: 1e-5)
        XCTAssertEqual(imported.points[2].longitude, -0.0695, accuracy: 1e-5)
    }

    func testGPXParserRejectsInternalDTDEntities() {
        let maliciousGPX = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE gpx [
          <!ENTITY xxe "51.5">
        ]>
        <gpx version="1.1"><trk><trkseg><trkpt lat="51.5" lon="-0.1"/></trkseg></trk></gpx>
        """
        let data = Data(maliciousGPX.utf8)
        XCTAssertThrowsError(try GPXCodec.parse(data: data)) { error in
            guard case GPXCodecError.invalidXML = error else {
                XCTFail("Expected GPXCodecError.invalidXML, got \(error)")
                return
            }
        }
    }

    func testL10nParseDoubleHandlesThousandsSeparatorsDecimalCommasAndArabicDigits() {
        // Thousands grouping must stay intact
        XCTAssertEqual(L10n.parseDouble("1,200") ?? -1, 1200.0, accuracy: 1e-9)
        XCTAssertEqual(L10n.parseDouble("1,200,500") ?? -1, 1200500.0, accuracy: 1e-9)

        // European decimal comma when fractional length != 3
        XCTAssertEqual(L10n.parseDouble("37,3346") ?? -1, 37.3346, accuracy: 1e-9)
        XCTAssertEqual(L10n.parseDouble("-0,0728") ?? -1, -0.0728, accuracy: 1e-9)

        // Arabic-Indic numerals & Unicode minus
        XCTAssertEqual(L10n.parseDouble("−٣٧.٣٣٤٦") ?? -1, -37.3346, accuracy: 1e-9)
    }

    func testBackupArchiveCodecValidRoundTripAndSchemaVersionGuards() throws {
        let favorite = FavoriteLocation(
            name: "Croydon",
            subtitle: "85 Westcombe Ave",
            group: "UK",
            latitude: 51.3721,
            longitude: -0.0728,
            altitude: 42.0
        )
        let route = SavedRoute(
            name: "Morning Run",
            waypoints: [
                RouteWaypoint(name: "A", latitude: 37.3346, longitude: -122.0090),
                RouteWaypoint(name: "B", latitude: 37.3360, longitude: -122.0070)
            ],
            points: [
                RoutePoint(latitude: 37.3346, longitude: -122.0090),
                RoutePoint(latitude: 37.3360, longitude: -122.0070)
            ],
            preset: .running,
            speedMetersPerSecond: 3.0,
            loopMode: .once,
            totalDistanceMeters: 235.0
        )

        let data = try iRelocBackupCodec.encode(favorites: [favorite], savedRoutes: [route])
        let decoded = try iRelocBackupCodec.decode(data: data)

        XCTAssertEqual(decoded.schema, iRelocBackupArchive.currentSchema)
        XCTAssertEqual(decoded.version, iRelocBackupArchive.currentVersion)
        XCTAssertEqual(decoded.favorites.count, 1)
        XCTAssertEqual(decoded.savedRoutes.count, 1)
        XCTAssertEqual(decoded.favorites[0].name, "Croydon")

        // Wrong schema must be rejected
        let wrongSchemaJSON = """
        {
          "schema": "other.app.backup",
          "version": 1,
          "exportedAt": "2026-01-01T00:00:00Z",
          "favorites": [],
          "savedRoutes": []
        }
        """
        XCTAssertThrowsError(try iRelocBackupCodec.decode(data: Data(wrongSchemaJSON.utf8)))

        // Future unsupported version must be rejected
        let futureVersionJSON = """
        {
          "schema": "\(iRelocBackupArchive.currentSchema)",
          "version": \(iRelocBackupArchive.currentVersion + 1),
          "exportedAt": "2026-01-01T00:00:00Z",
          "favorites": [],
          "savedRoutes": []
        }
        """
        XCTAssertThrowsError(try iRelocBackupCodec.decode(data: Data(futureVersionJSON.utf8)))
    }

    private func route(_ speed: Double, id: UUID = UUID(), name: String = "Home", length: Double = 1_100) -> SavedRoute {
        SavedRoute(
            id: id, name: name, waypoints: [],
            points: [RoutePoint(latitude: 1, longitude: 1), RoutePoint(latitude: 1.01, longitude: 1)],
            preset: .walking, speedMetersPerSecond: speed, loopMode: .once, totalDistanceMeters: length
        )
    }

    func testImportingAnUnchangedBackupKeepsSimilarItems() {
        let routes = [route(1.4), route(5)]
        let sameRoutes = BackupArchiveMerge.routes(routes, into: routes)
        XCTAssertEqual(sameRoutes.items, routes)
        XCTAssertEqual([sameRoutes.added, sameRoutes.updated], [0, 0])

        let favorites = [0.0, 0.00005].map { FavoriteLocation(name: "Home", latitude: 1 + $0, longitude: 1, altitude: 0) }
        let sameFavorites = BackupArchiveMerge.favorites(favorites, into: favorites)
        XCTAssertEqual(sameFavorites.items, favorites)
        XCTAssertEqual([sameFavorites.added, sameFavorites.updated], [0, 0])

        // Restoring on another device must not merge the two copies either.
        XCTAssertEqual(BackupArchiveMerge.routes(routes, into: []).items, routes)
        XCTAssertEqual(BackupArchiveMerge.favorites(favorites, into: []).items, favorites)
    }

    func testBackupMatchesByIDBeforeSimilarity() {
        let first = route(1), second = route(2), edited = route(3, id: second.id), foreign = route(4)
        // The similar route comes first in the backup, but may not take the place that the ID claims.
        let result = BackupArchiveMerge.routes([foreign, edited], into: [second, first])
        XCTAssertEqual(result.items, [edited, foreign])
        XCTAssertEqual([result.added, result.updated], [0, 2])

        let extra = route(5)
        let overflow = BackupArchiveMerge.routes([foreign, extra], into: [first])
        XCTAssertEqual(overflow.items, [foreign, extra])
        XCTAssertEqual([overflow.added, overflow.updated], [1, 1])

        let unrelated = [route(6, name: "Work"), route(7, length: 1_200)]
        XCTAssertEqual(BackupArchiveMerge.routes(unrelated, into: [first]).items, [first] + unrelated)
    }

    func testBackupWithRepeatedIDsProducesUniqueItems() {
        let original = route(1)
        let renamed = route(1, id: original.id, name: "Work")
        let result = BackupArchiveMerge.routes([original, original, renamed], into: [])
        XCTAssertEqual(result.items.map(\.name), ["Home", "Work"])
        XCTAssertEqual(Set(result.items.map(\.id)).count, 2)
        XCTAssertEqual(result.items[0], original)
    }
}
