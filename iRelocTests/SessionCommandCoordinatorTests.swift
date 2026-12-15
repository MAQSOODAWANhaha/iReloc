import XCTest
@testable import iReloc

final class SessionCommandCoordinatorTests: XCTestCase {
    /// Suspend the actual coordinator's stop operation until the test releases it.
    /// Every handoff uses a continuation so results do not depend on timer scheduling.
    @MainActor
    private final class Transport {
        private var entered: CheckedContinuation<Void, Never>?
        private var release: CheckedContinuation<Void, Never>?
        private var finished: CheckedContinuation<Void, Never>?
        private(set) var stopped = false
        var recoveries = 0
        var starts = 0

        func prepare(_ commands: SessionCommandCoordinator) {
            commands.drain({
                await self.stop()
            }, finished: {
                self.stopped = true
                self.finished?.resume()
                self.finished = nil
            }, recoverIfAbandoned: {
                self.recoveries += 1
            })
        }

        private func stop() async {
            await withCheckedContinuation { continuation in
                release = continuation
                entered?.resume()
                entered = nil
            }
        }

        func waitUntilStopping() async {
            guard release == nil else { return }
            await withCheckedContinuation { entered = $0 }
        }

        func finishStop() async {
            guard let release else { return XCTFail("Transport was not stopping") }
            self.release = nil
            await withCheckedContinuation {
                finished = $0
                release.resume()
            }
        }

        func switchSession(
            _ commands: SessionCommandCoordinator, succeeds: Bool = true
        ) -> Task<SessionCommandCoordinator.StartResult, Never> {
            Task { @MainActor in
                await commands.replace(prepare: { self.prepare(commands) }) {
                    self.starts += 1
                    if succeeds { commands.invalidate() }
                    return succeeds
                }
            }
        }
    }

    @MainActor
    func testConfirmedURLSupersedesShortcutBeforeURLTaskRuns() async {
        let commands = SessionCommandCoordinator()
        let transport = Transport()
        let shortcut = transport.switchSession(commands)
        await transport.waitUntilStopping()
        let shortcutID = commands.currentID

        let url = commands.enqueueReplacement {
            // Give the older shortcut every chance to resume before the URL starts.
            _ = await shortcut.value
            let result = await commands.replace(prepare: {}) {
                XCTAssertTrue(transport.stopped)
                transport.starts += 1
                commands.invalidate()
                return true
            }
            XCTAssertEqual(result, .started(commands.currentID))
        }
        XCTAssertFalse(commands.owns(shortcutID))
        XCTAssertTrue(commands.hasDeferredRecovery)
        await transport.finishStop()
        await url.value
        let shortcutResult = await shortcut.value
        XCTAssertEqual(shortcutResult, .superseded)
        XCTAssertEqual(transport.starts, 1)
        XCTAssertEqual(transport.recoveries, 0)
    }

    @MainActor
    func testStopBeforeConfirmedURLTaskRunsCancelsStartAndOwnsRecovery() async {
        let commands = SessionCommandCoordinator()
        let transport = Transport()
        let shortcut = transport.switchSession(commands)
        await transport.waitUntilStopping()
        let url = commands.enqueueReplacement { XCTFail("Stopped URL must not run") }
        commands.invalidate()
        await url.value
        await transport.finishStop()
        let shortcutResult = await shortcut.value
        XCTAssertEqual(shortcutResult, .superseded)
        XCTAssertEqual(transport.starts, 0)
        XCTAssertEqual(transport.recoveries, 0)
        XCTAssertFalse(commands.hasDeferredRecovery)
    }

