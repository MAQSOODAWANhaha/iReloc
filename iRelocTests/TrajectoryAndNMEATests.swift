import XCTest
@testable import iReloc

final class TrajectoryAndNMEATests: XCTestCase {

    private func hasValidNMEAChecksum(_ sentence: String) -> Bool {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("$"), let starIndex = trimmed.firstIndex(of: "*") else {
            return false
        }
        let body = String(trimmed[trimmed.index(after: trimmed.startIndex)..<starIndex])
        let expectedHex = String(trimmed[trimmed.index(after: starIndex)...])
        var checksum: UInt8 = 0
        for byte in body.utf8 {
            checksum ^= byte
        }
        return String(format: "%02X", checksum) == expectedHex.uppercased()
    }

    func testNMEAGeneratorProducesValidChecksumsAndVoidSentences() throws {
        let location = TargetLocation(
            latitude: 51.3721,
            longitude: -0.0728,
            altitude: 42.5,
            speedKnots: 5.2,
            courseDegrees: 123.4
        )
        let sentences = try NMEAGenerator.locationSentences(for: location, at: Date(timeIntervalSince1970: 1_700_000_000))
        let gga = try XCTUnwrap(sentences[1])
        let rmc = try XCTUnwrap(sentences[2])

        XCTAssertTrue(gga.hasPrefix("$GPGGA,"))
        XCTAssertTrue(rmc.hasPrefix("$GPRMC,"))
        XCTAssertTrue(hasValidNMEAChecksum(gga))
        XCTAssertTrue(hasValidNMEAChecksum(rmc))
        XCTAssertTrue(gga.contains(",N,") && gga.contains(",W,"))

        let voidSentences = NMEAGenerator.voidLocationSentences(at: Date(timeIntervalSince1970: 1_700_000_000))
        let voidGGA = try XCTUnwrap(voidSentences[1])
        let voidRMC = try XCTUnwrap(voidSentences[2])
        XCTAssertTrue(hasValidNMEAChecksum(voidGGA))
        XCTAssertTrue(hasValidNMEAChecksum(voidRMC))
        XCTAssertTrue(voidGGA.contains(",99.9,"))
        XCTAssertTrue(voidRMC.contains(",V,"))
    }

    func testTrajectoryDriverClampsNaNSpeedAndSlowsForSharpTurn() throws {
        // L-shaped ~240m track with a 90° bend in the middle
        let points = [
            RoutePoint(latitude: 37.3300, longitude: -122.0100),
            RoutePoint(latitude: 37.3310, longitude: -122.0100),
            RoutePoint(latitude: 37.3310, longitude: -122.0085)
        ]
        let driver = try XCTUnwrap(
            TrajectoryDriver(
                points: points,
                preset: .driving,
                speedMetersPerSecond: 15.0,
                loopMode: .once,
                realisticMotionEnabled: true,
                waitForStartLock: false,
                briefStopsEnabled: false
            )
        )

        // NaN speed must fall back to range lower bound instead of corrupting kinematics
        driver.setTargetSpeed(.nan)
        let afterNaN = driver.advance(toMonotonicTime: 100.0, stationaryJitter: false)
        XCTAssertTrue(afterNaN.progress.currentSpeedMps.isFinite)
        XCTAssertGreaterThan(afterNaN.progress.currentSpeedMps, 0.0)

        // Restore fast driving speed and advance toward the 90° corner (~111m ahead)
        driver.setTargetSpeed(15.0)
        var t = 101.0
        var minSpeedNearTurn = Double.greatestFiniteMagnitude
        for _ in 0..<14 {
            t += 1.0
            let step = driver.advance(toMonotonicTime: t, stationaryJitter: false)
            XCTAssertTrue(step.location.latitude.isFinite)
            XCTAssertTrue(step.location.longitude.isFinite)
            if step.progress.traveledMeters > 70 && step.progress.traveledMeters < 130 {
                minSpeedNearTurn = min(minSpeedNearTurn, step.progress.currentSpeedMps)
            }
        }
        // Corner look-ahead should decelerate well below 15.0 m/s
        XCTAssertLessThan(minSpeedNearTurn, 13.0)
    }

    func testJoystickDriverClampsNaNSpeedAndAdvancesUnderCruiseLock() {
        let initial = TargetLocation(latitude: 37.3346, longitude: -122.0090)
        let driver = JoystickDriver(
            initialLocation: initial,
            maxSpeedMps: 5.0,
            realisticMotionEnabled: false,
            waitForStartLock: false
        )

        // NaN max speed must remain finite
        driver.setMaxSpeed(.nan)
        _ = driver.setInput(magnitude: 1.0, headingDegrees: 0.0)
        let first = driver.advance(toMonotonicTime: 10.0, stationaryJitter: false)
        XCTAssertTrue(first.location.latitude.isFinite)

        // Set 5.0 m/s northbound and advance 2 seconds
        driver.setMaxSpeed(5.0)
        _ = driver.setInput(magnitude: 1.0, headingDegrees: 0.0)
        _ = driver.advance(toMonotonicTime: 11.0, stationaryJitter: false)
        let moved = driver.advance(toMonotonicTime: 13.0, stationaryJitter: false)
        XCTAssertGreaterThan(moved.location.latitude, initial.latitude)
        XCTAssertGreaterThan(moved.progress.traveledMeters, 1.0)
    }
}
