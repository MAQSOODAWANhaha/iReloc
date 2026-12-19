import Foundation
import GeoKit

/// Shared elevation resolution and route elevation profile enrichment client.
public enum ElevationService {
    private static let maxResponseBytes = 262_144

    /// Resolves ground elevation (meters) for a single WGS-84 coordinate using Open-Meteo with OpenTopoData fallback.
    public static func fetchSingleElevation(latitude: Double, longitude: Double) async -> Double? {
        guard latitude.isFinite, longitude.isFinite else { return nil }
        if let alt = await fetchSingleWithOpenMeteo(latitude: latitude, longitude: longitude) {
            return alt
        }
        guard !Task.isCancelled else { return nil }
        return await fetchSingleWithOpenTopoData(latitude: latitude, longitude: longitude)
    }

    /// Samples up to 16 evenly spaced points along a route using Open-Meteo's batch elevation API
    /// and linearly interpolates altitudes across all polyline vertices.
    public static func enrichElevationProfile(for points: [RoutePoint]) async -> [RoutePoint] {
        guard points.count >= 2 else { return points }
        let sampleCount = min(16, points.count)
        var sampleIndices: [Int] = []
        sampleIndices.reserveCapacity(sampleCount)
        if sampleCount == points.count {
            sampleIndices = Array(0..<points.count)
        } else {
            for i in 0..<sampleCount {
                let idx = Int((Double(i) * Double(points.count - 1) / Double(sampleCount - 1)).rounded())
                if sampleIndices.last != idx {
                    sampleIndices.append(idx)
                }
            }
        }

        let lats = sampleIndices.map { String(format: "%.5f", points[$0].latitude) }.joined(separator: ",")
        let lons = sampleIndices.map { String(format: "%.5f", points[$0].longitude) }.joined(separator: ",")
        guard let url = URL(string: "https://api.open-meteo.com/v1/elevation?latitude=\(lats)&longitude=\(lons)") else {
            return points
        }

        do {
            let data = try await fetchCappedJSONData(url: url, timeout: 3.0)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let values = json["elevation"] as? [NSNumber],
                  values.count == sampleIndices.count else {
                return points
            }

            let sampleAlts = values.map { min(50_000.0, max(-500.0, $0.doubleValue)) }
            guard sampleAlts.allSatisfy(\.isFinite) else { return points }

            var updated = points
            for seg in 0..<(sampleIndices.count - 1) {
                let i0 = sampleIndices[seg]
                let i1 = sampleIndices[seg + 1]
                let a0 = sampleAlts[seg]
                let a1 = sampleAlts[seg + 1]
                let span = Double(max(1, i1 - i0))
                for idx in i0...i1 {
                    let t = Double(idx - i0) / span
                    updated[idx].altitude = ((a0 + (a1 - a0) * t) * 10.0).rounded() / 10.0
                }
            }
            return updated
        } catch {
            return points
        }
    }

    private static func fetchSingleWithOpenMeteo(latitude: Double, longitude: Double) async -> Double? {
        let latStr = String(format: "%.6f", latitude)
        let lonStr = String(format: "%.6f", longitude)
        guard let url = URL(string: "https://api.open-meteo.com/v1/elevation?latitude=\(latStr)&longitude=\(lonStr)") else {
            return nil
        }
        do {
            let data = try await fetchCappedJSONData(url: url, timeout: 3.0)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let values = json["elevation"] as? [NSNumber],
                  let first = values.first else {
                return nil
            }
            let alt = first.doubleValue
            return alt.isFinite ? min(50_000.0, max(-500.0, alt)) : nil
        } catch {
            return nil
        }
    }

    private static func fetchSingleWithOpenTopoData(latitude: Double, longitude: Double) async -> Double? {
        let latStr = String(format: "%.6f", latitude)
        let lonStr = String(format: "%.6f", longitude)
        guard let url = URL(string: "https://api.opentopodata.org/v1/aster30m?locations=\(latStr),\(lonStr)") else {
            return nil
        }
        do {
            let data = try await fetchCappedJSONData(url: url, timeout: 3.0)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]],
                  let first = results.first,
                  let elev = first["elevation"] as? NSNumber else {
                return nil
            }
            let alt = elev.doubleValue
            return alt.isFinite ? min(50_000.0, max(-500.0, alt)) : nil
        } catch {
            return nil
        }
    }

    private static func fetchCappedJSONData(url: URL, timeout: TimeInterval) async throws -> Data {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue(SearchHTTPConfig.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              data.count <= maxResponseBytes else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