    @MainActor
    func testCancelledConfirmedURLBeforeTaskRunsRecoversAbandonedSwitchOnce() async {
        let commands = SessionCommandCoordinator()
        let transport = Transport()
        let shortcut = transport.switchSession(commands)
        await transport.waitUntilStopping()
        let url = commands.enqueueReplacement { XCTFail("Cancelled URL must not run") }
        url.cancel()
        await url.value
        XCTAssertEqual(transport.recoveries, 0)
        await transport.finishStop()
        let shortcutResult = await shortcut.value
        XCTAssertEqual(shortcutResult, .superseded)
        XCTAssertEqual(transport.starts, 0)
        XCTAssertEqual(transport.recoveries, 1)
        XCTAssertFalse(commands.hasDeferredRecovery)
    }

    @MainActor
    func testExplicitStopInvalidatesPendingStartWithoutDuplicateRecovery() async {
        let commands = SessionCommandCoordinator()
        let transport = Transport()
        let pending = transport.switchSession(commands)
        await transport.waitUntilStopping()
        XCTAssertTrue(commands.hasDeferredRecovery)
        commands.invalidate()
        let result = await pending.value
        XCTAssertEqual(result, .superseded)
        await transport.finishStop()
        XCTAssertEqual(transport.starts, 0)
        XCTAssertEqual(transport.recoveries, 0, "The explicit stop owns recovery")
    }

    @MainActor
    func testCancelledSwitchReturnsBeforeStopAndRecoversOnceAfterDrain() async {
        let commands = SessionCommandCoordinator()
        let transport = Transport()
        let pending = transport.switchSession(commands)
        await transport.waitUntilStopping()
        pending.cancel()
        let result = await pending.value
        XCTAssertEqual(result, .superseded)
        XCTAssertEqual(transport.recoveries, 0)
        await transport.finishStop()
        XCTAssertEqual(transport.recoveries, 1)
        XCTAssertEqual(transport.starts, 0)
        XCTAssertFalse(commands.hasDeferredRecovery)
    }

    @MainActor
    func testCancellingSupersededRequestCannotResumeItsSuccessor() async {
        let commands = SessionCommandCoordinator()
        let transport = Transport()
        let first = transport.switchSession(commands)
        await transport.waitUntilStopping()
        first.cancel()
        let result = await commands.replace(prepare: {
            Task { @MainActor in await transport.finishStop() }
        }) {
            XCTAssertTrue(transport.stopped)
            transport.starts += 1
            return true
        }
        let oldResult = await first.value
        XCTAssertEqual(oldResult, .superseded)
        XCTAssertEqual(result, .started(commands.currentID))
        XCTAssertEqual(transport.recoveries, 0)
        XCTAssertEqual(transport.starts, 1)
    }

    @MainActor
    func testLastRequestOwnsStartAndRefreshAcrossSharedTeardown() async {
        let commands = SessionCommandCoordinator()
        let transport = Transport()
        let first = transport.switchSession(commands)
        await transport.waitUntilStopping()
        let firstID = commands.currentID
        let second = Task { @MainActor in
            await commands.replace(prepare: {}) {
                transport.starts += 1
                commands.invalidate()
                return true
            }
        }
        let firstResult = await first.value
        XCTAssertEqual(firstResult, .superseded)
        XCTAssertFalse(commands.owns(firstID))
        XCTAssertEqual(transport.starts, 0)
        await transport.finishStop()
        let secondResult = await second.value
        guard case .started(let id) = secondResult else { return XCTFail("Expected a replacement session") }
        XCTAssertEqual(transport.starts, 1)
        XCTAssertEqual(transport.recoveries, 0)
        XCTAssertTrue(commands.owns(id))
        commands.invalidate()
        XCTAssertFalse(commands.owns(id))
    }

    @MainActor
    func testFailedReplacementRestoresAndIsDistinctFromMissingRoute() async {
        let commands = SessionCommandCoordinator()
        let transport = Transport()
        let pending = transport.switchSession(commands, succeeds: false)
        await transport.waitUntilStopping()
        await transport.finishStop()
        let result = await pending.value
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(transport.starts, 1)
        XCTAssertEqual(transport.recoveries, 1)
        XCTAssertFalse(commands.hasDeferredRecovery)
    }
}
