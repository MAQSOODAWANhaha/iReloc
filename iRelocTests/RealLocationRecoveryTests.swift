import XCTest
@testable import iReloc

@MainActor
private final class TestLocationSource: RealLocationSource {
    private(set) var calls: [String] = []
    func requestAndStart() { calls.append("start") }
    func pulseForAccessoryLock(requestSingleFix: Bool) { calls.append("pulse") }
    func stop() { calls.append("stop") }
}

/// Every wait stays pending until the test releases it, so no test depends on real time.
@MainActor
private final class TestClock {
    private(set) var waits: [TimeInterval] = []
    private var pending: [CheckedContinuation<Void, Never>] = []

    func sleep(_ seconds: TimeInterval) async {
        waits.append(seconds)
        await withCheckedContinuation { pending.append($0) }
    }

    func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    func release() async {
        await settle()
        let ready = pending
        pending = []
        ready.forEach { $0.resume() }
        await settle()
    }
}

final class RealLocationRecoveryTests: XCTestCase {
    @MainActor
    private func makeRecovery() -> (RealLocationRecovery, TestLocationSource, TestClock, () -> [RealLocationRecovery.Event]) {
        let source = TestLocationSource()
        let clock = TestClock()
        let recovery = RealLocationRecovery(source: source, sleep: { await clock.sleep($0) })
        final class Log { var events: [RealLocationRecovery.Event] = [] }
        let log = Log()
        recovery.onEvent = { log.events.append($0) }
        return (recovery, source, clock, { log.events })
    }

    @MainActor
    func testUnconfirmedCheckOffersTheGuideThenTimesOut() async {
        let (recovery, source, clock, events) = makeRecovery()
        recovery.begin()
        XCTAssertTrue(recovery.isChecking)
        XCTAssertFalse(recovery.accept(fixAt: Date()), "The session is still closing")
        recovery.verify(permissionBlocked: false, guided: false)
        await clock.release()
        XCTAssertEqual(source.calls, ["start", "pulse"])
        await clock.release()
        XCTAssertFalse(recovery.needsGuide)
        await clock.release()
        XCTAssertTrue(recovery.isChecking && recovery.needsGuide)
        await clock.release()
        XCTAssertEqual(clock.waits, [0.65, 3.5, 3.5, 15])
        XCTAssertFalse(recovery.isChecking)
        XCTAssertTrue(recovery.hasTimedOut && recovery.needsGuide)
        XCTAssertEqual(source.calls, ["start", "pulse", "pulse", "stop"])
        XCTAssertEqual(events(), [.started, .ended(.timeout)])

        XCTAssertFalse(recovery.accept(fixAt: Date().addingTimeInterval(-60)))
        XCTAssertTrue(recovery.hasTimedOut)
        XCTAssertFalse(recovery.accept(fixAt: Date().addingTimeInterval(1)), "A late fix is not a success")
        XCTAssertEqual(recovery.phase, .idle)
        XCTAssertEqual(events().last, .closed)
    }

    @MainActor
    func testOnlyAFixFromAfterTheCheckStartedRestores() async {
        let (recovery, source, clock, events) = makeRecovery()
        recovery.begin()
        recovery.verify(permissionBlocked: false, guided: false)
        XCTAssertFalse(recovery.accept(fixAt: Date().addingTimeInterval(-5)))
        XCTAssertTrue(recovery.accept(fixAt: Date().addingTimeInterval(1)))
        XCTAssertEqual(recovery.phase, .restored)
        XCTAssertEqual(source.calls, ["stop"])
        XCTAssertFalse(recovery.accept(fixAt: Date().addingTimeInterval(2)), "Success is reported once")
        await clock.release()
        XCTAssertEqual(recovery.phase, .idle)
        XCTAssertEqual(events(), [.started], "The owner reports success with the fix accuracy")
    }

    @MainActor
    func testCancellationStopsEveryTimer() async {
        let (recovery, source, clock, events) = makeRecovery()
        recovery.begin()
        recovery.verify(permissionBlocked: false, guided: false)
        await clock.settle()
        recovery.cancel(.superseded)
        await clock.release()
        XCTAssertEqual(recovery.phase, .idle)
        XCTAssertTrue(source.calls.isEmpty)
        XCTAssertEqual(events(), [.started, .ended(.superseded), .closed])

        // The notice of an earlier success must not clear the next check.
        recovery.begin()
        recovery.verify(permissionBlocked: false, guided: true)
        XCTAssertTrue(recovery.accept(fixAt: Date().addingTimeInterval(1)))
        await clock.settle()
        recovery.begin()
        await clock.release()
        XCTAssertTrue(recovery.isChecking)
    }

    @MainActor
    func testGuidedCheckOnlyWaitsForItsDeadline() async {
        let (recovery, source, clock, _) = makeRecovery()
        recovery.begin()
        recovery.verify(permissionBlocked: false, guided: true)
        await clock.release()
        XCTAssertEqual(clock.waits, [25])
        XCTAssertEqual(source.calls, ["stop"])
        XCTAssertTrue(recovery.hasTimedOut)
    }

    @MainActor
    func testMissingPermissionKeepsTheCheckWaiting() async {
        let (recovery, source, clock, events) = makeRecovery()
        recovery.begin()
        recovery.verify(permissionBlocked: true, guided: false)
        XCTAssertEqual(events(), [.started, .ended(.restricted)])
        XCTAssertTrue(recovery.isChecking)
        recovery.verify(permissionBlocked: false, guided: false)
        await clock.settle()
        recovery.suspendForPermission()
        await clock.release()
        XCTAssertTrue(recovery.isChecking)
        XCTAssertTrue(source.calls.isEmpty)
        XCTAssertFalse(recovery.accept(fixAt: Date().addingTimeInterval(1)))
        XCTAssertEqual(events(), [.started, .ended(.restricted), .started, .ended(.restricted)])
    }

    @MainActor
    func testClockMovingBackDoesNotBlockRecovery() async {
        let (recovery, _, _, _) = makeRecovery()
        recovery.begin()
        recovery.verify(permissionBlocked: false, guided: false)
        let earlier = Date().addingTimeInterval(-3600)
        XCTAssertTrue(recovery.isAhead(of: earlier))
        recovery.clockMovedBack(to: earlier)
        XCTAssertFalse(recovery.isAhead(of: earlier))
        XCTAssertTrue(recovery.accept(fixAt: earlier.addingTimeInterval(1)))
        recovery.cancel()
    }
}
