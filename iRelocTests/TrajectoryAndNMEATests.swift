import GeoKit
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

    func testMotionStartDistanceBoundaryRemainsStrict() {
        func sample(_ distance: Double) -> LocationFixAssessment {
            LocationFixAssessment(
                range: .far, accessory: true, simulated: false, horizontal: 5, vertical: 9.5,
                age: 0, distance: distance, tolerance: 25, increases: 0,
                subscribed: true, hasAcknowledgement: true, frozen: false
            )
        }
        XCTAssertEqual(sample(25).reason, .outsideTarget)
        XCTAssertEqual(sample(24.99).reason, .matched)
    }

    func testTrajectoryRelockDoesNotIntegrateWaitingTimeOrClearManualPause() throws {
        let driver = try XCTUnwrap(TrajectoryDriver(
            points: [RoutePoint(latitude: 37, longitude: -122), RoutePoint(latitude: 37.01, longitude: -122)],
            preset: .walking, speedMetersPerSecond: 1.5, loopMode: .once, realisticMotionEnabled: false
        ))
        func step(_ time: TimeInterval) -> TrajectoryProgress {
            driver.advance(toMonotonicTime: time, stationaryJitter: false).progress
        }
        XCTAssertEqual(step(10).traveledMeters, 0)
        XCTAssertTrue(driver.releaseStartLock(atMonotonicTime: 11))
        let moving = step(13)
        XCTAssertGreaterThan(moving.traveledMeters, 0)
        XCTAssertEqual(driver.currentTargetLocation(), moving.currentLocation)
        XCTAssertTrue(driver.holdForRelock())
        XCTAssertFalse(driver.holdForRelock())
        let held = step(120)
        XCTAssertTrue(held.isWaitingForStartLock)
        XCTAssertEqual(held.cumulativeTraveledMeters, moving.cumulativeTraveledMeters)
        XCTAssertEqual(held.currentSpeedMps, 0)
        XCTAssertTrue(driver.releaseStartLock(atMonotonicTime: 180))
        XCTAssertEqual(step(180).traveledMeters, moving.traveledMeters)

        driver.setPaused(true, atMonotonicTime: 181)
        XCTAssertTrue(driver.holdForRelock())
        XCTAssertTrue(driver.releaseStartLock(atMonotonicTime: 220))
        let paused = step(300)
        XCTAssertTrue(paused.isPaused)
        XCTAssertFalse(paused.isWaitingForStartLock)
        XCTAssertEqual(paused.traveledMeters, moving.traveledMeters)
        driver.setPaused(false, atMonotonicTime: 400)
        let delta = step(400.5).traveledMeters - paused.traveledMeters
        XCTAssertGreaterThan(delta, 0)
        XCTAssertLessThanOrEqual(delta, 0.75)
    }

    func testJoystickCruiseStaysHeldUntilRelockAndResumesWithoutAJump() {
        let driver = JoystickDriver(
            initialLocation: TargetLocation(latitude: 37, longitude: -122),
            maxSpeedMps: 4, realisticMotionEnabled: false
        )
        func step(_ time: TimeInterval) -> JoystickProgress {
            driver.advance(toMonotonicTime: time, stationaryJitter: false).progress
        }
        driver.setCruiseLocked(true)
        XCTAssertEqual(step(1).traveledMeters, 0)
        XCTAssertTrue(driver.releaseStartLock(atMonotonicTime: 10))
        let moving = step(12)
        XCTAssertTrue(moving.isMoving)
        XCTAssertTrue(driver.holdForRelock())
        XCTAssertFalse(driver.isActivelyMoving())
        let held = step(120)
        XCTAssertFalse(held.isMoving)
        XCTAssertTrue(held.isCruiseLocked)
        XCTAssertEqual(held.traveledMeters, moving.traveledMeters)
        XCTAssertEqual(held.currentLocation.latitude, moving.currentLocation.latitude)
        XCTAssertEqual(held.currentLocation.longitude, moving.currentLocation.longitude)
        XCTAssertTrue(driver.releaseStartLock(atMonotonicTime: 180))
        XCTAssertEqual(step(180).traveledMeters, held.traveledMeters)
        let resumed = step(180.5)
        XCTAssertTrue(resumed.isMoving)
        XCTAssertEqual(driver.currentTargetLocation(), resumed.currentLocation)
        XCTAssertGreaterThan(resumed.traveledMeters, held.traveledMeters)
        XCTAssertLessThanOrEqual(resumed.traveledMeters - held.traveledMeters, 2)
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
