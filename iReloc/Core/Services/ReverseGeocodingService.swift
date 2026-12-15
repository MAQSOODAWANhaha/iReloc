import Foundation

public struct ReverseGeocodedPlace: Equatable, Sendable {
    public let title: String
    public let address: String
}

/// Shared reverse-geocoding fallback service (OSM Nominatim + BigDataCloud)
/// honoring the shared `NominatimRateLimiter`, `SearchHTTPConfig.userAgent`, and a coordinate-rounded TTL cache.
public enum ReverseGeocodingService {
    private static let cache = ReverseGeocodeCache(maxEntries: 128, ttl: 600.0)
    private static let maxResponseBytes = 1_048_576 // 1 MB

    public static func reverseGeocodeFallback(
        latitude: Double,
        longitude: Double,
        acceptLanguage: String,
        bigDataCloudLanguage: String
    ) async -> ReverseGeocodedPlace? {
        guard latitude.isFinite, longitude.isFinite else { return nil }
        let cacheKey = String(format: "%.4f,%.4f|%@", latitude, longitude, acceptLanguage)
        if let cached = await cache.get(cacheKey) {
            return cached
        }

        if let nominatim = await fetchNominatim(latitude: latitude, longitude: longitude, acceptLanguage: acceptLanguage) {
            await cache.set(cacheKey, place: nominatim)
            return nominatim
        }
        guard !Task.isCancelled else { return nil }

        if let bdc = await fetchBigDataCloud(latitude: latitude, longitude: longitude, language: bigDataCloudLanguage) {
            await cache.set(cacheKey, place: bdc)
            return bdc
        }
        return nil
    }

    private static func cleanComponent(_ raw: String?) -> String? {
        guard let raw else { return nil }
        return raw
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
    }

    private static func fetchNominatim(
        latitude: Double,
        longitude: Double,
        acceptLanguage: String
    ) async -> ReverseGeocodedPlace? {
        guard await NominatimRateLimiter.shared.acquireSlot() else {
            return nil
        }
        let latStr = String(format: "%.6f", latitude)
        let lonStr = String(format: "%.6f", longitude)
        let encodedLang = acceptLanguage.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "en"
        guard let url = URL(string: "https://nominatim.openstreetmap.org/reverse?format=jsonv2&lat=\(latStr)&lon=\(lonStr)&zoom=18&addressdetails=1&accept-language=\(encodedLang)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.5
        req.setValue(SearchHTTPConfig.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 429 || http.statusCode == 403 {
                await NominatimRateLimiter.shared.recordRateLimitCooldown()
                return nil
            }
            guard (200...299).contains(http.statusCode),
                  data.count <= maxResponseBytes,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let addrDict = json["address"] as? [String: Any] ?? [:]
            let name = cleanComponent(json["name"] as? String)
                ?? cleanComponent(addrDict["road"] as? String)
                ?? cleanComponent(addrDict["neighbourhood"] as? String)
                ?? cleanComponent(addrDict["suburb"] as? String)
                ?? cleanComponent(addrDict["city"] as? String)
                ?? cleanComponent(addrDict["town"] as? String)
                ?? cleanComponent(addrDict["county"] as? String)
                ?? cleanComponent(addrDict["state"] as? String)

            let rawDisplay = (json["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = rawDisplay.map { text in
                text.split(separator: ",")
                    .compactMap { cleanComponent(String($0)) }
                    .joined(separator: ", ")
            }
            let parts = [
                addrDict["country"] as? String,
                addrDict["state"] as? String,
                (addrDict["city"] as? String) ?? (addrDict["town"] as? String) ?? (addrDict["county"] as? String),
                (addrDict["suburb"] as? String) ?? (addrDict["neighbourhood"] as? String),
                addrDict["road"] as? String,
                addrDict["house_number"] as? String,
            ].compactMap { cleanComponent($0) }.reduce(into: [String]()) { acc, item in
                if !acc.contains(item) { acc.append(item) }
            }

            let resolvedTitle = name ?? displayName ?? String(format: "%.5f, %.5f", latitude, longitude)
            let resolvedAddress = !parts.isEmpty
                ? parts.joined(separator: " ")
                : (displayName ?? String(format: "%.5f, %.5f", latitude, longitude))
            return ReverseGeocodedPlace(title: resolvedTitle, address: resolvedAddress)
        } catch {
            return nil
        }
    }

    private static func fetchBigDataCloud(
        latitude: Double,
        longitude: Double,
        language: String
    ) async -> ReverseGeocodedPlace? {
        let latStr = String(format: "%.6f", latitude)
        let lonStr = String(format: "%.6f", longitude)
        let encodedLang = language.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "en"
        guard let url = URL(string: "https://api.bigdatacloud.net/data/reverse-geocode-client?latitude=\(latStr)&longitude=\(lonStr)&localityLanguage=\(encodedLang)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        req.setValue(SearchHTTPConfig.userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  data.count <= maxResponseBytes,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let locality = (json["locality"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let city = (json["city"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let principalSub = (json["principalSubdivision"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let country = (json["countryName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

            let parts = [country, principalSub, city, locality]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .reduce(into: [String]()) { acc, item in
                    if !acc.contains(item) { acc.append(item) }
                }
            guard !parts.isEmpty else { return nil }
            let title = [locality, city, principalSub, country]
                .compactMap { $0 }
                .first(where: { !$0.isEmpty }) ?? parts.last!
            return ReverseGeocodedPlace(title: title, address: parts.joined(separator: " "))
        } catch {
            return nil
        }
    }
}

private actor ReverseGeocodeCache {
    private struct Entry {
        let place: ReverseGeocodedPlace
        let storedAt: TimeInterval
    }

    private var entries: [String: Entry] = [:]
    private var lruKeys: [String] = []
    private let maxEntries: Int
    private let ttl: TimeInterval

    init(maxEntries: Int, ttl: TimeInterval) {
        self.maxEntries = maxEntries
        self.ttl = ttl
    }

    func get(_ key: String) -> ReverseGeocodedPlace? {
        guard let entry = entries[key] else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if now - entry.storedAt > ttl {
            entries.removeValue(forKey: key)
            lruKeys.removeAll { $0 == key }
            return nil
        }
        lruKeys.removeAll { $0 == key }
        lruKeys.append(key)
        return entry.place
    }

    func set(_ key: String, place: ReverseGeocodedPlace) {
        let now = ProcessInfo.processInfo.systemUptime
        entries[key] = Entry(place: place, storedAt: now)
        lruKeys.removeAll { $0 == key }
        lruKeys.append(key)
        while lruKeys.count > maxEntries {
            let evicted = lruKeys.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }
}
