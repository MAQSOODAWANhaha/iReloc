import Foundation
import XCTest
@testable import iReloc

final class FixedLocationReviewTests: XCTestCase {
    private func date(_ t: TimeInterval) -> Date { Date(timeIntervalSince1970: 10_000 + t) }

    private func reading(_ t: TimeInterval, accessory: Bool = true) -> LiveLocationTelemetry {
        LiveLocationTelemetry(latitude: 37, longitude: -122, altitude: 10, horizontalAccuracy: 5,
                              verticalAccuracy: 9, speed: 0, isSimulatedBySoftware: false,
                              isProducedByAccessory: accessory, timestamp: date(t))
    }

    private func sample(_ distance: Double = 0.03, accessory: Bool = true, age: Double = 0) -> LocationFixAssessment {
        LocationFixAssessment(range: .far, accessory: accessory, simulated: false, horizontal: 5,
                              vertical: 9, age: age, distance: distance, tolerance: 80, increases: 0,
                              subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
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
            func display(_ t: Double) -> FixedLocationDisplayState {
                log.fixedDisplayState(decision: filter.decision(at: date(t)), permissionBlocked: false,
                                      reducedAccuracy: false, authenticated: true, subscribed: true,
                                      reconnecting: false, silenceLimit: 20, now: t)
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
            XCTAssertEqual(log.fixedDisplayState(decision: decision, permissionBlocked: false,
                                                 reducedAccuracy: false, authenticated: authenticated,
                                                 subscribed: false, reconnecting: false, silenceLimit: 20, now: 0),
                           .waitingInitialConfirmation)
        }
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
