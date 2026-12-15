import Combine
import XCTest
@testable import iReloc

final class LiveSessionTelemetryStoreTests: XCTestCase {
    @MainActor
    func testPacketAndMotionUpdatesStayLocalWhileControlsFollowSessionChanges() async {
        let store = LiveSessionTelemetryStore()
        let point = TargetLocation(latitude: 37, longitude: -122)
        store.trajectoryProgress = TrajectoryProgress(currentLocation: point)
        var controlUpdates = 0
        var liveUpdates = 0
        store.onControlsWillChange = { controlUpdates += 1 }
        let observation = store.objectWillChange.sink { liveUpdates += 1 }
        defer { observation.cancel() }

        for tick in 1...20 {
            store.snapshot.packetsAcknowledged = tick
            store.trajectoryProgress?.progress = Double(tick) / 100
            store.joystickProgress = JoystickProgress(currentLocation: point, headingDegrees: Double(tick))
        }
        XCTAssertGreaterThanOrEqual(liveUpdates, 60)
        XCTAssertEqual(controlUpdates, 0)

        store.snapshot.isRunning = true
        store.snapshot.authenticated = true
        store.injectionPhase = .waitingSubscription
        store.injectionPhase = .waitingSubscription
        store.trajectoryProgress?.isPaused = true
        XCTAssertEqual(controlUpdates, 4)

        store.trajectoryProgress?.isPaused = false
        store.isStoppingSession = true
        store.snapshot.isRunning = false
        store.snapshot.lastError = "disconnected"
        store.isStoppingSession = false
        XCTAssertEqual(controlUpdates, 9)
    }
}
