import XCTest
@testable import iReloc

/// Every wait stays pending until the test releases it, so no test depends on real time.
@MainActor
private final class StepClock {
    private(set) var waits: [TimeInterval] = []
    private var pending: [CheckedContinuation<Void, Never>] = []
    var now: TimeInterval = 1_000

    func sleep(_ seconds: TimeInterval) async {
        waits.append(seconds)
        await withCheckedContinuation { pending.append($0) }
    }

    func release(_ times: Int = 1) async {
        for _ in 0..<times {
            await settle()
            let ready = pending
            pending = []
            ready.forEach { $0.resume() }
            await settle()
        }
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

@MainActor
private final class RecoveryFixture {
    let clock = StepClock()
    let confirmation = LocationConfirmationTracker()
    let recovery: LocationLinkRecovery
    var status = LocationLinkRecovery.Status(isRunning: true)
    private(set) var steps: [LocationLinkRecovery.Step] = []

    init() {
        let clock = clock
        recovery = LocationLinkRecovery(
            confirmation: confirmation, uptime: { clock.now }, sleep: { await clock.sleep($0) }
        )
        recovery.status = { [unowned self] in self.status }
        recovery.onStep = { [unowned self] in self.steps.append($0) }
    }
}

final class LocationLinkRecoveryTests: XCTestCase {
    private let wakes: [LocationLinkRecovery.Step] = [
        .wakeSubscription(attempt: 1), .wakeSubscription(attempt: 2), .wakeSubscription(attempt: 3)
    ]

    @MainActor
    func testMissingSubscriptionEscalatesToOneReconnectPerCooldown() async {
        let fixture = RecoveryFixture()
        fixture.recovery.waitForSubscription()
        await fixture.clock.release(4)
        XCTAssertEqual(fixture.clock.waits, [1.5, 2, 2, 2.5])
        XCTAssertEqual(fixture.steps, wakes + [.reconnect])
        XCTAssertTrue(fixture.recovery.isReconnecting)

        // The link came back without a subscription. A second reconnect has to wait.
        fixture.recovery.linkRestored()
        fixture.recovery.waitForSubscription()
        await fixture.clock.release(4)
        XCTAssertEqual(fixture.steps.last, .review(reason: "subscription_timeout"))
        XCTAssertFalse(fixture.recovery.isReconnecting)

        fixture.clock.now += LocationLinkRecovery.reconnectCooldown
        fixture.recovery.waitForSubscription()
        await fixture.clock.release(4)
        XCTAssertEqual(fixture.steps.last, .reconnect)
    }

    @MainActor
    func testMatchingFixesKeepTheListenerAndTheLink() async {
        let fixture = RecoveryFixture()
        fixture.status.isStillMatching = true
        fixture.recovery.waitForSubscription()
        await fixture.clock.release(4)
        XCTAssertEqual(fixture.steps, wakes.dropLast() + [.review(reason: "subscription_timeout")])
    }

    @MainActor
    func testSubscriptionWaitEndsWhenItNoLongerApplies() async {
        let changes: [(String, (RecoveryFixture) -> Void)] = [
            ("subscribed", { $0.status.isSubscribed = true }),
            ("stopped", { $0.status.isRunning = false }),
            ("reduced accuracy", { $0.status.isPreciseLocationUnavailable = true }),
            ("cancelled", { $0.recovery.cancel() }),
            ("link dropped", { $0.recovery.linkDropped() }),
            ("link restored", { $0.recovery.linkRestored() })
        ]
        for (name, change) in changes {
            let fixture = RecoveryFixture()
            fixture.recovery.waitForSubscription()
            await fixture.clock.release()
            change(fixture)
            await fixture.clock.release(4)
            XCTAssertEqual(fixture.steps, [.wakeSubscription(attempt: 1)], name)
        }
    }

    @MainActor
    func testUnexpectedStopIsDebounced() async {
        let fixture = RecoveryFixture()
        fixture.recovery.recoverFromUnexpectedStop()
        await fixture.clock.release()
        XCTAssertEqual(fixture.clock.waits, [2])
        XCTAssertEqual(fixture.steps, [.resumeAfterStop])

        fixture.recovery.recoverFromUnexpectedStop()
        fixture.status.isSubscribed = true
        await fixture.clock.release()
        fixture.status.isSubscribed = false
        fixture.status.isGuideActive = true
        fixture.recovery.recoverFromUnexpectedStop()
        await fixture.clock.release()
        XCTAssertEqual(fixture.steps, [.resumeAfterStop], "A new subscription or a guide takes over")
    }

    @MainActor
    func testLockWatchBoostsRetriesThenAsksForAReview() async {
        let fixture = RecoveryFixture()
        fixture.recovery.watchLock()
        fixture.recovery.watchLock()
        XCTAssertTrue(fixture.recovery.isWatchingLock)
        await fixture.clock.release(3)
        XCTAssertEqual(fixture.clock.waits, [2, 3, fixture.confirmation.filter.confirmationTimeout - 5])
        XCTAssertEqual(fixture.steps, [.boostLock, .retryLock, .review(reason: "confirmation_timeout")])
        XCTAssertFalse(fixture.recovery.isWatchingLock)
    }

    @MainActor
    func testLockWatchWaitsForASlowerCadenceOnce() async {
        let fixture = RecoveryFixture()
        let original = fixture.confirmation.filter.confirmationTimeout
        fixture.recovery.watchLock()
        await fixture.clock.release(2)
        XCTAssertTrue(fixture.confirmation.setSubscriptionInterval(20))
        let extended = fixture.confirmation.filter.confirmationTimeout
        XCTAssertGreaterThan(extended, original)
        await fixture.clock.release()
        XCTAssertEqual(fixture.steps.count, 2, "The longer cadence has not run out yet")
        await fixture.clock.release()
        XCTAssertEqual(fixture.clock.waits.last, extended - original)
        XCTAssertEqual(fixture.steps.last, .review(reason: "confirmation_timeout"))
    }

    @MainActor
    func testConfirmedLockNeedsNoSteps() async {
        let fixture = RecoveryFixture()
        fixture.status.isConfirmed = true
        fixture.recovery.watchLock()
        await fixture.clock.release(3)
        XCTAssertEqual(fixture.steps, [])
        XCTAssertFalse(fixture.recovery.isWatchingLock)
    }

    @MainActor
    func testLeavingTheTargetReconnectsOncePerLoss() async {
        let fixture = RecoveryFixture()
        fixture.status.isSubscribed = true
        fixture.status.hasLeftTarget = true
        fixture.recovery.watchLock()
        await fixture.clock.release(3)
        XCTAssertEqual(fixture.steps, [.boostLock, .retryLock, .reconnectLock])
        XCTAssertTrue(fixture.recovery.isReconnecting)
        XCTAssertFalse(fixture.recovery.isWatchingLock)

        // The new link did not help. Even after the cooldown the user decides what happens next.
        fixture.recovery.linkRestored()
        fixture.clock.now += LocationLinkRecovery.reconnectCooldown
        fixture.recovery.watchLock()
        await fixture.clock.release(3)
        XCTAssertEqual(fixture.steps.last, .review(reason: "confirmation_timeout"))

        fixture.recovery.lockConfirmed()
        fixture.recovery.watchLock()
        await fixture.clock.release(3)
        XCTAssertEqual(fixture.steps.last, .reconnectLock, "A later loss gets its own attempt")
    }

    @MainActor
    func testLossReconnectRespectsTheManualRetryAndTheGuide() async {
        let blocks: [(String, (RecoveryFixture) -> Void)] = [
            ("manual retry", { $0.recovery.noteManualRetry() }),
            ("guide", { $0.status.isGuideActive = true }),
            ("no subscription", { $0.status.isSubscribed = false }),
            ("reduced accuracy", { $0.status.isPreciseLocationUnavailable = true })
        ]
        for (name, block) in blocks {
            let fixture = RecoveryFixture()
            fixture.status.isSubscribed = true
            fixture.status.hasLeftTarget = true
            block(fixture)
            fixture.recovery.watchLock()
            await fixture.clock.release(3)
            XCTAssertFalse(fixture.steps.contains(.reconnectLock), name)
        }
    }

    @MainActor
    func testDriftNudgesAreSpacedAndBounded() {
        let fixture = RecoveryFixture()
        var attempts: [Int] = []
        for _ in 0..<20 {
            if let attempt = fixture.recovery.takeDriftNudge() { attempts.append(attempt) }
            fixture.clock.now += LocationLinkRecovery.driftNudgeInterval / 2
        }
        XCTAssertEqual(attempts, [1, 2, 3])
        fixture.recovery.lockConfirmed()
        XCTAssertEqual(fixture.recovery.takeDriftNudge(), 1)
        XCTAssertNil(fixture.recovery.takeDriftNudge())
    }

    @MainActor
    func testRetryLimitsEndWithTheSession() {
        let fixture = RecoveryFixture()
        fixture.recovery.noteManualRetry()
        XCTAssertTrue(fixture.recovery.isManualRetryCoolingDown)
        XCTAssertFalse(fixture.recovery.canReconnect)
        fixture.recovery.allowReconnect()
        XCTAssertTrue(fixture.recovery.canReconnect && fixture.recovery.isManualRetryCoolingDown)
        fixture.clock.now += LocationLinkRecovery.manualRetryCooldown
        XCTAssertFalse(fixture.recovery.isManualRetryCoolingDown)

        fixture.recovery.noteManualRetry()
        fixture.recovery.linkDropped()
        fixture.recovery.reset()
        XCTAssertTrue(fixture.recovery.canReconnect)
        XCTAssertFalse(fixture.recovery.isManualRetryCoolingDown || fixture.recovery.isReconnecting)
    }
}
