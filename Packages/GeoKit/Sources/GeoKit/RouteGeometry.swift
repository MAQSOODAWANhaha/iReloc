import CoreLocation
import Foundation

// MARK: - Geodesic & Formatting Helpers

public enum RouteGeometry {
    private static let earthRadiusMeters = 6_371_000.0
    public static let mpsToKnots = 1.9438444924406

    public static func distanceMeters(from a: RoutePoint, to b: RoutePoint) -> Double {
        distanceMeters(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
    }

    public static func distanceMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let rLat1 = lat1 * .pi / 180.0
        let rLat2 = lat2 * .pi / 180.0
        let dLat = (lat2 - lat1) * .pi / 180.0
        let dLon = (lon2 - lon1) * .pi / 180.0
        let sinHalfLat = sin(dLat * 0.5)
        let sinHalfLon = sin(dLon * 0.5)
        let h = sinHalfLat * sinHalfLat + cos(rLat1) * cos(rLat2) * sinHalfLon * sinHalfLon
        return 2.0 * earthRadiusMeters * asin(min(1.0, sqrt(max(0.0, h))))
    }

    /// Initial forward true bearing in degrees [0, 360).
    public static func bearingDegrees(from a: RoutePoint, to b: RoutePoint) -> Double {
        let lat1 = a.latitude * .pi / 180.0
        let lat2 = b.latitude * .pi / 180.0
        let dLon = (b.longitude - a.longitude) * .pi / 180.0
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let deg = atan2(y, x) * 180.0 / .pi
        return (deg + 360.0).truncatingRemainder(dividingBy: 360.0)
    }

    /// Minimal angular deflection between two bearings in degrees [0, 180].
    public static func turnAngleDegrees(from b1: Double, to b2: Double) -> Double {
        let diff = abs(b2 - b1).truncatingRemainder(dividingBy: 360.0)
        return diff > 180.0 ? 360.0 - diff : diff
    }

    /// Offsets a WGS-84 coordinate by `meters` along `bearingDegrees`.
    public static func offset(
        latitude: Double,
        longitude: Double,
        meters: Double,
        bearingDegrees: Double
    ) -> (latitude: Double, longitude: Double) {
        guard abs(meters) > 1e-6 else { return (latitude, longitude) }
        let rad = bearingDegrees * .pi / 180.0
        let dNorth = meters * cos(rad)
        let dEast = meters * sin(rad)
        let dLat = dNorth / 111_320.0
        let cosLat = max(0.01, cos(latitude * .pi / 180.0))
        let dLon = dEast / (111_320.0 * cosLat)
        var wrappedLon = longitude + dLon
        if wrappedLon > 180.0 || wrappedLon < -180.0 {
            wrappedLon = ((wrappedLon + 180.0).truncatingRemainder(dividingBy: 360.0) + 360.0)
                .truncatingRemainder(dividingBy: 360.0) - 180.0
        }
        return (
            min(90.0, max(-90.0, latitude + dLat)),
            wrappedLon
        )
    }

    public static func totalDistance(of points: [RoutePoint]) -> Double {
        guard points.count >= 2 else { return 0 }
        var total = 0.0
        for i in 0..<(points.count - 1) {
            total += distanceMeters(from: points[i], to: points[i + 1])
        }
        return total
    }

    /// Samples an interpolated point along `points` at normalized progress `t` in `[0, 1]`.
    public static func samplePoint(along points: [RoutePoint], atProgress t: Double) -> RoutePoint? {
        guard let first = points.first else { return nil }
        guard points.count >= 2 else { return first }
        let clamped = min(1.0, max(0.0, t))
        if clamped <= 0.0 { return first }
        if clamped >= 1.0 { return points.last }

        let total = totalDistance(of: points)
        guard total > 1e-6 else { return first }
        let targetDist = total * clamped
        var accum = 0.0
        for i in 0..<(points.count - 1) {
            let a = points[i]
            let b = points[i + 1]
            let seg = distanceMeters(from: a, to: b)
            if accum + seg >= targetDist {
                let frac = seg > 1e-6 ? min(1.0, max(0.0, (targetDist - accum) / seg)) : 0.0
                return RoutePoint(
                    latitude: a.latitude + (b.latitude - a.latitude) * frac,
                    longitude: a.longitude + (b.longitude - a.longitude) * frac,
                    altitude: a.altitude + (b.altitude - a.altitude) * frac
                )
            }
            accum += seg
        }
        return points.last
    }

