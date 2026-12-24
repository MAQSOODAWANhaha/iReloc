import Foundation
import XCTest
@testable import iReloc

final class LocationStallRecoveryTests: XCTestCase {
    private func time(_ seconds: Double) -> LocationEventTime {
        LocationEventTime(wall: Date(timeIntervalSince1970: seconds), monotonic: seconds)
    }

    @MainActor
    private func recovery(fixed: Bool = true) -> LocationLinkRecovery {
        let tracker = LocationConfirmationTracker()
        tracker.reset(.restart(expectedInterval: 1, fixed: fixed, subscribedInterval: nil), now: time(0).wall)
        let link = LocationLinkRecovery(confirmation: tracker)
        link.status = { _ in .init(isRunning: true, isSubscribed: true) }
        let fix = LocationFixAssessment(range: .far, accessory: true, simulated: false,
                                       horizontal: 5, vertical: 10, age: 0, distance: 0,
                                       tolerance: 80, increases: 0, subscribed: true,
                                       hasAcknowledgement: true, frozen: false, fixed: fixed)
        for t in [0.0, 1] {
            _ = link.evaluate(fix, measuredAt: time(t).wall, evidence: nil, at: time(t))
        }
        _ = tracker.checkFreshness(at: time(46))
        return link
    }

    @MainActor
    func testOnlyConfirmedFixedTargetWithHealthyTrafficRestartsOnce() async throws {
        let motion = recovery(fixed: false)
        XCTAssertNil(motion.requestStallRecovery(.watchdog, at: time(70), active: true, healthy: true))
        let link = recovery()
        XCTAssertNil(link.requestStallRecovery(.watchdog, at: time(45.99), active: true, healthy: true))
        XCTAssertNil(link.requestStallRecovery(.watchdog, at: time(46), active: false, healthy: true))
        XCTAssertTrue(link.takeStallNudge(at: time(46)))
        XCTAssertFalse(link.takeStallNudge(at: time(76)))
        XCTAssertNil(link.requestStallRecovery(.foreground, at: time(316), active: true, healthy: false))
        let request = try XCTUnwrap(link.requestStallRecovery(.foreground, at: time(316.01), active: true, healthy: true))
        XCTAssertFalse(link.stall.acceptsDelivery(receivedAt: 316.1))
        XCTAssertTrue(link.completeStallRestart(request, started: true, at: time(316.26)))
        XCTAssertFalse(link.stall.acceptsDelivery(receivedAt: 316.25))
        XCTAssertTrue(link.stall.acceptsDelivery(receivedAt: 316.26))
        XCTAssertFalse(link.noteManualRetry(at: time(319.294)))
        XCTAssertNil(link.requestStallRecovery(.manual, at: time(319.294), active: true, healthy: true))
        link.settleStall(at: time(336.25))
        XCTAssertTrue(link.stall.isRecovering)
        link.settleStall(at: time(336.26))
        XCTAssertTrue(link.stall.exhausted)
        XCTAssertNil(link.requestStallRecovery(.watchdog, at: time(600), active: true, healthy: true))
    }

    @MainActor
    func testBuild21SoftReconnectKeepsTimeAndPendingRestart() async throws {
        let link = recovery()
        var reports: [LocationStallRecovery.Reason] = []
        link.onStallReport = { report, _ in reports.append(report.reason) }
        link.observationInterrupted(softReconnect: true, at: time(319))
        link.subscriptionResumed(at: time(319.47))
        let request = try XCTUnwrap(link.requestStallRecovery(.manual, at: time(320), active: true, healthy: true))
        XCTAssertTrue(link.isManualRetryCoolingDown(at: time(321)))
        link.observationInterrupted(softReconnect: true, at: time(320.1))
        XCTAssertTrue(link.completeStallRestart(request, started: true, at: time(320.25)))
        link.subscriptionResumed(at: time(320.5))
        link.settleStall(at: time(341))
        link.settleStall(at: time(342))
        XCTAssertEqual(reports, [.requested, .applied, .noSample])
        XCTAssertTrue(link.canReconnect(at: time(342)))
        XCTAssertFalse(link.isManualRetryCoolingDown(at: time(342)))
    }

