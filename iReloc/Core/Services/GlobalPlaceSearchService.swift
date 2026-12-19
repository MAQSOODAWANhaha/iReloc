import CoreLocation
import Foundation
import GeoKit
import MapKit

actor NominatimRateLimiter {
    static let shared = NominatimRateLimiter()
    private var nextAllowedTime: TimeInterval = 0
    private var blockedUntil: TimeInterval = 0

    func acquireSlot() async -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if now < blockedUntil {
            return false
        }
        let target = max(now, nextAllowedTime)
        nextAllowedTime = target + 1.1
        let delay = target - now
        if delay > 0.01 {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if Task.isCancelled { return false }
        }
        return ProcessInfo.processInfo.systemUptime >= blockedUntil
    }

    func recordRateLimitCooldown(seconds: TimeInterval = 60.0) {
        blockedUntil = max(blockedUntil, ProcessInfo.processInfo.systemUptime + seconds)
    }
}

/// Keyless Komoot Photon (OSM + Elasticsearch) client optimized for global prefix/fuzzy search and autocomplete.
public enum PhotonSearchClient {
    private static let cache = SearchResponseCache(maxEntries: 64, ttl: 300.0)

    public static func search(
        query: String,
        scope: PlaceSearchScope = .global,
        biasCoordinate: CLLocationCoordinate2D? = nil,
        limit: Int = 8,
        language: AppLanguage = L10n.currentLanguage
    ) async -> [PlaceSearchResult] {
        let trimmed = SearchQueryNormalizer.normalizeForGlobalSearch(query)
        guard !trimmed.isEmpty else { return [] }

        let primary = await fetch(
            normalizedQuery: trimmed,
            scope: scope,
            biasCoordinate: biasCoordinate,
            limit: limit,
            language: language
        )

        if let (_, streetQuery) = SearchQueryNormalizer.stripLeadingHouseNumber(trimmed) {
            let streetTokens = SearchQueryNormalizer.significantTokens(from: streetQuery)
            let hasStreetHit = !primary.isEmpty && primary.contains { item in
                let hay = "\(item.name) \(item.address ?? "")".lowercased()
                return streetTokens.first.map { hay.contains($0) } ?? false
            }
            if !hasStreetHit {
                let fallback = await fetch(
                    normalizedQuery: streetQuery,
                    scope: scope,
                    biasCoordinate: biasCoordinate,
                    limit: limit,
                    language: language
                )
                return primary + fallback
            }
        }
        return primary
    }

    private static func fetch(
        normalizedQuery trimmed: String,
        scope: PlaceSearchScope,
        biasCoordinate: CLLocationCoordinate2D?,
        limit: Int,
        language: AppLanguage
    ) async -> [PlaceSearchResult] {

        let clampedLimit = max(1, min(12, limit))
        // Komoot Photon only supports default/en/de/fr and rejects zh/ja/ko/ar with HTTP 400.
        let langParam = language.resolvedCode == "en" ? "en" : "default"
        let biasKey: String = {
            guard scope == .nearby,
                  let biasCoordinate,
                  biasCoordinate.latitude.isFinite,
                  biasCoordinate.longitude.isFinite else {
                return "global"
            }
            return String(format: "%.2f,%.2f", biasCoordinate.latitude, biasCoordinate.longitude)
        }()
        let cacheKey = "\(scope.rawValue)|\(langParam)|\(clampedLimit)|\(biasKey)|\(trimmed.lowercased())"
        if let cached = await cache.get(cacheKey) {
            return cached
        }

        var comps = URLComponents(string: "https://photon.komoot.io/api")
        var items: [URLQueryItem] = [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "limit", value: "\(clampedLimit)"),
            URLQueryItem(name: "lang", value: langParam),
        ]
        if scope == .nearby,
           let biasCoordinate,
           biasCoordinate.latitude.isFinite,
           biasCoordinate.longitude.isFinite,
           (-90.0...90.0).contains(biasCoordinate.latitude),
           (-180.0...180.0).contains(biasCoordinate.longitude) {
            items.append(URLQueryItem(name: "lat", value: String(format: "%.5f", biasCoordinate.latitude)))
            items.append(URLQueryItem(name: "lon", value: String(format: "%.5f", biasCoordinate.longitude)))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { return [] }

        var req = URLRequest(url: url)
        req.timeoutInterval = 6.0
        req.setValue(SearchHTTPConfig.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled,
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  data.count <= 1_048_576 else {
                return []
            }
            let parsed = parseResponse(data: data)
            if !parsed.isEmpty {
                await cache.set(cacheKey, results: parsed)
            }
            return parsed
        } catch {
            return []
        }
    }

