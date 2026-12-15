import CoreLocation
import Foundation
import MapKit

// MARK: - Control Mode & Route Models

public enum LocationControlMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case fixed
    case route
    case joystick

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fixed: return L10n.tr("mode.fixed")
        case .route: return L10n.tr("mode.route")
        case .joystick: return L10n.tr("mode.joystick")
        }
    }

    public var systemImage: String {
        switch self {
        case .fixed: return "mappin.circle.fill"
        case .route: return "point.filled.topleft.down.curvedto.point.bottomright.up"
        case .joystick: return "gamecontroller.fill"
        }
    }
}

public enum RouteStopGoalKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case none
    case distance
    case laps

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: return L10n.tr("route.goal.none")
        case .distance: return L10n.tr("route.goal.distance")
        case .laps: return L10n.tr("route.goal.laps")
        }
    }

    public var systemImage: String {
        switch self {
        case .none: return "infinity"
        case .distance: return "ruler"
        case .laps: return "repeat"
        }
    }
}

public enum RouteCreationMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case road
    case freehand

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .road: return L10n.tr("route.creation.road")
        case .freehand: return L10n.tr("route.creation.freehand")
        }
    }

    public var systemImage: String {
        switch self {
        case .road: return "point.filled.topleft.down.curvedto.point.bottomright.up"
        case .freehand: return "scribble.variable"
        }
    }
}

public enum RouteTransportPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case walking
    case running
    case cycling
    case driving

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .walking: return L10n.tr("route.preset.walking")
        case .running: return L10n.tr("route.preset.running")
        case .cycling: return L10n.tr("route.preset.cycling")
        case .driving: return L10n.tr("route.preset.driving")
        }
    }

    public var systemImage: String {
        switch self {
        case .walking: return "figure.walk"
        case .running: return "figure.run"
        case .cycling: return "bicycle"
        case .driving: return "car.fill"
        }
    }

    /// Default cruising speed in meters per second.
    public var defaultSpeedMps: Double {
        switch self {
        case .walking: return 1.4      // ~5.0 km/h
        case .running: return 3.0      // ~10.8 km/h (~5'33"/km)
        case .cycling: return 5.5      // ~19.8 km/h
        case .driving: return 13.9     // ~50.0 km/h
        }
    }

    public var usesPaceControl: Bool {
        self == .walking || self == .running
    }

    /// Supported pace slider bounds in seconds/km (walking & running).
    public var paceRangeSecondsPerKm: ClosedRange<Double> {
        switch self {
        case .walking: return 300.0...1500.0   // 5'00"/km .. 25'00"/km
        case .running: return 120.0...720.0    // 2'00"/km .. 12'00"/km
        case .cycling: return 50.0...660.0
        case .driving: return 22.0...500.0
        }
    }

    public var speedRangeMps: ClosedRange<Double> {
        switch self {
        case .walking: return 0.5...3.5
        case .running: return 1.4...8.5
        case .cycling: return 1.5...20.0
        case .driving: return 2.0...45.0
        }
    }

    public var speedRangeKmh: ClosedRange<Double> {
        switch self {
        case .walking: return 2.0...12.0
        case .running: return 5.0...30.0
        case .cycling: return 5.0...72.0
        case .driving: return 10.0...160.0
        }
    }

    public var speedStepKmh: Double {
        switch self {
        case .walking, .running: return 0.5
        case .cycling: return 1.0
        case .driving: return 2.0
        }
    }

    public var quickPacePresetsSeconds: [Int] {
        switch self {
        case .walking: return [480, 600, 720, 900, 1080]
        case .running: return [240, 270, 300, 330, 360, 390, 420, 480]
        case .cycling, .driving: return []
        }
    }

    public var quickSpeedPresetsKmh: [Double] {
        switch self {
        case .walking, .running: return []
        case .cycling: return [12, 16, 20, 25, 30, 36]
        case .driving: return [30, 50, 60, 80, 100, 120]
        }
    }

    public var speedStepMps: Double {
        switch self {
        case .walking, .running: return 0.1
        case .cycling: return 0.5
        case .driving: return 1.0
        }
    }

    /// Realistic pace variation fraction (±%).
    public var paceVarianceFraction: Double {
        switch self {
        case .walking: return 0.08
        case .running: return 0.06
        case .cycling: return 0.07
        case .driving: return 0.05
        }
    }

    /// Minimum speed multiplier on sharp corners (≥ 90° turn).
    public var sharpTurnSpeedFactor: Double {
        switch self {
        case .walking: return 0.60
        case .running: return 0.55
        case .cycling: return 0.45
        case .driving: return 0.35
        }
    }

    /// Physically plausible acceleration/deceleration bound (m/s²).
    public var maxAccelerationMps2: Double {
        switch self {
        case .walking: return 1.0
        case .running: return 1.5
        case .cycling: return 2.2
        case .driving: return 3.5
        }
    }

    /// Subtle lateral GPS meander amplitude (meters) perpendicular to heading.
    public var lateralDriftMeters: Double {
        switch self {
        case .walking: return 0.45
        case .running: return 0.55
        case .cycling: return 0.45
        case .driving: return 0.30
        }
    }

    /// Primary `MKDirectionsTransportType` (iOS 16+ compatible).
    public var directionsTransportType: MKDirectionsTransportType {
        switch self {
        case .walking, .running, .cycling:
            return .walking
        case .driving:
            return .automobile
        }
    }

    /// Whether changing between two presets requires re-querying road geometry.
    public func hasSameRoadTopology(as other: RouteTransportPreset) -> Bool {
        self.directionsTransportType == other.directionsTransportType
    }
}