    @MainActor
    func testGuideTakesOnlyPostAuthorizationAttemptAndHandsOffOnClose() async throws {
        let link = recovery()
        link.status = { _ in .init(isRunning: true, isSubscribed: true, isGuideActive: true) }
        XCTAssertNil(link.requestStallRecovery(.watchdog, at: time(60), active: true, healthy: true))
        XCTAssertFalse(link.takeStallNudge(at: time(60)))
        link.observationInterrupted(softReconnect: false, at: time(61))
        link.servicesRestored(at: time(70))
        XCTAssertNil(link.requestStallRecovery(.postRefresh, at: time(89.999), active: true, healthy: true))
        let request = try XCTUnwrap(link.requestStallRecovery(.foreground, at: time(90), active: true, healthy: true))
        XCTAssertEqual(request.trigger, .postRefresh)
        link.status = { _ in .init(isRunning: true, isSubscribed: true) }
        link.resumeAfterGuide(at: time(90.1))
        XCTAssertTrue(link.completeStallRestart(request, started: true, at: time(90.25)))
        XCTAssertNil(link.requestStallRecovery(.watchdog, at: time(100), active: true, healthy: true))
        link.settleStall(at: time(111))
        XCTAssertTrue(link.stall.exhausted)
    }

    @MainActor
    private func guideAfterAuthorization() -> LocationLinkRecovery {
        let tracker = LocationConfirmationTracker()
        tracker.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: time(0).wall)
        tracker.reset(.interrupted(.authorizationOrClock), now: time(4).wall)
        let link = LocationLinkRecovery(confirmation: tracker)
        link.status = { _ in .init(isRunning: true, isSubscribed: true, isGuideActive: true) }
        link.servicesRestored(at: time(4))
        return link
    }

    @MainActor
    func testGuideRetryRetiresOnlyThePreviousServicesWindow() async throws {
        let link = guideAfterAuthorization()
        XCTAssertNil(link.requestStallRecovery(.postRefresh, at: time(24), active: true, healthy: false))
        link.endServiceWait()
        XCTAssertNil(link.requestStallRecovery(.watchdog, at: time(25), active: true, healthy: true))
        link.servicesRestored(at: time(30))
        let request = try XCTUnwrap(link.requestStallRecovery(.watchdog, at: time(50), active: true, healthy: true))
        XCTAssertEqual(request.trigger, .postRefresh)
    }

    @MainActor
    func testGuideTimeoutSurvivesSubscriptionInterruptionInEitherOrder() async throws {
        for interruptFirst in [false, true] {
            let link = guideAfterAuthorization()
            let request = try XCTUnwrap(link.requestStallRecovery(.postRefresh, at: time(24), active: true, healthy: true))
            XCTAssertTrue(link.completeStallRestart(request, started: true, at: time(24.25)))
            var results: [LocationStallRecovery.Reason] = []
            link.onStallReport = { report, _ in results.append(report.reason) }
            let cutoff = time(44.25)
            if !interruptFirst { XCTAssertEqual(link.settleStall(at: cutoff), .noSample) }
            link.observationInterrupted(softReconnect: true, at: cutoff)
            XCTAssertEqual(link.settleStall(at: cutoff), interruptFirst ? .noSample : nil)
            XCTAssertNil(link.settleStall(at: time(45)))
            XCTAssertEqual(results, [.noSample])
        }
    }

    @MainActor
    func testGuideDeliveryWithoutSubscriptionRetainsVerificationDeadline() async throws {
        let link = guideAfterAuthorization()
        let request = try XCTUnwrap(link.requestStallRecovery(.postRefresh, at: time(24), active: true, healthy: true))
        XCTAssertTrue(link.completeStallRestart(request, started: true, at: time(24.25)))
        link.status = { _ in .init(isRunning: true, isGuideActive: true) }
        link.observationInterrupted(softReconnect: true, at: time(25))
        let fix = LocationFixAssessment(range: .far, accessory: false, simulated: false, horizontal: 3,
                                       vertical: 8, age: 0, distance: 500, tolerance: 80, increases: 0,
                                       subscribed: false, hasAcknowledgement: false, frozen: false, fixed: true)
        let result = link.evaluate(fix, measuredAt: time(26).wall, evidence: nil, at: time(26))
        XCTAssertEqual(result.update.stallReport?.reason, .sampleReceived)
        XCTAssertEqual(result.update.stallReport?.verificationDeadline, 44.25)
        XCTAssertNotEqual(result.decision.state, .confirmed)
    }

    @MainActor
    func testDelayedMeasurementUsesOneBackgroundNudgeAtDeliveryDeadline() async {
        let tracker = LocationConfirmationTracker()
        tracker.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: time(0).wall)
        let link = LocationLinkRecovery(confirmation: tracker)
        link.status = { _ in .init(isRunning: true, isSubscribed: true) }
        let fix = LocationFixAssessment(range: .near, accessory: true, simulated: false, horizontal: 5,
                                       vertical: 7, age: 7, distance: 0, tolerance: 80, increases: 0,
                                       subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
        _ = link.evaluate(fix, measuredAt: time(3).wall, evidence: nil, at: time(10))
        XCTAssertTrue(tracker.isConfirmed)
        _ = tracker.checkFreshness(at: time(48))
        XCTAssertEqual(tracker.state, .recovering)
        for t in [50.0, 53] {
            let decision = tracker.filter.decision(at: time(t))
            XCTAssertTrue(link.defersLockNudge(decision, at: time(t), background: true, healthy: true))
            XCTAssertFalse(link.defersLockNudge(decision, at: time(t), background: true, healthy: false))
            XCTAssertFalse(link.takeStallNudge(at: time(t)))
        }
        XCTAssertTrue(link.takeStallNudge(at: time(55)))
        XCTAssertFalse(link.takeStallNudge(at: time(60)))
    }

    func testRawWatchdogOnlyNudgesOverdueUnmanagedListener() {
        XCTAssertFalse(LocationStallRecovery.needsFallbackNudge(handled: true, reference: 1, now: 100))
        XCTAssertTrue(LocationStallRecovery.needsFallbackNudge(handled: false, reference: 1, now: 100))
        XCTAssertTrue(LocationStallRecovery.needsFallbackNudge(handled: nil, reference: 1, now: 100))
        XCTAssertFalse(LocationStallRecovery.needsFallbackNudge(handled: false, reference: 76, now: 100))
        XCTAssertTrue(LocationStallRecovery.needsFallbackNudge(handled: false, reference: 75, now: 100))
        XCTAssertFalse(LocationStallRecovery.needsFallbackNudge(handled: false, reference: nil, now: 100))
    }

    @MainActor
    func testStopTargetAndAuthorizationCancelOldCompletions() async throws {
        for action in 0...2 {
            let link = recovery()
            var reports: [LocationStallRecovery.Reason] = []
            link.onStallReport = { report, _ in reports.append(report.reason) }
            let request = try XCTUnwrap(link.requestStallRecovery(.manual, at: time(50), active: true, healthy: true))
            switch action {
            case 0: link.reset(at: time(50.1))
            case 1: link.allowReconnect(at: time(50.1))
            default: link.observationInterrupted(softReconnect: false, at: time(50.1))
            }
            XCTAssertFalse(link.completeStallRestart(request, started: true, at: time(50.25)))
            XCTAssertEqual(reports, [.requested, .cancelled])
            XCTAssertNil(link.requestStallRecovery(.foreground, at: time(150), active: true, healthy: true))
        }
    }

    @MainActor
    func testFailedStartAndExpiredCancellationReportOneOutcomePerAttempt() async throws {
        for started in [false, true] {
            let link = recovery()
            var reports: [LocationStallRecovery.Reason] = []
            link.onStallReport = { report, _ in reports.append(report.reason) }
            let request = try XCTUnwrap(link.requestStallRecovery(.watchdog, at: time(50), active: true, healthy: true))
            XCTAssertTrue(link.stall.isPending(request))
            XCTAssertTrue(link.completeStallRestart(request, started: started, at: time(50.25)))
            XCTAssertFalse(link.stall.isPending(request))
            link.reset(at: time(70.25))
            XCTAssertEqual(reports, started ? [.requested, .applied, .noSample] : [.requested, .failed])
            XCTAssertFalse(link.completeStallRestart(request, started: true, at: time(80)))
        }
    }

    @MainActor
    func testManualSubscriptionWakeDoesNotDelayAnAutomaticReconnect() async {
        let link = recovery()
        XCTAssertTrue(link.noteManualRetry(at: time(50), reconnecting: false))
        XCTAssertTrue(link.isManualRetryCoolingDown(at: time(53)))
        XCTAssertTrue(link.canReconnect(at: time(53)))
        XCTAssertFalse(link.isManualRetryCoolingDown(at: time(54)))
    }

    func testSlowCadencePreservesIndependentListenerAndAlertDeadlines() {
        var watch = LocationStallRecovery()
        var filter = LocationConfirmationFilter(expectedInterval: 15, fixed: true)
        let sample = LocationFixAssessment(range: .far, accessory: true, simulated: false,
                                          horizontal: 4, vertical: 5, age: 0, distance: 0,
                                          tolerance: 80, increases: 0, subscribed: true,
                                          hasAcknowledgement: true, frozen: false, fixed: true)
        for t in [0.0, 15, 30] {
            filter.evaluate(sample, measuredAt: time(t).wall, at: time(t))
            _ = watch.accepted(at: t, confirmed: filter.state == .confirmed)
        }
        filter.interrupt(kind: .softReconnect)
        let decision = filter.decision(at: time(60))
        XCTAssertEqual(watch.deadline(for: decision), 76.5)
        XCTAssertFalse(watch.isDue(decision, at: 76.49))
        XCTAssertTrue(watch.isDue(decision, at: 76.5))
        XCTAssertEqual(watch.alertDeadline(for: decision), 150)
        _ = watch.accepted(at: 90, confirmed: false)
        XCTAssertEqual(watch.alertDeadline(for: decision), 210)
        filter.interrupt(kind: .authorizationOrClock)
        XCTAssertNil(watch.alertDeadline(for: filter.decision(at: time(91))))
    }

    func testServiceRestorationNeedsNewDeliveryAndConfirmationBeforeRearming() {
        var watch = LocationStallRecovery()
        let decision = LocationConfirmationFilter(fixed: true).decision(at: time(50))
        watch.servicesRestored(at: 30)
        XCTAssertEqual(watch.deadline(for: decision), 50)
        XCTAssertNil(watch.alertDeadline(for: decision))
        _ = watch.accepted(at: 49, confirmed: false)
        XCTAssertNil(watch.deadline(for: decision))
        XCTAssertFalse(watch.isDue(decision, at: 120))
        _ = watch.accepted(at: 121, confirmed: true)
        XCTAssertEqual(watch.deadline(for: decision), 166)
    }

    func testAbsoluteDeadlineWinsEvenWhenDeliveryIsProcessedFirst() {
        for tickFirst in [false, true] {
            var watch = LocationStallRecovery()
            _ = watch.accepted(at: 1, confirmed: true)
            let request = watch.request(.watchdog, at: 46)
            XCTAssertEqual(watch.complete(request, started: true, at: 46.25, timeout: 20)?.reason, .applied)
            let first = tickFirst ? watch.settle(at: 66.25) : watch.accepted(at: 66.25, confirmed: false)
            XCTAssertEqual(first?.reason, .noSample)
            XCTAssertNil(watch.settle(at: 67))
            XCTAssertTrue(watch.exhausted)
            _ = watch.accepted(at: 68, confirmed: true)
            XCTAssertFalse(watch.exhausted)
        }
    }

    func testNewInaccurateReadingRestoresDeliveryOnlyAndOldOneCannotExtendIt() {
        var watch = LocationStallRecovery()
        _ = watch.accepted(at: 1, confirmed: true)
        _ = watch.accepted(at: 29, confirmed: false)
        let decision = LocationConfirmationFilter(fixed: true).decision(at: time(50))
        XCTAssertEqual(watch.deadline(for: decision), 74)
        let request = watch.request(.watchdog, at: 74)
        _ = watch.complete(request, started: true, at: 74.25, timeout: 20)
        XCTAssertEqual(watch.accepted(at: 75, confirmed: false)?.reason, .sampleReceived)
        XCTAssertNil(watch.settle(at: 95))
        XCTAssertNil(watch.deadline(for: decision))
        _ = watch.accepted(at: 96, confirmed: true)
        XCTAssertEqual(watch.deadline(for: decision), 141)
    }
}
