import XCTest
@testable import iReloc

/// Every wait stays pending until the test releases it, so no test depends on real time.
@MainActor
private final class StepClock {
    private(set) var waits: [TimeInterval] = []
    private var pending: [CheckedContinuation<Void, Never>] = []
    var now: TimeInterval = 1_000

    var event: LocationEventTime {
        LocationEventTime(wall: Date(timeIntervalSince1970: now), monotonic: now)
    }

    func advanceToWake() async {
        await settle()
        guard let wait = waits.last, !pending.isEmpty else { return XCTFail("Expected a scheduled wake") }
        now += wait
        await release()
    }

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
    private(set) var outcomes: [LocationLossRecovery.Outcome] = []
    private(set) var lastSettlement: LocationLinkRecovery.Settlement?

    init() {
        let clock = clock
        recovery = LocationLinkRecovery(
            confirmation: confirmation, uptime: { clock.now }, sleep: { await clock.sleep($0) }
        )
        recovery.status = { [unowned self] _ in self.status }
        recovery.onUpdate = { [unowned self] in self.record($0) }
    }

    func record(_ update: LocationLinkRecovery.Update) {
        if let step = update.step { steps.append(step) }
        if let result = update.settlement {
            lastSettlement = result
            outcomes.append(result.outcome)
        }
    }

    func confirm() {
        if let result = recovery.lockConfirmed(at: clock.event) { outcomes.append(result.outcome) }
    }

    @discardableResult
    func confirmFixedTarget() -> LocationFixAssessment {
        confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: clock.event.wall)
        let fix = LocationFixAssessment(range: .near, accessory: true, simulated: false, horizontal: 3,
                                        vertical: 5, age: 0, distance: 0, tolerance: 80, increases: 0,
                                        subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
        let result = recovery.evaluate(fix, measuredAt: clock.event.wall, evidence: nil, at: clock.event)
        XCTAssertEqual(result.decision.state, .confirmed)
        return fix
    }
}

final class LocationLinkRecoveryTests: XCTestCase {
    private let wakes: [LocationLinkRecovery.Step] = [
        .wakeSubscription(attempt: 1), .wakeSubscription(attempt: 2), .wakeSubscription(attempt: 3)
    ]

    @MainActor
    func testAuthenticationReusesAnActiveFixedListenerAcrossSubscriptionHandoff() async throws {
        let fixture = RecoveryFixture()
        let link = fixture.recovery
        let clock = fixture.clock
        XCTAssertEqual(link.listenerActivation(fixed: true, listening: false), .forceRestart)
        XCTAssertEqual(link.listenerActivation(fixed: false, listening: true), .forceRestart)
        XCTAssertEqual(link.listenerActivation(fixed: true, listening: true, resuming: true), .activate)
        fixture.status.isSubscribed = true
        fixture.confirmFixedTarget()
        XCTAssertEqual(link.listenerActivation(fixed: true, listening: true), .skip)
        clock.now += 45
        _ = fixture.confirmation.checkFreshness(at: clock.event)
        let request = try XCTUnwrap(link.requestStallRecovery(.watchdog, at: clock.event, active: true, healthy: true))
        XCTAssertEqual(link.listenerActivation(fixed: true, listening: false), .skip)
        XCTAssertEqual(link.listenerActivation(fixed: true, listening: false, resuming: true), .skip)
        clock.now += 0.25
        XCTAssertTrue(link.completeStallRestart(request, started: true, at: clock.event))
        clock.now += 20
        XCTAssertEqual(link.settleStall(at: clock.event), .noSample)
        XCTAssertTrue(link.stall.isBackingOff)
        XCTAssertEqual(link.listenerActivation(fixed: true, listening: true), .skip)

        link.linkDropped()
        fixture.status.isSubscribed = false
        XCTAssertEqual(link.listenerActivation(fixed: true, listening: true), .activate)
        XCTAssertEqual(link.listenerActivation(fixed: false, listening: true), .activate)
        fixture.status.isSubscribed = true
        link.subscriptionResumed(at: clock.event)
        XCTAssertFalse(link.isReconnecting)
        XCTAssertEqual(link.listenerActivation(fixed: true, listening: true), .skip)
        link.waitForSubscription(at: clock.event)
        XCTAssertFalse(link.isWaitingForSubscription)
        clock.now += 30
        let retry = try XCTUnwrap(link.requestStallRecovery(.watchdog, at: clock.event, active: true, healthy: true))
        XCTAssertEqual(retry.attempt, 2)
        XCTAssertTrue(link.completeStallRestart(retry, started: false, at: clock.event))
        XCTAssertTrue(link.stall.exhausted)
        XCTAssertEqual(link.listenerActivation(fixed: true, listening: true), .skip)
    }

    @MainActor
    func testMissingSubscriptionEscalatesToOneReconnectPerCooldown() async {
        let fixture = RecoveryFixture()
        fixture.recovery.waitForSubscription()
        for _ in 0..<4 { await fixture.clock.advanceToWake() }
        XCTAssertEqual(fixture.clock.waits, [1.5, 2, 2, 2.5])
        XCTAssertEqual(fixture.steps, wakes + [.reconnect])
        XCTAssertTrue(fixture.recovery.isReconnecting)

        // The link came back without a subscription. A second reconnect has to wait.
        fixture.recovery.linkRestored()
        fixture.recovery.waitForSubscription()
        for _ in 0..<4 { await fixture.clock.advanceToWake() }
        XCTAssertEqual(fixture.steps.last, .review(reason: "subscription_timeout"))
        XCTAssertFalse(fixture.recovery.isReconnecting)

        fixture.clock.now += LocationLinkRecovery.reconnectCooldown
        fixture.recovery.waitForSubscription()
        for _ in 0..<4 { await fixture.clock.advanceToWake() }
        XCTAssertEqual(fixture.steps.last, .reconnect)
    }

    @MainActor
    func testSubscriptionPulseSharesListenerObservationButKeepsEightSecondReconnect() async throws {
        for regained in [false, true] {
            let fixture = RecoveryFixture()
            let link = fixture.recovery
            let clock = fixture.clock
            let fix = fixture.confirmFixedTarget()
            clock.now += 42
            fixture.confirmation.reset(.interrupted(.softReconnect), now: clock.event.wall)
            link.observationInterrupted(softReconnect: true, at: clock.event)
            link.waitForSubscription(at: clock.event)
            for _ in 0..<3 { await clock.advanceToWake() }
            XCTAssertEqual(fixture.steps, wakes)
            let request = try XCTUnwrap(link.requestSubscriptionRestart(at: clock.event))
            XCTAssertNil(request.silenceThreshold)
            clock.now += 0.25
            XCTAssertTrue(link.completeStallRestart(request, started: true, at: clock.event))
            XCTAssertTrue(link.isWaitingForSubscription)
            if regained {
                fixture.status.isSubscribed = true
                clock.now += 0.05
                link.subscriptionResumed(at: clock.event)
                clock.now += 0.3
                XCTAssertNil(link.requestStallRecovery(.watchdog, at: clock.event, active: true, healthy: true))
                XCTAssertTrue(link.stall.isRecovering)
                let result = link.evaluate(fix, measuredAt: clock.event.wall, evidence: nil, at: clock.event)
                XCTAssertEqual(result.update.stallReport?.reason, .sampleReceived)
                XCTAssertEqual(result.decision.state, .confirmed)
            } else {
                clock.now = 1050
                await clock.release()
                XCTAssertEqual(fixture.steps, wakes + [.reconnect])
            }
            XCTAssertFalse(link.isWaitingForSubscription)
            link.reset()
            await clock.release()
        }
    }

