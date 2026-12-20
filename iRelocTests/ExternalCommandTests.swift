import XCTest
@testable import iReloc

final class ExternalCommandTests: XCTestCase {
    private func parse(_ text: String) throws -> ExternalCommand? {
        ExternalCommand(url: try XCTUnwrap(URL(string: text)))
    }

    func testCommandsAreParsedOnceWithTheirOptions() throws {
        XCTAssertNil(try parse("https://start?lat=1&lon=2"))
        XCTAssertNil(try parse("ireloc://erase"))
        XCTAssertEqual(try parse("IRELOC://Refresh"), .refresh)
        XCTAssertEqual(try parse("ireloc://stop"), .stop(refresh: false))
        XCTAssertEqual(try parse("ireloc://stop?refresh=1"), .stop(refresh: true))
        XCTAssertEqual(
            try parse("ireloc://route?name=Loop&speed=2.5&refresh=0"),
            .route(SavedItemReference(id: nil, name: "Loop"), speed: 2.5, refresh: .disabled)
        )
        XCTAssertEqual(
            try parse("ireloc://favorite?id=A&refresh=1"),
            .favorite(SavedItemReference(id: "A", name: nil), refresh: .explicit)
        )
        XCTAssertEqual(
            try parse("ireloc://favorite?id=A&name=%20"),
            .favorite(SavedItemReference(id: "A", name: nil), refresh: .automatic)
        )
        XCTAssertEqual(
            try parse("ireloc://start?LAT=1.50&lon=2&gcj02=TRUE&name=Pier"),
            .start(CoordinateRequest(latitude: 1.5, longitude: 2, altitude: nil, isGCJ02: true),
                   name: "Pier", coordinateText: "1.50, 2", refresh: .automatic)
        )
    }

    func testCoordinatesAreCheckedBeforeUse() throws {
        XCTAssertNil(CoordinateRequest(latitude: nil, longitude: 2).location(defaultAltitude: 0))
        XCTAssertNil(CoordinateRequest(latitude: .nan, longitude: 2).location(defaultAltitude: 0))
        XCTAssertNil(CoordinateRequest(latitude: 90.1, longitude: 2).location(defaultAltitude: 0))
        XCTAssertNil(CoordinateRequest(latitude: 1, longitude: -180.1).location(defaultAltitude: 0))

        let unknown = CoordinateRequest(latitude: 1, longitude: 2, altitude: .infinity)
        XCTAssertTrue(unknown.needsAltitude)
        XCTAssertEqual(try XCTUnwrap(unknown.location(defaultAltitude: 12)).altitude, 12)
        let high = CoordinateRequest(latitude: 1, longitude: 2, altitude: 90_000)
        XCTAssertFalse(high.needsAltitude)
        XCTAssertEqual(try XCTUnwrap(high.location(defaultAltitude: 12)).altitude, 50_000)

        let shifted = CoordinateRequest(latitude: 31.2304, longitude: 121.4737, isGCJ02: true)
        let wgs = try XCTUnwrap(shifted.location(defaultAltitude: 0))
        XCTAssertEqual(wgs.latitude, 31.2324, accuracy: 0.001)
        XCTAssertEqual(wgs.longitude, 121.4692, accuracy: 0.001)
    }

    func testConfirmationFallbackUsesIDWhenNameCannotBeResolved() throws {
        let command = try XCTUnwrap(parse("ireloc://favorite?id=favorite-id&name=Wrong%20Place"))
        let summary = command.summary(in: L10n.resources(for: .en))
        XCTAssertTrue(summary.contains("favorite-id"))
        XCTAssertFalse(summary.contains("Wrong Place"))
    }
}
