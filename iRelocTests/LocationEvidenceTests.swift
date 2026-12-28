import Foundation
import XCTest
@testable import iReloc

final class LocationEvidenceTests: XCTestCase {
    func testMissingSubscriptionCanWaitForRecentMatchingFixButCannotRestoreLock() {
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter(fixed: true)
        var review = LocationRefreshReview()
        log.start(UUID(), now: 0, fixed: true)
        func step(_ t: Double, _ sample: LocationFixAssessment) {
            filter.evaluate(sample, at: time(t))
            _ = log.observe(sample, state: filter.state, location: reading(t), now: t)
        }
        func matching(_ t: Double) -> Bool {
            log.matchingWhileUnsubscribed(silenceLimit: filter.silenceLimit, now: t)
        }
        func display(_ t: Double) -> FixedLocationDetail {
            log.fixedPresentation(decision: filter.decision(at: time(t)), permissionBlocked: false,
                                  reducedAccuracy: false, authenticated: true, subscribed: false,
                                  reconnecting: false, silenceLimit: filter.silenceLimit,
                                  refreshRequested: true, now: t).detail
        }
        let noSubscription = fix(distance: 0.04, age: 0, ack: false, subscribed: false)
        step(0, noSubscription)
        XCTAssertFalse(matching(0))
        XCTAssertEqual(display(0), .serviceFault)
        step(1, fix())
        step(2, fix())
        XCTAssertEqual(filter.state, .confirmed)
        filter.interrupt(kind: .softReconnect)
        log.resetWindow(now: 3)
        step(4, noSubscription)
        XCTAssertTrue(matching(5))
        XCTAssertEqual(display(5), .awaitingUpdate)
        review.request("subscription_timeout")
        XCTAssertEqual(review.takeIfReady(filter.decision(at: time(5)), promptVisible: false,
                                         observingQuality: matching(5)), "subscription_timeout")
        XCTAssertTrue(review.observingSubscription)
        func presentation(_ t: Double, guide: Bool = false) -> FixedLocationPresentation {
            log.fixedPresentation(decision: filter.decision(at: time(t)), permissionBlocked: false,
                                  reducedAccuracy: false, authenticated: true, subscribed: false,
                                  reconnecting: false, silenceLimit: filter.silenceLimit, refreshRequested: true,
                                  guideActive: guide, now: t)
        }
        XCTAssertEqual(presentation(5).action, .none)
        XCTAssertEqual(presentation(5, guide: true).action, .none)
        for t in [19.0, 34, 49, 64, 79] {
            step(t, noSubscription)
            XCTAssertTrue(matching(t))
            XCTAssertFalse(filter.state.hasLock)
            XCTAssertEqual(display(t), .awaitingUpdate)
            review.request("subscription_timeout")
            XCTAssertNil(review.takeIfReady(filter.decision(at: time(t)), promptVisible: false,
                                            observingQuality: matching(t)))
        }
        XCTAssertFalse(matching(99))
        XCTAssertEqual(display(99), .serviceFault)
        XCTAssertEqual(presentation(99).action, .recommendRecovery)
        XCTAssertEqual(review.takeIfReady(filter.decision(at: time(99)), promptVisible: false,
                                         observingQuality: matching(99)), "subscription_timeout")
        XCTAssertFalse(review.observingSubscription)
        let invalid = [fix(distance: 90, subscribed: false), fix(accuracy: 200, subscribed: false),
                       fix(accessory: false, subscribed: false), fix(simulated: true, subscribed: false)]
        for (index, sample) in invalid.enumerated() {
            let t = 100 + Double(index)
            step(t, sample)
            XCTAssertFalse(matching(t))
        }
        log.targetChanged()
        step(104, noSubscription)
        XCTAssertFalse(matching(104))
    }

