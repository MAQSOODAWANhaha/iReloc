import Foundation
import XCTest
@testable import iReloc

final class LocationEvidenceTests: XCTestCase {
    func testDuplicateCallbacksNeitherCountNorEraseIndependentDepartures() throws {
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter()
        var window = LocationObservationWindow(start: time(0))
        log.start(UUID(), now: 0, fixed: true)
        for i in 0...10 {
            let t = Double(i)
            let outside = i >= 2
            let sample = outside ? fix(distance: 10_000, accessory: false) : fix()
            XCTAssertNil(window.ingest(timestamp: time(t), now: time(t)))
            filter.evaluate(sample, at: time(t))
            _ = log.observe(sample, state: filter.state, location: reading(t, device: outside), now: t)
            guard outside else { continue }
            let replay = try XCTUnwrap(window.ingest(timestamp: time(t), now: time(t + 0.1)))
            XCTAssertEqual(replay, .duplicate)
            log.recordIgnoredSample(replay, now: t + 0.1)
            XCTAssertEqual(log.notice(silenceLimit: 10, now: t + 0.1), i == 2 ? .checkingDeviation : .outsideTarget)
        }
        XCTAssertEqual(log.evidenceFields(silenceLimit: 10, now: 11)["outside_streak"] as? Int, 9)
        XCTAssertEqual(log.context(now: 11)["ignored_duplicate"] as? Int, 9)
        XCTAssertEqual(filter.state, .recovering)
    }

