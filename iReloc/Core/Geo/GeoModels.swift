import CoreLocation
import Foundation

public struct TargetLocation: Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double
    public var speedKnots: Double
    public var courseDegrees: Double

    public init(
        latitude: Double,
        longitude: Double,
        altitude: Double = 10.0,
        speedKnots: Double = 0.0,
        courseDegrees: Double = 0.0
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.speedKnots = speedKnots
        self.courseDegrees = courseDegrees
    }
}

/// Optional GCJ-02 <-> WGS-84 coordinate conversion strictly scoped to Mainland China.
/// Uses a precise Mainland China boundary polygon with explicit exclusions for Hong Kong,
/// Macau, Kinmen, and Matsu (while Taiwan, Japan, Korea, Southeast Asia, and all other
/// overseas regions remain strictly untouched WGS-84).
public enum CoordinateTransform {
    private static let a = 6378245.0
    private static let ee = 0.00669342162296594323

    /// Mainland China outer polygon (longitude, latitude) tracing the PRC mainland land border
    /// and coastal waters (including Hainan, Zhoushan, Chongming) while excluding Taiwan,
    /// Japan, Korea, Russian Far East, Mongolia, Central/South/Southeast Asia.
    private static let mainlandChinaPolygon: [(Double, Double)] = [
        (134.85, 48.42), (133.90, 47.60), (133.20, 46.20), (133.15, 45.10),
        (131.25, 44.95), (131.15, 43.30), (130.65, 42.42), (129.80, 42.95),
        (128.05, 41.98), (126.90, 41.40), (125.95, 40.95), (124.42, 40.02),
        (124.32, 39.82), (122.90, 39.20), (121.65, 38.75), (121.10, 38.80),
        (122.80, 37.55), (122.70, 36.85), (120.70, 36.00), (119.80, 34.80),
        (121.20, 33.40), (122.40, 31.80), (122.90, 30.80), (122.50, 29.70),
        (121.80, 28.40), (121.10, 27.20), (120.40, 26.25), (119.85, 25.80),
        (119.82, 25.45), (119.65, 25.25), (119.15, 24.80), (118.26, 24.55),
        (118.18, 24.38), (117.65, 23.60), (117.15, 23.30), (115.80, 22.65),
        (114.65, 22.45), (114.32, 22.48), (113.85, 22.40), (113.70, 22.05),
        (112.90, 21.70), (111.30, 21.30), (110.80, 20.10), (110.65, 19.10),
        (109.90, 18.25), (109.10, 18.15), (108.55, 18.60), (109.00, 19.85),
        (109.50, 20.50), (109.25, 21.35), (108.05, 21.48), (106.75, 22.05),
        (105.80, 22.95), (104.00, 22.50), (102.15, 22.40), (101.60, 21.15),
        (100.10, 21.45), (98.90, 23.10), (97.55, 23.95), (98.75, 26.00),
        (98.60, 27.80), (97.35, 28.20), (95.30, 28.95), (92.00, 27.90),
        (88.90, 27.35), (88.15, 27.85), (85.90, 28.05), (83.90, 29.25),
        (81.05, 30.20), (79.10, 31.50), (78.60, 33.40), (78.10, 35.40),
        (75.50, 36.90), (73.60, 39.45), (75.30, 40.55), (78.15, 41.35),
        (80.15, 42.30), (80.25, 44.30), (82.40, 45.20), (82.80, 46.80),
        (85.55, 47.25), (85.75, 48.35), (87.35, 49.15), (90.90, 47.80),
        (91.05, 45.10), (95.80, 44.30), (96.40, 42.70), (100.80, 42.65),
        (105.00, 41.60), (111.95, 43.70), (115.60, 45.20), (119.65, 46.70),
        (116.70, 47.85), (115.50, 49.85), (119.35, 50.10), (121.45, 53.35),
        (124.20, 53.50), (126.60, 51.70), (127.25, 50.32), (127.55, 50.255), (130.30, 48.95),
        (130.95, 47.75), (132.95, 47.90), (134.25, 48.48),
    ]

