import XCTest
@testable import iReloc

// The existing filter scenarios use a synthetic date for both clocks. Production
// callers supply the two clocks separately, as do the clock-adjustment tests.
extension LocationEventTime {
    init(testDate: Date) {
        self.init(wall: testDate, monotonic: testDate.timeIntervalSince1970)
    }
}

extension LocationConfirmationFilter {
    mutating func evaluate(_ fix: LocationFixAssessment, at timestamp: Date, sustainedDeviation: Bool = false) {
        let age = fix.fresh ? fix.age : 0
        let event = LocationEventTime(wall: timestamp.addingTimeInterval(age),
                                      monotonic: timestamp.timeIntervalSince1970 + age)
        evaluate(fix, measuredAt: timestamp, at: event, sustainedDeviation: sustainedDeviation)
    }

    mutating func checkFreshness(at now: Date) -> TimeInterval? {
        checkFreshness(at: LocationEventTime(testDate: now))
    }

    func decision(at now: Date) -> ConfirmationDecision {
        decision(at: LocationEventTime(testDate: now))
    }

    func candidateGraceRemaining(at now: Date) -> TimeInterval {
        let event = LocationEventTime(testDate: now)
        guard let deadline = graceDeadline(at: event, acceptedBefore: .infinity) else { return 0 }
        return deadline - event.monotonic
    }
}

final class LocationConfirmationTrackerTests: XCTestCase {
    @MainActor
    private func confirm(_ tracker: LocationConfirmationTracker, at date: Date) {
        let sample = LocationFixAssessment(
            range: .near, accessory: true, simulated: false, horizontal: 5, vertical: 5, age: 0,
            distance: 1, tolerance: 80, increases: 0, subscribed: true, hasAcknowledgement: true,
            frozen: false, fixed: true
        )
        tracker.evaluate(sample, measuredAt: date, at: LocationEventTime(testDate: date), sustainedDeviation: false)
    }

    @MainActor
    func testEachResetKeepsOnlyWhatStillApplies() {
        let now = Date()
        let tracker = LocationConfirmationTracker()
        tracker.lockRange(.near)
        tracker.reset(.restart(expectedInterval: 5, fixed: true, subscribedInterval: nil), now: now)
        XCTAssertEqual(tracker.filter.decision(at: now).requiredFixes, 1, "The locked range applies before any fix")
        confirm(tracker, at: now)
        XCTAssertTrue(tracker.isConfirmed)

        tracker.requestReview("confirmation_timeout")
        tracker.reset(.interrupted(.softReconnect), now: now)
        XCTAssertEqual(tracker.state, .recovering)
        XCTAssertTrue(tracker.filter.hasConfirmedTarget)
        XCTAssertNil(tracker.takeReview(tracker.filter.decision(at: now), promptVisible: false, observingQuality: false))

        tracker.reset(.targetChanged, now: now)
        XCTAssertEqual(tracker.state, .pending)
        XCTAssertFalse(tracker.filter.hasConfirmedTarget)
        XCTAssertEqual(tracker.lockedRange, .near)

        tracker.reset(.restart(expectedInterval: nil, fixed: true, subscribedInterval: 12), now: now)
        XCTAssertEqual(tracker.filter.configuredInterval, 5)
        XCTAssertEqual(tracker.filter.expectedInterval, 12)
    }

    @MainActor
    func testDeferredGuideReviewFollowsTheGuideAcrossSubscriptionChangesOnly() {
        let tracker = LocationConfirmationTracker()
        let event = LocationEventTime.now
        tracker.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: event.wall)
        tracker.requestReview("post_refresh_timeout")
        let decision = tracker.filter.decision(at: event)
        XCTAssertEqual(tracker.takeReview(decision, promptVisible: false, observingQuality: true), "post_refresh_timeout")
        tracker.reset(.interrupted(.softReconnect), now: event.wall)
        tracker.subscriptionGained(at: event)
        let current = tracker.filter.decision(at: event)
        XCTAssertEqual(tracker.takeReview(current, promptVisible: false, observingQuality: false), "post_refresh_timeout")
        XCTAssertNil(tracker.takeReview(current, promptVisible: true, observingQuality: false))

        tracker.requestReview("post_refresh_timeout")
        tracker.reset(.interrupted(.authorizationOrClock), now: event.wall)
        XCTAssertNil(tracker.takeReview(tracker.filter.decision(at: event), promptVisible: false, observingQuality: false))
    }

    @MainActor
    func testResetAcceptsAFixThatTheOldWindowRejected() {
        let now = Date()
        let tracker = LocationConfirmationTracker()
        tracker.reset(.targetChanged, now: now)
        XCTAssertNil(tracker.admit(now, now: now, authorized: true, reducedAccuracy: false))
        XCTAssertNotNil(tracker.admit(now, now: now, authorized: true, reducedAccuracy: false), "Repeated fix")
        tracker.reset(.targetChanged, now: now)
        XCTAssertNil(tracker.admit(now, now: now, authorized: true, reducedAccuracy: false))
    }

    @MainActor
    func testWallClockAdjustmentDoesNotChangeCadenceOrSilence() throws {
        let tracker = LocationConfirmationTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        tracker.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: start)
        let fix = LocationFixAssessment(
            range: .far, accessory: true, simulated: false, horizontal: 5, vertical: 5, age: 0,
            distance: 1, tolerance: 80, increases: 0, subscribed: true, hasAcknowledgement: true,
            frozen: false, fixed: true
        )
        for (elapsed, wall) in [(0.0, 0.0), (15.0, 45.0)] {
            let event = LocationEventTime(wall: start.addingTimeInterval(wall), monotonic: elapsed)
            tracker.evaluate(fix, measuredAt: event.wall, at: event, sustainedDeviation: false)
        }
        XCTAssertTrue(tracker.isConfirmed)
        XCTAssertEqual(tracker.filter.observedInterval, 15)
        let check = LocationEventTime(wall: start.addingTimeInterval(3_600), monotonic: 38.25)
        XCTAssertEqual(try XCTUnwrap(tracker.checkFreshness(at: check)), 23.25, accuracy: 0.001)
        XCTAssertEqual(tracker.state, .degraded)
    }

    @MainActor
    func testEarliestDeadlineFiresOnce() async throws {
        let tracker = LocationConfirmationTracker()
        var expirations = 0
        tracker.onEvidenceExpired = { _ in expirations += 1 }
        tracker.scheduleExpiry(health: 60, evidence: 0.1, decision: nil, at: .now)
        tracker.scheduleExpiry(health: 30, evidence: nil, decision: nil, at: .now)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(expirations, 1)

        tracker.scheduleExpiry(health: 0.1, evidence: nil, decision: nil, at: .now)
        tracker.reset(.targetChanged, now: Date())
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(expirations, 1, "A reset voids the old deadline")
        tracker.scheduleExpiry(health: 0.1, evidence: nil, decision: nil, at: .now)
        XCTAssertTrue(tracker.setSubscriptionInterval(9))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(expirations, 1, "So does a new cadence")
    }
}
