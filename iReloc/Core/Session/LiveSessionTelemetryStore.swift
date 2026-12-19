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
    var fixedPresentation: FixedLocationPresentation? {
        willSet {
            if fixedPresentation != newValue {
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

    // A new view model has no transport session or pending teardown to back old state.
    var canBindToViewModel: Bool {
        onControlsWillChange == nil && snapshot == SessionSnapshot()
            && injectionPhase == .idle && !isAccessoryLocationConfirmed && !isStoppingSession
            && fixedPresentation == nil && measuredSummary == nil
            && trajectoryProgress == nil && joystickProgress == nil
    }

    public init() {}
}
