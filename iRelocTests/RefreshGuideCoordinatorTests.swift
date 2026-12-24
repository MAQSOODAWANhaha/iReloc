import Foundation
import XCTest
@testable import iReloc

@MainActor
final class TestRefreshGuideDisplay: RefreshGuideDisplay {
    var isActive = false
    var language: AppLanguage = .system
    var onClose: ((RefreshGuideCoordinator.CloseReason) -> Void)?
    var canStart = true
    private(set) var starts = 0
    private(set) var finishes = 0
    private(set) var teardowns = 0

    func start(countdownSeconds: Int, isDistant: Bool) -> Bool {
        starts += 1
        return canStart
    }

    private(set) var countdowns: [Int] = []

    func update(step: Int, headline: String, subtitle: String, countdown: Int?) {
        if let countdown { countdowns.append(countdown) }
    }

    func finish(succeeded: Bool, message: String, headline: String?) {
        finishes += 1
    }

    func teardown() {
        isActive = false
        teardowns += 1
    }
}

final class RefreshGuideCoordinatorTests: XCTestCase {
    @MainActor
    func testInactiveGuideReleasesOwnershipBeforeNotificationAndOnlyOnce() async {
        let first = TestRefreshGuideDisplay()
        let second = TestRefreshGuideDisplay()
        let a = RefreshGuideCoordinator(display: first)
        let b = RefreshGuideCoordinator(display: second)
        defer { a.teardown(); b.teardown() }

        var reasons: [RefreshGuideCoordinator.CloseReason] = []
        a.onGuideClosed = { reason in
            reasons.append(reason)
            XCTAssertEqual(first.teardowns, 1)
            b.startLocationRefreshGuide(id: UUID(), countdownSeconds: 7, isDistant: false)
        }
        var rejected = false
        b.onGuideClosed = { rejected = $0 == .failedToStart }
        a.startLocationRefreshGuide(id: UUID(), countdownSeconds: 7, isDistant: false)
        b.startLocationRefreshGuide(id: UUID(), countdownSeconds: 7, isDistant: false)
        XCTAssertTrue(rejected)
        XCTAssertEqual(second.starts, 0)
        b.teardown()
        XCTAssertEqual(first.teardowns, 0)
        a.closeIfInactive(reason: .stopped)
        a.close()
        XCTAssertEqual(reasons, [.stopped])
        XCTAssertEqual(second.starts, 1)
        XCTAssertEqual(first.teardowns, 1)
        XCTAssertEqual(second.teardowns, 0)
    }

    @MainActor
    func testFailedAndReplacedGuidesCannotCloseANewerPresentation() async {
        let display = TestRefreshGuideDisplay()
        let guide = RefreshGuideCoordinator(display: display)
        defer { guide.teardown() }
        var reasons: [RefreshGuideCoordinator.CloseReason] = []
        guide.onGuideClosed = { reasons.append($0) }

        display.canStart = false
        guide.startLocationRefreshGuide(id: UUID(), countdownSeconds: 7, isDistant: false)
        XCTAssertEqual(reasons, [.failedToStart])
        XCTAssertEqual(display.teardowns, 1)
        display.canStart = true
        guide.startLocationRefreshGuide(id: UUID(), countdownSeconds: 7, isDistant: false)
        let lateClose = display.onClose
        display.isActive = true
        guide.closeIfInactive(reason: .stopped)
        guide.finishLocationRefresh(succeeded: true, message: "Done")
        XCTAssertEqual(display.finishes, 1)
        guide.startLocationRefreshGuide(id: UUID(), countdownSeconds: 7, isDistant: false)
        lateClose?(.stopped)
        XCTAssertEqual(display.teardowns, 2)
        XCTAssertEqual(reasons, [.failedToStart])
        display.onClose?(.stopped)
        XCTAssertEqual(display.teardowns, 3)
        XCTAssertEqual(reasons, [.failedToStart, .stopped])
    }

