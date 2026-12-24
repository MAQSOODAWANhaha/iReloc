import Foundation
import XCTest
@testable import iReloc

final class FixedLocationReviewTests: XCTestCase {
    private func date(_ t: TimeInterval) -> Date { Date(timeIntervalSince1970: 10_000 + t) }

    private func reading(_ t: TimeInterval, accessory: Bool = true, latitude: Double = 37) -> LiveLocationTelemetry {
        LiveLocationTelemetry(latitude: latitude, longitude: -122, altitude: 10, horizontalAccuracy: 5,
                              verticalAccuracy: 9, speed: 0, isSimulatedBySoftware: false,
                              isProducedByAccessory: accessory, timestamp: date(t))
    }

    private func sample(_ distance: Double = 0.03, accessory: Bool = true, age: Double = 0) -> LocationFixAssessment {
        LocationFixAssessment(range: .far, accessory: accessory, simulated: false, horizontal: 5,
                              vertical: 9, age: age, distance: distance, tolerance: 80, increases: 0,
                              subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
    }

    func testFiveStatusHeadingsPreserveDiagnosticDetail() {
        XCTAssertEqual(Set(FixedLocationDetail.allCases.map(\.status)), Set(FixedLocationStatus.allCases))
        XCTAssertEqual(FixedLocationStatus.allCases.count, 5)
        XCTAssertEqual(FixedLocationDetail.horizontalMatchVerticalRisk.status, .confirmed)
        XCTAssertEqual(FixedLocationDetail.awaitingUpdate.status, .review)
        XCTAssertEqual(FixedLocationDetail.qualityInsufficient.status, .review)
        XCTAssertEqual(FixedLocationDetail.reviewingDeviation.status, .review)
        XCTAssertEqual(FixedLocationDetail.suspectedSnapback.status, .deviated)
    }

    func testUnresolvedDeviationOffersRecoveryOnlyAfterTimeout() {
        for previouslyConfirmed in [false, true] {
            var log = LocationSessionDiagnostics()
            var filter = LocationConfirmationFilter(fixed: true)
            log.start(UUID(), now: 0, fixed: true)
            func step(_ t: Double, distance: Double) {
                let fix = sample(distance)
                let location = reading(t)
                let evidence = log.positionEvidence(fix, location: location, now: t)
                filter.evaluate(fix, at: date(t), sustainedDeviation: evidence.sustainedDeviation)
                _ = log.observe(fix, state: filter.state, location: location, now: t,
                                decision: filter.decision(at: date(t)), positionEvidence: evidence)
            }
            func view(_ t: Double, prompt: Bool, guide: Bool = false) -> FixedLocationPresentation {
                log.fixedPresentation(decision: filter.decision(at: date(t)), permissionBlocked: false,
                                      reducedAccuracy: false, authenticated: true, subscribed: true,
                                      reconnecting: false, silenceLimit: 20, refreshRequested: prompt,
                                      guideActive: guide, now: t)
            }
            if previouslyConfirmed {
                step(0, distance: 0.03)
                step(1, distance: 0.03)
            }
            // Before first confirmation or where the horizontal error overlaps the target.
            for t in 2...26 { step(Double(t), distance: previouslyConfirmed ? 82 : 1_000) }
            XCTAssertEqual(view(26, prompt: false).detail, .reviewingDeviation)
            XCTAssertEqual(view(26, prompt: false).action, .none)
            XCTAssertEqual(view(26, prompt: true).action, .recommendRecovery)
            XCTAssertEqual(view(26, prompt: true, guide: true).action, .none)
        }
    }

    func testConnectionProgressAndCandidateProtectAgainstStaleActions() {
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter(fixed: true)
        log.start(UUID(), now: 0, fixed: true)
        filter.evaluate(sample(), at: date(1))
        func view(connected: Bool = true, reconnecting: Bool = false, blocked: Bool = false) -> FixedLocationPresentation {
            log.fixedPresentation(decision: filter.decision(at: date(2)), permissionBlocked: blocked,
                                  reducedAccuracy: false, authenticated: connected, subscribed: true,
                                  reconnecting: reconnecting, silenceLimit: 20, refreshRequested: true, now: 2)
        }
        XCTAssertEqual(view().progress, .waitingForSecond)
        XCTAssertEqual(view(connected: false).progress, .connecting)
        XCTAssertEqual(view(reconnecting: true).progress, .reconnecting)
        XCTAssertEqual(view(blocked: true).detail, .serviceFault)
        for state in [view(), view(connected: false), view(reconnecting: true), view(blocked: true)] {
            XCTAssertEqual(state.action, .none)
        }
    }

    func testRestoringUpdatesSuppressesRetryAndAutomaticGuideButAllowsExplicitRefresh() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        var filter = LocationConfirmationFilter(fixed: true)
        for t in [1.0, 2] { filter.evaluate(sample(), at: date(t)) }
        _ = filter.checkFreshness(at: date(50))
        let decision = filter.decision(at: date(50))
        func presentation(restarting: Bool, guide: Bool = false, blocked: Bool = false,
                          healthy: Bool = true) -> FixedLocationPresentation {
            log.fixedPresentation(decision: decision, permissionBlocked: blocked, reducedAccuracy: false,
                                  authenticated: true, subscribed: true, reconnecting: false, silenceLimit: 20,
                                  refreshRequested: true, guideActive: guide, recoveringUpdates: restarting,
                                  stallRetryBlocked: !restarting && healthy, now: 50)
        }
        let active = presentation(restarting: true)
        XCTAssertEqual(active.detail, .awaitingUpdate)
        XCTAssertEqual(active.progress, .restoringUpdates)
        XCTAssertEqual(active.action, .manualRefresh)
        XCTAssertEqual(presentation(restarting: true, guide: true).action, .none)
        XCTAssertEqual(presentation(restarting: true, blocked: true).detail, .serviceFault)
        XCTAssertNil(presentation(restarting: false).progress)
        XCTAssertEqual(presentation(restarting: false).action, .manualRefresh)
        XCTAssertEqual(presentation(restarting: false, healthy: false).action, .optionalRecovery)
        XCTAssertEqual(presentation(restarting: false, guide: true, healthy: false).action, .none)
        XCTAssertFalse(LocationRefreshRequest.automatic.shouldStart(decision, recoveringUpdates: true))
        XCTAssertTrue(LocationRefreshRequest.explicit.shouldStart(decision, recoveringUpdates: true))
    }

