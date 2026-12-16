import Foundation
import XCTest
@testable import iReloc

final class LocationSessionDiagnosticsTests: XCTestCase {
    private func time(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: 1_000 + seconds)
    }

    private func fix(
        _ horizontal: Double = 5, vertical: Double = 9.5, range: LocationTargetRange = .far,
        accessory: Bool? = true, distance: Double = 0.1, tolerance: Double = 80, age: Double = 0,
        subscribed: Bool = true, ack: Bool = true, frozen: Bool = false
    ) -> LocationFixAssessment {
        LocationFixAssessment(
            range: range, accessory: accessory, simulated: nil,
            horizontal: horizontal, vertical: vertical, age: age, distance: distance,
            tolerance: tolerance, increases: frozen ? 6 : 0, subscribed: subscribed,
            hasAcknowledgement: ack, frozen: frozen
        )
    }

    private func confirmedFilter() -> LocationConfirmationFilter {
        var filter = LocationConfirmationFilter()
        filter.evaluate(fix(), at: time(1))
        filter.evaluate(fix(), at: time(2))
        XCTAssertEqual(filter.state, .confirmed)
        return filter
    }

    func testObservationWindowRejectsReplaysOldFutureAndOutOfOrderSamples() {
        var window = LocationObservationWindow(start: time(1))
        XCTAssertEqual(window.ingest(timestamp: time(0.5), now: time(2)), .beforeWindow)
        XCTAssertEqual(window.ingest(timestamp: time(3), now: time(2)), .future)
        XCTAssertEqual(window.ingest(timestamp: time(1), now: time(2), authorized: false), .unauthorized)
        XCTAssertNil(window.ingest(timestamp: time(1), now: time(2)))
        XCTAssertEqual(window.ingest(timestamp: time(1), now: time(3)), .duplicate)
        XCTAssertNil(window.ingest(timestamp: time(3), now: time(3)))
        XCTAssertEqual(window.ingest(timestamp: time(2), now: time(3)), .outOfOrder)
        XCTAssertEqual(window.ingest(timestamp: time(4), now: time(14)), .stale)
        XCTAssertNil(window.ingest(timestamp: time(4.125), now: time(14)))
    }

    func testNewTargetWindowDiscardsPreviousFixes() {
        var window = LocationObservationWindow(start: time(0))
        XCTAssertNil(window.ingest(timestamp: time(4), now: time(4)))
        window = LocationObservationWindow(start: time(5))
        XCTAssertEqual(window.ingest(timestamp: time(4.5), now: time(5.5)), .beforeWindow)
        XCTAssertNil(window.ingest(timestamp: time(5.5), now: time(6)))
    }

    func testDeviceClockRollbackIsDistinctFromOneFutureFix() {
        var window = LocationObservationWindow(start: time(1800))
        XCTAssertEqual(window.ingest(timestamp: time(1900), now: time(1801)), .future)
        XCTAssertFalse(window.clockMovedBack(at: time(1802)))
        XCTAssertNil(window.ingest(timestamp: time(1810), now: time(1811)))
        XCTAssertTrue(window.clockMovedBack(at: time(1805)))
        XCTAssertTrue(window.clockMovedBack(at: time(5)))
        window = LocationObservationWindow(start: time(5))
        XCTAssertEqual(window.ingest(timestamp: time(1812), now: time(6)), .future)
        XCTAssertNil(window.ingest(timestamp: time(6), now: time(6)))
    }

    func testSlowCadenceDoesNotExpireFreshUpdatesOrAcceptOldSamples() {
        for step in [9.9, 10, 10.1] {
            var filter = LocationConfirmationFilter(expectedInterval: 10)
            XCTAssertGreaterThan(filter.confirmationTimeout, 2 * step)
            filter.evaluate(fix(), at: time(0))
            for n in 1...10 {
                let date = time(Double(n) * step)
                _ = filter.checkFreshness(at: date)
                filter.evaluate(fix(), at: date)
                XCTAssertEqual(filter.state, .confirmed)
            }
            XCTAssertEqual(fix(age: 10).reason, .staleFix)
            XCTAssertEqual(fix(age: -1).reason, .staleFix)
            XCTAssertNil(filter.checkFreshness(at: time(step * 10 + 26)))
            XCTAssertEqual(filter.state, .recovering)
            filter.interrupt()
            XCTAssertEqual(filter.expectedInterval, 10)
        }
    }

    func testSubscriptionCanSlowAndRestoreTheConfiguredCadence() {
        var filter = LocationConfirmationFilter(expectedInterval: 1)
        filter.evaluate(fix(), at: time(0))
        filter.setSubscriptionInterval(10)
        XCTAssertEqual(filter.expectedInterval, 10)
        XCTAssertGreaterThan(filter.confirmationTimeout, 20.2)
        filter.evaluate(fix(), at: time(1))
        XCTAssertEqual(filter.state, .pending, "The old cadence's candidate must be discarded")
        filter.setSubscriptionInterval(10)
        filter.evaluate(fix(), at: time(11.1))
        XCTAssertEqual(filter.state, .confirmed)
        _ = filter.checkFreshness(at: time(21.2))
        XCTAssertEqual(filter.state, .confirmed)

        filter.interrupt()
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertEqual(filter.expectedInterval, 10)
        filter.setSubscriptionInterval(0.25)
        XCTAssertEqual(filter.expectedInterval, 1)
        XCTAssertEqual(filter.confirmationTimeout, 8)
    }

    func testSlowerSubscriptionAllowsFreshPairsWithoutExtendingSilencePastAStall() {
        var filter = LocationConfirmationFilter()
        filter.setSubscriptionInterval(12)
        filter.evaluate(fix(), at: time(0))
        filter.evaluate(fix(), at: time(12.1))
        XCTAssertEqual(filter.state, .confirmed)
        _ = filter.checkFreshness(at: time(24.2))
        XCTAssertEqual(filter.state, .confirmed)
        filter.setSubscriptionInterval(.greatestFiniteMagnitude)
        XCTAssertEqual(filter.silenceLimit, LocationConfirmationFilter.stallTimeout)
        XCTAssertTrue(filter.confirmationTimeout.isFinite)
        XCTAssertNil(filter.checkFreshness(at: time(38)))
        XCTAssertEqual(filter.state, .recovering)
    }

    func testSlowRecoveryKeepsOneGoodCandidateAfterAMissedUpdate() {
        var filter = LocationConfirmationFilter(expectedInterval: 10)
        filter.evaluate(fix(), at: time(-10))
        filter.evaluate(fix(), at: time(0))
        // No callback at t=10. A real absence of updates must still expire at t=25.
        _ = filter.checkFreshness(at: time(12))
        XCTAssertEqual(filter.state, .degraded)
        var silent = filter
        XCTAssertNil(silent.checkFreshness(at: time(25)))
        XCTAssertEqual(silent.state, .recovering)

        filter.evaluate(fix(), at: time(20))
        XCTAssertEqual(filter.checkFreshness(at: time(25)), 7)
        XCTAssertEqual(filter.state, .degraded)
        var noFollowUp = filter
        XCTAssertNil(noFollowUp.checkFreshness(at: time(32)))
        XCTAssertEqual(noFollowUp.state, .recovering)
        filter.evaluate(fix(), at: time(30))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testRejectedFollowUpEndsCandidateGraceOnArrival() {
        var filter = LocationConfirmationFilter(expectedInterval: 10)
        filter.evaluate(fix(), at: time(-10))
        filter.evaluate(fix(), at: time(0))
        filter.evaluate(fix(900), at: time(10))
        filter.evaluate(fix(), at: time(20))
        XCTAssertEqual(filter.checkFreshness(at: time(25)), 7)
        for age in [0.0, 2.0] {
            var trial = filter
            // The view model checks the old deadline before it processes the new fix.
            XCTAssertEqual(trial.checkFreshness(at: time(26)), 6)
            trial.evaluate(fix(900, age: age), at: time(26 - age))
            XCTAssertEqual(trial.state, .recovering)
            XCTAssertFalse(trial.state.hasLock)
        }
    }

    func testTargetChangeWaitsForSecondGoodFixAfterTwoAcknowledgements() {
        for step in [4.0, 10.0] {
            var filter = LocationConfirmationFilter()
            filter.setSubscriptionInterval(step)
            let deadline = filter.confirmationTimeout
            // A target change just after a send can cost a full interval before ACK 1.
            filter.evaluate(fix(ack: false), at: time(step))
            XCTAssertEqual(filter.candidateGraceRemaining(at: time(deadline)), 0)
            filter.evaluate(fix(), at: time(2 * step))
            XCTAssertEqual(filter.state, .pending)
            XCTAssertEqual(filter.candidateGraceRemaining(at: time(deadline)), step)
            XCTAssertEqual(filter.candidateGraceRemaining(at: time(deadline + step)), 0)

            var noisy = filter
            noisy.evaluate(fix(900), at: time(deadline))
            XCTAssertEqual(noisy.candidateGraceRemaining(at: time(deadline)), 0)
            filter.evaluate(fix(), at: time(3 * step))
            XCTAssertEqual(filter.state, .confirmed)
            XCTAssertEqual(filter.candidateGraceRemaining(at: time(3 * step)), 0)
        }
    }

    func testSlowRecoveryExtendsExpiryOnlyForOneFreshCandidate() {
        var filter = LocationConfirmationFilter()
        filter.setSubscriptionInterval(10)
        filter.evaluate(fix(), at: time(-10))
        filter.evaluate(fix(), at: time(0))
        filter.evaluate(fix(900), at: time(10))
        XCTAssertEqual(filter.state, .degraded)

        var noCandidate = filter
        noCandidate.evaluate(fix(900), at: time(20))
        XCTAssertNil(noCandidate.checkFreshness(at: time(25)))
        XCTAssertEqual(noCandidate.state, .recovering)

        filter.evaluate(fix(), at: time(20))
        XCTAssertEqual(filter.checkFreshness(at: time(25)), 7)
        XCTAssertEqual(filter.state, .degraded)
        var noFollowUp = filter
        XCTAssertNil(noFollowUp.checkFreshness(at: time(32)))
        XCTAssertEqual(noFollowUp.state, .recovering)
        filter.evaluate(fix(), at: time(30))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testCloseCoordinatesAloneDoNotConfirmAnUncertainDistantFix() {
        var filter = LocationConfirmationFilter()
        // An observed 0.1 m residual was accompanied by hundreds of meters of uncertainty.
        for (i, h) in [724.8, 724.8, 2002.2, 2002.2, -1, .infinity, .nan].enumerated() {
            let sample = fix(h, vertical: i < 2 ? 30.6 : 64.0)
            XCTAssertEqual(sample.reason, .lowAccuracy)
            XCTAssertTrue(JSONSerialization.isValidJSONObject(sample.fields))
            filter.evaluate(sample, at: time(Double(i)))
            XCTAssertEqual(filter.state, .pending)
        }
        XCTAssertEqual(fix(5, vertical: 48.7, frozen: true).reason, .qualityDegraded)
        XCTAssertEqual(fix(25.1, tolerance: 25).reason, .lowAccuracy)
        XCTAssertEqual(fix(80).reason, .matched)
    }

    func testDistantLockRequiresTwoDistinctGoodFixesWithinTenSeconds() {
        var filter = LocationConfirmationFilter()
        for seconds in [1, 1, 0] {
            filter.evaluate(fix(), at: time(Double(seconds)))
            XCTAssertEqual(filter.state, .pending)
        }
        filter.evaluate(fix(724.8), at: time(2))
        filter.evaluate(fix(), at: time(3))
        XCTAssertEqual(filter.state, .pending)
        filter.evaluate(fix(), at: time(13))
        XCTAssertEqual(filter.state, .pending)
        filter.evaluate(fix(), at: time(14))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testBriefNoiseDegradesWithoutLosingLockAndAGoodSampleResetsMisses() {
        var filter = confirmedFilter()
        for start in [3.0, 6.0] {
            filter.evaluate(fix(900), at: time(start))
            XCTAssertEqual(filter.state, .degraded)
            XCTAssertTrue(filter.state.hasLock)
            filter.evaluate(fix(900), at: time(start + 1))
            XCTAssertEqual(filter.state, .degraded)
            filter.evaluate(fix(), at: time(start + 2))
            XCTAssertEqual(filter.state, .degraded)
            filter.evaluate(fix(), at: time(start + 2.5))
            XCTAssertEqual(filter.state, .confirmed)
        }
    }

    func testSustainedNoiseRequiresTwoGoodDistantSamplesToRecover() {
        var filter = confirmedFilter()
        for second in 3...5 {
            filter.evaluate(fix(900), at: time(Double(second)))
        }
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertFalse(filter.state.hasLock)
        filter.evaluate(fix(), at: time(6))
        XCTAssertEqual(filter.state, .recovering)
        filter.evaluate(fix(), at: time(7))
        XCTAssertEqual(filter.state, .confirmed)
        filter.evaluate(fix(frozen: true), at: time(8))
        XCTAssertEqual(filter.state, .recovering)
    }

    func testAlternatingAccuracyDoesNotFlickerBetweenHealthyAndDegraded() {
        var filter = confirmedFilter()
        for tick in 1...30 {
            let horizontal = tick.isMultiple(of: 2) ? 5.0 : 724.8
            filter.evaluate(fix(horizontal), at: time(2 + Double(tick) / 10))
            XCTAssertEqual(filter.state, .degraded)
        }
        filter.evaluate(fix(), at: time(6))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testRepeatedBadGoodGoodBurstsCannotFloodQualityTransitions() {
        var filter = confirmedFilter()
        var transitions = 0
        for tick in 1...750 {
            let date = time(2 + Double(tick) / 10)
            let before = filter.state
            _ = filter.checkFreshness(at: date)
            if filter.state != before { transitions += 1 }
            let prior = filter.state
            filter.evaluate(fix(tick % 3 == 1 ? 724.8 : 5), at: date)
            if filter.state != prior { transitions += 1 }
            XCTAssertNotEqual(filter.state, .confirmed)
        }
        XCTAssertEqual(transitions, 2)
        XCTAssertEqual(filter.state, .recovering)
        filter.evaluate(fix(), at: time(78))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testBurstOfDistantLowAccuracyCallbacksGetsBoundedGraceOnlyWhileSourceAndPointMatch() {
        var filter = confirmedFilter()
        for tick in 1...19 {
            filter.evaluate(fix(724.8), at: time(2 + Double(tick) / 10))
            XCTAssertEqual(filter.state, .degraded)
        }
        filter.evaluate(fix(724.8), at: time(4))
        XCTAssertEqual(filter.state, .recovering)
        filter = confirmedFilter()
        for tick in 1...3 {
            filter.evaluate(fix(724.8, distance: 500), at: time(2 + Double(tick) / 10))
        }
        XCTAssertEqual(filter.state, .recovering)
        filter = confirmedFilter()
        filter.evaluate(fix(724.8, frozen: true), at: time(2.1))
        XCTAssertEqual(filter.state, .recovering)
    }

    func testNearTargetKeepsSingleFixRecoveryAndRejectsInvalidCoordinates() {
        var filter = LocationConfirmationFilter()
        filter.evaluate(fix(range: .near), at: time(1))
        XCTAssertEqual(filter.state, .confirmed)
        filter.evaluate(fix(-1, range: .near), at: time(2))
        XCTAssertEqual(filter.state, .degraded)
        filter.evaluate(fix(range: .near), at: time(3))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testMissingSourceAndSubscriptionLossReleaseTheLock() {
        var filter = confirmedFilter()
        filter.evaluate(fix(accessory: nil), at: time(3))
        XCTAssertEqual(filter.state, .degraded)
        filter.evaluate(fix(accessory: false), at: time(4))
        XCTAssertEqual(filter.state, .recovering)

        filter = confirmedFilter()
        filter.evaluate(fix(subscribed: false), at: time(3))
        XCTAssertEqual(filter.state, .recovering)
    }

    func testSilenceDegradesAtTenSecondsAndExpiresAtTwentyFiveFromLastGoodFix() {
        var filter = confirmedFilter()
        // The last good fix was at t=2. Checking a deadline must not renew the lock.
        XCTAssertEqual(filter.checkFreshness(at: time(11)), 1)
        XCTAssertEqual(filter.state, .confirmed)
        XCTAssertEqual(filter.checkFreshness(at: time(12)), 15)
        XCTAssertEqual(filter.state, .degraded)
        XCTAssertTrue(filter.state.hasLock)
        XCTAssertEqual(filter.checkFreshness(at: time(26)), 1)
        XCTAssertNil(filter.checkFreshness(at: time(27)))
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertFalse(filter.state.hasLock)
        XCTAssertNil(filter.checkFreshness(at: time(28)))
        filter.evaluate(fix(), at: time(29))
        XCTAssertEqual(filter.state, .recovering)
        filter.evaluate(fix(), at: time(30))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testOnlyGoodFixesRenewFreshnessDeadlines() {
        var filter = confirmedFilter()
        filter.evaluate(fix(900), at: time(7))
        XCTAssertEqual(filter.checkFreshness(at: time(8)), 19)
        filter.evaluate(fix(), at: time(8))
        filter.evaluate(fix(), at: time(9))
        XCTAssertEqual(filter.checkFreshness(at: time(12)), 7)
        XCTAssertEqual(filter.state, .confirmed)
        // A delayed check after background suspension must expire even if the first deadline was missed.
        XCTAssertNil(filter.checkFreshness(at: time(35)))
        XCTAssertEqual(filter.state, .recovering)
    }

    func testReconnectDropsPriorEvidenceAndDoesNotReuseSubscriptionAcks() {
        var filter = confirmedFilter()
        filter.interrupt()
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertNil(filter.checkFreshness(at: time(3)))
        var window = LocationObservationWindow(start: time(4))
        func observe(_ timestamp: Double, acknowledged: Bool) {
            let date = time(timestamp)
            guard window.ingest(timestamp: date, now: time(7)) == nil else { return }
            filter.evaluate(fix(ack: acknowledged), at: date)
        }
        observe(3.5, acknowledged: true)
        observe(4, acknowledged: false)
        observe(5, acknowledged: false)
        XCTAssertEqual(filter.state, .recovering)
        observe(6, acknowledged: true)
        XCTAssertEqual(filter.state, .recovering)
        filter.interrupt()
        window = LocationObservationWindow(start: time(6.25))
        observe(6.5, acknowledged: true)
        XCTAssertEqual(filter.state, .recovering)
        observe(7, acknowledged: true)
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testInterruptedCandidateAndPreviousSessionCannotCompleteANewLock() {
        var filter = LocationConfirmationFilter()
        XCTAssertEqual(filter.state, .pending)
        filter.evaluate(fix(), at: time(8))
        XCTAssertEqual(filter.state, .pending)
        filter.interrupt()
        filter.evaluate(fix(), at: time(9))
        XCTAssertEqual(filter.state, .pending)
        filter = LocationConfirmationFilter()
        filter.evaluate(fix(), at: time(10))
        XCTAssertEqual(filter.state, .pending)
        filter.evaluate(fix(), at: time(11))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testUnknownRangeNeedsAccurateFixesAndNearStillAcceptsOneValidFix() {
        XCTAssertEqual(LocationTargetRange(distance: nil), .unknown)
        XCTAssertEqual(LocationTargetRange(distance: 15_000), .near)
        XCTAssertEqual(LocationTargetRange(distance: 15_001), .far)
        var filter = LocationConfirmationFilter()
        filter.evaluate(fix(2002.2, range: .unknown), at: time(1))
        XCTAssertEqual(filter.state, .pending)
        XCTAssertEqual(fix(2002.2, range: .unknown).reason, .lowAccuracy)
        filter.evaluate(fix(range: .unknown), at: time(2))
        XCTAssertEqual(filter.state, .pending)
        filter.evaluate(fix(range: .unknown), at: time(3))
        XCTAssertEqual(filter.state, .confirmed)
        filter = LocationConfirmationFilter()
        filter.evaluate(fix(90, range: .near), at: time(1))
        XCTAssertEqual(filter.state, .confirmed)
        XCTAssertEqual(fix(-1, range: .near).reason, .lowAccuracy)
        XCTAssertEqual(fix(subscribed: false).reason, .noSubscription)
        XCTAssertEqual(fix(ack: false).reason, .awaitingAck)
        XCTAssertEqual(fix(age: 10).reason, .staleFix)
        XCTAssertEqual(fix(accessory: nil).reason, .unknownSource)
        XCTAssertEqual(fix(accessory: false).reason, .nonAccessory)
        XCTAssertEqual(fix(distance: 80).reason, .outsideTarget)
    }

    func testRecoveryRecordsBothSourceChangesEvenInsideTheSamplingInterval() throws {
        for ack in [true, false] {
            var log = LocationSessionDiagnostics()
            log.start(UUID(), now: 0)
            _ = log.observe(fix(724.8, ack: ack), state: .recovering, now: 0)
            let away = fix(accessory: false, distance: 1_000_000, ack: ack)
            let change = try XCTUnwrap(log.observe(away, state: .recovering, now: 0.5))
            XCTAssertEqual(change["is_accessory"] as? Bool, false)
            XCTAssertEqual(change["distance_m"] as? Double, 1_000_000)
            XCTAssertNil(log.observe(away, state: .recovering, now: 1.5))
            let back = try XCTUnwrap(log.observe(fix(ack: ack), state: .recovering, now: 1.6))
            XCTAssertEqual(back["is_accessory"] as? Bool, true)
            XCTAssertNil(log.observe(fix(ack: ack), state: .recovering, now: 1.7))
        }
    }

    func testBatchContextDoesNotReuseOrDoubleCountEarlierDelivery() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0)
        _ = log.observe(fix(), state: .confirmed, delivery: .init(receivedAt: 1, batchCount: 1), now: 1)
        let fields = log.context(now: 5, incomingBatch: true)
        XCTAssertEqual(fields["callback_count"] as? Int, 1)
        XCTAssertEqual(fields["batch_callback_index"] as? Int, 2)
        XCTAssertNil(fields["delivery_delay_ms"])
        XCTAssertNil(fields["batch_count"])
        XCTAssertNil(fields["last_callback_s"])
        log.recordIgnoredSample(.duplicate, delivery: .init(receivedAt: 2, batchCount: 3), now: 5)
        XCTAssertEqual(log.context(now: 5)["callback_count"] as? Int, 2)
        XCTAssertEqual(log.context(now: 5)["batch_count"] as? Int, 3)
        XCTAssertEqual(log.context(now: 5)["delivery_delay_ms"] as? Double, 3000)
    }

    func testBatchCrossingExpiryKeepsProcessedCallbackCountMonotonic() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        var filter = LocationConfirmationFilter()
        for t in [0.0, 1] {
            filter.evaluate(fix(), at: time(t))
            _ = log.observe(fix(), state: filter.state, now: t)
        }
        let batch = log.context(now: 11.1, incomingBatch: true)
        _ = filter.checkFreshness(at: time(11.1))
        XCTAssertEqual(filter.state, .degraded)
        let expired = log.context(now: 11.1)
        let sample = fix(age: 0.3)
        filter.evaluate(sample, at: time(10.8))
        _ = log.observe(sample, state: filter.state, delivery: .init(receivedAt: 10.8, batchCount: 2), now: 11.1)
        let accepted = log.context(now: 11.1)
        XCTAssertEqual([batch, expired, accepted].compactMap { $0["callback_count"] as? Int }, [2, 2, 3])
        XCTAssertEqual(batch["batch_callback_index"] as? Int, accepted["callback_count"] as? Int)
        XCTAssertNil(expired["batch_callback_index"])
        XCTAssertEqual(accepted["delivery_delay_ms"] as? Double, 300)
    }

    func testQueuedCallbacksUseDeliveryOrderAndNotThePreviousProcessingTime() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(age: 2), state: .confirmed, delivery: .init(receivedAt: 2, batchCount: 1), now: 4)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 12), "callback_timeout")
        log.recordIgnoredSample(.duplicate, delivery: .init(receivedAt: 3, batchCount: 1), now: 4.01)
        XCTAssertEqual(log.context(now: 12)["last_callback_s"] as? Double, 9)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 12), "fix_timeout")
        _ = log.observe(fix(900, age: 1), state: .degraded, delivery: .init(receivedAt: 3.5, batchCount: 1), now: 4.5)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 12), "quality_timeout")
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 13.5), "callback_timeout")
    }

    func testDelayedGoodFixDoesNotTurnSilenceIntoQualityLoss() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0)
        _ = log.observe(fix(age: 0.5), state: .confirmed, now: 0.5)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 10.05), "callback_timeout")
        log.recordIgnoredSample(.duplicate, now: 9.5)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 10.05), "fix_timeout")
        _ = log.observe(fix(900), state: .degraded, now: 10)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 10.05), "quality_timeout")
    }

    func testSilenceAfterDelayedRecoveryCandidateIsNotAQualityFailure() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0)
        _ = log.observe(fix(), state: .confirmed, now: 0)
        _ = log.observe(fix(age: 1), state: .degraded, now: 21)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 30), "callback_timeout")
        log.recordIgnoredSample(.duplicate, now: 29)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 30), "fix_timeout")
        _ = log.observe(fix(900), state: .degraded, now: 29.5)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 30), "quality_timeout")
        _ = log.observe(fix(), state: .degraded, now: 29.9)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 30), "quality_timeout")
    }

    func testDiagnosticsSeparateIgnoredCallbacksFromSilenceAndQualityLoss() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0)
        _ = log.observe(fix(), state: .confirmed, now: 1)
        for tick in 2...26 { log.recordIgnoredSample(.stale, now: Double(tick)) }
        let context = log.context(now: 26)
        XCTAssertEqual(context["ignored_stale"] as? Int, 25)
        XCTAssertEqual(context["ignored_samples"] as? Int, 25)
        XCTAssertEqual(context["last_callback_s"] as? Double, 0)
        XCTAssertEqual(context["last_accepted_s"] as? Double, 25)
        XCTAssertEqual(context["last_match_s"] as? Double, 25)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 26), "fix_timeout")
        let bad = log.observe(fix(724.8), state: .recovering, now: 27)
        XCTAssertEqual(bad?["callback_gap_s"] as? Double, 1)
        XCTAssertEqual(bad?["accepted_gap_s"] as? Double, 26)
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 28), "quality_timeout")
        XCTAssertEqual(log.timeoutReason(silenceLimit: 10, now: 38), "callback_timeout")
    }

    func testLifecycleNotificationOverridesDelayedForegroundFlag() {
        XCTAssertTrue(LocationSessionDiagnostics.isBackground(appState: "background", fallback: false))
        XCTAssertFalse(LocationSessionDiagnostics.isBackground(appState: "foreground", fallback: true))
        XCTAssertTrue(LocationSessionDiagnostics.isBackground(appState: nil, fallback: true))
    }

    func testNetworkSwitchesAndTargetChangesForceASampleAndResetPerSession() throws {
        var log = LocationSessionDiagnostics()
        XCTAssertNil(log.updateNetwork(.wifi))
        XCTAssertNil(log.observe(fix(), state: .pending, now: 1))
        let id = UUID()
        log.start(id, now: 10)
        XCTAssertEqual(log.context(now: 10)["network"] as? String, "wifi")
        let initial = try XCTUnwrap(log.observe(fix(), state: .pending, now: 10))
        XCTAssertEqual(initial["reason"] as? String, "awaiting_stability")
        XCTAssertEqual(initial["state"] as? String, "pending")
        XCTAssertEqual(initial["confirmed"] as? Bool, false)
        XCTAssertNil(log.updateNetwork(.wifi))
        XCTAssertNil(log.observe(fix(), state: .confirmed, now: 11))
        XCTAssertEqual(log.updateNetwork(.cellular), .wifi)
        let sample = try XCTUnwrap(log.observe(fix(724.8), state: .degraded, now: 11.5))
        XCTAssertEqual(sample["callback_gap_s"] as? Double, 0.5)
        XCTAssertEqual(sample["reason"] as? String, "low_accuracy")
        XCTAssertEqual(sample["state"] as? String, "degraded")
        XCTAssertEqual(sample["confirmed"] as? Bool, false)
        XCTAssertEqual(log.updateNetwork(.offline), .cellular)
        XCTAssertEqual(log.updateNetwork(.wifi), .offline)
        let stable = try XCTUnwrap(log.observe(fix(), state: .confirmed, now: 12))
        XCTAssertEqual(stable["state"] as? String, "confirmed")
        XCTAssertEqual(stable["confirmed"] as? Bool, true)
        log.targetChanged()
        XCTAssertNil(log.context(now: 12.1)["last_match_s"])
        XCTAssertNotNil(log.observe(fix(), state: .pending, now: 12.2))
        XCTAssertEqual(log.context(now: 12.2)["target_revision"] as? Int, 1)
        XCTAssertEqual(log.context(now: 13.2)["last_callback_s"] as? Double, 1)
        log.recordConfirmation()
        log.recordLoss()
        log.subscriptionStopped(now: 14)
        log.end(willRecover: true)
        XCTAssertEqual(log.recoverySessionID, id)
        log.finishRecovery()
        XCTAssertNil(log.recoverySessionID)
        XCTAssertNil(log.sessionID)
        XCTAssertNil(log.observe(fix(), state: .confirmed, now: 15))
        let newID = UUID()
        log.start(newID, now: 100)
        XCTAssertEqual(log.sessionID, newID)
        XCTAssertNil(log.subscriptionResumed(now: 100))
        XCTAssertEqual(log.confirmations, 0)
        XCTAssertEqual(log.losses, 0)
        XCTAssertEqual(log.context(now: 100)["network"] as? String, "wifi")
        XCTAssertEqual(log.context(now: 100)["target_revision"] as? Int, 0)
        XCTAssertEqual(log.context(now: 100)["sample_count"] as? Int, 0)
        XCTAssertNil(log.context(now: 100)["last_callback_s"])
        XCTAssertNotNil(log.observe(fix(), state: .pending, now: 100))
    }

    func testHealthySlowCallbacksKeepMinuteHeartbeatButReportRealGaps() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0)
        var filter = LocationConfirmationFilter()
        filter.setSubscriptionInterval(10)
        for tick in 0...6 {
            let sample = log.observe(fix(), state: .confirmed, silenceLimit: filter.silenceLimit, now: Double(tick) * 10.1)
            XCTAssertEqual(sample != nil, tick == 0 || tick == 6)
        }
        XCTAssertNotNil(log.observe(fix(), state: .confirmed, silenceLimit: filter.silenceLimit, now: 73))
    }

    func testLateCleanupKeepsItsOwnIDWithoutAcceptingOldSessionProgress() {
        let first = UUID(), next = UUID()
        var log = LocationSessionDiagnostics()
        log.start(first)
        log.end(willRecover: false)
        XCTAssertNil(log.recoverySessionID)
        log.start(next)
        let packet = ProtocolEvent(name: "location_link_acknowledged", detail: "{}")
        XCTAssertNil(log.transportEvent(packet, from: first))
        XCTAssertEqual(log.transportEvent(packet, from: next)?.sessionID, next)
        for name in ["virtual_accessory_closed", "virtual_accessory_cleanup_error"] {
            let cleanup = ProtocolEvent(name: name, detail: "{}")
            XCTAssertEqual(log.transportEvent(cleanup, from: first)?.sessionID, first)
        }
        XCTAssertEqual(log.sessionID, next)
    }

    func testHealthyTicksAreSampledAndSubscriptionGapsUseActualElapsedTime() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0)
        var emitted = 0
        for tick in 0...600 {
            if log.observe(fix(), state: .confirmed, now: Double(tick) / 10) != nil { emitted += 1 }
        }
        XCTAssertEqual(emitted, 2)
        XCTAssertNil(log.subscriptionResumed(now: 60))
        log.subscriptionStopped(now: 61)
        log.subscriptionStopped(now: 62)
        XCTAssertEqual(log.subscriptionResumed(now: 83.25), 22.25)
        XCTAssertNil(log.subscriptionResumed(now: 84))
        let resumed = log.observe(fix(), state: .recovering, now: 84)
        XCTAssertEqual(resumed?["callback_gap_s"] as? Double, 24)
        XCTAssertEqual(resumed?["state"] as? String, "recovering")
        XCTAssertEqual(resumed?["confirmed"] as? Bool, false)
        XCTAssertEqual(resumed?["reason"] as? String, "awaiting_stability")
    }
}