    @MainActor
    func testEveryWayOfEndingAGuideCancelsItsWork() async {
        let endings: [(String, (RefreshGuideCoordinator, TestRefreshGuideDisplay) -> Void)] = [
            ("teardown", { guide, _ in guide.teardown() }),
            ("close", { guide, _ in guide.close() }),
            ("inactive", { guide, display in display.isActive = false; guide.closeIfInactive(reason: .stopped) }),
            ("display closed", { _, display in display.onClose?(.stopped) }),
            ("visible result", { guide, _ in guide.finishLocationRefresh(succeeded: true, message: "Done") }),
            ("hidden result", { guide, display in
                display.isActive = false
                guide.finishLocationRefresh(succeeded: false, message: "Done")
            }),
            ("replaced", { guide, _ in
                guide.startLocationRefreshGuide(id: UUID(), countdownSeconds: 7, isDistant: false)
            })
        ]
        for (name, end) in endings {
            let display = TestRefreshGuideDisplay()
            let guide = RefreshGuideCoordinator(display: display)
            guide.startLocationRefreshGuide(id: UUID(), countdownSeconds: 7, isDistant: false)
            display.isActive = true
            let kinds: [RefreshGuideCoordinator.Work] = [.countdown, .stopDebounce, .recovery]
            let cancelled = expectation(description: name)
            cancelled.expectedFulfillmentCount = kinds.count
            for kind in kinds {
                guide.run(kind) {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    if Task.isCancelled { cancelled.fulfill() }
                }
            }
            guide.beginRetry()
            XCTAssertFalse(guide.hasStarted(.recovery))
            guide.sawServicesDisabled = true
            end(guide, display)
            XCTAssertFalse(kinds.contains { guide.hasStarted($0) }, name)
            XCTAssertFalse(guide.sawServicesDisabled, name)
            XCTAssertEqual(guide.retryCount, 0, name)
            await fulfillment(of: [cancelled], timeout: 5)
            guide.teardown()
        }
    }

    @MainActor
    func testWorkCannotStartOutsideAGuideInProgress() async {
        let display = TestRefreshGuideDisplay()
        let guide = RefreshGuideCoordinator(display: display)
        defer { guide.teardown() }
        guide.run(.recovery) { XCTFail("No guide is active") }
        XCTAssertFalse(guide.hasStarted(.recovery))
        guide.startLocationRefreshGuide(id: UUID(), countdownSeconds: 7, isDistant: false)
        display.isActive = true
        guide.finishLocationRefresh(succeeded: true, message: "Done")
        guide.run(.recovery) { XCTFail("The guide already has a result") }
        XCTAssertFalse(guide.hasStarted(.recovery))
        await Task.yield()
    }

    @MainActor
    func testDelayedCountdownSkipsExpiredSeconds() async {
        let display = TestRefreshGuideDisplay()
        let guide = RefreshGuideCoordinator(display: display)
        defer { guide.teardown() }
        guide.startLocationRefreshGuide(id: UUID(), countdownSeconds: 7, isDistant: false)
        let done = expectation(description: "countdown already elapsed")
        guide.startCountdown(from: 7, startedAt: LocationDiagnosticClock.now - 8, headline: "Wait", subtitle: "") {
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 2)
        XCTAssertTrue(display.countdowns.isEmpty)
    }

    @MainActor
    func testCountdownReportsEachSecondThenCompletes() async {
        let display = TestRefreshGuideDisplay()
        let guide = RefreshGuideCoordinator(display: display)
        defer { guide.teardown() }
        guide.startLocationRefreshGuide(id: UUID(), countdownSeconds: 7, isDistant: false)
        let done = expectation(description: "countdown")
        guide.startCountdown(from: 2, headline: "Wait", subtitle: "") { done.fulfill() }
        await fulfillment(of: [done], timeout: 10)
        XCTAssertEqual(display.countdowns, [2, 1])
    }
}