    func testReducedAccuracyCannotConsumeAFixOrReuseTheOldLock() {
        var window = LocationObservationWindow(start: date(0))
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter(fixed: true)
        log.start(UUID(), now: 0, fixed: true)
        for t in [1.0, 2] { filter.evaluate(sample(), at: date(t)) }
        XCTAssertEqual(filter.state, .confirmed)
        let view = log.fixedPresentation(decision: filter.decision(at: date(2)), permissionBlocked: false,
                                         reducedAccuracy: true, authenticated: true, subscribed: true,
                                         reconnecting: false, silenceLimit: 20, now: 2)
        XCTAssertEqual(view.detail.status, .serviceFault)
        XCTAssertEqual(view.action, .none)
        filter.interrupt(kind: .authorizationOrClock)
        XCTAssertEqual(window.ingest(timestamp: date(3), now: date(3), reducedAccuracy: true), .reducedAccuracy)
        XCTAssertFalse(filter.state.hasLock)
        XCTAssertFalse(filter.hasConfirmedTarget)
        filter.evaluate(sample(), at: date(4))
        XCTAssertTrue(filter.decision(at: date(4)).awaitingSecondFix)
        filter.evaluate(sample(), at: date(5))
        XCTAssertEqual(filter.state, .confirmed)
    }