    public static func parseResponse(data: Data) -> [PlaceSearchResult] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let features = root["features"] as? [[String: Any]] else {
            return []
        }
        var results: [PlaceSearchResult] = []
        results.reserveCapacity(features.count)
        for (idx, feature) in features.enumerated() {
            guard let geometry = feature["geometry"] as? [String: Any],
                  let coords = geometry["coordinates"] as? [Any],
                  coords.count >= 2,
                  let lon = (coords[0] as? NSNumber)?.doubleValue,
                  let lat = (coords[1] as? NSNumber)?.doubleValue,
                  lat.isFinite, lon.isFinite,
                  (-90.0...90.0).contains(lat),
                  (-180.0...180.0).contains(lon) else {
                continue
            }

            let props = feature["properties"] as? [String: Any] ?? [:]
            let cleanString: (String) -> String? = { key in
                guard let raw = props[key] as? String else { return nil }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }

            let name = cleanString("name")
            let street = cleanString("street")
            let houseNumber = cleanString("housenumber")
            let isoCountry = cleanString("countrycode")?.uppercased()
            let houseFirstCountries: Set<String> = ["GB", "US", "CA", "AU", "NZ", "IE", "FR", "SG", "HK"]
            let streetLine: String? = {
                switch (street, houseNumber) {
                case let (s?, h?):
                    return (isoCountry.map { houseFirstCountries.contains($0) } ?? false) ? "\(h) \(s)" : "\(s) \(h)"
                case let (s?, nil):
                    return s
                default:
                    return nil
                }
            }()
            let district = cleanString("district") ?? cleanString("locality")
            let city = cleanString("city") ?? cleanString("town") ?? cleanString("village") ?? cleanString("county")
            let state = cleanString("state")
            let postcode = cleanString("postcode")
            let country = cleanString("country")

            let primaryName = name ?? streetLine ?? city ?? state ?? country ?? String(format: "%.5f, %.5f", lat, lon)
            var addressParts: [String] = []
            for part in [streetLine, district, city, state, postcode, country] {
                if let part, !addressParts.contains(part), part != primaryName {
                    addressParts.append(part)
                }
            }
            let address = addressParts.isEmpty ? nil : addressParts.joined(separator: ", ")
            let osmType = cleanString("osm_type") ?? "N"
            let osmID = (props["osm_id"] as? NSNumber)?.stringValue ?? "\(idx)"

            results.append(PlaceSearchResult(
                id: "photon-\(osmType)-\(osmID)-\(idx)",
                name: primaryName,
                address: address,
                latitude: lat,
                longitude: lon,
                isoCountryCode: isoCountry,
                isPureWGS84: true,
                isOSMResult: true,
                source: .photon
            ))
        }
        return results
    }
}

/// Keyless OpenStreetMap Nominatim forward search used on explicit search submission
/// (rate-limited & cached per OSM Nominatim usage policy).
public enum NominatimSearchClient {
    private static let cache = SearchResponseCache(maxEntries: 64, ttl: 600.0)
    private static let rateLimiter = NominatimRateLimiter.shared

    public static func search(
        query: String,
        scope: PlaceSearchScope = .global,
        region: MKCoordinateRegion? = nil,
        limit: Int = 8,
        language: AppLanguage = L10n.currentLanguage
    ) async -> [PlaceSearchResult] {
        let trimmed = SearchQueryNormalizer.normalizeForGlobalSearch(query)
        guard !trimmed.isEmpty else { return [] }

        let primary = await fetch(
            normalizedQuery: trimmed,
            scope: scope,
            region: region,
            limit: limit,
            language: language
        )
        if !primary.isEmpty {
            return primary
        }
        if let (_, streetQuery) = SearchQueryNormalizer.stripLeadingHouseNumber(trimmed) {
            return await fetch(
                normalizedQuery: streetQuery,
                scope: scope,
                region: region,
                limit: limit,
                language: language
            )
        }
        return []
    }

