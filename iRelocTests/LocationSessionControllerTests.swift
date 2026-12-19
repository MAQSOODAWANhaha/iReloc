import GeoKit
import XCTest
@testable import iReloc

final class LocationSessionControllerTests: XCTestCase {
    private let target = TargetLocation(latitude: 10, longitude: 20)

    @MainActor
    private func makeController() -> (LocationSessionController, LiveSessionTelemetryStore) {
        let telemetry = LiveSessionTelemetryStore()
        return (LocationSessionController(telemetry: telemetry, isForeground: true), telemetry)
    }

    @MainActor
    private func begin(_ controller: LocationSessionController, _ movement: LocationSessionController.Movement) {
        controller.prepare(movement)
        _ = controller.makeSession(id: UUID(), mode: .send, movement: movement, target: target, microJitterEnabled: false)
    }

    private func makeJoystick() -> JoystickDriver {
        JoystickDriver(initialLocation: target, maxSpeedMps: 2, realisticMotionEnabled: false, waitForStartLock: true)
    }

    private func makeRoute() throws -> TrajectoryDriver {
        try XCTUnwrap(TrajectoryDriver(
            points: [RoutePoint(latitude: 10, longitude: 20), RoutePoint(latitude: 10.01, longitude: 20)],
            preset: .walking, speedMetersPerSecond: 1.5, loopMode: .once
        ))
    }

    @MainActor
    func testEndingEitherWayLeavesNoActivity() async throws {
        for end in [{ (c: LocationSessionController) in c.finish() }, { (c: LocationSessionController) in _ = c.detach() }] {
            let (controller, telemetry) = makeController()
            begin(controller, .route(try makeRoute()))
            XCTAssertEqual(controller.activity, .route)
            XCTAssertNotNil(telemetry.trajectoryProgress)
            controller.toggleTrajectoryPause()
            XCTAssertEqual(telemetry.trajectoryProgress?.isPaused, true)
            end(controller)
            XCTAssertNil(controller.session)
            XCTAssertEqual(controller.activity, .none)
            XCTAssertNil(controller.liveTrajectory)

            begin(controller, .joystick(makeJoystick()))
            controller.toggleCruiseLock()
            XCTAssertEqual(controller.activity, .joystick(cruiseLocked: true))
            XCTAssertEqual(telemetry.joystickProgress?.isCruiseLocked, true)
            end(controller)
            XCTAssertEqual(controller.activity, .none)
            XCTAssertNil(controller.liveJoystick)
            controller.toggleCruiseLock()
            XCTAssertEqual(controller.activity, .none)
        }
    }

    @MainActor
    func testBackgroundHoldsCountersButPublishesTransitions() async {
        let (controller, telemetry) = makeController()
        begin(controller, .fixed)
        telemetry.isAccessoryLocationConfirmed = true
        var updates: [LocationSessionController.SnapshotUpdate] = []
        controller.onEvent = { if case .snapshot(let update) = $0 { updates.append(update) } }
        controller.enterBackground()

        var next = telemetry.snapshot
        next.packetsAcknowledged = 5
        controller.receive(next)
        XCTAssertEqual(telemetry.snapshot.packetsAcknowledged, 0)
        XCTAssertEqual(updates.last?.isPublished, false)

        next.activeSentences = [1]
        next.packetsAcknowledged = 6
        controller.receive(next)
        XCTAssertEqual(telemetry.snapshot.packetsAcknowledged, 6)
        XCTAssertEqual(updates.last?.gainedSubscription, true)

        next.packetsAcknowledged = 7
        controller.receive(next)
        XCTAssertEqual(telemetry.snapshot.packetsAcknowledged, 6)
        XCTAssertTrue(controller.enterForeground())
        XCTAssertEqual(telemetry.snapshot.packetsAcknowledged, 7)
        XCTAssertFalse(controller.enterForeground())

        next.activeSentences = []
        controller.receive(next)
        XCTAssertEqual(updates.last?.lostSubscription, true)
    }

    @MainActor
    func testDetachingPublishesTheLastHeldCounters() async {
        let (controller, telemetry) = makeController()
        begin(controller, .fixed)
        telemetry.isAccessoryLocationConfirmed = true
        controller.enterBackground()
        var next = telemetry.snapshot
        next.packetsAcknowledged = 9
        controller.receive(next)
        XCTAssertNotNil(controller.detach())
        XCTAssertEqual(telemetry.snapshot.packetsAcknowledged, 9)
        XCTAssertNil(controller.detach())
        XCTAssertFalse(controller.enterForeground())
    }

    @MainActor
    func testCallbacksFromAReplacedSessionAreDropped() async throws {
        let (controller, _) = makeController()
        begin(controller, .fixed)
        let old = try XCTUnwrap(controller.session?.id)
        _ = controller.detach()
        begin(controller, .fixed)
        let current = try XCTUnwrap(controller.session?.id)

        var delivered: [UUID] = []
        let finished = expectation(description: "current session callback")
        LocationSessionController.deliver(to: controller, from: old) { _ in delivered.append(old) }
        LocationSessionController.deliver(to: controller, from: current) { _ in
            delivered.append(current)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(delivered, [current])
    }

    @MainActor
    func testToleranceFollowsTheMovement() throws {
        let (controller, telemetry) = makeController()
        begin(controller, .fixed)
        XCTAssertEqual(controller.matchTolerance, 80)

        let route = try makeRoute()
        begin(controller, .route(route))
        XCTAssertEqual(controller.matchTolerance, 25, "Waiting for the first lock")
        controller.session?.markCoreLocationConfirmed(true)
        telemetry.trajectoryProgress?.currentSpeedMps = 20
        XCTAssertEqual(controller.matchTolerance, 70)
        telemetry.trajectoryProgress?.currentSpeedMps = 1
        XCTAssertEqual(controller.matchTolerance, 35)
        telemetry.trajectoryProgress?.isPaused = true
        XCTAssertEqual(controller.matchTolerance, 50)

        begin(controller, .joystick(makeJoystick()))
        XCTAssertEqual(controller.matchTolerance, 25)
        controller.session?.markCoreLocationConfirmed(true)
        XCTAssertEqual(controller.matchTolerance, 55)
        telemetry.joystickProgress?.isMoving = true
        telemetry.joystickProgress?.currentSpeedMps = 20
        XCTAssertEqual(controller.matchTolerance, 70)
    }

    @MainActor
    func testOnlyADetachedSessionIsStopping() {
        let (controller, telemetry) = makeController()
        XCTAssertNil(controller.detach())
        XCTAssertFalse(telemetry.isStoppingSession)
        begin(controller, .fixed)
        XCTAssertNotNil(controller.detach())
        XCTAssertTrue(telemetry.isStoppingSession)
        controller.finishStopping()
        XCTAssertFalse(telemetry.isStoppingSession)
    }
}