    func testDuplicatesCannotBridgeSilenceBetweenAcceptedDeliveries() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, location: reading(0), now: 0)
        let away = fix(distance: 10_000, accessory: false)
        _ = log.observe(away, state: .degraded, location: reading(1, device: true), now: 1)
        log.recordIgnoredSample(.duplicate, now: 9)
        // The sample timestamps are only 9 seconds apart, but the callback gap is 10.
        _ = log.observe(fix(distance: 10_000, accessory: false, age: 1), state: .recovering,
                        location: reading(10, device: true), now: 11)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 11), .checkingDeviation)
        log.recordIgnoredSample(.stale, now: 11.5)
        _ = log.observe(away, state: .recovering, location: reading(12, device: true), now: 12)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 12), .checkingDeviation)
    }

    func testQualityWarningReleasesAtOneSecondWithNoFurtherCallback() throws {
        for warning in [fix(accuracy: 200), fix(frozen: true)] {
            var log = LocationSessionDiagnostics()
            log.start(UUID(), now: 0, fixed: true)
            _ = log.observe(warning, state: .recovering, location: reading(0), now: 0)
            _ = log.observe(fix(), state: .recovering, location: reading(0.5), now: 0.5)
            XCTAssertTrue(log.notice(silenceLimit: 10, now: 0.5)?.isQualityWarning == true)
            XCTAssertEqual(log.nextEvidenceExpiry(silenceLimit: 10, now: 0.5), 0.5)
            XCTAssertEqual(log.notice(silenceLimit: 10, now: 1), .waitingForSecond)
            XCTAssertEqual(try XCTUnwrap(log.nextEvidenceExpiry(silenceLimit: 10, now: 1)), 9.49, accuracy: 0.001)
        }
    }

    func testDwellSamplesDoNotMoveTheFirstCandidateDeadline() throws {
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter()
        log.start(UUID(), now: 0, fixed: true)
        filter.evaluate(fix(), at: time(-2))
        filter.evaluate(fix(), at: time(-1))
        filter.interrupt()
        for (t, sample) in [(1.9, fix(accuracy: 200)), (2.0, fix(age: 0.3)), (2.8, fix(age: 0.2))] {
            let arrival = t + sample.age
            filter.evaluate(sample, at: time(t))
            _ = log.observe(sample, state: filter.state, location: reading(t),
                            candidateAge: filter.candidateAge(at: time(arrival)), now: arrival)
        }
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(8)), 4, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(log.nextEvidenceExpiry(silenceLimit: 10, now: 8)), 4, accuracy: 0.001)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 11.9), .waitingForSecond)
        let expired = log.evidenceFields(silenceLimit: 10, now: 12.1)
        XCTAssertEqual(expired["awaiting_second_fix"] as? Bool, false)
        XCTAssertEqual(expired["candidate_expired"] as? Bool, true)
        XCTAssertEqual(expired["callback_status"] as? String, "recent")
        XCTAssertEqual(expired["last_fix_age_s"] as? Double, 9.3)
        XCTAssertNil(log.notice(silenceLimit: 10, now: 12.1))
        filter.evaluate(fix(age: 0), at: time(12.1))
        _ = log.observe(fix(age: 0), state: filter.state, location: reading(12.1),
                        candidateAge: filter.candidateAge(at: time(12.1)), now: 12.1)
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 12.1), .waitingForSecond)
    }

    func testCadenceChangeDropsThePendingNoticeButRetainsTheLastReading() {
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter()
        log.start(UUID(), now: 0, fixed: true)
        filter.evaluate(fix(), at: time(0))
        _ = log.observe(fix(), state: filter.state, location: reading(0), now: 0)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 1), .waitingForSecond)
        filter.setSubscriptionInterval(10)
        log.discardCandidate(silenceLimit: filter.silenceLimit, now: 1)
        let fields = log.evidenceFields(silenceLimit: filter.silenceLimit, now: 1)
        XCTAssertEqual(fields["awaiting_second_fix"] as? Bool, false)
        XCTAssertEqual(fields["last_fix_distance_m"] as? Double, 0.12)
        XCTAssertNil(log.notice(silenceLimit: filter.silenceLimit, now: 1))
        filter.evaluate(fix(), at: time(2))
        _ = log.observe(fix(), state: filter.state, location: reading(2), now: 2)
        XCTAssertEqual(filter.state, .pending)
        XCTAssertEqual(log.notice(silenceLimit: filter.silenceLimit, now: 2), .waitingForSecond)
    }

    func testLockExpiryDiscardsRecentCandidateAfterNoiseButKeepsExpiredEvidence() {
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter()
        log.start(UUID(), now: 0, fixed: true)
        for (t, sample) in [(-1.0, fix()), (0, fix()), (23.5, fix(accuracy: 200)), (24, fix())] {
            _ = filter.checkFreshness(at: time(t))
            filter.evaluate(sample, at: time(t))
            _ = log.observe(sample, state: filter.state, location: reading(t), now: t)
        }
        XCTAssertEqual(filter.state, .degraded)
        XCTAssertNil(filter.checkFreshness(at: time(25)))
        XCTAssertEqual(filter.state, .recovering)
        var expired = log
        log.discardCandidate(silenceLimit: 10, now: 25)
        XCTAssertNil(log.notice(silenceLimit: 10, now: 25))
        XCTAssertEqual(log.evidenceFields(silenceLimit: 10, now: 25)["awaiting_second_fix"] as? Bool, false)
        expired.discardCandidate(silenceLimit: 10, now: 35)
        XCTAssertEqual(expired.evidenceFields(silenceLimit: 10, now: 35)["candidate_expired"] as? Bool, true)
    }

    func testOnlyTheTransitionToNearBaselineBypassesOrdinarySampling() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true, reference: reading(-1, device: true), at: time(0))
        _ = log.observe(fix(), state: .confirmed, location: reading(0, latitude: 37.09), now: 0)
        let device = fix(distance: 10_000, accessory: false)
        for i in 1...4 {
            let t = Double(i)
            _ = log.observe(device, state: .recovering, location: reading(t, device: true, latitude: 37.01), now: t)
        }
        _ = log.observe(device, state: .recovering, location: reading(5, device: true), now: 5)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 5), .outsideTarget)
        XCTAssertNotNil(log.observe(device, state: .recovering, location: reading(6, device: true), now: 6))
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 6), .nearBaseline)
        XCTAssertNil(log.observe(device, state: .recovering, location: reading(7, device: true), now: 7))
        XCTAssertNotNil(log.observe(device, state: .recovering,
                                    location: reading(8, device: true, latitude: 37.01), now: 8))
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 8), .outsideTarget)
    }

    func testFixedRefreshWaitsForSecondFixThroughTheMatchingWindow() {
        var filter = LocationConfirmationFilter()
        filter.evaluate(fix(), at: time(-2))
        filter.evaluate(fix(), at: time(-1))
        filter.interrupt()
        // Build 10 prompted 29 ms before the second good callback, 6.021 s after the first.
        filter.evaluate(fix(), at: time(2))
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(7.992)), 4.008, accuracy: 0.001)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(12)), 0)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(1)), 0)
        var invalidated = filter
        invalidated.evaluate(fix(ack: false), at: time(7))
        XCTAssertEqual(invalidated.candidateGraceRemaining(at: time(8)), 0)
        filter.evaluate(fix(), at: time(8.021))
        XCTAssertEqual(filter.state, .confirmed)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(9)), 0)
    }

    func testFixedGraceDoesNotChangeMotionTimingOrExtendExpiredCandidates() {
        var motion = LocationConfirmationFilter()
        motion.evaluate(fix(fixed: false), at: time(2))
        XCTAssertEqual(motion.candidateGraceRemaining(at: time(5)), 0)
        for step in [1.0, 10, 25] {
            var filter = LocationConfirmationFilter(expectedInterval: step)
            filter.evaluate(fix(), at: time(1))
            filter.evaluate(fix(), at: time(1))
            XCTAssertEqual(filter.state, .pending)
            XCTAssertEqual(filter.candidateGraceRemaining(at: time(3)), filter.silenceLimit - 2)
            XCTAssertEqual(filter.candidateGraceRemaining(at: time(1 + filter.silenceLimit)), 0)
            filter.evaluate(fix(), at: time(1 + filter.silenceLimit))
            XCTAssertEqual(filter.state, .pending)
            filter.interrupt()
            XCTAssertEqual(filter.candidateGraceRemaining(at: time(2 + filter.silenceLimit)), 0)
        }
    }

    func testFixedCandidateAfterNoiseCanDelayPromptWithoutRelaxingConfirmation() {
        var filter = LocationConfirmationFilter()
        filter.evaluate(fix(), at: time(-2))
        filter.evaluate(fix(), at: time(-1))
        filter.interrupt()
        filter.evaluate(fix(accuracy: 200), at: time(1.9))
        filter.evaluate(fix(), at: time(2))
        filter.evaluate(fix(), at: time(2.1))
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(8)), 4)
        filter.evaluate(fix(), at: time(8.1))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testStallAfterEarlyCheckIgnoresRejectedCallbacksButRespectsNewReadings() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, now: 1)
        _ = log.observe(fix(accuracy: 200), state: .recovering, now: 29)
        XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 31))
        _ = log.observe(fix(frozen: true), state: .recovering, now: 33)
        for i in 34...58 {
            log.recordIgnoredSample(.duplicate, now: Double(i))
            XCTAssertEqual(log.takeStallRecovery(foreground: true, currentSubscription: true, now: Double(i)), i == 58)
        }
        let first = log.observe(fix(), state: .recovering, now: 59)
        XCTAssertEqual(first?["after_stall_request_s"] as? Double, 1)
        XCTAssertEqual(first?["reason"] as? String, "awaiting_stability")
        XCTAssertEqual(first?["confirmed"] as? Bool, false)
        XCTAssertFalse(log.expireStallRecovery(now: 84))
        XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 84))
        _ = log.observe(fix(), state: .confirmed, now: 85)
        XCTAssertTrue(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 110))
    }

    func testNearTargetWithVerticalWarningThenSilenceDoesNotReportDeparture() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, location: reading(1), now: 1)
        let warning = fix(distance: 0.05, accuracy: 4.65, frozen: true)
        _ = log.observe(warning, state: .recovering, location: reading(30), now: 30)
        let current = log.evidenceFields(silenceLimit: 10, now: 31)
        XCTAssertEqual(current["position_status"] as? String, "near_target")
        XCTAssertEqual(current["quality_status"] as? String, "vertical_trend")
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 31), .verticalTrend)
        let expired = log.evidenceFields(silenceLimit: 10, now: 55)
        XCTAssertEqual(expired["position_status"] as? String, "unknown")
        XCTAssertEqual(expired["last_fix_distance_m"] as? Double, 0.05)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 55), .noUpdates)
    }

    func testReconnectRestartsOnlyTheUnusedWaitingPeriodAndNeverCarriesEvidence() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, location: reading(1), now: 1)
        log.resetWindow(now: 50)
        log.resetWindow(now: 51)
        log.recordIgnoredSample(.beforeWindow, now: 75)
        XCTAssertNil(log.context(now: 75)["last_accepted_s"])
        XCTAssertNil(log.evidenceFields(silenceLimit: 10, now: 75)["last_fix_distance_m"])
        XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 75))
        XCTAssertTrue(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 76))
        log.resetWindow(now: 77)
        XCTAssertFalse(log.expireStallRecovery(now: 102))
        XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 102))
        let sample = log.observe(fix(), state: .recovering, now: 103)
        XCTAssertNil(sample?["after_stall_request_s"])
    }

    func testStallTimeoutReportedOnceAndOnlyNewConfirmationRearms() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, now: 1)
        XCTAssertTrue(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 26))
        log.recordIgnoredSample(.stale, now: 50)
        XCTAssertFalse(log.expireStallRecovery(now: 50))
        XCTAssertTrue(log.expireStallRecovery(now: 51))
        XCTAssertFalse(log.expireStallRecovery(now: 81))
        XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 81))
        _ = log.observe(fix(), state: .confirmed, now: 82)
        var changed = log
        changed.targetChanged()
        XCTAssertFalse(changed.takeStallRecovery(foreground: true, currentSubscription: true, now: 120))
        log.resetWindow(discardReference: true, now: 83)
        XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 120))
        _ = log.observe(fix(), state: .confirmed, now: 121)
        log.end(willRecover: false)
        log.start(UUID(), now: 122, fixed: true)
        XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 160))
    }

    func testRejectedOnlyAndSilentCallbacksDoNotPassAsNewLocations() throws {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        log.recordIgnoredSample(.beforeWindow, delivery: LocationDelivery(receivedAt: 1, batchCount: 3), now: 1.5)
        XCTAssertEqual(log.context(now: 1.5)["delivery_delay_ms"] as? Double, 500)
        XCTAssertEqual(log.context(now: 1.5)["batch_count"] as? Int, 3)
        XCTAssertEqual(log.context(now: 1.5)["callback_count"] as? Int, 1)
        XCTAssertEqual(log.context(now: 1.5)["sample_count"] as? Int, 0)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 1.5), .unusable)
        XCTAssertEqual(log.nextEvidenceExpiry(silenceLimit: 10, now: 1.5), 9.5)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 11), .noUpdates)
        XCTAssertNil(log.nextEvidenceExpiry(silenceLimit: 10, now: 11))

        _ = log.observe(fix(), state: .degraded, location: reading(15), now: 15)
        log.recordIgnoredSample(.duplicate, now: 20)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 20), .waitingForSecond)
        XCTAssertEqual(try XCTUnwrap(log.nextEvidenceExpiry(silenceLimit: 10, now: 20)), 4.99, accuracy: 0.001)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 25), .unusable)
        XCTAssertEqual(log.nextEvidenceExpiry(silenceLimit: 10, now: 25), 5)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 30), .noUpdates)
        let details = log.evidenceFields(silenceLimit: 10, now: 30)
        XCTAssertEqual(details["last_fix_age_s"] as? Double, 15.01)
        XCTAssertEqual(details["last_fix_distance_m"] as? Double, 0.12)
        XCTAssertEqual(details["position_status"] as? String, "unknown")
        XCTAssertNil(details["distance_m"])
    }

    func testOnlyConfirmedStalledFixedSessionCanPulseOnceInForeground() {
        var log = LocationSessionDiagnostics()
        for fixed in [false, true] {
            log.start(UUID(), now: 0, fixed: fixed)
            XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 30))
            _ = log.observe(fix(fixed: fixed), state: .confirmed, location: reading(31), now: 31)
            XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 55.9))
            XCTAssertFalse(log.takeStallRecovery(foreground: false, currentSubscription: true, now: 56))
            XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: false, now: 56))
            XCTAssertEqual(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 56), fixed)
            XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 70))
            log.resetWindow()
            XCTAssertFalse(log.takeStallRecovery(foreground: true, currentSubscription: true, now: 90))
        }
    }

    func testEvidenceDoesNotCrossTargetsOrReconfirmFromLinkActivity() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true, reference: reading(-1, device: true), at: time(0))
        _ = log.observe(fix(), state: .confirmed, location: reading(1), now: 1)
        log.startIncident("callback_timeout")
        log.startIncident("recovery_timeout")
        _ = log.updateNetwork(.wifi)
        let expired = log.evidenceFields(silenceLimit: 10, now: 68.225)
        XCTAssertEqual(expired["initial_reason"] as? String, "callback_timeout")
        XCTAssertEqual(expired["position_status"] as? String, "unknown")
        XCTAssertEqual(expired["callback_status"] as? String, "silent")
        log.targetChanged()
        XCTAssertNil(log.evidenceFields(silenceLimit: 10, now: 69)["last_fix_distance_m"])
        XCTAssertNil(log.initialReason)
        XCTAssertEqual(log.context(now: 69)["window_revision"] as? Int, 1)
        for second in 70...71 {
            _ = log.observe(fix(distance: 20_000, accessory: false), state: .pending,
                            location: reading(Double(second), device: true), now: Double(second))
        }
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 71), .deviceSource)
        XCTAssertNotEqual(log.notice(silenceLimit: 10, now: 71), .nearBaseline)
    }

    func testHighRateNoiseIsBoundedAndFirstDepartureStillReported() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, location: reading(0), now: 0)
        var emitted = 0
        var notices = Set<LocationNotice>()
        _ = log.captureHistory(now: 0)
        for i in 1...100 {
            let t = Double(i) / 10
            let accuracy = i.isMultiple(of: 2) ? 5.0 : 216.15
            if log.observe(fix(accuracy: accuracy), state: .degraded, location: reading(t), now: t) != nil {
                emitted += 1
            }
            if let notice = log.notice(silenceLimit: 10, now: t) { notices.insert(notice) }
        }
        XCTAssertLessThanOrEqual(emitted, 10)
        XCTAssertEqual(notices, [.lowAccuracy])
        _ = log.observe(fix(distance: 500), state: .degraded, location: reading(11), now: 11)
        let away = log.observe(fix(distance: 500), state: .degraded, location: reading(12), now: 12)
        XCTAssertNotNil(away)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 12), .outsideTarget)
    }

    func testHistoryIsBoundedClearedAndIsolatedByWindow() throws {
        var log = LocationSessionDiagnostics()
        let session = UUID()
        log.start(session, now: 0, fixed: true)
        for i in 0...205 {
            let t = Double(i) / 10
            _ = log.observe(fix(), state: .confirmed, location: reading(t), now: t)
        }
        let samples = log.captureHistory(now: 20.5)
        XCTAssertEqual(samples.count, 10)
        XCTAssertTrue(samples.allSatisfy { $0.sessionID == session && $0.name == "location_sample" })
        XCTAssertTrue(log.captureHistory(now: 21).isEmpty)
        for t in 22...55 {
            _ = log.captureHistory(now: Double(t))
            _ = log.observe(fix(), state: .confirmed, location: reading(Double(t)), now: Double(t))
        }
        XCTAssertFalse(log.captureHistory(now: 56).isEmpty)
        _ = log.observe(fix(), state: .confirmed, location: reading(57), now: 57)
        log.clearHistory()
        XCTAssertTrue(log.captureHistory(now: 58).isEmpty)
        log.targetChanged()
        _ = log.observe(fix(), state: .confirmed, location: reading(60), now: 60)
        _ = log.observe(fix(), state: .confirmed, location: reading(61), now: 61)
        log.resetWindow()
        XCTAssertTrue(log.captureHistory(now: 62).isEmpty)
    }

    func testEachRecoveryAttemptHasOnlyOneTerminalOutcome() {
        var log = LocationSessionDiagnostics()
        let session = UUID()
        log.start(session, now: 0)
        log.end(willRecover: true)
        for (index, result) in LocationSessionDiagnostics.RecoveryResult.allCases.enumerated() {
            XCTAssertEqual(log.beginRecoveryAttempt(), index + 1)
            let fields = log.finishRecoveryAttempt(result)
            XCTAssertEqual(fields?["recovery_attempt"] as? Int, index + 1)
            XCTAssertEqual(fields?["recovery_result"] as? String, result.rawValue)
            XCTAssertNil(log.finishRecoveryAttempt(.restored))
            XCTAssertNil(log.activeRecovery)
        }
        XCTAssertEqual(log.recoverySessionID, session)
        log.finishRecovery()
        XCTAssertNil(log.recoverySessionID)
    }

    private func time(_ seconds: Double) -> Date {
        Date(timeIntervalSince1970: 1_000 + seconds)
    }

    private func reading(_ t: Double, device: Bool = false, vertical: Double = 5,
                         latitude: Double = 37, simulated: Bool = false) -> LiveLocationTelemetry {
        LiveLocationTelemetry(
            latitude: latitude, longitude: -122, altitude: 10, horizontalAccuracy: 5,
            verticalAccuracy: vertical, speed: 0, isSimulatedBySoftware: simulated,
            isProducedByAccessory: !device, timestamp: time(t)
        )
    }

    private func fix(distance: Double = 0.12, accuracy: Double = 4, accessory: Bool? = true,
                     frozen: Bool = false, fixed: Bool = true, simulated: Bool = false,
                     age: Double = 0.01, ack: Bool = true, subscribed: Bool = true) -> LocationFixAssessment {
        LocationFixAssessment(
            range: .far, accessory: accessory, simulated: simulated, horizontal: accuracy,
            vertical: frozen ? 21.01 : 9.5, age: age, distance: distance, tolerance: 80,
            increases: frozen ? 11 : 0, subscribed: subscribed, hasAcknowledgement: ack,
            frozen: frozen, fixed: fixed
        )
    }

    func testFixedVerticalUncertaintyDoesNotGrantOrImmediatelyRevokeConfirmation() {
        var filter = LocationConfirmationFilter()
        filter.evaluate(fix(frozen: true), at: time(0))
        XCTAssertEqual(filter.state, .pending)
        filter.evaluate(fix(), at: time(1))
        filter.evaluate(fix(), at: time(2))
        XCTAssertEqual(filter.state, .confirmed)
        var motion = filter
        motion.evaluate(fix(frozen: true, fixed: false), at: time(3))
        XCTAssertEqual(motion.state, .recovering)
        for t in 3...8 { filter.evaluate(fix(frozen: true), at: time(Double(t))) }
        XCTAssertEqual(filter.state, .degraded)
        XCTAssertNil(filter.checkFreshness(at: time(27)))
        XCTAssertEqual(filter.state, .recovering)
        filter.evaluate(fix(), at: time(28))
        XCTAssertEqual(filter.state, .recovering)
        filter.evaluate(fix(), at: time(29))
        XCTAssertEqual(filter.state, .confirmed)
        XCTAssertNotEqual(fix(simulated: true).reason, .matched)
        XCTAssertEqual(fix(distance: 1_000, frozen: true).reason, .outsideTarget)
    }

    func testVerticalTrendRequiresContinuityAcrossSampleAndDeliveryTimes() {
        var trend = LocationVerticalTrend()
        func step(_ sec: Double, _ vertical: Double, delay: Double = 0, latitude: Double = 37) {
            trend.observe(reading(sec, vertical: vertical, latitude: latitude), fixed: true,
                          silenceLimit: 10, receivedAt: sec + delay)
        }
        for i in 0...5 { step(Double(i), 13 + Double(i)) }
        XCTAssertEqual(trend.increases, 5)
        XCTAssertFalse(trend.frozen)
        step(6, 19.99)
        XCTAssertFalse(trend.frozen)
        step(7, 20.1)
        XCTAssertTrue(trend.frozen)
        step(22.803, 21.01)
        XCTAssertEqual(trend.increases, 0)
        step(23, 22, delay: 10)
        XCTAssertEqual(trend.increases, 0)
        step(34, -1)
        step(35, 24)
        XCTAssertEqual(trend.increases, 0)
        for i in 0...6 { step(Double(36 + i), 14 + Double(i)) }
        XCTAssertTrue(trend.frozen)
        step(43, 20)
        XCTAssertEqual(trend.increases, 0)
        step(44, 21, latitude: 37.01)
        XCTAssertEqual(trend.increases, 0)
    }

    func testDepartureRequiresConfirmedTargetAndIndependentReliableFixes() {
        var evidence = LocationEvidence()
        let device = fix(distance: 10_957_000, accessory: false)
        evidence.start(reference: reading(-1, device: true), at: time(0))
        func step(_ t: Double, _ f: LocationFixAssessment, confirmed: Bool = false) -> LocationNotice? {
            evidence.observe(f, location: reading(t, device: f.accessory == false),
                             confirmed: confirmed, silenceLimit: 10, now: time(t))
            return evidence.notice
        }
        XCTAssertEqual(step(1, device), .deviceSource)
        XCTAssertEqual(step(2, device), .deviceSource)
        XCTAssertNil(step(3, fix(), confirmed: true))
        XCTAssertEqual(step(4, device), .checkingDeviation)
        XCTAssertEqual(step(4.2, device), .checkingDeviation)
        XCTAssertEqual(step(5, device), .nearBaseline)
        XCTAssertEqual(step(6, fix(distance: 10_000, accessory: nil)), .unknownSource)
        XCTAssertEqual(step(7, device), .checkingDeviation)
        XCTAssertEqual(step(8, fix(distance: 10_000, accuracy: 1000)), .lowAccuracy)
        XCTAssertEqual(step(9, fix(distance: 80)), .checkingDeviation)
        XCTAssertEqual(step(10, fix(distance: 500)), .checkingDeviation)
        XCTAssertEqual(step(11, fix(distance: 500)), .outsideTarget)
        evidence.resetWindow()
        XCTAssertEqual(step(12, device), .deviceSource)
        _ = step(13, fix(), confirmed: true)
        XCTAssertEqual(step(14, device), .checkingDeviation)
        XCTAssertEqual(step(30, device), .checkingDeviation)
        _ = step(301, device)
        XCTAssertEqual(step(302, device), .outsideTarget)
    }

    func testUnusableBaselineNeverClaimsReturnToDevice() {
        for reference in [nil, reading(-20, device: true), reading(-1), reading(1, device: true),
                          reading(-1, device: true, simulated: true)] {
            var evidence = LocationEvidence()
            evidence.start(reference: reference, at: time(0))
            evidence.observe(fix(), location: reading(0), confirmed: true, silenceLimit: 10, now: time(0))
            for i in 1...2 {
                evidence.observe(fix(distance: 5_000, accessory: false),
                                 location: reading(Double(i), device: true), confirmed: false,
                                 silenceLimit: 10, now: time(Double(i)))
            }
            XCTAssertEqual(evidence.notice, .outsideTarget)
        }
    }

    func testOneCandidateAfterSilenceExplainsBothClocks() throws {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        var filter = LocationConfirmationFilter()
        for i in 0...52 {
            let t = Double(i)
            filter.evaluate(fix(), at: time(t))
            _ = log.observe(fix(), state: filter.state, location: reading(t), now: t)
        }
        XCTAssertEqual(filter.state, .confirmed)
        _ = filter.checkFreshness(at: time(62.026))
        XCTAssertEqual(filter.state, .degraded)
        filter.evaluate(fix(), at: time(65.077))
        let candidate = try XCTUnwrap(log.observe(fix(), state: filter.state, location: reading(65.077), now: 65.077))
        XCTAssertEqual(candidate["reason"] as? String, "awaiting_stability")
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 65.077), .waitingForSecond)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 75.1), .noUpdates)
        XCTAssertEqual(log.context(now: 65.077)["sample_count"] as? Int, 54)
        let info = log.evidenceFields(silenceLimit: 10, now: 77.086)
        XCTAssertEqual(log.context(now: 77.086)["since_confirmed_callback_s"] as? Double, 25.086)
        XCTAssertEqual(info["callback_status"] as? String, "silent")
        XCTAssertEqual(info["awaiting_second_fix"] as? Bool, false)
        XCTAssertEqual(info["candidate_expired"] as? Bool, true)
        XCTAssertEqual(log.context(now: 77.086)["last_match_s"] as? Double, 12.009)
        XCTAssertNil(filter.checkFreshness(at: time(77.086)))
        XCTAssertEqual(filter.state, .recovering)
    }

    func testFixedTargetNeverConfirmsFromACKsOrAStaleOrContradictoryFix() {
        var filter = LocationConfirmationFilter()
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        let nonMatching = [
            fix(distance: 10_957_000, accessory: false),
            fix(distance: 80), fix(distance: -1), fix(distance: .nan), fix(accuracy: 216.15), fix(accuracy: -1),
            fix(accessory: nil), fix(simulated: true), fix(frozen: true),
            fix(age: 10), fix(age: -0.1), fix(ack: false), fix(subscribed: false)
        ]
        for (index, bad) in nonMatching.enumerated() {
            let t = Double(index * 3 - nonMatching.count * 3)
            filter.evaluate(fix(), at: time(t))
            filter.evaluate(bad, at: time(t + 1))
            XCTAssertEqual(filter.state, .pending)
        }
        for i in 21...22 { filter.evaluate(fix(), at: time(Double(i))) }
        XCTAssertEqual(filter.state, .confirmed)
        _ = log.observe(fix(), state: filter.state, location: reading(22), now: 22)
        for i in 23...25 {
            let uncertain = fix(distance: 0.05, accuracy: 216.15)
            filter.evaluate(uncertain, at: time(Double(i)))
            _ = log.observe(uncertain, state: filter.state, location: reading(Double(i)), now: Double(i))
        }
        let status = log.evidenceFields(silenceLimit: 10, now: 25)
        XCTAssertEqual(status["position_status"] as? String, "near_target")
        XCTAssertEqual(status["quality_status"] as? String, "low_accuracy")
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 25), .lowAccuracy)
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 117.8), .noUpdates)
    }
}