    func testBusinessEvidenceIncludesFirstDepartureAndEscalationWithoutRepeats() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true, reference: reading(-1, accessory: false), at: date(0))
        _ = log.observe(sample(), state: .confirmed, location: reading(0), now: 0)
        func step(_ t: Double, latitude: Double) -> Bool {
            let fix = sample(1_000, accessory: false)
            let point = reading(t, accessory: false, latitude: latitude)
            let next = log.positionEvidence(fix, location: point, now: t)
            let highlight = log.beginsDeviation(next)
            let fields = log.observe(fix, state: .recovering, location: point, now: t, positionEvidence: next)
            if highlight { XCTAssertNotNil(fields) }
            return highlight
        }
        XCTAssertFalse(step(50, latitude: 37.01))
        XCTAssertTrue(step(52, latitude: 37.01))
        XCTAssertEqual(log.notice(silenceLimit: 20, now: 52), .outsideTarget)
        XCTAssertFalse(step(54, latitude: 37.01))
        XCTAssertFalse(step(58, latitude: 37))
        XCTAssertTrue(step(60, latitude: 37))
        XCTAssertEqual(log.notice(silenceLimit: 20, now: 60), .nearBaseline)
        XCTAssertFalse(step(62, latitude: 37))
    }

    func testOldDepartureDoesNotKeepReportingCurrentDeviation() {
        for device in [true, false] {
            var log = LocationSessionDiagnostics()
            log.start(UUID(), now: 0, fixed: true, reference: reading(-1, accessory: false), at: date(0))
            _ = log.observe(sample(), state: .confirmed, location: reading(0), now: 0)
            for t in [1.0, 16.0] {
                _ = log.observe(sample(1_000, accessory: !device), state: .recovering,
                                location: reading(t, accessory: !device), now: t)
            }
            var filter = LocationConfirmationFilter(fixed: true)
            filter.evaluate(sample(), at: date(-1))
            filter.evaluate(sample(), at: date(0))
            filter.interrupt(kind: .deviationOrNonAccessory)
            func display(_ t: Double) -> FixedLocationDetail {
                log.fixedPresentation(decision: filter.decision(at: date(t)), permissionBlocked: false,
                                      reducedAccuracy: false, authenticated: true, subscribed: true,
                                      reconnecting: false, silenceLimit: 20, now: t).detail
            }
            XCTAssertEqual(display(16), device ? .suspectedSnapback : .sustainedDeviation)
            XCTAssertEqual(display(99), .awaitingUpdate)
            XCTAssertEqual(log.lastHistoricalDistanceMeters, 0.03)
            let summary = log.measuredSummary(decision: filter.decision(at: date(99)))
            XCTAssertEqual(summary?.distanceMeters, 1_000)
            XCTAssertEqual(summary?.isHistorical, false)
        }
    }

    func testFreshlyStartingLinkDoesNotReportServiceFailure() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        let decision = LocationConfirmationFilter(fixed: true).decision(at: date(0))
        for authenticated in [false, true] {
            XCTAssertEqual(log.fixedPresentation(decision: decision, permissionBlocked: false,
                                                 reducedAccuracy: false, authenticated: authenticated,
                                                 subscribed: false, reconnecting: false, silenceLimit: 20, now: 0).detail,
                           .waitingInitialConfirmation)
        }
    }

    func testBufferedSampleKeepsItsProcessingTimeWhenLaterExported() throws {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 100, fixed: true)
        _ = log.observe(sample(), state: .confirmed, location: reading(1), now: 101, wallTime: date(1))
        let buffered = log.observe(sample(age: 2), state: .confirmed, location: reading(2),
                                   now: 104, wallTime: date(4))
        XCTAssertNil(buffered)
        let entry = try XCTUnwrap(log.captureHistory(now: 109, wallTime: date(9)).first)
        XCTAssertEqual(entry.timestamp, date(4))
    }

    func testDisplayedAgeIncludesDeliveryDelayAndSurvivesReconnect() throws {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 100, fixed: true)
        let decision = LocationConfirmationFilter(fixed: true).decision(at: date(0))
        _ = log.observe(sample(age: 3), state: .confirmed, location: reading(1), now: 104)
        let current = try XCTUnwrap(log.measuredSummary(decision: decision))
        XCTAssertEqual(current.elapsedSeconds(at: 105.9), 4)
        XCTAssertEqual(current.age(at: 124.25), 23.25)
        XCTAssertNil(current.age(at: 100.9))
        _ = log.observe(sample(1_000, accessory: false), state: .degraded,
                        location: reading(3_600, accessory: false), now: 108)
        XCTAssertEqual(log.measuredSummary(decision: decision)?.elapsedSeconds(at: 110), 2)
        log.resetWindow(now: 111)
        let historical = try XCTUnwrap(log.measuredSummary(decision: decision))
        XCTAssertTrue(historical.isHistorical)
        XCTAssertEqual(historical.elapsedSeconds(at: 112), 11)
        log.targetChanged(now: 113)
        XCTAssertNil(log.measuredSummary(decision: decision))
    }

    func testReferenceExpiresEvenWhileTargetRemainsMatched() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true, reference: reading(-1, accessory: false), at: date(0))
        _ = log.observe(sample(), state: .confirmed, location: reading(1), now: 1)
        XCTAssertEqual(log.evidenceFields(silenceLimit: 20, now: 1)["reference_status"] as? String, "valid")
        XCTAssertEqual(log.evidenceFields(silenceLimit: 20, now: 300)["reference_status"] as? String, "expired")
        log.resetWindow(now: 301)
        XCTAssertEqual(log.evidenceFields(silenceLimit: 20, now: 302)["reference_status"] as? String, "expired")
        log.resetWindow(discardReference: true, now: 303)
        XCTAssertFalse(log.hasHistoricalConfirmation)
        XCTAssertNil(log.lastHistoricalMatchAt)
    }

    func testLateCandidateDefersExactlyOneRefreshReviewUntilItsDeadline() {
        var filter = LocationConfirmationFilter(fixed: true)
        var review = LocationRefreshReview()
        filter.evaluate(sample(), at: date(21))
        let candidate = filter.decision(at: date(21))
        XCTAssertNil(review.takeIfReady(candidate, promptVisible: true))
        XCTAssertNil(review.takeIfReady(filter.decision(at: date(45)), promptVisible: false))
        _ = filter.checkFreshness(at: date(46))
        XCTAssertEqual(review.takeIfReady(filter.decision(at: date(46)), promptVisible: false), "confirmation_timeout")
        XCTAssertNil(review.takeIfReady(filter.decision(at: date(60)), promptVisible: false))
    }

    func testConfirmationCancelsDeferredReviewAndSuppressesOnlyAutomaticRefresh() {
        var filter = LocationConfirmationFilter(fixed: true)
        var review = LocationRefreshReview()
        filter.evaluate(sample(), at: date(0))
        let first = filter.decision(at: date(1))
        review.request("recovery_timeout")
        XCTAssertNil(review.takeIfReady(first, promptVisible: false))
        XCTAssertFalse(LocationRefreshRequest(parameter: nil).shouldStart(first))
        XCTAssertTrue(LocationRefreshRequest(parameter: "1").shouldStart(first))
        filter.evaluate(sample(), at: date(15))
        let confirmed = filter.decision(at: date(15.129))
        XCTAssertEqual(confirmed.retryBlockedReason(reconnecting: false, guideActive: false, inCooldown: false),
                       "already_confirmed")
        XCTAssertFalse(LocationRefreshRequest(parameter: nil).shouldStart(confirmed))
        XCTAssertTrue(LocationRefreshRequest(parameter: "1").shouldStart(confirmed))
        XCTAssertNil(review.takeIfReady(confirmed, promptVisible: false))
        filter.interrupt(kind: .softReconnect)
        let interrupted = filter.decision(at: date(16))
        XCTAssertNil(review.takeIfReady(interrupted, promptVisible: false))
        XCTAssertTrue(LocationRefreshRequest(parameter: nil).shouldStart(interrupted))
        XCTAssertFalse(LocationRefreshRequest(parameter: "0").shouldStart(interrupted))
        XCTAssertEqual(interrupted.retryBlockedReason(reconnecting: true, guideActive: false, inCooldown: false), "reconnecting")
        XCTAssertEqual(interrupted.retryBlockedReason(reconnecting: false, guideActive: false, inCooldown: true), "cooldown")
        XCTAssertNil(interrupted.retryBlockedReason(reconnecting: false, guideActive: false, inCooldown: false))
    }

    func testQualityAdvisoryRechecksOnceWhenEvidenceExpires() {
        var review = LocationRefreshReview()
        let decision = LocationConfirmationFilter(fixed: true).decision(at: date(20))
        review.request("post_refresh_timeout")
        XCTAssertEqual(review.takeIfReady(decision, promptVisible: false, observingQuality: true), "post_refresh_timeout")
        XCTAssertNil(review.takeIfReady(decision, promptVisible: false, observingQuality: true))
        XCTAssertEqual(review.takeIfReady(decision, promptVisible: false), "post_refresh_timeout")
        XCTAssertNil(review.takeIfReady(decision, promptVisible: true))
    }

    func testMotionCandidateDoesNotBlockManualRetry() {
        var filter = LocationConfirmationFilter()
        var fix = sample()
        fix.fixed = false
        filter.evaluate(fix, at: date(0))
        let d = filter.decision(at: date(8))
        XCTAssertTrue(d.awaitingSecondFix)
        XCTAssertNil(d.retryBlockedReason(reconnecting: false, guideActive: false, inCooldown: false, fixed: false))
    }

    func testHistoricalMatchAgeIncludesDeliveryDelayAfterReconnect() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(sample(age: 9), state: .confirmed, location: reading(1), now: 10)
        log.resetWindow(now: 10)
        XCTAssertEqual(log.lastMatchWallClockDate, date(1))
        XCTAssertEqual(log.evidenceFields(silenceLimit: 20, now: 11)["last_historical_match_s"] as? Double, 10)
    }

    func testDiagnosticsCannotInventSecondFixWithoutAFilterCandidate() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(sample(), state: .recovering, location: reading(0), now: 0)
        XCTAssertNil(log.notice(silenceLimit: 20, now: 1))
        let fields = log.evidenceFields(silenceLimit: 20, now: 1)
        XCTAssertEqual(fields["awaiting_second_fix"] as? Bool, false)
        XCTAssertNil(fields["candidate_remaining_s"])
    }

    func testOnlyBriefInterruptionsWithALiveListenerCanReuseIt() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        func reuse(_ listening: Bool = true, guide: Bool = false) -> Bool {
            log.canReuseListener(listening: listening, guideActive: guide)
        }
        XCTAssertFalse(reuse())
        log.subscriptionStopped(now: 1)
        _ = log.subscriptionResumed(now: 1.02)
        XCTAssertTrue(reuse())
        XCTAssertFalse(reuse(false))
        XCTAssertFalse(reuse(guide: true))
        log.subscriptionStopped(now: 2)
        XCTAssertFalse(reuse())
        _ = log.subscriptionResumed(now: 4)
        XCTAssertFalse(reuse())
        log.start(UUID(), now: 5, fixed: false)
        log.subscriptionStopped(now: 6)
        _ = log.subscriptionResumed(now: 6.02)
        XCTAssertFalse(reuse())
    }
}
