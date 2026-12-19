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
}