    @MainActor
    func testChangingTargetsDuringSubscriptionRestartKeepsOriginalReconnectDeadline() async throws {
        let fixture = RecoveryFixture()
        let link = fixture.recovery
        let clock = fixture.clock
        fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil),
                                   now: clock.event.wall)
        link.servicesRestored(at: clock.event)
        link.waitForSubscription(at: clock.event)
        for _ in 0..<3 { await clock.advanceToWake() }
        let request = try XCTUnwrap(link.requestSubscriptionRestart(at: clock.event))
        func changeTarget() {
            link.allowReconnect(at: clock.event)
            fixture.confirmation.reset(.targetChanged, now: clock.event.wall)
            XCTAssertTrue(link.isWaitingForSubscription)
        }
        clock.now = 1_005.6
        link.recoverFromUnexpectedStop(at: clock.event)
        changeTarget()
        clock.now = 1_005.75
        XCTAssertTrue(link.completeStallRestart(request, started: true, at: clock.event))
        clock.now = 1_006
        changeTarget()
        clock.now = 1_007.99
        await clock.release()
        XCTAssertEqual(fixture.steps, wakes)
        clock.now = 1_008
        await clock.release()
        XCTAssertEqual(fixture.steps, wakes + [.reconnect])
        XCTAssertTrue(link.stall.isRecovering)
        XCTAssertFalse(link.isWaitingForSubscription)
        link.reset()
        await clock.release()
    }

    @MainActor
    func testClosingGuideDuringListenerRestartResumesEightSecondWait() async throws {
        for trigger in [LocationStallRecovery.Trigger.subscription, .watchdog] {
            let fixture = RecoveryFixture()
            let link = fixture.recovery
            let clock = fixture.clock
            fixture.confirmFixedTarget()
            clock.now += 45
            _ = fixture.confirmation.checkFreshness(at: clock.event)
            let request: LocationStallRecovery.Request
            if trigger == .subscription {
                link.waitForSubscription()
                request = try XCTUnwrap(link.requestSubscriptionRestart(at: clock.event))
                link.pauseForGuide()
            } else {
                fixture.status.isSubscribed = true
                request = try XCTUnwrap(link.requestStallRecovery(trigger, at: clock.event, active: true, healthy: true))
            }
            clock.now += 0.25
            XCTAssertTrue(link.completeStallRestart(request, started: true, at: clock.event))
            if trigger == .watchdog { link.pauseForGuide() }
            fixture.status.isSubscribed = false
            clock.now = 1_046
            link.resumeAfterGuide()
            link.waitForSubscription()
            XCTAssertTrue(link.isWaitingForSubscription)
            for time in [1_047.5, 1_049.5, 1_051.5, 1_053.99] {
                clock.now = time
                await clock.release()
            }
            XCTAssertTrue(fixture.steps.isEmpty)
            clock.now = 1_054
            await clock.release()
            XCTAssertEqual(fixture.steps, [.reconnect])
            XCTAssertTrue(link.stall.isRecovering)
            link.reset()
            await clock.release()
        }
    }

    @MainActor
    func testChangingTargetRetiresEarlierDepartureCutoffOnly() async throws {
        let fixture = RecoveryFixture()
        let link = fixture.recovery
        let clock = fixture.clock
        fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil),
                                   now: clock.event.wall)
        link.beginLoss()
        let cutoff = try XCTUnwrap(link.loss?.deadline)
        clock.now = cutoff - 6
        link.waitForSubscription()
        clock.now = cutoff - 0.5
        await clock.release()
        XCTAssertEqual(fixture.steps, [.wakeSubscription(attempt: 3)])
        link.allowReconnect()
        XCTAssertEqual(fixture.outcomes, [.cancelled])
        XCTAssertTrue(link.isWaitingForSubscription)
        clock.now = cutoff
        await clock.release()
        XCTAssertEqual(fixture.steps, [.wakeSubscription(attempt: 3)])
        clock.now = cutoff + 2
        await clock.release()
        XCTAssertEqual(fixture.steps, [.wakeSubscription(attempt: 3), .reconnect])
        XCTAssertEqual(fixture.outcomes, [.cancelled])
    }

    @MainActor
    func testSubscriptionPulseSharesBudgetWithoutCancellingDepartureReview() async throws {
        let fixture = RecoveryFixture()
        let link = fixture.recovery
        let clock = fixture.clock
        fixture.confirmFixedTarget()
        fixture.confirmation.reset(.interrupted(.softReconnect), now: clock.event.wall)
        link.beginLoss()
        let cutoff = try XCTUnwrap(link.loss?.deadline)
        link.waitForSubscription()
        clock.now += 5.5
        await clock.release()
        let first = try XCTUnwrap(link.requestSubscriptionRestart(at: clock.event))
        XCTAssertEqual(first.attempt, 1)
        XCTAssertTrue(link.isWatchingLock)
        XCTAssertFalse(link.prioritizesListenerRecovery(guideActive: false, retryBlocked: false))
        clock.now += 0.25
        XCTAssertTrue(link.completeStallRestart(first, started: true, at: clock.event))
        fixture.status.isSubscribed = true
        link.subscriptionResumed()
        clock.now = cutoff
        await clock.release()
        XCTAssertEqual(fixture.outcomes, [.timeout])
        XCTAssertTrue(link.stall.isSubscriptionRestart)
        clock.now = 1_025.75
        XCTAssertEqual(link.settleStall(at: clock.event), .noSample)
        clock.now += 30
        let second = try XCTUnwrap(link.requestStallRecovery(.watchdog, at: clock.event, active: true, healthy: true))
        XCTAssertEqual(second.attempt, 2)
        XCTAssertTrue(link.completeStallRestart(second, started: false, at: clock.event))
        XCTAssertTrue(link.stall.exhausted)
        link.reset()
        await clock.release()
    }

    @MainActor
    func testEarlyWakeCannotSpendAnAttemptOrFinishAReview() async {
        let fixture = RecoveryFixture()
        fixture.recovery.watchLock()
        await fixture.clock.release()
        XCTAssertTrue(fixture.steps.isEmpty)
        for _ in 0..<2 { await fixture.clock.advanceToWake() }
        XCTAssertEqual(fixture.steps, [.boostLock, .retryLock])
        await fixture.clock.release()
        XCTAssertEqual(fixture.steps, [.boostLock, .retryLock])
        await fixture.clock.advanceToWake()
        XCTAssertEqual(fixture.steps.last, .review(reason: "confirmation_timeout"))
        fixture.recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testDelayedSubscriptionWatchSkipsObsoleteWakeAttempts() async {
        let fixture = RecoveryFixture()
        fixture.recovery.waitForSubscription()
        fixture.clock.now += 12
        await fixture.clock.release()
        XCTAssertEqual(fixture.steps, [.reconnect])
        fixture.recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testMatchingFixesKeepTheListenerAndTheLink() async {
        let fixture = RecoveryFixture()
        fixture.status.isStillMatching = true
        fixture.recovery.waitForSubscription()
        for _ in 0..<4 { await fixture.clock.advanceToWake() }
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
            await fixture.clock.advanceToWake()
            change(fixture)
            fixture.clock.now += 10
            await fixture.clock.release(4)
            XCTAssertEqual(fixture.steps, [.wakeSubscription(attempt: 1)], name)
        }
    }

    @MainActor
    func testUnexpectedStopIsDebounced() async {
        let fixture = RecoveryFixture()
        fixture.recovery.recoverFromUnexpectedStop()
        await fixture.clock.advanceToWake()
        XCTAssertEqual(fixture.clock.waits, [2])
        XCTAssertEqual(fixture.steps, [.resumeAfterStop])

        fixture.recovery.recoverFromUnexpectedStop()
        fixture.status.isSubscribed = true
        await fixture.clock.advanceToWake()
        fixture.status.isSubscribed = false
        fixture.status.isGuideActive = true
        fixture.recovery.recoverFromUnexpectedStop()
        await fixture.clock.advanceToWake()
        XCTAssertEqual(fixture.steps, [.resumeAfterStop], "A new subscription or a guide takes over")
    }

    @MainActor
    func testLockWatchBoostsRetriesThenAsksForAReview() async {
        let fixture = RecoveryFixture()
        fixture.recovery.watchLock()
        fixture.recovery.watchLock()
        XCTAssertTrue(fixture.recovery.isWatchingLock)
        for _ in 0..<3 { await fixture.clock.advanceToWake() }
        XCTAssertEqual(fixture.clock.waits, [2, 3, fixture.confirmation.filter.confirmationTimeout - 5])
        XCTAssertEqual(fixture.steps, [.boostLock, .retryLock, .review(reason: "confirmation_timeout")])
        XCTAssertFalse(fixture.recovery.isWatchingLock)
    }

    @MainActor
    func testLockWatchWaitsForASlowerCadenceOnce() async {
        let fixture = RecoveryFixture()
        let original = fixture.confirmation.filter.confirmationTimeout
        fixture.recovery.watchLock()
        for _ in 0..<2 { await fixture.clock.advanceToWake() }
        XCTAssertTrue(fixture.confirmation.setSubscriptionInterval(20))
        let extended = fixture.confirmation.filter.confirmationTimeout
        XCTAssertGreaterThan(extended, original)
        await fixture.clock.advanceToWake()
        XCTAssertEqual(fixture.steps.count, 2, "The longer cadence has not run out yet")
        await fixture.clock.advanceToWake()
        XCTAssertEqual(fixture.clock.waits.last, extended - original)
        XCTAssertEqual(fixture.steps.last, .review(reason: "confirmation_timeout"))
    }

    @MainActor
    func testConfirmedLockNeedsNoSteps() async {
        let fixture = RecoveryFixture()
        fixture.status.isConfirmed = true
        fixture.recovery.watchLock()
        for _ in 0..<3 { await fixture.clock.advanceToWake() }
        XCTAssertEqual(fixture.steps, [])
        XCTAssertFalse(fixture.recovery.isWatchingLock)
    }

    @MainActor
    func testLeavingTheTargetReconnectsOncePerLoss() async {
        let fixture = RecoveryFixture()
        fixture.status.isSubscribed = true
        fixture.status.hasLeftTarget = true
        fixture.recovery.beginLoss()
        for _ in 0..<3 { await fixture.clock.advanceToWake() }
        XCTAssertEqual(fixture.steps, [.boostLock, .retryLock, .reconnectLock])
        XCTAssertTrue(fixture.recovery.isReconnecting)
        XCTAssertTrue(fixture.recovery.isWatchingLock, "Reauthentication also needs a deadline")
        XCTAssertFalse(fixture.recovery.noteManualRetry())

        // The new link did not help. Even after the cooldown the user decides what happens next.
        fixture.recovery.linkRestored()
        fixture.recovery.subscriptionResumed()
        fixture.clock.now += LocationLinkRecovery.reconnectCooldown
        fixture.recovery.watchLock()
        await fixture.clock.release(3)
        XCTAssertEqual(fixture.steps.last, .review(reason: "recovery_timeout"))
        XCTAssertEqual(fixture.outcomes, [.timeout])
        XCTAssertFalse(fixture.recovery.noteManualRetry())

        fixture.confirm()
        XCTAssertEqual(fixture.outcomes, [.timeout], "Late confirmation cannot settle twice")
        fixture.recovery.beginLoss()
        for _ in 0..<3 { await fixture.clock.advanceToWake() }
        XCTAssertEqual(fixture.steps.last, .reconnectLock, "A later loss gets its own attempt")
        fixture.recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testBuild20RecoveryCountsFreshSourcesAcrossReconnectAndSettlesOnce() async throws {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        fixture.status.isSubscribed = true
        fixture.status.hasLeftTarget = true
        fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil),
                                   now: fixture.clock.event.wall)
        recovery.beginLoss()
        func devicePoint(_ seconds: TimeInterval, acknowledged: Bool = true) {
            fixture.clock.now = 1000 + seconds
            let sample = LocationFixAssessment(range: .far, accessory: false, simulated: false,
                horizontal: 38, vertical: 300, age: 0.01, distance: 10_957_000, tolerance: 80, increases: 0,
                subscribed: true, hasAcknowledgement: acknowledged, frozen: false, fixed: true)
            let event = fixture.clock.event
            fixture.record(recovery.evaluate(sample, measuredAt: event.wall.addingTimeInterval(-sample.age),
                                             evidence: nil, at: event).update)
        }
        for second in [4.308, 10.331, 16.314] { devicePoint(second) }
        fixture.clock.now = 1020.678
        XCTAssertTrue(recovery.checkLossDeadline())
        XCTAssertEqual(fixture.steps, [.reconnectLock])
        recovery.observationInterrupted(softReconnect: true)
        fixture.clock.now = 1021.191
        recovery.subscriptionResumed()
        devicePoint(21.29, acknowledged: false)
        devicePoint(27.288)
        devicePoint(32.285)
        fixture.clock.now = 1041.555
        XCTAssertTrue(recovery.checkLossDeadline())
        let result = try XCTUnwrap(fixture.lastSettlement)
        XCTAssertEqual(result.outcome, .timeout)
        XCTAssertEqual(result.recovery.failureReason, .nonAccessory)
        XCTAssertEqual(result.accessoryCount, 0)
        XCTAssertEqual(result.nonAccessoryCount, 6)
        XCTAssertEqual(result.fields(at: fixture.clock.now)["recovery_elapsed_s"] as? Double, 20.513)
        devicePoint(45.269)
        recovery.reset()
        await fixture.clock.release()
        XCTAssertEqual(fixture.outcomes, [.timeout])
    }

    @MainActor
    func testInterruptionAfterCutoffCannotEraseTheLastVerificationSample() async throws {
        for timerFirst in [true, false] {
            let fixture = RecoveryFixture()
            let recovery = fixture.recovery
            fixture.status.isSubscribed = true
            fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil),
                                       now: fixture.clock.event.wall)
            recovery.beginLoss()
            XCTAssertTrue(recovery.noteManualRetry())
            fixture.clock.now += 1
            recovery.subscriptionResumed()
            let cutoff = try XCTUnwrap(recovery.loss?.deadline)
            let away = LocationFixAssessment(range: .far, accessory: false, simulated: false,
                horizontal: 5, vertical: 10, age: 0, distance: 1_000, tolerance: 80, increases: 0,
                subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
            fixture.clock.now = cutoff - 2
            let event = fixture.clock.event
            fixture.record(recovery.evaluate(away, measuredAt: event.wall, evidence: nil, at: event).update)
            fixture.clock.now = cutoff
            if timerFirst { recovery.checkLossDeadline() }
            fixture.clock.now += 0.02
            fixture.status.isSubscribed = false
            recovery.observationInterrupted(softReconnect: true)
            fixture.clock.now += 0.08
            fixture.status.isSubscribed = true
            recovery.subscriptionResumed()
            recovery.checkLossDeadline()
            XCTAssertEqual(fixture.outcomes, [.timeout])
            XCTAssertEqual(fixture.steps, [.review(reason: "recovery_timeout")])
            XCTAssertEqual(fixture.lastSettlement?.recovery.failureReason, .nonAccessory)
            XCTAssertEqual(fixture.lastSettlement?.nonAccessoryCount, 1)
            recovery.reset()
            await fixture.clock.release()
        }
    }

    @MainActor
    func testRecoveryUsesTheAckTimeEvenWhenTheWatchdogWakesLate() async throws {
        for offset in [-0.1, 0, 0.1] {
            let fixture = RecoveryFixture()
            let recovery = fixture.recovery
            let acknowledgements = LocationAcknowledgements()
            let id = acknowledgements.setSubscribed(true)
            let generation = acknowledgements.generationForPacket()
            acknowledgements.acknowledge(generation, at: fixture.clock.now)
            fixture.status.isSubscribed = true
            fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil),
                                       now: fixture.clock.event.wall)
            recovery.beginLoss()
            let cutoff = try XCTUnwrap(recovery.loss?.deadline)
            let point = LocationFixAssessment(range: .far, accessory: true, simulated: false,
                horizontal: 5, vertical: 10, age: 0, distance: 1, tolerance: 80, increases: 0,
                subscribed: true, hasAcknowledgement: false, frozen: false, fixed: true)
            fixture.clock.now += 1
            let event = fixture.clock.event
            let pending = acknowledgements.status(for: id)
            fixture.record(recovery.evaluate(point, measuredAt: event.wall, evidence: nil,
                                              ackGeneration: pending.generation, at: event).update)
            // The worker processes the ACK and the stop before the main actor wakes.
            acknowledgements.acknowledge(generation, at: cutoff + offset)
            acknowledgements.setSubscribed(false)
            XCTAssertFalse(pending.ready)
            XCTAssertFalse(acknowledgements.hasAcknowledgements(for: id))
            fixture.clock.now = cutoff + 1
            fixture.status.isSubscribed = false
            recovery.observationInterrupted(softReconnect: true)
            recovery.checkLossDeadline()
            let expected: LocationLossRecovery.FailureReason = offset < 0 ? .noUsableFix : .awaitingAck
            XCTAssertEqual(fixture.lastSettlement?.recovery.failureReason, expected)
            XCTAssertEqual(fixture.outcomes, [.timeout])
            XCTAssertFalse(fixture.confirmation.isConfirmed)
            recovery.reset()
            await fixture.clock.release()
        }
    }

    @MainActor
    func testRecoveryCountsEndWithTheirOwnerAndVerificationStartsWithNewEvidence() async throws {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        fixture.status.isSubscribed = true
        fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil),
                                   now: fixture.clock.event.wall)
        let point = LocationFixAssessment(range: .far, accessory: true, simulated: false,
            horizontal: 5, vertical: 10, age: 0, distance: 1, tolerance: 80, increases: 0,
            subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
        func accept() {
            fixture.clock.now += 2
            let event = fixture.clock.event
            fixture.record(recovery.evaluate(point, measuredAt: event.wall, evidence: nil, at: event).update)
        }
        recovery.beginLoss()
        accept()
        XCTAssertTrue(recovery.noteManualRetry())
        fixture.confirmation.reset(.interrupted(.softReconnect), now: fixture.clock.event.wall)
        recovery.subscriptionResumed()
        fixture.clock.now += 20
        XCTAssertTrue(recovery.checkLossDeadline())
        let timeout = try XCTUnwrap(fixture.lastSettlement)
        XCTAssertEqual(timeout.accessoryCount, 1)
        XCTAssertEqual(timeout.recovery.failureReason, .noUsableFix)
        recovery.reset()
        recovery.beginLoss()
        recovery.allowReconnect()
        XCTAssertEqual(fixture.lastSettlement?.accessoryCount, 0)
        XCTAssertNil(fixture.lastSettlement?.recovery.failureReason)
        recovery.beginLoss()
        accept()
        accept()
        let success = try XCTUnwrap(fixture.lastSettlement)
        XCTAssertEqual(success.accessoryCount, 2)
        XCTAssertNil(success.fields(at: fixture.clock.now)["recovery_failure_reason"])
        XCTAssertEqual(fixture.outcomes, [.timeout, .cancelled, .confirmed])
        recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testRecoveryReasonUsesTheCurrentWindowAndExcludesUnattributedSamples() async throws {
        let cases: [(Bool?, Bool, Double, Double, Bool, LocationLossRecovery.FailureReason)] = [
            (nil, false, 5, 1, true, .unknownSource),
            (true, true, 5, 1, true, .unknownSource),
            (true, false, 5, 1, false, .awaitingAck),
            (true, false, 110, 1, true, .lowAccuracy),
            (true, false, 5, 500, true, .outsideTarget),
            (true, false, 5, 1, true, .incompleteConfirmation)
        ]
        for (source, simulated, horizontal, distance, ack, expected) in cases {
            let fixture = RecoveryFixture()
            let recovery = fixture.recovery
            fixture.status.isSubscribed = true
            fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil),
                                       now: fixture.clock.event.wall)
            recovery.beginLoss()
            let sample = LocationFixAssessment(range: .far, accessory: source, simulated: simulated,
                horizontal: horizontal, vertical: 10, age: 0, distance: distance, tolerance: 80, increases: 0,
                subscribed: true, hasAcknowledgement: ack, frozen: false, fixed: true)
            fixture.clock.now += 1
            let event = fixture.clock.event
            fixture.record(recovery.evaluate(sample, measuredAt: event.wall, evidence: nil, at: event).update)
            fixture.clock.now += 30
            XCTAssertTrue(recovery.checkLossDeadline())
            let result = try XCTUnwrap(fixture.lastSettlement)
            XCTAssertEqual(result.recovery.failureReason, expected)
            XCTAssertEqual(result.accessoryCount, source == true && !simulated ? 1 : 0)
            XCTAssertEqual(result.nonAccessoryCount, 0)
            recovery.reset()
            await fixture.clock.release()
        }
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
            fixture.recovery.beginLoss()
            await fixture.clock.release(2)
            fixture.clock.now += fixture.confirmation.filter.confirmationTimeout
            await fixture.clock.release()
            XCTAssertFalse(fixture.steps.contains(.reconnectLock), name)
        }
    }

    @MainActor
    func testRepeatedRetriesCannotExtendTheSameDeparture() async throws {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        fixture.status.isSubscribed = true
        fixture.status.hasLeftTarget = true
        fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: Date())
        recovery.watchLock() // A previous silent interval was already being watched.
        recovery.beginLoss()
        let start = fixture.clock.now
        fixture.clock.now += 10.86
        XCTAssertTrue(recovery.noteManualRetry())
        recovery.linkDropped()
        recovery.observationInterrupted(softReconnect: true)
        fixture.clock.now += 0.5
        recovery.linkRestored()
        recovery.subscriptionResumed()
        let first = try XCTUnwrap(recovery.loss)
        XCTAssertEqual(first.startedAt, start)
        XCTAssertEqual(first.trigger, .manual)
        XCTAssertEqual(first.phase, .verifying)
        XCTAssertEqual(first.deadline, fixture.clock.now + fixture.confirmation.filter.confirmationTimeout)
        for offset in [4.21, 4.71, 9.252, 15.649, 19.8] {
            fixture.clock.now = start + 11.36 + offset
            recovery.beginLoss()
            recovery.subscriptionResumed()
            XCTAssertFalse(recovery.noteManualRetry())
            XCTAssertEqual(recovery.loss, first)
        }
        fixture.clock.now = first.deadline
        await fixture.clock.release(4)
        XCTAssertFalse(fixture.steps.contains(.reconnectLock))
        XCTAssertEqual(fixture.steps.filter { $0 == .review(reason: "recovery_timeout") }.count, 1)
        XCTAssertEqual(fixture.outcomes, [.timeout])
        XCTAssertEqual(recovery.loss?.retryBlockedReason, "recovery_exhausted")
        recovery.reset()
        XCTAssertNil(recovery.loss)
    }

    @MainActor
    func testAutomaticRecoveryKeepsTheLearnedWindowAcrossASecondInterruption() async throws {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        let tracker = fixture.confirmation
        let start = Date().addingTimeInterval(-45)
        tracker.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: start)
        let match = LocationFixAssessment(range: .far, accessory: true, simulated: false, horizontal: 5,
            vertical: 10, age: 0, distance: 1, tolerance: 80, increases: 0,
            subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
        for offset in [0.0, 15, 30] {
            let timestamp = start.addingTimeInterval(offset)
            tracker.evaluate(match, measuredAt: timestamp, at: LocationEventTime(testDate: timestamp), sustainedDeviation: false)
        }
        tracker.reset(.interrupted(.deviationOrNonAccessory), now: Date())
        fixture.status.isSubscribed = true
        fixture.status.hasLeftTarget = true
        recovery.beginLoss()
        let initial = try XCTUnwrap(recovery.loss)
        XCTAssertEqual(initial.deadline - initial.startedAt, 23.25, accuracy: 0.001)
        fixture.clock.now += 5
        await fixture.clock.release(2)
        XCTAssertEqual(fixture.clock.waits.last, 18.25)
        fixture.clock.now = initial.deadline
        XCTAssertFalse(recovery.noteManualRetry(), "The automatic decision already owns the deadline")
        await fixture.clock.release()
        XCTAssertEqual(recovery.loss?.trigger, .automatic)
        recovery.linkDropped()
        recovery.observationInterrupted(softReconnect: true)
        fixture.clock.now += 0.45
        recovery.linkRestored()
        recovery.subscriptionResumed()
        let verification = try XCTUnwrap(recovery.loss)
        XCTAssertEqual(verification.deadline - fixture.clock.now, 23.25, accuracy: 0.001)
        fixture.clock.now += 6
        recovery.linkDropped()
        recovery.observationInterrupted(softReconnect: true)
        recovery.linkRestored()
        recovery.subscriptionResumed()
        XCTAssertEqual(recovery.loss, verification)
        XCTAssertFalse(recovery.noteManualRetry())
        await fixture.clock.release(2)
        fixture.clock.now = verification.deadline
        await fixture.clock.release()
        XCTAssertEqual(fixture.outcomes, [.timeout])
        XCTAssertEqual(fixture.steps.filter { $0 == .reconnectLock }.count, 1)
        let failed = try XCTUnwrap(recovery.loss)
        let elapsed = failed.fields(at: fixture.clock.now + 60)["recovery_elapsed_s"] as? Double
        XCTAssertEqual(elapsed, 23.7)
        fixture.confirm()
        XCTAssertNil(recovery.loss)
        XCTAssertEqual(fixture.outcomes, [.timeout])
    }

    @MainActor
    func testMissingResubscriptionTimesOutAndCancellationInvalidatesOldWork() async {
        for finish in ["timeout", "confirmed", "target", "permission", "guide", "stop"] {
            let fixture = RecoveryFixture()
            let recovery = fixture.recovery
            fixture.status.isSubscribed = true
            recovery.beginLoss()
            XCTAssertTrue(recovery.noteManualRetry())
            switch finish {
            case "confirmed":
                recovery.linkRestored()
                recovery.subscriptionResumed()
                fixture.confirm()
            case "target": recovery.allowReconnect()
            case "permission": recovery.observationInterrupted(softReconnect: false)
            case "guide": recovery.cancel()
            case "stop": recovery.reset()
            default: fixture.clock.now += fixture.confirmation.filter.confirmationTimeout
            }
            await fixture.clock.release(4)
            if finish == "timeout" {
                XCTAssertEqual(fixture.outcomes, [.timeout])
                XCTAssertEqual(fixture.steps, [.review(reason: "subscription_timeout")])
            } else {
                XCTAssertEqual(fixture.outcomes, finish == "confirmed" ? [.confirmed] : [.cancelled])
                XCTAssertNil(recovery.loss)
                XCTAssertTrue(fixture.steps.isEmpty)
            }
        }
    }

    @MainActor
    func testInitialWatchUsesItsOriginalCutoffAfterADelayedWake() async {
        let fixture = RecoveryFixture()
        fixture.status.isSubscribed = true
        fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: Date())
        fixture.recovery.watchLock()
        fixture.clock.now += 25
        await fixture.clock.release()
        XCTAssertEqual(fixture.steps, [.review(reason: "confirmation_timeout")])
        XCTAssertFalse(fixture.recovery.isWatchingLock)
        fixture.recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testExpiredWatchCannotApplyToReplacementTarget() async {
        let fixture = RecoveryFixture()
        fixture.status.isSubscribed = true
        fixture.recovery.beginLoss()
        await fixture.clock.advanceToWake()
        fixture.recovery.allowReconnect()
        fixture.clock.now += 60
        fixture.recovery.beginLoss()
        let replacement = fixture.recovery.loss
        await fixture.clock.advanceToWake()
        XCTAssertEqual(fixture.outcomes, [.cancelled])
        XCTAssertEqual(fixture.recovery.loss, replacement)
        XCTAssertEqual(fixture.steps, [.boostLock, .boostLock])
        fixture.recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testOverdueWatchSkipsBothNudgesAndSettlesOnce() async {
        let fixture = RecoveryFixture()
        fixture.status.isSubscribed = true
        fixture.recovery.beginLoss()
        fixture.clock.now += 30
        await fixture.clock.release()
        XCTAssertEqual(fixture.steps, [.review(reason: "recovery_timeout")])
        XCTAssertEqual(fixture.outcomes, [.timeout])
        fixture.confirm()
        await fixture.clock.release()
        XCTAssertEqual(fixture.outcomes, [.timeout])
    }

    @MainActor
    func testDelayedFirstWakeCannotPushTheNextCheckPastTheDeadline() async throws {
        let fixture = RecoveryFixture()
        fixture.status.isSubscribed = true
        fixture.recovery.beginLoss()
        let cutoff = try XCTUnwrap(fixture.recovery.loss?.deadline)
        fixture.clock.now = cutoff - 1
        await fixture.clock.release()
        XCTAssertLessThanOrEqual(try XCTUnwrap(fixture.clock.waits.last), 1)
        fixture.clock.now = cutoff
        await fixture.clock.release()
        XCTAssertEqual(fixture.outcomes, [.timeout])
        XCTAssertFalse(fixture.steps.contains(.retryLock))
    }

    @MainActor
    func testSubscriptionExactlyAtCutoffTimesOutOnce() async throws {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        fixture.status.isSubscribed = true
        recovery.beginLoss()
        XCTAssertTrue(recovery.noteManualRetry())
        recovery.linkDropped()
        fixture.clock.now = try XCTUnwrap(recovery.loss?.deadline)
        recovery.subscriptionResumed(at: fixture.clock.event)
        fixture.confirm()
        await fixture.clock.release()
        XCTAssertEqual(fixture.outcomes, [.timeout])
        XCTAssertEqual(fixture.lastSettlement?.recovery.failureReason, .subscriptionTimeout)
        XCTAssertEqual(fixture.steps, [.review(reason: "subscription_timeout")])
    }

    @MainActor
    func testOneEventTimeForCandidateEligibilityAndRecoveryResult() async {
        // Original cutoff at 24s. A candidate received at 22s remains valid until 47s.
        let cases: [(first: Double, second: Double, before: Double, after: Double, outcome: LocationLossRecovery.Outcome)] = [
            (22, 23.999, 0, 0, .confirmed),
            (22, 23.999, 0, 0.002, .confirmed),
            (22, 24.001, 0, 0.002, .confirmed),
            (22, 38, 0, 0.002, .confirmed),
            (23.999, 38, 0, 0, .confirmed),
            (23.999, 38, 0.002, 0, .confirmed),
            (22, 46.999, 0, 0.002, .confirmed),
            (22, 47, 0, 0, .timeout),
            (24.001, 38, 0, 0, .timeout)
        ]
        let match = LocationFixAssessment(range: .far, accessory: true, simulated: false,
            horizontal: 5, vertical: 10, age: 0, distance: 1, tolerance: 80, increases: 0,
            subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
        for guided in [false, true] {
            for scenario in cases {
                let fixture = RecoveryFixture()
                let recovery = fixture.recovery
                let tracker = fixture.confirmation
                let start = Date(timeIntervalSince1970: 1_000)
                tracker.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: start)
                fixture.status.isSubscribed = true
                fixture.clock.now = 1_004
                recovery.beginLoss()
                fixture.status.isGuideActive = guided
                if guided { recovery.pauseForGuide() }
                for second in [scenario.first, scenario.second] {
                    let date = start.addingTimeInterval(second)
                    fixture.clock.now = 1_000 + second
                    let event = LocationEventTime(wall: date, monotonic: fixture.clock.now)
                    if second == scenario.second { fixture.clock.now += scenario.before }
                    let result = recovery.evaluate(match, measuredAt: date, evidence: nil, at: event)
                    if tracker.isConfirmed { fixture.clock.now += scenario.after }
                    fixture.record(result.update)
                    XCTAssertEqual(result.update.time, event)
                    XCTAssertEqual(result.decision.state, tracker.state)
                }
                if guided && !tracker.isConfirmed {
                    fixture.status.isGuideActive = false
                    recovery.resumeAfterGuide()
                }
                XCTAssertEqual(tracker.isConfirmed, scenario.second < scenario.first + 25)
                XCTAssertEqual(fixture.outcomes, [scenario.outcome], "guide=\(guided) \(scenario)")
                recovery.reset()
                await fixture.clock.release()
            }
        }
    }

    @MainActor
    func testLateFirstMatchEndsPreviousReviewButCanStartANewPair() async {
        let fixture = RecoveryFixture()
        let tracker = fixture.confirmation
        let recovery = fixture.recovery
        tracker.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: fixture.clock.event.wall)
        fixture.status.isSubscribed = true
        fixture.status.hasLeftTarget = true
        recovery.beginLoss()
        let fix = LocationFixAssessment(range: .far, accessory: true, simulated: false,
            horizontal: 5, vertical: 10, age: 0, distance: 1, tolerance: 80, increases: 0,
            subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
        fixture.clock.now += 21
        let first = recovery.evaluate(fix, measuredAt: fixture.clock.event.wall, evidence: nil, at: fixture.clock.event)
        XCTAssertTrue(first.decision.awaitingSecondFix)
        XCTAssertEqual(first.update.settlement?.outcome, .timeout)
        XCTAssertEqual(first.update.settlement?.recovery.failureReason, .noUsableFix)
        XCTAssertEqual(first.update.settlement?.accessoryCount, 0)
        XCTAssertEqual(first.update.step, .review(reason: "recovery_timeout"))
        XCTAssertFalse(recovery.isReconnecting)
        XCTAssertTrue(fixture.outcomes.isEmpty, "A sample returns its decision before effects are published")
        fixture.record(first.update)
        fixture.clock.now += 15
        let second = recovery.evaluate(fix, measuredAt: fixture.clock.event.wall, evidence: nil, at: fixture.clock.event)
        fixture.record(second.update)
        XCTAssertEqual(second.decision.state, .confirmed)
        XCTAssertNil(recovery.loss)
        XCTAssertEqual(fixture.outcomes, [.timeout])
        await fixture.clock.release()
    }

    @MainActor
    func testSubscriptionSnapshotOwnsTheVerificationDeadline() async throws {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        fixture.status.isSubscribed = true
        fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: Date())
        recovery.beginLoss()
        XCTAssertTrue(recovery.noteManualRetry())
        recovery.linkDropped()

        let cutoff = try XCTUnwrap(recovery.loss?.deadline)
        let gainedAt = cutoff - 0.002
        // Handling the snapshot finishes just after the cutoff, before the separate request notification.
        fixture.clock.now = cutoff + 0.001
        XCTAssertTrue(fixture.confirmation.setSubscriptionInterval(25))
        recovery.subscriptionResumed(at: LocationEventTime(wall: Date(), monotonic: gainedAt))
        let verification = try XCTUnwrap(recovery.loss)
        XCTAssertEqual(verification.phase, .verifying)
        XCTAssertEqual(verification.deadline, gainedAt + 27, accuracy: 0.001)
        XCTAssertTrue(recovery.acceptsLocationAcknowledgements)
        fixture.clock.now += 1
        recovery.subscriptionResumed()
        XCTAssertEqual(recovery.loss, verification)
        XCTAssertTrue(fixture.outcomes.isEmpty)

        // A second interruption cannot defer an overdue verification until the next timer tick.
        recovery.linkDropped()
        fixture.clock.now = verification.deadline
        recovery.subscriptionResumed()
        XCTAssertEqual(fixture.outcomes, [.timeout])
        XCTAssertEqual(fixture.steps, [.review(reason: "recovery_timeout")])
        recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testLateSubscriptionAndConfirmationCannotBeatTheTimeoutTask() async throws {
        for lateEvent in ["subscription", "confirmation"] {
            let fixture = RecoveryFixture()
            let recovery = fixture.recovery
            fixture.status.isSubscribed = true
            recovery.beginLoss()
            XCTAssertTrue(recovery.noteManualRetry())
            recovery.linkDropped()
            recovery.linkRestored()
            if lateEvent == "confirmation" { recovery.subscriptionResumed() }
            fixture.clock.now = try XCTUnwrap(recovery.loss?.deadline) + 1
            if lateEvent == "subscription" {
                recovery.subscriptionResumed()
                XCTAssertEqual(recovery.loss?.phase, .failed)
            }
            fixture.confirm()
            await fixture.clock.release(3)
            XCTAssertEqual(fixture.outcomes, [.timeout], lateEvent)
            XCTAssertNil(recovery.loss)
        }
    }

    @MainActor
    func testReconnectIgnoresConfirmationUntilTheNewSubscription() async {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        fixture.status.isSubscribed = true
        recovery.beginLoss()
        XCTAssertTrue(recovery.noteManualRetry())
        recovery.reconnectRequested()
        XCTAssertFalse(recovery.acceptsLocationAcknowledgements)
        fixture.confirm()
        XCTAssertTrue(fixture.outcomes.isEmpty)
        XCTAssertTrue(recovery.isWatchingLock)
        recovery.linkDropped()
        recovery.linkRestored()
        XCTAssertFalse(recovery.acceptsLocationAcknowledgements)
        fixture.confirm()
        XCTAssertEqual(recovery.loss?.phase, .reconnecting)
        recovery.subscriptionResumed()
        XCTAssertTrue(recovery.acceptsLocationAcknowledgements)
        fixture.confirm()
        await fixture.clock.release()
        XCTAssertEqual(fixture.outcomes, [.confirmed])
    }

    @MainActor
    func testClosingGuideResumesTheSameRecoveryAndRetryBudget() async throws {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        fixture.status.isSubscribed = true
        fixture.status.hasLeftTarget = true
        recovery.beginLoss()
        let original = try XCTUnwrap(recovery.loss)
        recovery.pauseForGuide()
        fixture.clock.now += 5
        recovery.resumeAfterGuide()
        XCTAssertEqual(recovery.loss, original)
        XCTAssertTrue(recovery.noteManualRetry())
        recovery.linkDropped()
        recovery.linkRestored()
        recovery.subscriptionResumed()
        let verifying = try XCTUnwrap(recovery.loss)
        recovery.pauseForGuide()
        fixture.clock.now += 5
        recovery.resumeAfterGuide()
        XCTAssertEqual(recovery.loss, verifying)
        XCTAssertFalse(recovery.noteManualRetry())
        XCTAssertTrue(fixture.outcomes.isEmpty)
        recovery.pauseForGuide()
        fixture.clock.now = verifying.deadline + 1
        recovery.resumeAfterGuide()
        XCTAssertEqual(fixture.outcomes, [.timeout])
        XCTAssertFalse(recovery.noteManualRetry())
        recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testDepartureFirstDetectedDuringGuideOwnsTheFirstRetryOnClose() async {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        fixture.status.isSubscribed = true
        recovery.pauseForGuide()
        fixture.status.hasLeftTarget = true
        recovery.resumeAfterGuide()
        XCTAssertTrue(recovery.noteManualRetry())
        XCTAssertEqual(recovery.loss?.trigger, .manual)
        recovery.pauseForGuide()
        recovery.observationInterrupted(softReconnect: false)
        fixture.status.hasLeftTarget = false
        recovery.resumeAfterGuide()
        XCTAssertNil(recovery.loss)
        XCTAssertEqual(fixture.outcomes, [.cancelled])
        await fixture.clock.release()
    }

    @MainActor
    func testCandidateProcessedAfterDeadlineCannotExtendAnOverdueWatch() async throws {
        let fixture = RecoveryFixture()
        fixture.status.isSubscribed = true
        let now = Date()
        fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil),
                                   now: now.addingTimeInterval(-30))
        fixture.recovery.beginLoss()
        await fixture.clock.release(2)
        fixture.clock.now = try XCTUnwrap(fixture.recovery.loss?.deadline) + 2
        // The measurement predates the cutoff but was only processed after it.
        let fix = LocationFixAssessment(range: .far, accessory: true, simulated: false,
            horizontal: 5, vertical: 10, age: 3, distance: 1, tolerance: 80, increases: 0,
            subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
        let late = LocationEventTime(wall: now, monotonic: fixture.clock.now)
        fixture.confirmation.evaluate(fix, measuredAt: now.addingTimeInterval(-3), at: late, sustainedDeviation: false)
        await fixture.clock.release()
        XCTAssertEqual(fixture.outcomes, [.timeout])
        fixture.recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testCandidateKeepsMeasuredDeadlineAcrossWallClockAdjustment() async throws {
        let fixture = RecoveryFixture()
        let tracker = fixture.confirmation
        let recovery = fixture.recovery
        let start = Date(timeIntervalSince1970: 1_000)
        tracker.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: start)
        fixture.status.isSubscribed = true
        recovery.beginLoss()
        let point = LocationFixAssessment(range: .far, accessory: true, simulated: false,
            horizontal: 5, vertical: 10, age: 3, distance: 1, tolerance: 80, increases: 0,
            subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
        // Measured at 16s, accepted at 19s. Three seconds of the 25s window are already used.
        let first = LocationEventTime(testDate: start.addingTimeInterval(19))
        tracker.evaluate(point, measuredAt: start.addingTimeInterval(16), at: first, sustainedDeviation: false)
        fixture.clock.now += 20
        let wake = LocationEventTime(wall: start.addingTimeInterval(3_620), monotonic: fixture.clock.now)
        recovery.checkLossDeadline(at: wake)
        XCTAssertEqual(try XCTUnwrap(recovery.loss?.deadline), 1_041, accuracy: 0.001)
        XCTAssertTrue(fixture.outcomes.isEmpty)
        recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testGuideKeepsTheCandidateGraceWithoutRunningAutomaticSteps() async throws {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        let start = Date(timeIntervalSince1970: 1_000)
        let tracker = fixture.confirmation
        tracker.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: start)
        fixture.status.isSubscribed = true
        recovery.beginLoss()
        let cutoff = try XCTUnwrap(recovery.loss?.deadline)
        fixture.status.isGuideActive = true
        recovery.pauseForGuide()

        let match = LocationFixAssessment(range: .far, accessory: true, simulated: false,
            horizontal: 5, vertical: 10, age: 0, distance: 1, tolerance: 80, increases: 0,
            subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
        let first = LocationEventTime(testDate: start.addingTimeInterval(19))
        tracker.evaluate(match, measuredAt: first.wall, at: first, sustainedDeviation: false)
        fixture.clock.now = cutoff + 14
        let second = start.addingTimeInterval(34)
        recovery.checkLossDeadline(at: LocationEventTime(wall: second, monotonic: fixture.clock.now))
        XCTAssertEqual(recovery.loss?.deadline, cutoff + 24)
        XCTAssertFalse(recovery.isWatchingLock)
        tracker.evaluate(match, measuredAt: second, at: LocationEventTime(testDate: second), sustainedDeviation: false)
        XCTAssertTrue(tracker.isConfirmed)
        fixture.confirm()
        await fixture.clock.release()
        XCTAssertEqual(fixture.outcomes, [.confirmed])
        XCTAssertTrue(fixture.steps.isEmpty)
    }

    @MainActor
    func testGuideDefersOverdueAutomaticActionUntilClose() async throws {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        fixture.status.isSubscribed = true
        fixture.status.hasLeftTarget = true
        recovery.beginLoss()
        fixture.status.isGuideActive = true
        recovery.pauseForGuide()
        fixture.clock.now = try XCTUnwrap(recovery.loss?.deadline) + 1
        recovery.checkLossDeadline()
        XCTAssertTrue(fixture.steps.isEmpty)
        XCTAssertTrue(fixture.outcomes.isEmpty)
        fixture.status.isGuideActive = false
        recovery.resumeAfterGuide()
        XCTAssertEqual(fixture.steps, [.reconnectLock])
        recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testReplacementCandidateCannotExtendTheSameVerificationTwice() async throws {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        let tracker = fixture.confirmation
        let start = Date(timeIntervalSince1970: 1_000)
        tracker.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: start)
        fixture.status.isSubscribed = true
        recovery.beginLoss()
        XCTAssertTrue(recovery.noteManualRetry())
        recovery.subscriptionResumed()
        let cutoff = try XCTUnwrap(recovery.loss?.deadline)
        func point(_ second: TimeInterval, accessory: Bool) {
            let fix = LocationFixAssessment(range: .far, accessory: accessory, simulated: false,
                horizontal: 5, vertical: 10, age: 0, distance: accessory ? 1 : 10_000, tolerance: 80,
                increases: 0, subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
            let event = LocationEventTime(testDate: start.addingTimeInterval(second))
            tracker.evaluate(fix, measuredAt: event.wall, at: event, sustainedDeviation: false)
        }
        point(1, accessory: true)
        fixture.clock.now = cutoff
        recovery.checkLossDeadline(at: LocationEventTime(wall: start.addingTimeInterval(20), monotonic: fixture.clock.now))
        XCTAssertEqual(recovery.loss?.deadline, cutoff + 6)
        point(20, accessory: false)
        point(22, accessory: true)
        fixture.clock.now = cutoff + 6
        let expiry = start.addingTimeInterval(26)
        XCTAssertTrue(tracker.filter.decision(at: expiry).awaitingSecondFix)
        recovery.checkLossDeadline(at: LocationEventTime(wall: expiry, monotonic: fixture.clock.now))
        XCTAssertEqual(fixture.outcomes, [.timeout])
        XCTAssertEqual(recovery.loss?.deadline, cutoff + 6)
        recovery.reset()
        await fixture.clock.release()
    }

    @MainActor
    func testCandidateGetsOneGracePeriodAtVerificationDeadline() async throws {
        let fixture = RecoveryFixture()
        let recovery = fixture.recovery
        fixture.status.isSubscribed = true
        let now = Date()
        fixture.confirmation.reset(.restart(expectedInterval: 1, fixed: true, subscribedInterval: nil), now: now)
        recovery.beginLoss()
        XCTAssertTrue(recovery.noteManualRetry())
        recovery.subscriptionResumed()
        await fixture.clock.release(2)
        fixture.clock.now += 20
        let fix = LocationFixAssessment(range: .far, accessory: true, simulated: false,
            horizontal: 5, vertical: 10, age: 0, distance: 1, tolerance: 80, increases: 0,
            subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true)
        let first = LocationEventTime(wall: now, monotonic: fixture.clock.now - 0.001)
        fixture.confirmation.evaluate(fix, measuredAt: now, at: first, sustainedDeviation: false)
        await fixture.clock.release()
        let grace = try XCTUnwrap(recovery.loss?.deadline)
        XCTAssertGreaterThan(grace, fixture.clock.now + 20)
        XCTAssertTrue(fixture.outcomes.isEmpty)
        let second = LocationEventTime(wall: now.addingTimeInterval(15), monotonic: first.monotonic + 15)
        fixture.clock.now = second.monotonic
        fixture.confirmation.evaluate(fix, measuredAt: second.wall, at: second, sustainedDeviation: false)
        XCTAssertTrue(fixture.confirmation.isConfirmed)
        fixture.confirm()
        await fixture.clock.release()
        XCTAssertEqual(fixture.outcomes, [.confirmed])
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
        fixture.confirm()
        XCTAssertEqual(fixture.recovery.takeDriftNudge(), 1)
        XCTAssertNil(fixture.recovery.takeDriftNudge())
    }

    @MainActor
    func testRetryLimitsEndWithTheSession() {
        let fixture = RecoveryFixture()
        fixture.recovery.noteManualRetry()
        XCTAssertTrue(fixture.recovery.isManualRetryCoolingDown(at: fixture.clock.event))
        XCTAssertFalse(fixture.recovery.canReconnect(at: fixture.clock.event))
        fixture.recovery.allowReconnect()
        XCTAssertTrue(fixture.recovery.canReconnect(at: fixture.clock.event) && fixture.recovery.isManualRetryCoolingDown(at: fixture.clock.event))
        fixture.clock.now += LocationLinkRecovery.manualRetryCooldown
        XCTAssertFalse(fixture.recovery.isManualRetryCoolingDown(at: fixture.clock.event))

        fixture.recovery.noteManualRetry()
        fixture.recovery.linkDropped()
        fixture.recovery.reset()
        XCTAssertTrue(fixture.recovery.canReconnect(at: fixture.clock.event))
        XCTAssertFalse(fixture.recovery.isManualRetryCoolingDown(at: fixture.clock.event) || fixture.recovery.isReconnecting)
    }
}
