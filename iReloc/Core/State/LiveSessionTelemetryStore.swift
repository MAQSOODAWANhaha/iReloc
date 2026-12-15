import Combine
import Foundation

/// High-frequency live session telemetry store isolated from `iRelocViewModel` so
/// 1–10 Hz NMEA/trajectory/joystick updates only re-render views that explicitly observe telemetry.
@MainActor
public final class LiveSessionTelemetryStore: ObservableObject {
    @Published public var snapshot = SessionSnapshot()
    @Published public var injectionPhase: InjectionPhase = .idle
    @Published public var isAccessoryLocationConfirmed = false
    @Published public var trajectoryProgress: TrajectoryProgress?
    @Published public var joystickProgress: JoystickProgress?
    @Published public var isStoppingSession = false

    public init() {}
}