    public static func sampleBearing(along points: [RoutePoint], atProgress t: Double) -> Double? {
        guard points.count >= 2 else { return nil }
        let clamped = min(1.0, max(0.0, t))
        let total = totalDistance(of: points)
        guard total > 1e-6 else { return nil }
        let targetDist = total * clamped
        var accum = 0.0
        for i in 0..<(points.count - 1) {
            let a = points[i]
            let b = points[i + 1]
            let seg = distanceMeters(from: a, to: b)
            if seg > 1e-6 && (accum + seg >= targetDist || i == points.count - 2) {
                return bearingDegrees(from: a, to: b)
            }
            accum += seg
        }
        return bearingDegrees(from: points[points.count - 2], to: points[points.count - 1])
    }

    /// Formats a true compass bearing `[0, 360)` as cardinal + degrees, e.g. `"NE 045°"`.
    public static func formatHeading(_ degrees: Double) -> String {
        guard degrees.isFinite else { return "N 000°" }
        let norm = ((degrees.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let rounded = Int(norm.rounded()) % 360
        let dirs = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let idx = Int(((Double(rounded) + 22.5) / 45.0).truncatingRemainder(dividingBy: 8.0))
        return String(format: "%@ %03d°", dirs[max(0, min(7, idx))], rounded)
    }

    public static func formatDistance(_ meters: Double) -> String {
        guard meters.isFinite else { return "0 m" }
        if meters < 1000 {
            return String(format: "%.0f m", max(0, meters))
        }
        return String(format: "%.2f km", meters / 1000.0)
    }

    public static func formatSpeedKmh(_ mps: Double) -> String {
        String(format: "%.1f km/h", max(0, mps) * 3.6)
    }

    public static func formatPaceSeconds(_ secondsPerKm: Int) -> String {
        let clamped = max(1, secondsPerKm)
        let mins = clamped / 60
        let secs = clamped % 60
        return String(format: "%d'%02d\"/km", mins, secs)
    }

    public static func formatPacePerKm(_ mps: Double) -> String? {
        guard mps >= 0.25 else { return nil }
        let secondsPerKm = Int((1000.0 / mps).rounded())
        return formatPaceSeconds(secondsPerKm)
    }

    public static func formatETA(seconds: Double) -> String {
        guard seconds.isFinite && seconds > 0 else { return "--" }
        let clamped = min(seconds, Double(365 * 24 * 3600))
        let total = Int(clamped.rounded())
        let hours = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%dh %02dm", hours, mins)
        } else if mins > 0 {
            return String(format: "%dm %02ds", mins, secs)
        } else {
            return String(format: "%ds", secs)
        }
    }

    /// Geodesic Douglas-Peucker simplification (local equirectangular projection in meters).
    public static func rdp(_ points: [RoutePoint], epsilonMeters: Double) -> [RoutePoint] {
        guard points.count >= 3, epsilonMeters > 0 else { return points }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true

        var stack: [(Int, Int)] = [(0, points.count - 1)]
        while let (startIdx, endIdx) = stack.popLast() {
            guard endIdx - startIdx >= 2 else { continue }
            let a = points[startIdx]
            let b = points[endIdx]
            var maxDist = -1.0
            var splitIdx = -1
            for i in (startIdx + 1)..<endIdx {
                let d = perpendicularDistanceMeters(point: points[i], segmentStart: a, segmentEnd: b)
                if d > maxDist {
                    maxDist = d
                    splitIdx = i
                }
            }
            if maxDist > epsilonMeters, splitIdx > startIdx {
                keep[splitIdx] = true
                stack.append((startIdx, splitIdx))
                stack.append((splitIdx, endIdx))
            }
        }

        var result: [RoutePoint] = []
        result.reserveCapacity(points.count)
        for i in points.indices where keep[i] {
            result.append(points[i])
        }
        return result
    }

    public static func perpendicularDistanceMeters(
        point p: RoutePoint,
        segmentStart a: RoutePoint,
        segmentEnd b: RoutePoint
    ) -> Double {
        let refLatRad = ((a.latitude + b.latitude) * 0.5) * .pi / 180.0
        let metersPerLat = 111_320.0
        let metersPerLon = max(1.0, 111_320.0 * cos(refLatRad))

        let bx = (b.longitude - a.longitude) * metersPerLon
        let by = (b.latitude - a.latitude) * metersPerLat
        let px = (p.longitude - a.longitude) * metersPerLon
        let py = (p.latitude - a.latitude) * metersPerLat

        let lenSq = bx * bx + by * by
        if lenSq < 1e-6 {
            return hypot(px, py)
        }
        let t = min(1.0, max(0.0, (px * bx + py * by) / lenSq))
        let projX = t * bx
        let projY = t * by
        return hypot(px - projX, py - projY)
    }
}