public enum RouteLoopMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case once
    case roundTrip
    case loop

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .once: return L10n.tr("route.loop.once")
        case .roundTrip: return L10n.tr("route.loop.round_trip")
        case .loop: return L10n.tr("route.loop.closed")
        }
    }

    public var systemImage: String {
        switch self {
        case .once: return "flag.checkered"
        case .roundTrip: return "arrow.left.arrow.right"
        case .loop: return "repeat"
        }
    }
}

public struct RoutePoint: Codable, Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double

    public init(latitude: Double, longitude: Double, altitude: Double = 10.0) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
    }

    public var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

public struct RouteWaypoint: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double

    public init(
        id: UUID = UUID(),
        name: String,
        latitude: Double,
        longitude: Double,
        altitude: Double = 10.0
    ) {
        self.id = id
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
    }

    public var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    public var routePoint: RoutePoint {
        RoutePoint(latitude: latitude, longitude: longitude, altitude: altitude)
    }
}

public struct SavedRoute: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var waypoints: [RouteWaypoint]
    public var points: [RoutePoint]
    public var preset: RouteTransportPreset
    public var speedMetersPerSecond: Double
    public var loopMode: RouteLoopMode
    public var totalDistanceMeters: Double
    public var isFreehand: Bool
    public var targetDistanceMeters: Double?
    public var targetLaps: Int?
    public var createdAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, name, waypoints, points, preset, speedMetersPerSecond, loopMode, totalDistanceMeters, isFreehand, targetDistanceMeters, targetLaps, createdAt
    }

    public init(
        id: UUID = UUID(),
        name: String,
        waypoints: [RouteWaypoint],
        points: [RoutePoint],
        preset: RouteTransportPreset,
        speedMetersPerSecond: Double,
        loopMode: RouteLoopMode,
        totalDistanceMeters: Double,
        isFreehand: Bool = false,
        targetDistanceMeters: Double? = nil,
        targetLaps: Int? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.waypoints = waypoints
        self.points = points
        self.preset = preset
        self.speedMetersPerSecond = speedMetersPerSecond
        self.loopMode = loopMode
        self.totalDistanceMeters = totalDistanceMeters
        self.isFreehand = isFreehand
        self.targetDistanceMeters = targetDistanceMeters
        self.targetLaps = targetLaps
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.waypoints = try c.decode([RouteWaypoint].self, forKey: .waypoints)
        self.points = try c.decode([RoutePoint].self, forKey: .points)
        self.preset = try c.decode(RouteTransportPreset.self, forKey: .preset)
        self.speedMetersPerSecond = try c.decode(Double.self, forKey: .speedMetersPerSecond)
        self.loopMode = try c.decode(RouteLoopMode.self, forKey: .loopMode)
        self.totalDistanceMeters = try c.decode(Double.self, forKey: .totalDistanceMeters)
        self.isFreehand = try c.decodeIfPresent(Bool.self, forKey: .isFreehand) ?? false
        self.targetDistanceMeters = try c.decodeIfPresent(Double.self, forKey: .targetDistanceMeters)
        self.targetLaps = try c.decodeIfPresent(Int.self, forKey: .targetLaps)
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
    }
}

public struct TrajectoryProgress: Equatable, Sendable {
    public var currentLocation: TargetLocation
    public var traveledMeters: Double
    public var cumulativeTraveledMeters: Double
    public var totalDistanceMeters: Double
    public var targetTotalDistanceMeters: Double?
    public var targetLaps: Int?
    public var progress: Double
    public var currentSpeedMps: Double
    public var bearingDegrees: Double
    public var lapCount: Int
    public var isPaused: Bool
    public var isBriefStopping: Bool
    public var isWaitingForStartLock: Bool
    public var isCompleted: Bool
    public var isReversing: Bool

    public init(
        currentLocation: TargetLocation,
        traveledMeters: Double = 0,
        cumulativeTraveledMeters: Double = 0,
        totalDistanceMeters: Double = 0,
        targetTotalDistanceMeters: Double? = nil,
        targetLaps: Int? = nil,
        progress: Double = 0,
        currentSpeedMps: Double = 0,
        bearingDegrees: Double = 0,
        lapCount: Int = 1,
        isPaused: Bool = false,
        isBriefStopping: Bool = false,
        isWaitingForStartLock: Bool = true,
        isCompleted: Bool = false,
        isReversing: Bool = false
    ) {
        self.currentLocation = currentLocation
        self.traveledMeters = traveledMeters
        self.cumulativeTraveledMeters = cumulativeTraveledMeters
        self.totalDistanceMeters = totalDistanceMeters
        self.targetTotalDistanceMeters = targetTotalDistanceMeters
        self.targetLaps = targetLaps
        self.progress = progress
        self.currentSpeedMps = currentSpeedMps
        self.bearingDegrees = bearingDegrees
        self.lapCount = lapCount
        self.isPaused = isPaused
        self.isBriefStopping = isBriefStopping
        self.isWaitingForStartLock = isWaitingForStartLock
        self.isCompleted = isCompleted
        self.isReversing = isReversing
    }
}

public struct TrajectoryStep: Sendable {
    public let location: TargetLocation
    public let progress: TrajectoryProgress
    public let didTeleportLap: Bool
}

public struct RoutePlanningResult: Sendable {
    public let points: [RoutePoint]
    public let totalDistanceMeters: Double
    public let usedRoadRouting: Bool
    public let usedStraightFallback: Bool
    public let isClosedCircuit: Bool
}
