import Foundation
import GeoKit

/// A position given by a link or a shortcut, before its range and datum are checked.
struct CoordinateRequest: Equatable {
    var latitude: Double?
    var longitude: Double?
    var altitude: Double?
    var isGCJ02 = false

    private var validAltitude: Double? {
        altitude.flatMap { $0.isFinite ? min(50_000, max(-500, $0)) : nil }
    }
    var needsAltitude: Bool { validAltitude == nil }

    /// Returns nil when the position is missing or out of range.
    func location(defaultAltitude: Double) -> TargetLocation? {
        guard let latitude, let longitude, latitude.isFinite, longitude.isFinite,
              (-90.0...90.0).contains(latitude), (-180.0...180.0).contains(longitude) else { return nil }
        var location = TargetLocation(
            latitude: latitude, longitude: longitude, altitude: validAltitude ?? defaultAltitude
        )
        if isGCJ02 {
            let wgs = CoordinateTransform.gcj02ToWGS84(lat: latitude, lon: longitude)
            location.latitude = wgs.latitude
            location.longitude = wgs.longitude
        }
        return location
    }
}

/// Names one saved item. An ID takes precedence over a name.
struct SavedItemReference: Equatable {
    let id: String?
    let name: String?
    var label: String? { name ?? id }

    /// Blank values count as missing.
    init(id: String?, name: String?) {
        func cleaned(_ text: String?) -> String? {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }
        self.id = cleaned(id)
        self.name = cleaned(name)
    }
}

/// The commands that another app can send. The URL is parsed once, so the confirmation
/// describes exactly what will run.
/// - `ireloc://start?lat=...&lon=...&alt=...&name=...&gcj02=0|1&refresh=0|1`
/// - `ireloc://route?id=...&name=...&speed=...&refresh=0|1`
/// - `ireloc://favorite?id=...&name=...&refresh=0|1`
/// - `ireloc://stop?refresh=0|1`
/// - `ireloc://refresh`
enum ExternalCommand: Equatable {
    case start(CoordinateRequest, name: String?, coordinateText: String, refresh: LocationRefreshRequest)
    case route(SavedItemReference, speed: Double?, refresh: LocationRefreshRequest)
    case favorite(SavedItemReference, refresh: LocationRefreshRequest)
    case stop(refresh: Bool)
    case refresh

    init?(url: URL) {
        guard url.scheme?.lowercased() == "ireloc" else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ key: String) -> String? {
            items.first { $0.name.lowercased() == key }?.value
        }
        let refresh = LocationRefreshRequest(parameter: value("refresh"))
        let item = SavedItemReference(id: value("id"), name: value("name"))
        switch url.host?.lowercased() {
        case "start":
            let request = CoordinateRequest(
                latitude: value("lat").flatMap(Double.init),
                longitude: value("lon").flatMap(Double.init),
                altitude: value("alt").flatMap(Double.init),
                isGCJ02: ["1", "true"].contains(value("gcj02")?.lowercased())
            )
            let text = "\(value("lat") ?? "?"), \(value("lon") ?? "?")"
            self = .start(request, name: item.name, coordinateText: text, refresh: refresh)
        case "route":
            self = .route(item, speed: value("speed").flatMap(Double.init), refresh: refresh)
        case "favorite":
            self = .favorite(item, refresh: refresh)
        case "stop":
            self = .stop(refresh: value("refresh") == "1")
        case "refresh":
            self = .refresh
        default:
            return nil
        }
    }

    /// `resolvedLabel` is supplied by the owner when an ID has been resolved locally.
    /// Falling back to the ID keeps an invalid ID from being presented as a different name.
    func summary(in strings: L10n.Resources, resolvedLabel: String? = nil) -> String {
        switch self {
        case .start(_, let name, let coordinateText, _):
            return strings.format("external.confirm.url_start", name.map { "\($0) (\(coordinateText))" } ?? coordinateText)
        case .route(let item, _, _):
            let label = resolvedLabel ?? item.id ?? item.name ?? strings.tr("route.saved.default_name")
            return strings.format("external.confirm.url_route", label)
        case .favorite(let item, _):
            let label = resolvedLabel ?? item.id ?? item.name ?? strings.tr("places.tab.favorites")
            return strings.format("external.confirm.url_favorite", label)
        case .stop:
            return strings.tr("external.confirm.url_stop")
        case .refresh:
            return strings.tr("external.confirm.url_refresh")
        }
    }
}
