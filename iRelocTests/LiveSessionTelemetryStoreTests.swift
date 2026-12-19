import Combine
import Foundation
import GeoKit
import XCTest
@testable import iReloc

final class LiveSessionTelemetryStoreTests: XCTestCase {
    @MainActor
    func testFixedPositionUpdatesRefreshOnlyTelemetryUntilStatusChanges() async {
        let store = LiveSessionTelemetryStore()
        store.fixedPresentation = FixedLocationPresentation(detail: .confirmed)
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
            store.fixedPresentation = FixedLocationPresentation(detail: .confirmed)
        }
        XCTAssertEqual(store.measuredSummary?.lastUpdatedAt, Date(timeIntervalSince1970: 3))
        XCTAssertEqual(controlUpdates, 0)
        XCTAssertEqual(liveUpdates, 3)

        store.fixedPresentation = FixedLocationPresentation(detail: .awaitingUpdate)
        XCTAssertEqual(controlUpdates, 1)
        XCTAssertEqual(liveUpdates, 4)
    }

    @MainActor
    func testFixedProgressChangesNotifyControlsOnceEvenWithinTheSamePhase() async {
        let store = LiveSessionTelemetryStore()
        store.injectionPhase = .recovering
        store.fixedPresentation = FixedLocationPresentation(detail: .awaitingUpdate)
        var controlUpdates = 0
        var liveUpdates = 0
        store.onControlsWillChange = { controlUpdates += 1 }
        let observation = store.objectWillChange.sink { liveUpdates += 1 }
        defer { observation.cancel() }

        let steps: [FixedLocationProgress] = [.connecting, .reconnecting, .waitingSubscription, .waitingForSecond, .awaitingDwell]
        for step in steps {
            store.fixedPresentation?.progress = step
            store.fixedPresentation?.progress = step
        }
        store.fixedPresentation?.progress = nil
        XCTAssertEqual(controlUpdates, steps.count + 1)
        XCTAssertEqual(liveUpdates, controlUpdates)
        XCTAssertEqual(store.fixedPresentation?.detail, .awaitingUpdate)
        XCTAssertFalse(store.isAccessoryLocationConfirmed)
    }

    @MainActor
    func testExplanationAndActionsChangeTogetherWithinOnePhase() async {
        let store = LiveSessionTelemetryStore()
        store.injectionPhase = .recovering
        var controlUpdates = 0
        var liveUpdates = 0
        store.onControlsWillChange = { controlUpdates += 1 }
        let observation = store.objectWillChange.sink { liveUpdates += 1 }
        defer { observation.cancel() }

        let quality = FixedLocationPresentation(detail: .qualityInsufficient, notice: .lowAccuracy, action: .manualRefresh)
        for _ in 0..<20 { store.fixedPresentation = quality }
        XCTAssertEqual(store.fixedPresentation?.notice, .lowAccuracy)
        store.fixedPresentation = FixedLocationPresentation(detail: .awaitingUpdate, progress: .waitingForSecond)
        XCTAssertNil(store.fixedPresentation?.notice)
        XCTAssertEqual(store.fixedPresentation?.action, FixedLocationPresentation.Action.none)
        store.fixedPresentation = nil
        XCTAssertEqual(controlUpdates, 3)
        XCTAssertEqual(liveUpdates, 3)
        XCTAssertFalse(store.isAccessoryLocationConfirmed)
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