    private static func fetch(
        normalizedQuery trimmed: String,
        scope: PlaceSearchScope,
        region: MKCoordinateRegion?,
        limit: Int,
        language: AppLanguage
    ) async -> [PlaceSearchResult] {

        let clampedLimit = max(1, min(10, limit))
        let acceptLang = L10n.resources(for: language).nominatimAcceptLanguage
        let regionKey: String = {
            guard scope == .nearby, let region,
                  region.center.latitude.isFinite,
                  region.center.longitude.isFinite else {
                return "global"
            }
            return String(format: "%.2f,%.2f", region.center.latitude, region.center.longitude)
        }()
        let cacheKey = "\(scope.rawValue)|\(acceptLang)|\(clampedLimit)|\(regionKey)|\(trimmed.lowercased())"
        if let cached = await cache.get(cacheKey) {
            return cached
        }

        guard await rateLimiter.acquireSlot() else {
            return []
        }

        var comps = URLComponents(string: "https://nominatim.openstreetmap.org/search")
        var items: [URLQueryItem] = [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "format", value: "jsonv2"),
            URLQueryItem(name: "addressdetails", value: "1"),
            URLQueryItem(name: "limit", value: "\(clampedLimit)"),
            URLQueryItem(name: "accept-language", value: acceptLang),
        ]
        if scope == .nearby,
           let region,
           region.center.latitude.isFinite,
           region.center.longitude.isFinite,
           region.span.latitudeDelta > 0,
           region.span.longitudeDelta > 0 {
            let clampedCenterLat = min(84.9, max(-84.9, region.center.latitude))
            let halfLat = min(15.0, max(0.05, region.span.latitudeDelta * 1.5))
            let halfLon = min(20.0, max(0.05, region.span.longitudeDelta * 1.5))
            let left = max(-180.0, region.center.longitude - halfLon)
            let right = min(180.0, region.center.longitude + halfLon)
            let top = min(85.0, clampedCenterLat + halfLat)
            let bottom = max(-85.0, clampedCenterLat - halfLat)
            if left < right && bottom < top {
                items.append(URLQueryItem(
                    name: "viewbox",
                    value: String(format: "%.5f,%.5f,%.5f,%.5f", left, top, right, bottom)
                ))
            }
        }
        comps?.queryItems = items
        guard let url = comps?.url else { return [] }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8.0
        req.setValue(SearchHTTPConfig.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled,
                  let http = response as? HTTPURLResponse else {
                return []
            }
            if http.statusCode == 429 || http.statusCode == 403 {
                await rateLimiter.recordRateLimitCooldown(seconds: 60.0)
                return []
            }
            guard (200...299).contains(http.statusCode), data.count <= 1_048_576 else {
                return []
            }
            let parsed = parseResponse(data: data)
            if !parsed.isEmpty {
                await cache.set(cacheKey, results: parsed)
            }
            return parsed
        } catch {
            return []
        }
    }

    public static func parseResponse(data: Data) -> [PlaceSearchResult] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        var results: [PlaceSearchResult] = []
        results.reserveCapacity(array.count)
        for (idx, item) in array.enumerated() {
            guard let latStr = item["lat"] as? String,
                  let lonStr = item["lon"] as? String,
                  let lat = Double(latStr),
                  let lon = Double(lonStr),
                  lat.isFinite, lon.isFinite,
                  (-90.0...90.0).contains(lat),
                  (-180.0...180.0).contains(lon) else {
                continue
            }
            let cleanVariant: (String) -> String? = { segment in
                segment.split(separator: ";")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first(where: { !$0.isEmpty })
            }
            let rawName = (item["name"] as? String).flatMap(cleanVariant)
            let displayName = (item["display_name"] as? String).map { raw in
                raw.split(separator: ",")
                    .compactMap { cleanVariant(String($0)) }
                    .joined(separator: ", ")
            }
            let addrDict = item["address"] as? [String: Any]
            let isoCountry = (addrDict?["country_code"] as? String)?.uppercased()

            let primaryName: String
            if let rawName, !rawName.isEmpty {
                primaryName = rawName
            } else if let displayName,
                      let firstNonEmpty = displayName
                          .split(separator: ",")
                          .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                          .first(where: { !$0.isEmpty }) {
                primaryName = firstNonEmpty
            } else {
                primaryName = String(format: "%.5f, %.5f", lat, lon)
            }

            let placeID = (item["place_id"] as? NSNumber)?.stringValue ?? "\(idx)"
            results.append(PlaceSearchResult(
                id: "osm-\(placeID)-\(idx)",
                name: primaryName,
                address: displayName,
                latitude: lat,
                longitude: lon,
                isoCountryCode: isoCountry,
                isPureWGS84: true,
                isOSMResult: true,
                source: .nominatim
            ))
        }
        return results
    }
}

