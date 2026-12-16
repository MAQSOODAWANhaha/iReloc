import Combine
import Foundation
import XCTest
@testable import iReloc

final class LiveSessionTelemetryStoreTests: XCTestCase {
    @MainActor
    func testFixedPositionUpdatesRefreshOnlyTelemetryUntilStatusChanges() async {
        let store = LiveSessionTelemetryStore()
        store.fixedDisplayState = .confirmed
        var controlUpdates = 0
        var liveUpdates = 0
        store.onControlsWillChange = { controlUpdates += 1 }
        let observation = store.objectWillChange.sink { liveUpdates += 1 }
        defer { observation.cancel() }

        for tick in 1...3 {
            let sample = FixedMeasuredSummary(
                distanceMeters: 0.03, horizontalAccuracyMeters: 5,
                lastUpdatedAt: Date(timeIntervalSince1970: Double(tick)),
                isHistorical: false, deviationStreak: 0, verticalRisk: false
            )
            store.measuredSummary = sample
            store.measuredSummary = sample
            store.fixedDisplayState = .confirmed
        }
        XCTAssertEqual(store.measuredSummary?.lastUpdatedAt, Date(timeIntervalSince1970: 3))
        XCTAssertEqual(controlUpdates, 0)
        XCTAssertEqual(liveUpdates, 3)

        store.fixedDisplayState = .awaitingUpdate
        XCTAssertEqual(controlUpdates, 1)
        XCTAssertEqual(liveUpdates, 4)
    }

    @MainActor
    func testFixedProgressChangesNotifyControlsOnceEvenWithinTheSamePhase() async {
        let store = LiveSessionTelemetryStore()
        store.injectionPhase = .recovering
        store.fixedDisplayState = .awaitingUpdate
        var controlUpdates = 0
        var liveUpdates = 0
        store.onControlsWillChange = { controlUpdates += 1 }
        let observation = store.objectWillChange.sink { liveUpdates += 1 }
        defer { observation.cancel() }

        let steps: [FixedLocationProgress] = [.connecting, .reconnecting, .waitingSubscription, .waitingForSecond, .awaitingDwell]
        for step in steps {
            store.fixedProgress = step
            store.fixedProgress = step
        }
        store.fixedProgress = nil
        XCTAssertEqual(controlUpdates, steps.count + 1)
        XCTAssertEqual(liveUpdates, controlUpdates)
        XCTAssertEqual(store.fixedDisplayState, .awaitingUpdate)
        XCTAssertFalse(store.isAccessoryLocationConfirmed)
    }

    @MainActor
    func testLocationNoticePublishesOnlyChangesWithinAPhase() async {
        let store = LiveSessionTelemetryStore()
        store.snapshot.isRunning = true
        store.snapshot.authenticated = true
        store.snapshot.activeSentences = [1, 2]
        store.injectionPhase = .recovering
        var controlUpdates = 0
        var liveUpdates = 0
        store.onControlsWillChange = { controlUpdates += 1 }
        let observation = store.objectWillChange.sink { liveUpdates += 1 }
        defer { observation.cancel() }

        for _ in 0..<20 { store.locationNotice = .noUpdates }
        XCTAssertEqual(store.displayedLocationNotice, .noUpdates)
        store.locationNotice = .waitingForSecond
        XCTAssertEqual(store.displayedLocationNotice, .waitingForSecond)
        store.locationNotice = nil
        XCTAssertNil(store.displayedLocationNotice)
        XCTAssertEqual(controlUpdates, 3)
        XCTAssertEqual(liveUpdates, 3)
        XCTAssertFalse(store.isAccessoryLocationConfirmed)
    }

    @MainActor
    func testLocationNoticeNeverOverridesConnectionOrConfirmation() async {
        let store = LiveSessionTelemetryStore()
        store.locationNotice = .verticalTrend
        store.snapshot.isRunning = true
        store.snapshot.authenticated = true
        store.snapshot.activeSentences = [1, 2]
        for phase in [InjectionPhase.idle, .connecting, .waitingSubscription, .activeConfirmed] {
            store.injectionPhase = phase
            XCTAssertNil(store.displayedLocationNotice)
        }
        for phase in [InjectionPhase.injectingPendingLock, .qualityDegraded, .recovering] {
            store.injectionPhase = phase
            XCTAssertEqual(store.displayedLocationNotice, .verticalTrend)
        }
        store.snapshot.mode = .probe
        XCTAssertNil(store.displayedLocationNotice)
        store.snapshot.mode = .send
        store.isStoppingSession = true
        XCTAssertNil(store.displayedLocationNotice)
        store.isStoppingSession = false
        store.snapshot.activeSentences = []
        XCTAssertNil(store.displayedLocationNotice)
        store.snapshot.activeSentences = [1]
        store.snapshot.authenticated = false
        XCTAssertNil(store.displayedLocationNotice)
        store.snapshot.authenticated = true
        store.snapshot.isRunning = false
        XCTAssertNil(store.displayedLocationNotice)
    }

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