    func testBuild24GapReadingSurvivesSubscriptionHandoffOnlyAsAnObservation() throws {
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter(fixed: true)
        log.start(UUID(), now: 0, fixed: true)
        func step(_ t: Double, _ sample: LocationFixAssessment) {
            filter.evaluate(sample, at: time(t))
            _ = log.observe(sample, state: filter.state, location: reading(t), now: t)
        }
        step(0, fix())
        step(1, fix())
        filter.interrupt(kind: .softReconnect)
        log.resetWindow(now: 46)
        log.subscriptionStopped(now: 46)
        // A background wake queued before the reading must recheck at execution,
        // whether the subscription is still missing or has just resumed.
        XCTAssertFalse(log.matchingWhileUnsubscribed(silenceLimit: 20, now: 47.95))
        step(48, fix(distance: 0.02, accuracy: 4.3, age: 0.01, ack: false, subscribed: false))
        XCTAssertTrue(log.matchingWhileUnsubscribed(silenceLimit: 20, now: 48))
        log.resetWindow(now: 48.001)
        _ = log.subscriptionResumed(now: 48.001)
        XCTAssertTrue(log.canReuseListener(listening: true, guideActive: false))
        XCTAssertTrue(log.shouldObservePosition(filter.decision(at: time(48.1)), recovery: nil, now: 48.1))
        let decision = filter.decision(at: time(68.1))
        let summary = try XCTUnwrap(log.measuredSummary(decision: decision))
        XCTAssertEqual(summary.distanceMeters, 0.02)
        XCTAssertEqual(summary.horizontalAccuracyMeters, 4.3)
        XCTAssertFalse(summary.isHistorical)
        XCTAssertEqual(summary.elapsedSeconds(at: 68.1), 20)
        XCTAssertFalse(decision.protocolLock)
        XCTAssertEqual(decision.validSampleCount, 0)
        XCTAssertFalse(log.matchingWhileUnsubscribed(silenceLimit: 20, now: 48.002))
        XCTAssertEqual(log.lastMatchWallClockDate, time(1))
        let view = log.fixedPresentation(decision: decision, permissionBlocked: false, reducedAccuracy: false,
                                         authenticated: true, subscribed: true, reconnecting: false, silenceLimit: 20,
                                         refreshRequested: true, stallRetryBlocked: true, trafficHealthy: true, now: 68.1)
        XCTAssertEqual(view.detail, .awaitingUpdate)
        XCTAssertEqual(view.action, .none)
        XCTAssertNil(view.progress)
        step(69, fix())
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testCoarseDistantDeviceReadingsShowDepartureWithoutClaimingSnapback() {
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter(fixed: true)
        log.start(UUID(), now: 0, fixed: true, reference: reading(-1, device: true), at: time(0))

        func observe(_ sample: LocationFixAssessment, at t: Double) -> Int? {
            let location = reading(t, device: sample.accessory == false)
            let evidence = log.positionEvidence(sample, location: location, now: t)
            filter.evaluate(sample, at: time(t), sustainedDeviation: evidence.position == "outside_target")
            _ = log.observe(sample, state: filter.state, location: location, now: t, positionEvidence: evidence)
            return log.evidenceFields(silenceLimit: 20, now: t)["far_non_accessory_streak"] as? Int
        }
        _ = observe(fix(), at: 0)
        _ = observe(fix(), at: 1)
        XCTAssertEqual(filter.state, .confirmed)
        let coarse = fix(distance: 10_940_071, accuracy: 3_664, accessory: false)
        XCTAssertEqual(observe(coarse, at: 11), 1)
        XCTAssertEqual(filter.state, .degraded)
        XCTAssertEqual(log.notice(silenceLimit: 20, now: 11), .checkingDeviation)
        XCTAssertEqual(observe(fix(distance: 10_938_831, accuracy: 29_793, accessory: false), at: 16), 2)
        let fields = log.evidenceFields(silenceLimit: 20, now: 16)
        XCTAssertEqual(fields["quality_status"] as? String, "low_accuracy")
        XCTAssertEqual(fields["position_status"] as? String, "outside_target")
        XCTAssertEqual(fields["outside_streak"] as? Int, 2)
        XCTAssertEqual(fields["device_streak"] as? Int, 2)
        XCTAssertEqual(fields["baseline_relation"] as? String, "unknown")
        XCTAssertEqual(log.notice(silenceLimit: 20, now: 16), .outsideTarget)
        let decision = filter.decision(at: time(16))
        XCTAssertEqual(decision.state, .recovering)
        XCTAssertFalse(decision.protocolLock)
        XCTAssertEqual(log.fixedPresentation(decision: decision, permissionBlocked: false, reducedAccuracy: false,
                                             authenticated: true, subscribed: true, reconnecting: false,
                                             silenceLimit: 20, now: 16).detail, .sustainedDeviation)
        XCTAssertEqual(log.measuredSummary(decision: decision)?.deviationStreak, 2)
        XCTAssertEqual(observe(coarse, at: 80), 1)
        XCTAssertNil(observe(fix(distance: 200, accuracy: 150, accessory: false), at: 81))
        XCTAssertNil(observe(fix(distance: 50_000, accuracy: -1, accessory: false), at: 82))
        XCTAssertNil(observe(fix(distance: 50_000, accessory: false, simulated: true), at: 83))
        XCTAssertEqual(observe(coarse, at: 84), 1)
        log.resetWindow(now: 85)
        XCTAssertEqual(observe(coarse, at: 86), 1)
        log.targetChanged()
        XCTAssertNil(observe(coarse, at: 87))
    }

    func testCoarseDepartureRequiresIndependentDeviceEvidenceAndNonOverlappingAccuracy() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, location: reading(0), now: 0)
        for invalid in [fix(distance: 1080, accuracy: 1000, accessory: false),
                        fix(distance: 5000, accuracy: 1000), fix(distance: 5000, accuracy: 1000, accessory: nil),
                        fix(distance: 5000, accuracy: 1000, accessory: false, ack: false),
                        fix(distance: 5000, accuracy: 1000, accessory: false, subscribed: false),
                        fix(distance: 5000, accuracy: 1000, accessory: false, age: 10)] {
            let evidence = log.positionEvidence(invalid, location: reading(1, device: true), now: 1)
            XCTAssertEqual(evidence.outsideStreak, 0)
        }
        let coarse = fix(distance: 5000, accuracy: 1000, accessory: false)
        _ = log.observe(coarse, state: .degraded, location: reading(1, device: true), now: 1)
        _ = log.observe(coarse, state: .recovering, location: reading(1.2, device: true), now: 1.2)
        XCTAssertEqual(log.notice(silenceLimit: 20, now: 1.2), .checkingDeviation)
        _ = log.observe(fix(), state: .confirmed, location: reading(2), now: 2)
        XCTAssertNil(log.evidenceFields(silenceLimit: 20, now: 2)["far_non_accessory_streak"])
    }

    func testDistantSystemReadingsRemainObservableWithoutSubscriptionOrAcknowledgement() throws {
        for subscribed in [false, true] {
            var log = LocationSessionDiagnostics()
            log.start(UUID(), now: 0, fixed: true)
            let away = fix(distance: 10_940_071, accuracy: 3664, accessory: false, ack: false, subscribed: subscribed)
            func observe(_ sample: LocationFixAssessment, _ t: Double) -> [String: Any] {
                _ = log.observe(sample, state: .recovering, location: reading(t, device: true), now: t)
                return log.evidenceFields(silenceLimit: 20, now: t)
            }
            XCTAssertNil(observe(away, 1)["far_non_accessory_streak"])
            _ = log.observe(fix(), state: .confirmed, location: reading(2), now: 2)
            log.resetWindow(now: 3)
            XCTAssertEqual(observe(away, 4)["far_non_accessory_streak"] as? Int, 1)
            log.recordIgnoredSample(.duplicate, now: 5)
            let second = try XCTUnwrap(log.observe(away, state: .recovering, location: reading(8, device: true), now: 8))
            XCTAssertEqual(second["reason"] as? String, subscribed ? "awaiting_ack" : "no_subscription")
            let fields = log.evidenceFields(silenceLimit: 20, now: 8)
            XCTAssertEqual(fields["far_non_accessory_streak"] as? Int, 2)
            XCTAssertEqual(fields["outside_streak"] as? Int, 0)
            XCTAssertEqual(fields["device_streak"] as? Int, 0)
            XCTAssertEqual(fields["baseline_relation"] as? String, "unknown")
            XCTAssertNil(log.notice(silenceLimit: 20, now: 8))
            XCTAssertEqual(observe(away, 68)["far_non_accessory_streak"] as? Int, 1)
            XCTAssertNil(observe(fix(distance: 1080, accuracy: 1000, accessory: false, ack: false), 69)["far_non_accessory_streak"])
            XCTAssertEqual(observe(away, 70)["far_non_accessory_streak"] as? Int, 1)
            log.targetChanged()
            XCTAssertNil(observe(away, 71)["far_non_accessory_streak"])
        }
    }

    func testUnlinkedDeviceDepartureRequiresNewPairWithoutDeclaringSnapback() {
        for subscribed in [false, true] {
            var log = LocationSessionDiagnostics()
            var filter = LocationConfirmationFilter(fixed: true)
            log.start(UUID(), now: 0, fixed: true)
            func step(_ sample: LocationFixAssessment, at t: Double) {
                let point = reading(t, device: sample.accessory == false)
                let evidence = log.positionEvidence(sample, location: point, now: t)
                filter.evaluate(sample, at: time(t), sustainedDeviation: evidence.sustainedDeviation)
                _ = log.observe(sample, state: filter.state, location: point, now: t,
                                decision: filter.decision(at: time(t)), positionEvidence: evidence)
            }
            step(fix(), at: 0)
            step(fix(), at: 1)
            filter.interrupt(kind: .softReconnect)
            log.resetWindow(now: 2)
            let away = fix(distance: 10_940_000, accuracy: 3_664, accessory: false, ack: false, subscribed: subscribed)
            step(away, at: 3)
            step(away, at: 3.4)
            XCTAssertFalse(filter.requiresStrictReconfirmation)
            step(away, at: 5)
            XCTAssertTrue(filter.requiresStrictReconfirmation)
            XCTAssertNil(log.notice(silenceLimit: 20, now: 5))
            XCTAssertEqual(log.evidenceFields(silenceLimit: 20, now: 5)["outside_streak"] as? Int, 0)
            filter.interrupt(kind: .softReconnect)
            log.resetWindow(now: 6)
            step(fix(), at: 7)
            XCTAssertTrue(filter.decision(at: time(7)).awaitingSecondFix)
            XCTAssertFalse(filter.state.hasLock)
            step(fix(), at: 8)
            XCTAssertEqual(filter.state, .confirmed)
            XCTAssertFalse(filter.requiresStrictReconfirmation)
        }
    }

    func testStopNotificationDoesNotDiscardMatchAfterEmptySnapshot() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, location: reading(1), now: 1)
        func stop(_ t: Double) {
            if log.subscriptionStopped(now: t) { log.resetWindow(now: t) }
        }
        stop(2)
        let gap = fix(ack: false, subscribed: false)
        _ = log.observe(gap, state: .recovering, location: reading(2.1), now: 2.1)
        stop(2.2)
        XCTAssertTrue(log.matchingWhileUnsubscribed(silenceLimit: 20, now: 10))
        XCTAssertEqual(log.context(now: 10)["window_revision"] as? Int, 1)
        XCTAssertEqual(log.subscriptionResumed(now: 11), 9)
        stop(12)
        XCTAssertFalse(log.matchingWhileUnsubscribed(silenceLimit: 20, now: 12))
        XCTAssertEqual(log.context(now: 12)["window_revision"] as? Int, 2)
    }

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

    func testListenerRestartPreservesDeviationOnlyWithinTheSameEvidenceWindow() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true, reference: reading(-1, device: true), at: time(0))
        _ = log.observe(fix(), state: .confirmed, location: reading(2), now: 2)
        let away = fix(distance: 10_000, accessory: false)
        _ = log.observe(away, state: .degraded, location: reading(3, device: true), now: 3)
        log.listenerRestarted()
        log.recordIgnoredSample(.beforeWindow, beforeWindowGap: 0.1, now: 48.1)
        XCTAssertEqual(log.context(now: 49)["before_window_gap_ms"] as? Int, 100)
        XCTAssertNil(log.evidenceFields(silenceLimit: 20, now: 49)["last_fix_distance_m"])

        let second = log.positionEvidence(away, location: reading(53, device: true), now: 53)
        XCTAssertEqual(second.position, "outside_target")
        XCTAssertEqual(second.outsideStreak, 2)
        XCTAssertEqual(second.notice, .nearBaseline)
        // Both measurement and receipt gaps must stay below 60 seconds.
        for measured in [53.5, 63] {
            let late = log.positionEvidence(away, location: reading(measured, device: true), now: 63)
            XCTAssertEqual(late.outsideStreak, 1)
        }
        log.resetWindow(now: 49)
        XCTAssertEqual(log.positionEvidence(away, location: reading(53, device: true), now: 53).outsideStreak, 1)
        log.resetWindow(discardReference: true, now: 50)
        XCTAssertEqual(log.positionEvidence(away, location: reading(53, device: true), now: 53).outsideStreak, 0)
    }

    @MainActor
    func testFirstDeliveryAfterRestartCanStartTheDepartureWatch() async throws {
        let tracker = LocationConfirmationTracker()
        tracker.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: time(0))
        let link = LocationLinkRecovery(confirmation: tracker)
        link.status = { _ in .init(isRunning: true, isSubscribed: true) }
        defer { link.cancel() }
        func event(_ t: Double) -> LocationEventTime { LocationEventTime(wall: time(t), monotonic: t) }
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        func accept(_ fix: LocationFixAssessment, at t: Double) -> LocationLinkRecovery.Update {
            let location = reading(t, device: fix.accessory == false)
            let evidence = log.positionEvidence(fix, location: location, now: t)
            let result = link.evaluate(fix, measuredAt: location.timestamp, evidence: evidence, at: event(t))
            _ = log.observe(fix, state: result.decision.state, location: location, now: t, positionEvidence: evidence)
            return result.update
        }
        _ = accept(fix(age: 0, range: .near), at: 2)
        let away = fix(distance: 10_000, accessory: false, age: 0)
        XCTAssertFalse(accept(away, at: 3).startedLoss)
        _ = tracker.checkFreshness(at: event(48))
        let request = try XCTUnwrap(link.requestStallRecovery(.manual, at: event(48), active: true, healthy: true))
        XCTAssertTrue(link.completeStallRestart(request, started: true, at: event(48.25)))
        log.listenerRestarted()
        let update = accept(away, at: 53)
        XCTAssertEqual(update.stallReport?.reason, .sampleReceived)
        XCTAssertTrue(update.startedLoss)
        XCTAssertTrue(link.isWatchingLock)
    }

    func testDuplicatesCannotBridgeSilenceBetweenAcceptedDeliveries() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, location: reading(0), now: 0)
        let away = fix(distance: 10_000, accessory: false)
        _ = log.observe(away, state: .degraded, location: reading(1, device: true), now: 1)
        log.recordIgnoredSample(.duplicate, now: 9)
        // A 10s slow delivery remains within the 60s fixed deviation continuity limit,
        // while a >= 60s gap between accepted deliveries must reset the streak.
        _ = log.observe(fix(distance: 10_000, accessory: false, age: 1), state: .recovering,
                        location: reading(10, device: true), now: 11)
        XCTAssertEqual(log.notice(silenceLimit: 20, now: 11), .outsideTarget)
        log.recordIgnoredSample(.duplicate, now: 69)
        _ = log.observe(fix(distance: 10_000, accessory: false, age: 1), state: .recovering,
                        location: reading(70, device: true), now: 71)
        XCTAssertEqual(log.notice(silenceLimit: 20, now: 71), .checkingDeviation)
        log.recordIgnoredSample(.stale, now: 71.5)
        _ = log.observe(away, state: .recovering, location: reading(72, device: true), now: 72)
        XCTAssertEqual(log.notice(silenceLimit: 20, now: 72), .checkingDeviation)
        _ = log.observe(away, state: .recovering, location: reading(73, device: true), now: 73)
        XCTAssertEqual(log.notice(silenceLimit: 20, now: 73), .outsideTarget)
    }

    func testQualityWarningCannotCreateOrHideAnUnrelatedCandidate() {
        for warning in [fix(accuracy: 200), fix(frozen: true)] {
            var log = LocationSessionDiagnostics()
            var filter = LocationConfirmationFilter(fixed: true)
            log.start(UUID(), now: 0, fixed: true)
            filter.evaluate(warning, at: time(0))
            _ = log.observe(warning, state: filter.state, location: reading(0), now: 0,
                            decision: filter.decision(at: time(0)))
            filter.evaluate(fix(), at: time(0.5))
            let d = filter.decision(at: time(0.5))
            _ = log.observe(fix(), state: d.state, location: reading(0.5), now: 0.5, decision: d)
            let notice = log.notice(silenceLimit: filter.silenceLimit, now: 0.5, decision: d)
            if warning.lowAccuracy {
                XCTAssertEqual(notice, .waitingForSecond)
                XCTAssertEqual(d.validSampleCount, 1)
            } else {
                XCTAssertNil(notice)
                XCTAssertEqual(d.state, .confirmed)
                XCTAssertFalse(d.verticalRiskActive)
            }
        }
    }

    func testDwellSamplesDoNotMoveTheFirstCandidateDeadline() throws {
        var filter = LocationConfirmationFilter(fixed: true)
        filter.evaluate(fix(), at: time(-2))
        filter.evaluate(fix(), at: time(-1))
        filter.interrupt(kind: .deviationOrNonAccessory)
        filter.evaluate(fix(accuracy: 200), at: time(1.9))
        filter.evaluate(fix(age: 0.3), at: time(2))
        filter.evaluate(fix(), at: time(2.8))
        let during = filter.decision(at: time(2.85))
        XCTAssertTrue(during.awaitingRecoveryDwell)
        XCTAssertFalse(during.awaitingSecondFix)
        XCTAssertEqual(during.validSampleCount, 2)
        XCTAssertEqual(try XCTUnwrap(during.dwellRemainingSeconds), 0.05, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(filter.checkFreshness(at: time(2.85))), 0.05, accuracy: 0.001)
        _ = filter.checkFreshness(at: time(3))
        let after = filter.decision(at: time(3))
        XCTAssertFalse(after.awaitingRecoveryDwell)
        XCTAssertTrue(after.awaitingSecondFix)
        XCTAssertEqual(after.validSampleCount, 1)
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(8)), 19, accuracy: 0.001)
        _ = filter.checkFreshness(at: time(27))
        let expired = filter.decision(at: time(27))
        XCTAssertTrue(expired.candidateExpired)
        XCTAssertFalse(expired.awaitingRecoveryDwell)
        XCTAssertEqual(expired.validSampleCount, 0)
        filter.evaluate(fix(), at: time(27.1))
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertTrue(filter.decision(at: time(27.1)).awaitingSecondFix)
        filter.evaluate(fix(), at: time(28.1))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testCadenceChangeDropsThePendingNoticeButRetainsTheLastReading() {
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter()
        log.start(UUID(), now: 0, fixed: true)
        filter.evaluate(fix(), at: time(0))
        _ = log.observe(fix(), state: filter.state, location: reading(0), now: 0)
        XCTAssertEqual(log.notice(silenceLimit: filter.silenceLimit, now: 1, decision: filter.decision(at: time(1))), .waitingForSecond)
        filter.setSubscriptionInterval(10)
        let fields = log.evidenceFields(silenceLimit: filter.silenceLimit, now: 1, decision: filter.decision(at: time(1)))
        XCTAssertEqual(fields["awaiting_second_fix"] as? Bool, false)
        XCTAssertEqual(fields["last_fix_distance_m"] as? Double, 0.12)
        XCTAssertNil(log.notice(silenceLimit: filter.silenceLimit, now: 1))
        filter.evaluate(fix(), at: time(2))
        _ = log.observe(fix(), state: filter.state, location: reading(2), now: 2)
        XCTAssertEqual(filter.state, .pending)
        XCTAssertEqual(log.notice(silenceLimit: filter.silenceLimit, now: 2, decision: filter.decision(at: time(2))), .waitingForSecond)
    }

    func testSingleMatchInDwellDoesNotRenewFixedLockOrCreateAPair() {
        var filter = LocationConfirmationFilter(fixed: true)
        for (t, sample) in [(-1.0, fix()), (0, fix()), (23.5, fix(accuracy: 200)), (24, fix())] {
            _ = filter.checkFreshness(at: time(t))
            filter.evaluate(sample, at: time(t))
        }
        let during = filter.decision(at: time(24))
        XCTAssertTrue(during.awaitingRecoveryDwell)
        XCTAssertFalse(during.awaitingSecondFix)
        XCTAssertNil(during.candidateRemainingSeconds)
        XCTAssertEqual(filter.checkFreshness(at: time(25)), 20)
        XCTAssertEqual(filter.state, .degraded)
        XCTAssertFalse(filter.decision(at: time(25)).awaitingRecoveryDwell)
        XCTAssertNil(filter.checkFreshness(at: time(45)))
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertEqual(filter.decision(at: time(45)).validSampleCount, 0)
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
        var filter = LocationConfirmationFilter(fixed: true)
        filter.evaluate(fix(), at: time(-2))
        filter.evaluate(fix(), at: time(-1))
        filter.interrupt(kind: .deviationOrNonAccessory)
        // Strict reconfirmation after deviation uses the fixed pairing window (>= 25s).
        filter.evaluate(fix(), at: time(2))
        XCTAssertEqual(filter.state, .recovering)
        let window = filter.candidatePairingWindow
        XCTAssertGreaterThanOrEqual(window, 25)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(10)), window - 8, accuracy: 0.001)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(2 + window)), 0)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(1)), 0)
        var invalidated = filter
        invalidated.evaluate(fix(ack: false), at: time(7))
        XCTAssertEqual(invalidated.candidateGraceRemaining(at: time(8)), 0)
        filter.evaluate(fix(), at: time(18))
        XCTAssertEqual(filter.state, .confirmed)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(19)), 0)
    }

    func testFixedGraceDoesNotChangeMotionTimingOrExtendExpiredCandidates() {
        var motion = LocationConfirmationFilter()
        motion.evaluate(fix(fixed: false), at: time(2))
        XCTAssertEqual(motion.candidateGraceRemaining(at: time(5)), 0)
        for step in [1.0, 10, 25] {
            var filter = LocationConfirmationFilter(expectedInterval: step, fixed: true)
            filter.evaluate(fix(), at: time(1))
            filter.evaluate(fix(), at: time(1))
            XCTAssertEqual(filter.state, .pending)
            let pairingWindow = filter.candidatePairingWindow
            XCTAssertGreaterThanOrEqual(pairingWindow, 25)
            XCTAssertEqual(filter.candidateGraceRemaining(at: time(3)), pairingWindow - 2, accuracy: 0.001)
            XCTAssertEqual(filter.candidateGraceRemaining(at: time(1 + pairingWindow)), 0)
            filter.evaluate(fix(), at: time(1 + pairingWindow))
            XCTAssertEqual(filter.state, .pending)
            filter.interrupt(kind: .targetChanged)
            XCTAssertEqual(filter.candidateGraceRemaining(at: time(2 + pairingWindow)), 0)
        }
    }

    func testFixedCandidateAfterNoiseCanDelayPromptWithoutRelaxingConfirmation() {
        var filter = LocationConfirmationFilter(fixed: true)
        filter.evaluate(fix(), at: time(-2))
        filter.evaluate(fix(), at: time(-1))
        filter.interrupt(kind: .deviationOrNonAccessory)
        filter.evaluate(fix(accuracy: 200), at: time(1.9))
        filter.evaluate(fix(), at: time(2))
        filter.evaluate(fix(), at: time(2.1))
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertEqual(filter.candidateGraceRemaining(at: time(8)), filter.candidatePairingWindow - 6, accuracy: 0.001)
        filter.evaluate(fix(), at: time(18))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testFirstAcceptedReadingAfterRestartIsLoggedEvenWhenWaitingForSecond() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, now: 1)
        var filter = LocationConfirmationFilter(fixed: true)
        filter.evaluate(fix(), at: time(2))
        let first = log.observe(fix(), state: filter.state, now: 2, decision: filter.decision(at: time(2)),
                                afterStallRequest: 1)
        XCTAssertEqual(first?["after_stall_request_s"] as? Double, 1)
        XCTAssertEqual(first?["reason"] as? String, "awaiting_stability")
        XCTAssertEqual(first?["confirmed"] as? Bool, false)
    }

    func testNearTargetWithVerticalWarningThenSilenceDoesNotReportDeparture() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, location: reading(1), now: 1)
        let warning = fix(distance: 0.05, accuracy: 4.65, frozen: true)
        _ = log.observe(warning, state: .confirmed, location: reading(30), now: 30)
        let current = log.evidenceFields(silenceLimit: 20, now: 31)
        XCTAssertEqual(current["position_status"] as? String, "near_target")
        XCTAssertEqual(current["quality_status"] as? String, "vertical_trend")
        XCTAssertEqual(log.notice(silenceLimit: 20, now: 31), .verticalTrend)
        let expired = log.evidenceFields(silenceLimit: 20, now: 60)
        XCTAssertEqual(expired["position_status"] as? String, "unknown")
        XCTAssertEqual(expired["last_fix_distance_m"] as? Double, 0.05)
        XCTAssertEqual(log.notice(silenceLimit: 20, now: 60), .noUpdates)
    }

    func testNewWindowKeepsOnlyItsOwnClosestRejectionGap() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, location: reading(1), now: 1)
        log.resetWindow(now: 50)
        log.recordIgnoredSample(.beforeWindow, beforeWindowGap: 750, now: 51)
        XCTAssertEqual(log.context(now: 51)["before_window_gap_ms"] as? Int, 60_000)
        log.recordIgnoredSample(.beforeWindow, beforeWindowGap: 0.014, now: 52)
        XCTAssertNil(log.context(now: 52)["last_accepted_s"])
        XCTAssertNil(log.evidenceFields(silenceLimit: 10, now: 52)["last_fix_distance_m"])
        XCTAssertEqual(log.context(now: 52)["before_window_gap_ms"] as? Int, 14)
        log.resetWindow(now: 53)
        XCTAssertNil(log.context(now: 53)["before_window_gap_ms"])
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

        var filter = LocationConfirmationFilter(fixed: true)
        filter.evaluate(fix(), at: time(15))
        _ = log.observe(fix(), state: filter.state, location: reading(15), now: 15, decision: filter.decision(at: time(15)))
        log.recordIgnoredSample(.duplicate, now: 20)
        XCTAssertEqual(log.notice(silenceLimit: 10, now: 20, decision: filter.decision(at: time(20))), .waitingForSecond)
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
                     age: Double = 0.01, ack: Bool = true, subscribed: Bool = true,
                     range: LocationTargetRange = .far) -> LocationFixAssessment {
        LocationFixAssessment(
            range: range, accessory: accessory, simulated: simulated, horizontal: accuracy,
            vertical: frozen ? 21.01 : 9.5, age: age, distance: distance, tolerance: 80,
            increases: frozen ? 11 : 0, subscribed: subscribed, hasAcknowledgement: ack,
            frozen: frozen, fixed: fixed
        )
    }

    func testFixedVerticalUncertaintyDoesNotGrantOrImmediatelyRevokeConfirmation() {
        var filter = LocationConfirmationFilter(fixed: true)
        // First fix with vertical frozen flag still starts pairing for initial distant confirmation.
        filter.evaluate(fix(frozen: true), at: time(0))
        XCTAssertEqual(filter.state, .pending)
        XCTAssertTrue(filter.decision(at: time(0)).verticalRiskActive)
        filter.evaluate(fix(), at: time(1))
        XCTAssertEqual(filter.state, .confirmed)
        XCTAssertTrue(filter.decision(at: time(1)).protocolLock)

        // Motion mode (fixed: false) MUST still reject frozen vertical readings immediately.
        var motion = LocationConfirmationFilter(fixed: false)
        motion.evaluate(fix(fixed: false), at: time(1))
        motion.evaluate(fix(fixed: false), at: time(2))
        XCTAssertEqual(motion.state, .confirmed)
        motion.evaluate(fix(frozen: true, fixed: false), at: time(3))
        XCTAssertEqual(motion.state, .recovering)

        // Fixed mode continues holding horizontal confirmation while monitoring vertical risk separately.
        for t in 3...8 { filter.evaluate(fix(frozen: true), at: time(Double(t))) }
        XCTAssertEqual(filter.state, .confirmed)
        XCTAssertTrue(filter.decision(at: time(8)).verticalRiskActive)
        XCTAssertNotNil(filter.checkFreshness(at: time(27)))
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
        XCTAssertTrue(trend.frozen, "One flat reading does not end the trend")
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
        XCTAssertEqual(step(30, device), .nearBaseline)
        XCTAssertEqual(step(301, device), .checkingDeviation)
        XCTAssertEqual(evidence.referenceStatus, "expired")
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
        var filter = LocationConfirmationFilter(fixed: true)
        for i in 0...52 {
            let t = Double(i)
            filter.evaluate(fix(), at: time(t))
            _ = log.observe(fix(), state: filter.state, silenceLimit: filter.silenceLimit,
                            location: reading(t), now: t, decision: filter.decision(at: time(t)))
        }
        XCTAssertEqual(filter.state, .confirmed)
        // Enter awaitingUpdate at >= 20s silence (t = 73 = 52 + 21).
        _ = filter.checkFreshness(at: time(73))
        XCTAssertEqual(filter.state, .degraded)
        XCTAssertTrue(filter.decision(at: time(73)).protocolLock)
        // After prolonged silence (>= 45s at t = 98), transitions to recovering while preserving historical facts.
        XCTAssertNil(filter.checkFreshness(at: time(98)))
        XCTAssertEqual(filter.state, .recovering)
        // Single fresh matched fix restores confirmed immediately after pure silence.
        filter.evaluate(fix(), at: time(99))
        XCTAssertEqual(filter.state, .confirmed)
        let restored = try XCTUnwrap(log.observe(fix(), state: filter.state, silenceLimit: filter.silenceLimit,
                                                 location: reading(99), now: 99, decision: filter.decision(at: time(99))))
        XCTAssertEqual(restored["reason"] as? String, "matched")
        XCTAssertEqual(restored["confirmed"] as? Bool, true)
    }

    func testFixedTargetNeverConfirmsFromACKsOrAStaleOrContradictoryFix() {
        var filter = LocationConfirmationFilter(fixed: true)
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        let nonMatching = [
            fix(distance: 10_957_000, accessory: false),
            fix(distance: 80), fix(distance: -1), fix(distance: .nan), fix(accuracy: 216.15), fix(accuracy: -1),
            fix(accessory: nil), fix(simulated: true), fix(frozen: true, fixed: false),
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
        _ = log.observe(fix(), state: filter.state, silenceLimit: filter.silenceLimit, location: reading(22), now: 22)
        for i in 23...25 {
            let uncertain = fix(distance: 0.05, accuracy: 216.15)
            filter.evaluate(uncertain, at: time(Double(i)))
            _ = log.observe(uncertain, state: filter.state, silenceLimit: filter.silenceLimit, location: reading(Double(i)), now: Double(i))
        }
        let status = log.evidenceFields(silenceLimit: filter.silenceLimit, now: 25)
        XCTAssertEqual(status["position_status"] as? String, "near_target")
        XCTAssertEqual(status["quality_status"] as? String, "low_accuracy")
        XCTAssertEqual(log.notice(silenceLimit: filter.silenceLimit, now: 25), .lowAccuracy)
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertEqual(log.notice(silenceLimit: filter.silenceLimit, now: 117.8), .noUpdates)
    }

    // MARK: - New Acceptance Coverage

    func testDiagnosticCountsStayAlignedWithColdCandidateUntilItsDeadline() {
        var filter = LocationConfirmationFilter(fixed: true)
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        let first = fix(age: 0)
        filter.evaluate(first, at: time(0))
        _ = log.observe(first, state: filter.state, silenceLimit: filter.silenceLimit,
                        location: reading(0), now: 0, decision: filter.decision(at: time(0)))
        for t in [21.0, 25, 26] {
            _ = filter.checkFreshness(at: time(t))
            let decision = filter.decision(at: time(t))
            let fields = log.evidenceFields(silenceLimit: filter.silenceLimit, now: t, decision: decision)
            XCTAssertEqual(decision.awaitingSecondFix, t < 25)
            XCTAssertEqual(decision.validSampleCount, t < 25 ? 1 : 0)
            XCTAssertEqual(fields["awaiting_second_fix"] as? Bool, decision.awaitingSecondFix)
            XCTAssertEqual(fields["candidate_expired"] as? Bool, t >= 25)
            XCTAssertEqual(fields["valid_sample_count"] as? Int, decision.validSampleCount)
            XCTAssertEqual(fields["candidate_remaining_s"] as? Double, decision.candidateRemainingSeconds)
        }
    }

    func testRecoveryDwellExpiresWithoutAnotherCallbackOrAutomaticConfirmation() {
        var filter = LocationConfirmationFilter(fixed: true)
        filter.evaluate(fix(), at: time(0))
        filter.evaluate(fix(), at: time(1))
        filter.interrupt(kind: .softReconnect)
        filter.evaluate(fix(ack: false), at: time(3))
        filter.evaluate(fix(), at: time(3.3))
        XCTAssertTrue(filter.decision(at: time(3.4)).awaitingRecoveryDwell)
        XCTAssertEqual(filter.checkFreshness(at: time(3.5)), 0.5)
        // A delayed watchdog must also see the wait as over before its timer has run.
        let after = filter.decision(at: time(63))
        XCTAssertFalse(after.awaitingRecoveryDwell)
        XCTAssertFalse(after.awaitingSecondFix)
        XCTAssertEqual(after.validSampleCount, 0)
        XCTAssertNil(filter.checkFreshness(at: time(63)))
        XCTAssertEqual(filter.state, .recovering)
        filter.evaluate(fix(), at: time(64))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testLongInterruptionRequiresSamePairWhetherOrNotTimerRan() {
        for deadlines in [[21.0, 46], [131], []] {
            var filter = LocationConfirmationFilter(fixed: true)
            filter.evaluate(fix(), at: time(0))
            filter.evaluate(fix(), at: time(1))
            for t in deadlines { _ = filter.checkFreshness(at: time(t)) }
            filter.evaluate(fix(), at: time(132))
            let first = filter.decision(at: time(132))
            XCTAssertTrue(first.protocolLock, "Silence retains steady sending while a fresh pair is pending")
            XCTAssertTrue(first.requiresStrictReconfirmation)
            XCTAssertTrue(first.awaitingSecondFix)
            XCTAssertEqual(first.requiredFixes, 2)
            filter.evaluate(fix(), at: time(133))
            XCTAssertEqual(filter.state, .confirmed)
            XCTAssertFalse(filter.requiresStrictReconfirmation)
        }
    }

    func testOnlySilenceCanKeepSteadySendingAfterVerificationExpires() {
        for interruption in [LocationConfirmationFilter.InterruptionKind.softReconnect,
                             .authorizationOrClock, .targetChanged] {
            var filter = LocationConfirmationFilter(fixed: true)
            filter.evaluate(fix(), at: time(0))
            filter.evaluate(fix(), at: time(1))
            for seconds in [21.0, 46, 66, 121, 301, 901] {
                _ = filter.checkFreshness(at: time(seconds))
                let decision = filter.decision(at: time(seconds))
                XCTAssertTrue(decision.protocolLock)
                XCTAssertNotEqual(decision.state, .confirmed)
                XCTAssertEqual(decision.requiresStrictReconfirmation, seconds >= 121)
            }
            filter.interrupt(kind: interruption)
            XCTAssertFalse(filter.protocolLock)
        }

        var filter = LocationConfirmationFilter(fixed: true)
        filter.evaluate(fix(), at: time(0))
        filter.evaluate(fix(), at: time(1))
        _ = filter.checkFreshness(at: time(50))
        filter.evaluate(fix(distance: 500, accessory: false), at: time(51))
        XCTAssertFalse(filter.protocolLock)
        XCTAssertTrue(filter.requiresStrictReconfirmation)
    }

    func testChangingTargetKeepsOnlyTheUnresolvedAuthorizationOrClockRequirement() {
        var filter = LocationConfirmationFilter(fixed: true)
        let near = fix(age: 0, range: .near)
        filter.evaluate(near, at: time(0))
        XCTAssertEqual(filter.state, .confirmed)

        filter.interrupt(kind: .authorizationOrClock)
        filter.evaluate(near, at: time(1))
        XCTAssertTrue(filter.decision(at: time(1)).awaitingSecondFix)
        filter.interrupt(kind: .targetChanged)
        XCTAssertEqual(filter.decision(at: time(2)).validSampleCount, 0)
        filter.evaluate(near, at: time(3))
        let first = filter.decision(at: time(3))
        XCTAssertTrue(first.requiresStrictReconfirmation)
        XCTAssertTrue(first.awaitingSecondFix)
        XCTAssertFalse(first.protocolLock)
        filter.evaluate(near, at: time(4))
        XCTAssertEqual(filter.state, .confirmed)
        XCTAssertFalse(filter.requiresStrictReconfirmation)

        for cause in [LocationConfirmationFilter.InterruptionKind.deviationOrNonAccessory, .longOutage] {
            filter.interrupt(kind: cause)
            XCTAssertTrue(filter.requiresStrictReconfirmation)
            filter.interrupt(kind: .targetChanged)
            XCTAssertEqual(filter.requiredFixes(for: .near, fixed: true), 1)
        }
    }

    func testSustainedAccessoryDepartureReleasesLockAndRequiresPairEvenForNearTarget() {
        var filter = LocationConfirmationFilter(fixed: true)
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        filter.setTargetRange(.near)
        XCTAssertEqual(filter.decision(at: time(0)).requiredFixes, 1)
        func step(_ t: Double, distance: Double, accuracy: Double = 4) -> ConfirmationDecision {
            let sample = fix(distance: distance, accuracy: accuracy, age: 0, range: .near)
            let location = reading(t)
            let evidence = log.positionEvidence(sample, location: location, now: t)
            filter.evaluate(sample, at: time(t), sustainedDeviation: evidence.position == "outside_target")
            let decision = filter.decision(at: time(t))
            _ = log.observe(sample, state: filter.state, silenceLimit: filter.silenceLimit,
                            location: location, now: t, decision: decision, positionEvidence: evidence)
            return decision
        }
        XCTAssertEqual(step(0, distance: 0).state, .confirmed)
        let inaccurate = step(1, distance: 1000, accuracy: 200)
        XCTAssertFalse(inaccurate.requiresStrictReconfirmation)
        XCTAssertEqual(step(2, distance: 0).state, .confirmed)
        XCTAssertTrue(step(3, distance: 1000).protocolLock)
        XCTAssertFalse(step(5, distance: 1000).protocolLock)
        XCTAssertEqual(log.notice(silenceLimit: filter.silenceLimit, now: 5), .outsideTarget)
        let first = step(7, distance: 0)
        XCTAssertTrue(first.requiresStrictReconfirmation)
        XCTAssertTrue(first.awaitingSecondFix)
        XCTAssertEqual(first.requiredFixes, 2)
        XCTAssertEqual(step(8, distance: 0).state, .confirmed)
        XCTAssertFalse(filter.requiresStrictReconfirmation)
    }

    func testDelayedSecondFixCannotResurrectExpiredPair() {
        var filter = LocationConfirmationFilter(fixed: true)
        filter.evaluate(fix(), at: time(0))
        // Timestamp inside the window but delivered after the 25s cutoff.
        filter.evaluate(fix(age: 2), at: time(24))
        let candidate = filter.decision(at: time(26))
        XCTAssertTrue(candidate.awaitingSecondFix)
        XCTAssertFalse(candidate.candidateExpired)
        XCTAssertEqual(candidate.candidateResetReason, "expired")
        XCTAssertEqual(candidate.validSampleCount, 1)
        filter.evaluate(fix(), at: time(28))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testFixed15sColdStartAndSteadyStateNeverDropsLock() {
        var filter = LocationConfirmationFilter(expectedInterval: 1, fixed: true)
        // Cold start under 15s Core Location cadence: pair succeeds within >= 25s pairing window.
        filter.evaluate(fix(), at: time(0))
        XCTAssertEqual(filter.state, .pending)
        XCTAssertTrue(filter.decision(at: time(10)).awaitingSecondFix)
        XCTAssertGreaterThan(filter.decision(at: time(10)).candidateRemainingSeconds ?? 0, 14)

        filter.evaluate(fix(), at: time(15))
        XCTAssertEqual(filter.state, .confirmed)
        XCTAssertTrue(filter.decision(at: time(15)).protocolLock)

        // Steady-state 15s callbacks must remain confirmed with zero false degraded flips.
        for cycle in 2...6 {
            let t = Double(cycle) * 15.0
            _ = filter.checkFreshness(at: time(t - 0.1))
            XCTAssertEqual(filter.state, .confirmed)
            filter.evaluate(fix(), at: time(t))
            XCTAssertEqual(filter.state, .confirmed)
        }

        // Pure 24s silence (> awaitingUpdateThreshold) enters awaitingUpdate (.degraded) while holding protocolLock.
        let last = 90.0
        _ = filter.checkFreshness(at: time(last + 25.0))
        XCTAssertEqual(filter.state, .degraded)
        XCTAssertTrue(filter.decision(at: time(last + 25.0)).protocolLock)

        // Single fresh matched fix restores .confirmed immediately (requiredFixes == 1 for pure silence).
        filter.evaluate(fix(), at: time(last + 26.0))
        XCTAssertEqual(filter.state, .confirmed)
        XCTAssertEqual(filter.decision(at: time(last + 26.0)).requiredFixes, 1)
    }

    func testFixedVerticalTrendNeverVetoesHorizontalConfirmationAndBypassesLogThrottle() {
        var filter = LocationConfirmationFilter(fixed: true)
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)

        func step(_ t: Double, _ vertical: Double) -> [String: Any]? {
            let f = fix(frozen: vertical >= 20)
            filter.evaluate(f, at: time(t))
            let decision = filter.decision(at: time(t))
            return log.observe(f, state: filter.state, silenceLimit: filter.silenceLimit,
                               location: reading(t, vertical: vertical), now: t, decision: decision)
        }

        _ = step(0, 10)
        _ = step(1, 15)
        XCTAssertEqual(filter.state, .confirmed)

        // Immediate emission when vertical risk appears (bypasses 60s healthy heartbeat throttle).
        let appeared = step(5, 65)
        XCTAssertNotNil(appeared)
        XCTAssertEqual(appeared?["vertical_risk"] as? Bool, true)
        XCTAssertEqual(filter.state, .confirmed)
        XCTAssertEqual(
            log.fixedPresentation(decision: filter.decision(at: time(5)), permissionBlocked: false,
                                  reducedAccuracy: false, authenticated: true, subscribed: true,
                                  reconnecting: false, silenceLimit: filter.silenceLimit, now: 5).detail,
            .horizontalMatchVerticalRisk
        )

        // Immediate emission when vertical risk clears.
        let cleared = step(6, 5)
        XCTAssertNotNil(cleared)
        XCTAssertEqual(cleared?["vertical_risk"] as? Bool, false)
        XCTAssertEqual(filter.state, .confirmed)

        // Horizontal lowAccuracy still blocks confirmation even with nominal vertical accuracy.
        filter.evaluate(fix(accuracy: 250), at: time(7))
        filter.evaluate(fix(accuracy: 250), at: time(8))
        filter.evaluate(fix(accuracy: 250), at: time(9))
        XCTAssertEqual(filter.state, .recovering)
    }

    func testSoftReconnectPreservesHistoricalFactsWhileTargetChangeClearsThem() {
        var filter = LocationConfirmationFilter(fixed: true)
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        for t in [1.0, 2.0] {
            filter.evaluate(fix(), at: time(t))
            _ = log.observe(fix(), state: filter.state, silenceLimit: filter.silenceLimit,
                            location: reading(t), now: t, decision: filter.decision(at: time(t)))
        }
        XCTAssertTrue(filter.hasConfirmedTarget)
        XCTAssertTrue(log.hasHistoricalConfirmation)

        // Soft reconnect preserves historical confirmation facts, clears current window & ACKs.
        filter.interrupt(kind: .softReconnect)
        log.resetWindow(now: 5)
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertTrue(filter.hasConfirmedTarget)
        XCTAssertTrue(log.hasHistoricalConfirmation)
        XCTAssertEqual(
            log.fixedPresentation(decision: filter.decision(at: time(5)), permissionBlocked: false,
                                  reducedAccuracy: false, authenticated: true, subscribed: false,
                                  reconnecting: true, silenceLimit: filter.silenceLimit, now: 5).detail,
            .awaitingUpdate
        )

        // Target change clears all historical confirmation facts and restores 2-fix cold confirmation.
        filter.interrupt(kind: .targetChanged)
        log.targetChanged()
        XCTAssertEqual(filter.state, .pending)
        XCTAssertFalse(filter.hasConfirmedTarget)
        XCTAssertFalse(log.hasHistoricalConfirmation)
        XCTAssertEqual(filter.requiredFixes(for: .far, fixed: true), 2)
    }

    func testLowFrequency15sAnd30sDeparturesStillTriggerSustainedDeviationAndSnapback() {
        for cadence in [15.0, 30.0] {
            var filter = LocationConfirmationFilter(fixed: true)
            var log = LocationSessionDiagnostics()
            log.start(UUID(), now: 0, fixed: true, reference: reading(-1, device: true), at: time(0))
            filter.evaluate(fix(), at: time(0))
            _ = log.observe(fix(), state: filter.state, silenceLimit: filter.silenceLimit, location: reading(0), now: 0)
            filter.evaluate(fix(), at: time(1))
            _ = log.observe(fix(), state: filter.state, silenceLimit: filter.silenceLimit, location: reading(1), now: 1)
            XCTAssertEqual(filter.state, .confirmed)

            let away1 = fix(distance: 10_000, accessory: false)
            filter.evaluate(away1, at: time(1 + cadence))
            _ = log.observe(away1, state: filter.state, silenceLimit: filter.silenceLimit,
                            location: reading(1 + cadence, device: true), now: 1 + cadence,
                            decision: filter.decision(at: time(1 + cadence)))

            let away2 = fix(distance: 10_000, accessory: false)
            filter.evaluate(away2, at: time(1 + 2 * cadence))
            _ = log.observe(away2, state: filter.state, silenceLimit: filter.silenceLimit,
                            location: reading(1 + 2 * cadence, device: true), now: 1 + 2 * cadence,
                            decision: filter.decision(at: time(1 + 2 * cadence)))

            XCTAssertEqual(filter.state, .recovering)
            XCTAssertTrue(filter.requiresStrictReconfirmation)
            XCTAssertEqual(log.evidenceFields(silenceLimit: filter.silenceLimit, now: 1 + 2 * cadence)["outside_streak"] as? Int, 2)
            XCTAssertEqual(log.notice(silenceLimit: filter.silenceLimit, now: 1 + 2 * cadence), .nearBaseline)
            XCTAssertEqual(
                log.fixedPresentation(decision: filter.decision(at: time(1 + 2 * cadence)),
                                      permissionBlocked: false, reducedAccuracy: false,
                                      authenticated: true, subscribed: true, reconnecting: false,
                                      silenceLimit: filter.silenceLimit, now: 1 + 2 * cadence).detail,
                .suspectedSnapback
            )

            // Reconfirming after deviation requires 2 fresh matched fixes, then clears requiresStrictReconfirmation.
            filter.evaluate(fix(), at: time(2 + 2 * cadence))
            XCTAssertEqual(filter.state, .recovering)
            filter.evaluate(fix(), at: time(3 + 2 * cadence))
            XCTAssertEqual(filter.state, .confirmed)
            XCTAssertFalse(filter.requiresStrictReconfirmation)
        }
    }

    func testMonotonicThresholdsNeverInvertForSlowSubscriptionsAndExpiredCandidatesNeverRevive() {
        for expected in [1.0, 10.0, 15.0, 25.0] {
            for observed in [1.0, 15.0, 25.0] {
                var filter = LocationConfirmationFilter(expectedInterval: expected, fixed: true)
                filter.evaluate(fix(), at: time(100))
                filter.evaluate(fix(), at: time(100 + observed))
                filter.evaluate(fix(), at: time(100 + 2 * observed))
                let d = filter.decision(at: time(100 + 2 * observed))
                XCTAssertGreaterThan(d.awaitingUpdateThreshold, LocationFixAssessment.maximumAge)
                XCTAssertGreaterThan(d.candidatePairingWindow, d.awaitingUpdateThreshold)
                XCTAssertGreaterThan(d.prolongedSilenceThreshold, d.candidatePairingWindow)
            }
        }

        // Expired candidate cannot retroactively pair with an earlier fix.
        var filter = LocationConfirmationFilter(fixed: true)
        filter.evaluate(fix(), at: time(0))
        let deadline = filter.candidatePairingWindow
        _ = filter.checkFreshness(at: time(deadline + 0.1))
        XCTAssertNil(filter.decision(at: time(deadline + 0.1)).candidateRemainingSeconds)
        XCTAssertTrue(filter.decision(at: time(deadline + 0.1)).candidateExpired)
        filter.evaluate(fix(), at: time(deadline + 1))
        XCTAssertEqual(filter.state, .pending)
    }
}