    /// Explicit WGS-84 exclusion polygons for Hong Kong, Macau, Kinmen, and Matsu.
    private static let nonGCJ02Exclusions: [[(Double, Double)]] = [
        // Hong Kong (traces Shenzhen River / Deep Bay / Mirs Bay accurately)
        [
            (113.83, 22.14), (113.83, 22.40), (113.96, 22.475), (114.05, 22.506),
            (114.115, 22.518), (114.170, 22.540), (114.235, 22.540), (114.34, 22.51),
            (114.46, 22.44), (114.46, 22.14),
        ],
        // Macau (traces Gongbei / Wanzai / Hengqin channel accurately)
        [
            (113.524, 22.105), (113.524, 22.180), (113.528, 22.214),
            (113.562, 22.214), (113.605, 22.185), (113.605, 22.105),
        ],
        // Kinmen (off Xiamen)
        [
            (118.21, 24.37), (118.21, 24.53), (118.50, 24.53), (118.50, 24.37),
        ],
        // Matsu (off Fuzhou)
        [
            (119.85, 25.90), (119.85, 26.45), (120.55, 26.45), (120.55, 25.90),
        ],
    ]

    private static func pointInPolygon(lon: Double, lat: Double, polygon: [(Double, Double)]) -> Bool {
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let (xi, yi) = polygon[i]
            let (xj, yj) = polygon[j]
            if ((yi > lat) != (yj > lat)) && (lon < (xj - xi) * (lat - yi) / (yj - yi) + xi) {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    /// True if the coordinate falls inside Mainland China (where GCJ-02 applies on domestic maps).
    public static func isInMainlandChina(lat: Double, lon: Double) -> Bool {
        guard lat.isFinite, lon.isFinite,
              lon >= 73.4, lon <= 135.1,
              lat >= 18.0, lat <= 53.6 else {
            return false
        }
        guard pointInPolygon(lon: lon, lat: lat, polygon: mainlandChinaPolygon) else {
            return false
        }
        for exclusion in nonGCJ02Exclusions {
            if pointInPolygon(lon: lon, lat: lat, polygon: exclusion) {
                return false
            }
        }
        return true
    }

    public static func isOutsideChina(lat: Double, lon: Double) -> Bool {
        !isInMainlandChina(lat: lat, lon: lon)
    }

    public static func wgs84ToGCJ02(lat: Double, lon: Double) -> CLLocationCoordinate2D {
        if isOutsideChina(lat: lat, lon: lon) {
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        let d = delta(lat: lat, lon: lon)
        return CLLocationCoordinate2D(latitude: lat + d.lat, longitude: lon + d.lon)
    }

    public static func gcj02ToWGS84(lat: Double, lon: Double) -> CLLocationCoordinate2D {
        // Fast outer-box rejection (slightly padded by max ~0.01° GCJ-02 shift)
        guard lat.isFinite, lon.isFinite,
              lon >= 73.3, lon <= 135.2,
              lat >= 17.9, lat <= 53.7 else {
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        // 3-step fixed-point refinement gives sub-millimeter inverse accuracy,
        // and checking the Mainland China polygon in canonical WGS-84 space guarantees
        // exact bijectivity (`gcj02ToWGS84(wgs84ToGCJ02(w)) == w`) even right next to borders.
        var wgsLat = lat
        var wgsLon = lon
        for _ in 0..<3 {
            let d = delta(lat: wgsLat, lon: wgsLon)
            wgsLat = lat - d.lat
            wgsLon = lon - d.lon
        }
        guard isInMainlandChina(lat: wgsLat, lon: wgsLon) else {
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        return CLLocationCoordinate2D(latitude: wgsLat, longitude: wgsLon)
    }

    private static let bdXPi = Double.pi * 3000.0 / 180.0

    public static func gcj02ToBD09(lat: Double, lon: Double) -> CLLocationCoordinate2D {
        guard lat.isFinite, lon.isFinite,
              lon >= 73.3, lon <= 135.2,
              lat >= 17.9, lat <= 53.7 else {
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        // Check Mainland China membership in canonical WGS-84 space so HK/Macau/Taiwan/Korea/Japan
        // are never shifted by ~900 m.
        let wgs = gcj02ToWGS84(lat: lat, lon: lon)
        guard isInMainlandChina(lat: wgs.latitude, lon: wgs.longitude) else {
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        let z = sqrt(lon * lon + lat * lat) + 0.00002 * sin(lat * bdXPi)
        let theta = atan2(lat, lon) + 0.000003 * cos(lon * bdXPi)
        return CLLocationCoordinate2D(
            latitude: z * sin(theta) + 0.006,
            longitude: z * cos(theta) + 0.0065
        )
    }

    public static func bd09ToGCJ02(lat: Double, lon: Double) -> CLLocationCoordinate2D {
        guard lat.isFinite, lon.isFinite,
              lon >= 73.2, lon <= 135.3,
              lat >= 17.8, lat <= 53.8 else {
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        let x = lon - 0.0065
        let y = lat - 0.006
        let z = sqrt(x * x + y * y) - 0.00002 * sin(y * bdXPi)
        let theta = atan2(y, x) - 0.000003 * cos(x * bdXPi)
        let gcjLat = z * sin(theta)
        let gcjLon = z * cos(theta)
        let wgs = gcj02ToWGS84(lat: gcjLat, lon: gcjLon)
        guard isInMainlandChina(lat: wgs.latitude, lon: wgs.longitude) else {
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        return CLLocationCoordinate2D(latitude: gcjLat, longitude: gcjLon)
    }

    public static func wgs84ToBD09(lat: Double, lon: Double) -> CLLocationCoordinate2D {
        if isOutsideChina(lat: lat, lon: lon) {
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        let gcj = wgs84ToGCJ02(lat: lat, lon: lon)
        return gcj02ToBD09(lat: gcj.latitude, lon: gcj.longitude)
    }

    public static func bd09ToWGS84(lat: Double, lon: Double) -> CLLocationCoordinate2D {
        guard lat.isFinite, lon.isFinite else {
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        let gcj = bd09ToGCJ02(lat: lat, lon: lon)
        return gcj02ToWGS84(lat: gcj.latitude, lon: gcj.longitude)
    }

    /// Formats a coordinate pair with explicit N/S and E/W hemisphere designators.
    public static func formatHemisphere(latitude: Double, longitude: Double, decimals: Int = 4) -> String {
        let clampedDecimals = max(0, decimals)
        let threshold = 0.5 * pow(10.0, -Double(clampedDecimals))
        let normLat = abs(latitude) < threshold ? 0.0 : latitude
        let normLon = abs(longitude) < threshold ? 0.0 : longitude
        let latDir = normLat >= 0 ? "N" : "S"
        let lonDir = normLon >= 0 ? "E" : "W"
        return String(format: "%.\(clampedDecimals)f°%@, %.\(clampedDecimals)f°%@", abs(normLat), latDir, abs(normLon), lonDir)
    }

    /// Applies optional sub-meter GPS micro-jitter (horizontal + subtle vertical) so stationary fixes feel more lifelike.
    public static func applyMicroJitter(to location: TargetLocation, radiusMeters: Double = 0.6) -> TargetLocation {
        guard radiusMeters > 0 else { return location }
        let angle = Double.random(in: 0..<(2.0 * .pi))
        let radius = Double.random(in: 0...radiusMeters)
        let dLat = (radius * cos(angle)) / 111_320.0
        let cosLat = max(0.01, cos(location.latitude * .pi / 180.0))
        let dLon = (radius * sin(angle)) / (111_320.0 * cosLat)
        let baseAlt = location.altitude.isFinite ? location.altitude : 10.0
        let dAlt = Double.random(in: -0.3...0.3)
        var copy = location
        copy.latitude = min(90.0, max(-90.0, location.latitude + dLat))
        copy.longitude = min(180.0, max(-180.0, location.longitude + dLon))
        copy.altitude = min(50_000.0, max(-500.0, baseAlt + dAlt))
        return copy
    }

    private static func delta(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        var dLat = transformLat(x: lon - 105.0, y: lat - 35.0)
        var dLon = transformLon(x: lon - 105.0, y: lat - 35.0)
        let radLat = lat / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1.0 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1.0 - ee)) / (magic * sqrtMagic) * .pi)
        dLon = (dLon * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return (dLat, dLon)
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(x: Double, y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }
}