/// Coordinates concurrent global/nearby search across Apple `MKLocalSearch`, Komoot Photon, and OSM Nominatim,
/// merging & deduplicating results in canonical WGS-84 space so domestic Apple/AutoNavi hits never mask overseas POIs.
public enum GlobalPlaceSearchService {
    public static func search(
        query: String,
        scope: PlaceSearchScope,
        appleRegion: MKCoordinateRegion,
        wgsRegion: MKCoordinateRegion,
        limit: Int = 12,
        language: AppLanguage = L10n.currentLanguage
    ) async -> (results: [PlaceSearchResult], primaryError: Error?) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], nil) }
        let normalizedQuery = SearchQueryNormalizer.normalizeForGlobalSearch(trimmed)
        let effectiveQuery = normalizedQuery.isEmpty ? trimmed : normalizedQuery

        let effectiveAppleRegion = scope == .global ? MKCoordinateRegion(MKMapRect.world) : appleRegion
        let biasCoord: CLLocationCoordinate2D? = (scope == .nearby && wgsRegion.center.latitude.isFinite && wgsRegion.center.longitude.isFinite)
            ? wgsRegion.center
            : nil

        async let appleOutcome = searchApple(query: effectiveQuery, region: effectiveAppleRegion, language: language)
        async let geocoderResults = geocodeAddress(effectiveQuery)
        async let photonResults = PhotonSearchClient.search(
            query: effectiveQuery,
            scope: scope,
            biasCoordinate: biasCoord,
            limit: 8,
            language: language
        )
        async let nominatimResults = NominatimSearchClient.search(
            query: effectiveQuery,
            scope: scope,
            region: scope == .nearby ? wgsRegion : nil,
            limit: 8,
            language: language
        )

        let (appleResults, appleError) = await appleOutcome
        let geocoded = await geocoderResults
        let photon = await photonResults
        let nominatim = await nominatimResults

        var interleaved: [PlaceSearchResult] = []
        if scope == .global {
            let maxRounds = max(
                max(appleResults.count, geocoded.count),
                max(photon.count, nominatim.count)
            )
            for idx in 0..<maxRounds {
                if idx < appleResults.count { interleaved.append(appleResults[idx]) }
                if idx < geocoded.count { interleaved.append(geocoded[idx]) }
                if idx < photon.count { interleaved.append(photon[idx]) }
                if idx < nominatim.count { interleaved.append(nominatim[idx]) }
            }
        } else {
            interleaved.append(contentsOf: appleResults)
            interleaved.append(contentsOf: geocoded)
            interleaved.append(contentsOf: photon)
            interleaved.append(contentsOf: nominatim)
        }

        let merged = deduplicateAndRank(
            interleaved,
            query: effectiveQuery,
            scope: scope,
            limit: limit
        )
        return (merged, merged.isEmpty ? appleError : nil)
    }

    public static func geocodeAddress(_ query: String) async -> [PlaceSearchResult] {
        let normalized = SearchQueryNormalizer.normalizeForGlobalSearch(query)
        let effective = normalized.isEmpty ? query.trimmingCharacters(in: .whitespacesAndNewlines) : normalized
        guard !effective.isEmpty else { return [] }
        let primary = await geocodeWithApple(query: effective)
        if !primary.isEmpty {
            return primary
        }
        if let (_, streetQuery) = SearchQueryNormalizer.stripLeadingHouseNumber(effective) {
            return await geocodeWithApple(query: streetQuery)
        }
        return []
    }

    private static func geocodeWithApple(query: String) async -> [PlaceSearchResult] {
        guard !Task.isCancelled else { return [] }
        let geocoder = CLGeocoder()
        return await withTaskCancellationHandler {
            do {
                let placemarks = try await geocoder.geocodeAddressString(query)
                guard !Task.isCancelled, !placemarks.isEmpty else { return [] }
                return placemarks.enumerated().compactMap { idx, pm in
                    guard let loc = pm.location else { return nil }
                    let coord = loc.coordinate
                    guard coord.latitude.isFinite, coord.longitude.isFinite else { return nil }
                    let street = [pm.subThoroughfare, pm.thoroughfare]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    let nameCandidate = pm.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let primaryName = (nameCandidate?.isEmpty == false ? nameCandidate : nil)
                        ?? (!street.isEmpty ? street : nil)
                        ?? pm.locality
                        ?? String(format: "%.5f, %.5f", coord.latitude, coord.longitude)
                    let addrParts = [
                        !street.isEmpty && street != primaryName ? street : nil,
                        pm.locality,
                        pm.administrativeArea,
                        pm.postalCode,
                        pm.country,
                    ]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    let addr = addrParts.isEmpty ? nil : addrParts.joined(separator: ", ")
                    return PlaceSearchResult(
                        id: "clg-\(idx)-\(coord.latitude)-\(coord.longitude)",
                        name: primaryName,
                        address: addr,
                        latitude: coord.latitude,
                        longitude: coord.longitude,
                        isoCountryCode: pm.isoCountryCode,
                        isPureWGS84: false,
                        isOSMResult: false,
                        source: .apple
                    )
                }
            } catch {
                return []
            }
        } onCancel: {
            geocoder.cancelGeocode()
        }
    }

    private static func searchApple(
        query: String,
        region: MKCoordinateRegion,
        language: AppLanguage
    ) async -> ([PlaceSearchResult], Error?) {
        guard !Task.isCancelled else { return ([], nil) }
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = query
        req.region = region
        let search = MKLocalSearch(request: req)
        return await withTaskCancellationHandler {
            do {
                let response = try await search.start()
                let items = response.mapItems
                let mapped = items.enumerated().map { idx, item in
                    let coord = item.placemark.coordinate
                    let title = item.name ?? L10n.resources(for: language).tr("map.unknown_place")
                    let formattedAddr: String? = {
                        if let pTitle = item.placemark.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !pTitle.isEmpty, pTitle != item.name {
                            return pTitle
                        }
                        let parts = [
                            item.placemark.administrativeArea,
                            item.placemark.locality,
                            item.placemark.subLocality,
                            item.placemark.thoroughfare,
                            item.placemark.subThoroughfare,
                        ]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        if !parts.isEmpty {
                            return parts.joined(separator: " ")
                        }
                        return String(format: "%.5f, %.5f", coord.latitude, coord.longitude)
                    }()
                    return PlaceSearchResult(
                        id: "mk-\(idx)-\(title)-\(coord.latitude)-\(coord.longitude)",
                        name: title,
                        address: formattedAddr,
                        latitude: coord.latitude,
                        longitude: coord.longitude,
                        isoCountryCode: item.placemark.isoCountryCode,
                        isPureWGS84: false,
                        isOSMResult: false,
                        source: .apple
                    )
                }
                return (mapped, nil)
            } catch {
                return ([], error)
            }
        } onCancel: {
            search.cancel()
        }
    }

    private static func canonicalWGS84(for result: PlaceSearchResult) -> CLLocationCoordinate2D {
        if !result.isPureWGS84,
           (result.isoCountryCode == nil || result.isoCountryCode?.uppercased() == "CN") {
            return CoordinateTransform.gcj02ToWGS84(lat: result.latitude, lon: result.longitude)
        }
        return result.coordinate
    }

    private static func relevanceScore(
        for result: PlaceSearchResult,
        tokens: [String],
        houseNumber: String?
    ) -> Int {
        guard !tokens.isEmpty else { return 0 }
        let haystack = "\(result.name) \(result.address ?? "")".lowercased()
        var score = 0
        for token in tokens where haystack.contains(token) {
            score += (token == houseNumber) ? 3 : 2
        }
        if let houseNumber, haystack.contains(houseNumber.lowercased()) {
            score += 2
        }
        return score
    }

    private static func deduplicateAndRank(
        _ candidates: [PlaceSearchResult],
        query: String,
        scope: PlaceSearchScope,
        limit: Int
    ) -> [PlaceSearchResult] {
        var accepted: [(result: PlaceSearchResult, wgs: CLLocationCoordinate2D, normalizedName: String, originalIndex: Int)] = []
        accepted.reserveCapacity(candidates.count)

        for item in candidates {
            guard item.latitude.isFinite, item.longitude.isFinite else { continue }
            let wgs = canonicalWGS84(for: item)
            let normName = item.name
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            let isDuplicate = accepted.contains { existing in
                let dist = RouteGeometry.distanceMeters(
                    lat1: existing.wgs.latitude,
                    lon1: existing.wgs.longitude,
                    lat2: wgs.latitude,
                    lon2: wgs.longitude
                )
                if dist > 65.0 { return false }
                if existing.normalizedName == normName { return true }
                return !normName.isEmpty && !existing.normalizedName.isEmpty
                    && (existing.normalizedName.contains(normName) || normName.contains(existing.normalizedName))
            }
            if !isDuplicate {
                accepted.append((item, wgs, normName, accepted.count))
            }
        }

        if scope == .global {
            let tokens = SearchQueryNormalizer.significantTokens(from: query)
            let houseNumber = SearchQueryNormalizer.stripLeadingHouseNumber(query)?.houseNumber
            if !tokens.isEmpty {
                accepted.sort { lhs, rhs in
                    let ls = relevanceScore(for: lhs.result, tokens: tokens, houseNumber: houseNumber)
                    let rs = relevanceScore(for: rhs.result, tokens: tokens, houseNumber: houseNumber)
                    if ls != rs { return ls > rs }
                    return lhs.originalIndex < rhs.originalIndex
                }
            }
        }
        return accepted.prefix(limit).map(\.result)
    }
}
