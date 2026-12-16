import Combine
import Foundation

/// High-frequency live session telemetry store isolated from `iRelocViewModel` so
/// 1–10 Hz NMEA/trajectory/joystick updates only re-render views that explicitly observe telemetry.
@MainActor
public final class LiveSessionTelemetryStore: ObservableObject {
    /// Controls need session transitions, but not packet counters, speed or coordinates.
    /// Keep one source of truth and notify the owning view model only on these edges.
    var onControlsWillChange: (() -> Void)?

    @Published public var snapshot = SessionSnapshot() {
        willSet {
            if snapshot.isRunning != newValue.isRunning
                || snapshot.authenticated != newValue.authenticated
                || snapshot.lastError != newValue.lastError {
                onControlsWillChange?()
            }
        }
    }
    @Published public var injectionPhase: InjectionPhase = .idle {
        willSet {
            if injectionPhase != newValue { onControlsWillChange?() }
        }
    }
    var fixedDisplayState: FixedLocationDisplayState? {
        willSet {
            if fixedDisplayState != newValue {
                objectWillChange.send()
                onControlsWillChange?()
            }
        }
    }

    var fixedProgress: FixedLocationProgress? {
        willSet {
            if fixedProgress != newValue {
                objectWillChange.send()
                onControlsWillChange?()
            }
        }
    }

    var measuredSummary: FixedMeasuredSummary? {
        willSet {
            if measuredSummary != newValue {
                objectWillChange.send()
            }
        }
    }

    /// A new explanation can arrive without a phase transition. Suppress repeated
    /// reports of the same condition, including for views observing this store.
    var locationNotice: LocationNotice? {
        willSet {
            if locationNotice != newValue {
                objectWillChange.send()
                onControlsWillChange?()
            }
        }
    }

    var displayedLocationNotice: LocationNotice? {
        guard snapshot.isRunning, snapshot.mode == .send, snapshot.authenticated,
              !snapshot.activeSentences.isEmpty, !isStoppingSession else { return nil }
        switch injectionPhase {
        case .injectingPendingLock, .qualityDegraded, .recovering:
            return locationNotice
        case .idle, .connecting, .waitingSubscription, .activeConfirmed:
            return nil
        }
    }

    @Published public var isAccessoryLocationConfirmed = false
    @Published public var trajectoryProgress: TrajectoryProgress? {
        willSet {
            if trajectoryProgress?.isPaused != newValue?.isPaused { onControlsWillChange?() }
        }
    }
    @Published public var joystickProgress: JoystickProgress?
    @Published public var isStoppingSession = false {
        willSet {
            if isStoppingSession != newValue { onControlsWillChange?() }
        }
    }

    public init() {}
}
