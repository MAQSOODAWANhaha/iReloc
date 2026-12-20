import Foundation
import SwiftUI

public enum AppAppearanceMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var title: String { title(in: L10n.resources()) }

    func title(in strings: L10n.Resources) -> String {
        switch self {
        case .system: return strings.tr("appearance.system")
        case .light: return strings.tr("appearance.light")
        case .dark: return strings.tr("appearance.dark")
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

public enum MapSource: String, CaseIterable, Codable, Identifiable, Sendable {
    case appleNative
    case globalStreet
    case globalOSM
    case globalSatellite

    public var id: String { rawValue }

    public var title: String { title(in: L10n.resources()) }

    func title(in strings: L10n.Resources) -> String {
        switch self {
        case .appleNative: return strings.tr("map.source.apple")
        case .globalStreet: return strings.tr("map.source.esri_street")
        case .globalOSM: return strings.tr("map.source.osm")
        case .globalSatellite: return strings.tr("map.source.esri_satellite")
        }
    }

    public var shortTitle: String { shortTitle(in: L10n.resources()) }

    func shortTitle(in strings: L10n.Resources) -> String {
        switch self {
        case .appleNative: return strings.tr("map.source.apple.short")
        case .globalStreet: return strings.tr("map.source.esri_street.short")
        case .globalOSM: return strings.tr("map.source.osm.short")
        case .globalSatellite: return strings.tr("map.source.esri_satellite.short")
        }
    }

    /// True when the tile source uses pure WGS-84 coordinates (no GCJ-02 shift in Mainland China).
    public var isPureWGS84: Bool {
        self != .appleNative
    }
}

public enum MapDisplayStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard
    case satellite
    case hybrid

    public var id: String { rawValue }

    public var title: String { title(in: L10n.resources()) }

    func title(in strings: L10n.Resources) -> String {
        switch self {
        case .standard: return strings.tr("map.style.standard")
        case .satellite: return strings.tr("map.style.satellite")
        case .hybrid: return strings.tr("map.style.hybrid")
        }
    }
}

public enum RefreshCountdownPreset: Int, CaseIterable, Codable, Identifiable, Sendable {
    case auto = 0
    case sec7 = 7
    case sec15 = 15
    case sec30 = 30

    public var id: Int { rawValue }

    public var title: String { title(in: L10n.resources()) }

    func title(in strings: L10n.Resources) -> String {
        switch self {
        case .auto: return strings.tr("settings.refresh_countdown.auto")
        case .sec7: return strings.format("settings.refresh_countdown.seconds", 7)
        case .sec15: return strings.format("settings.refresh_countdown.seconds", 15)
        case .sec30: return strings.format("settings.refresh_countdown.seconds", 30)
        }
    }

    public func effectiveSeconds(isDistant: Bool) -> Int {
        switch self {
        case .auto:
            return isDistant ? 18 : 7
        case .sec7, .sec15, .sec30:
            return rawValue
        }
    }
}


public struct FavoriteLocation: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var subtitle: String?
    public var group: String?
    public var note: String?
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double

    private enum CodingKeys: String, CodingKey {
        case id, name, subtitle, group, note, latitude, longitude, altitude
    }

    public init(
        id: UUID = UUID(),
        name: String,
        subtitle: String? = nil,
        group: String? = nil,
        note: String? = nil,
        latitude: Double,
        longitude: Double,
        altitude: Double = 10.0
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        let cleanGroup = group?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.group = (cleanGroup?.isEmpty == false) ? cleanGroup : nil
        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.note = (cleanNote?.isEmpty == false) ? cleanNote : nil
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
        let rawGroup = try c.decodeIfPresent(String.self, forKey: .group)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.group = (rawGroup?.isEmpty == false) ? rawGroup : nil
        let rawNote = try c.decodeIfPresent(String.self, forKey: .note)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.note = (rawNote?.isEmpty == false) ? rawNote : nil
        self.latitude = try c.decode(Double.self, forKey: .latitude)
        self.longitude = try c.decode(Double.self, forKey: .longitude)
        self.altitude = try c.decodeIfPresent(Double.self, forKey: .altitude) ?? 10.0
    }
}

public enum RecentSimulationKind: String, Codable, Equatable, Sendable {
    case fixed
    case route
    case joystick
}

public struct RecentLocation: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var subtitle: String?
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double
    public var usedAt: Date
    public var kind: RecentSimulationKind

    private enum CodingKeys: String, CodingKey {
        case id, name, subtitle, latitude, longitude, altitude, usedAt, kind
    }

    public init(
        id: UUID = UUID(),
        name: String,
        subtitle: String? = nil,
        latitude: Double,
        longitude: Double,
        altitude: Double = 10.0,
        usedAt: Date = Date(),
        kind: RecentSimulationKind = .fixed
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.usedAt = usedAt
        self.kind = kind
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
        self.latitude = try c.decode(Double.self, forKey: .latitude)
        self.longitude = try c.decode(Double.self, forKey: .longitude)
        self.altitude = try c.decodeIfPresent(Double.self, forKey: .altitude) ?? 10.0
        self.usedAt = try c.decodeIfPresent(Date.self, forKey: .usedAt) ?? Date()
        self.kind = try c.decodeIfPresent(RecentSimulationKind.self, forKey: .kind) ?? .fixed
    }
}

public struct CachedRealLocationRecord: Codable, Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double
    public var savedAt: Date

    public init(latitude: Double, longitude: Double, altitude: Double, savedAt: Date = Date()) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.savedAt = savedAt
    }
}

public struct InterruptedSessionRecord: Codable, Equatable, Sendable {
    public var placeName: String
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double
    public var savedAt: Date

    public init(
        placeName: String,
        latitude: Double,
        longitude: Double,
        altitude: Double,
        savedAt: Date = Date()
    ) {
        self.placeName = placeName
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.savedAt = savedAt
    }
}

/// Persists location preferences, favorites, history and recovery snapshots.
