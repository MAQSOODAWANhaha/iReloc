import XCTest
@testable import iReloc

final class LocationConfirmationTrackerTests: XCTestCase {
    @MainActor
    private func confirm(_ tracker: LocationConfirmationTracker, at date: Date) {
        let sample = LocationFixAssessment(
            range: .near, accessory: true, simulated: false, horizontal: 5, vertical: 5, age: 0,
            distance: 1, tolerance: 80, increases: 0, subscribed: true, hasAcknowledgement: true,
            frozen: false, fixed: true
        )
        tracker.evaluate(sample, at: date, sustainedDeviation: false)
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
    func testEarliestDeadlineFiresOnce() async throws {
        let tracker = LocationConfirmationTracker()
        var expirations = 0
        tracker.onEvidenceExpired = { expirations += 1 }
        tracker.scheduleExpiry(health: 60, evidence: 0.1, fixed: false)
        tracker.scheduleExpiry(health: 30, evidence: nil, fixed: false)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(expirations, 1)

        tracker.scheduleExpiry(health: 0.1, evidence: nil, fixed: false)
        tracker.reset(.targetChanged, now: Date())
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(expirations, 1, "A reset voids the old deadline")
        tracker.scheduleExpiry(health: 0.1, evidence: nil, fixed: false)
        XCTAssertTrue(tracker.setSubscriptionInterval(9))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(expirations, 1, "So does a new cadence")
    }
}
