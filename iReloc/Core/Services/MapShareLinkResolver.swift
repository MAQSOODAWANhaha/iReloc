import CoreLocation
import Foundation
import GeoKit

public enum MapLinkResolution: Sendable {
    case place(PlaceSearchResult)
    case fallbackQuery(String)
}

/// Parses and resolves shared map URLs (Google Maps `maps.app.goo.gl`, Apple Maps, OpenStreetMap, Amap, Baidu, `geo:`)
/// with strict host-allowlisted SSRF guards and canonical WGS-84 coordinate normalization.
public enum MapShareLinkResolver {
    private static let allowedExactHosts: Set<String> = [
        "maps.app.goo.gl",
        "goo.gl",
        "consent.google.com",
        "maps.google.com",
        "google.com",
        "www.google.com",
        "maps.apple.com",
        "maps.apple",
        "openstreetmap.org",
        "www.openstreetmap.org",
        "osm.org",
        "surl.amap.com",
        "amap.com",
        "www.amap.com",
        "uri.amap.com",
        "ditu.amap.com",
        "j.map.baidu.com",
        "map.baidu.com",
        "api.map.baidu.com",
        "apis.map.qq.com",
    ]

    private static let httpURLRegex = try? NSRegularExpression(
        pattern: #"https?://[^\s<>"'）)」】]+"#,
        options: .caseInsensitive
    )
    private static let latLonPairRegex = try? NSRegularExpression(
        pattern: #"^\s*([+-]?\d+(?:\.\d+)?)\s*,\s*([+-]?\d+(?:\.\d+)?)"#
    )
    private static let htmlTitleRegexes: [NSRegularExpression] = [
        #"<meta[^>]+property=["']og:title["'][^>]+content=["']([^"']+)["']"#,
        #"<meta[^>]+content=["']([^"']+)["'][^>]+property=["']og:title["']"#,
        #"<title[^>]*>([^<]+)</title>"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    private static let osmMapFragmentRegex = try? NSRegularExpression(
        pattern: #"map=\d+/(-?\d+(?:\.\d+)?)/(-?\d+(?:\.\d+)?)"#
    )
    private static let googlePinRegex = try? NSRegularExpression(
        pattern: #"!3d(-?\d+(?:\.\d+)?)!4d(-?\d+(?:\.\d+)?)"#
    )
    private static let googleViewportRegex = try? NSRegularExpression(
        pattern: #"/@(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)"#
    )
    private static let htmlCoordRegexes: [NSRegularExpression] = [
        #"!3d(-?\d+\.\d+)!4d(-?\d+\.\d+)"#,
        #"\\u00213d(-?\d+\.\d+)\\u00214d(-?\d+\.\d+)"#,
        #"center=(-?\d+\.\d+)(?:%2C|,)(-?\d+\.\d+)"#,
        #"ll=(-?\d+\.\d+)(?:%2C|,)(-?\d+\.\d+)"#,
        #"/@(-?\d+\.\d+),(-?\d+\.\d+),"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    public static func isAllowedMapURL(_ url: URL) -> Bool {
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "geo" {
            return true
        }
        guard scheme == "https" || scheme == "http",
              let host = url.host?.lowercased() else {
            return false
        }
        if allowedExactHosts.contains(host) {
            return true
        }
        return isGoogleHost(host)
    }

    private static func isGoogleHost(_ host: String) -> Bool {
        if host == "maps.app.goo.gl" || host == "goo.gl" || host == "consent.google.com" {
            return true
        }
        let googleRegionalPattern = #"^(?:www\.|maps\.)?google\.(?:com|co\.[a-z]{2}|com\.[a-z]{2}|[a-z]{2})$"#
        return host.range(of: googleRegionalPattern, options: .regularExpression) != nil
    }

    public static func extractSupportedURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.lowercased().hasPrefix("geo:") {
            let firstToken = trimmed.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? trimmed
            // iOS 16 rejects an unescaped label instead of encoding it.
            let encoded = firstToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.union(["%"]))
            if let url = URL(string: firstToken) ?? encoded.flatMap(URL.init(string:)), isAllowedMapURL(url) {
                return url
            }
        }

        guard let regex = Self.httpURLRegex else {
            return nil
        }
        let nsRange = NSRange(trimmed.startIndex..., in: trimmed)
        for match in regex.matches(in: trimmed, range: nsRange) {
            guard let range = Range(match.range, in: trimmed) else { continue }
            var rawURL = String(trimmed[range])
            while let last = rawURL.last, ",.;:!?)]}".contains(last) {
                rawURL.removeLast()
            }
            if let url = URL(string: rawURL), isAllowedMapURL(url) {
                if url.scheme?.lowercased() == "http",
                   var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                    comps.scheme = "https"
                    return comps.url ?? url
                }
                return url
            }
        }
        return nil
    }

    public static func resolve(text: String) async -> MapLinkResolution? {
        guard let initialURL = extractSupportedURL(from: text) else {
            return nil
        }
        if let direct = parseDirect(url: initialURL) {
            return .place(direct)
        }
        if initialURL.scheme?.lowercased() == "geo" {
            return geoQuery(in: initialURL).map(MapLinkResolution.fallbackQuery)
        }

        let collector = RedirectCollectorDelegate()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8.0
        config.timeoutIntervalForResource = 8.0
        let session = URLSession(configuration: config, delegate: collector, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: initialURL)
        req.timeoutInterval = 8.0
        req.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        do {
            let maxResponseBytes = 262_144
            let (bytesStream, response) = try await session.bytes(for: req)
            var buffer = Data()
            buffer.reserveCapacity(min(65_536, maxResponseBytes))
            for try await byte in bytesStream {
                if Task.isCancelled { return nil }
                buffer.append(byte)
                if buffer.count >= maxResponseBytes {
                    break
                }
            }
            guard !Task.isCancelled else { return nil }

            var candidateURLs = collector.visitedURLs
            if let responseURL = response.url, !candidateURLs.contains(responseURL) {
                candidateURLs.append(responseURL)
            }
            if candidateURLs.isEmpty {
                candidateURLs.append(initialURL)
            }

            for url in candidateURLs.reversed() {
                if let parsed = parseDirect(url: url) {
                    return .place(parsed)
                }
            }

            let html = String(data: buffer, encoding: .utf8) ?? String(data: buffer, encoding: .ascii)
            let finalURL = candidateURLs.last ?? initialURL

            if let html, let parsedHTML = parseFromHTML(html, sourceURL: finalURL) {
                return .place(parsedHTML)
            }

            if let fallback = extractFallbackQuery(from: text, urls: candidateURLs, html: html) {
                return .fallbackQuery(fallback)
            }
            return nil
        } catch {
            let visited = collector.visitedURLs
            for url in visited.reversed() {
                if let parsed = parseDirect(url: url) {
                    return .place(parsed)
                }
            }
            if let fallback = extractFallbackQuery(from: text, urls: visited + [initialURL], html: nil) {
                return .fallbackQuery(fallback)
            }
            return nil
        }
    }

    public static func parseDirect(url: URL, depth: Int = 0) -> PlaceSearchResult? {
        guard depth <= 2, isAllowedMapURL(url) else { return nil }

        let scheme = (url.scheme ?? "").lowercased()
        let host = (url.host ?? "").lowercased()

        if scheme == "geo" {
            return parseGeo(url)
        }

        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = comps?.queryItems ?? []
        let queryValue: (String) -> String? = { name in
            queryItems.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value
        }

        if host == "consent.google.com", let cont = queryValue("continue"), let nextURL = URL(string: cont) {
            return parseDirect(url: nextURL, depth: depth + 1)
        }

        let rawString = url.absoluteString

        // OpenStreetMap
        if host.contains("openstreetmap.org") || host == "osm.org" {
            let title = queryValue("q") ?? queryValue("query")
            if let mlatStr = queryValue("mlat"), let mlonStr = queryValue("mlon"),
               let lat = Double(mlatStr), let lon = Double(mlonStr),
               isValidCoordinate(lat: lat, lon: lon) {
                return makeMapLinkResult(name: title, address: nil, rawLat: lat, rawLon: lon, datum: .wgs84, url: url)
            }
            if let fragment = comps?.fragment,
               let regex = Self.osmMapFragmentRegex,
               let (lat, lon) = firstMatchLatLon(in: fragment, regex: regex) {
                return makeMapLinkResult(name: title, address: nil, rawLat: lat, rawLon: lon, datum: .wgs84, url: url)
            }
            return nil
        }

        // Amap (lon,lat order in `position`)
        if host.contains("amap.com") {
            let name = cleanPlaceLabel(queryValue("name") ?? queryValue("poiname"))
            if let pos = queryValue("position"), let (lon, lat) = parseLatLonPair(pos, allowWideFirst: true),
               isValidCoordinate(lat: lat, lon: lon) {
                return makeMapLinkResult(name: name, address: nil, rawLat: lat, rawLon: lon, datum: .gcj02IfChina, url: url)
            }
            if let q = queryValue("q"), let (lat, lon) = parseLatLonPair(q) {
                return makeMapLinkResult(name: name, address: nil, rawLat: lat, rawLon: lon, datum: .gcj02IfChina, url: url)
            }
            return nil
        }

        // Baidu Map (BD-09)
        if host.contains("baidu.com") {
            let name = cleanPlaceLabel(queryValue("title") ?? queryValue("content"))
            if let loc = queryValue("location"), let (lat, lon) = parseLatLonPair(loc) {
                return makeMapLinkResult(name: name, address: nil, rawLat: lat, rawLon: lon, datum: .bd09IfChina, url: url)
            }
            if let q = queryValue("q"), let (lat, lon) = parseLatLonPair(q) {
                return makeMapLinkResult(name: name, address: nil, rawLat: lat, rawLon: lon, datum: .bd09IfChina, url: url)
            }
            return nil
        }

        // Apple Maps
        if host == "maps.apple.com" || host == "maps.apple" {
            let name = cleanPlaceLabel(queryValue("q") ?? queryValue("name"))
            let addr = cleanPlaceLabel(queryValue("address"))
            for key in ["coordinate", "ll", "sll", "daddr"] {
                if let val = queryValue(key), let (lat, lon) = parseLatLonPair(val) {
                    return makeMapLinkResult(name: name ?? addr, address: addr, rawLat: lat, rawLon: lon, datum: .gcj02IfChina, url: url)
                }
            }
            return nil
        }

        guard isGoogleHost(host) else { return nil }

        // Google Maps (exact !3d!4d pin takes priority over @lat,lon viewport center)
        let googleTitle = extractGooglePlaceName(from: url, queryValue: queryValue)
        if let pinRegex = Self.googlePinRegex,
           let (lat, lon) = lastMatchLatLon(in: rawString, regex: pinRegex) {
            return makeMapLinkResult(name: googleTitle, address: nil, rawLat: lat, rawLon: lon, datum: .gcj02IfChina, url: url)
        }
        for key in ["q", "ll", "query", "center", "destination", "daddr", "sll"] {
            if let val = queryValue(key), let (lat, lon) = parseLatLonPair(val) {
                return makeMapLinkResult(name: googleTitle, address: nil, rawLat: lat, rawLon: lon, datum: .gcj02IfChina, url: url)
            }
        }
        if let viewportRegex = Self.googleViewportRegex,
           let (lat, lon) = firstMatchLatLon(in: rawString, regex: viewportRegex) {
            return makeMapLinkResult(name: googleTitle, address: nil, rawLat: lat, rawLon: lon, datum: .gcj02IfChina, url: url)
        }

        return nil
    }

    private enum LinkDatum {
        case wgs84
        case gcj02IfChina
        case bd09IfChina
    }

    private static func makeMapLinkResult(
        name: String?,
        address: String?,
        rawLat: Double,
        rawLon: Double,
        datum: LinkDatum,
        url: URL
    ) -> PlaceSearchResult? {
        guard isValidCoordinate(lat: rawLat, lon: rawLon) else { return nil }
        let wgs: CLLocationCoordinate2D
        switch datum {
        case .wgs84:
            wgs = CLLocationCoordinate2D(latitude: rawLat, longitude: rawLon)
        case .gcj02IfChina:
            wgs = CoordinateTransform.gcj02ToWGS84(lat: rawLat, lon: rawLon)
        case .bd09IfChina:
            wgs = CoordinateTransform.bd09ToWGS84(lat: rawLat, lon: rawLon)
        }
        guard isValidCoordinate(lat: wgs.latitude, lon: wgs.longitude) else { return nil }

        let cleanedName = cleanPlaceLabel(name) ?? String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
        let host = url.host ?? "Map Link"
        return PlaceSearchResult(
            id: "link-\(host)-\(wgs.latitude)-\(wgs.longitude)",
            name: cleanedName,
            address: address ?? CoordinateTransform.formatHemisphere(latitude: wgs.latitude, longitude: wgs.longitude, decimals: 5),
            latitude: wgs.latitude,
            longitude: wgs.longitude,
            isoCountryCode: nil,
            isPureWGS84: true,
            isOSMResult: true,
            source: .mapLink
        )
    }

    private static func datumForHost(_ host: String?) -> LinkDatum {
        let lower = (host ?? "").lowercased()
        if lower.contains("openstreetmap.org") || lower == "osm.org" {
            return .wgs84
        }
        if lower.contains("baidu.com") {
            return .bd09IfChina
        }
        return .gcj02IfChina
    }

    private static func parseFromHTML(_ html: String, sourceURL: URL) -> PlaceSearchResult? {
        let title = extractHTMLTitle(from: html)
        let datum = datumForHost(sourceURL.host)
        for regex in Self.htmlCoordRegexes {
            if let (lat, lon) = lastMatchLatLon(in: html, regex: regex) {
                return makeMapLinkResult(name: title, address: nil, rawLat: lat, rawLon: lon, datum: datum, url: sourceURL)
            }
        }
        return nil
    }

    private static func extractHTMLTitle(from html: String) -> String? {
        for regex in htmlTitleRegexes {
            if let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let range = Range(match.range(at: 1), in: html) {
                var raw = decodeBasicHTMLEntities(String(html[range]))
                for suffix in [" - Google Maps", " · Google Maps", " - Google 地图", " - Google 地圖", " - Google マップ"] {
                    if raw.hasSuffix(suffix) {
                        raw = String(raw.dropLast(suffix.count))
                    }
                }
                if let cleaned = cleanPlaceLabel(raw),
                   cleaned.caseInsensitiveCompare("Google Maps") != .orderedSame {
                    return cleaned
                }
            }
        }
        return nil
    }

    private static func decodeBasicHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#34;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&middot;", with: "·")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func extractGooglePlaceName(from url: URL, queryValue: (String) -> String?) -> String? {
        let comps = url.pathComponents
        if let placeIdx = comps.firstIndex(of: "place"), placeIdx + 1 < comps.count {
            let segment = comps[placeIdx + 1].replacingOccurrences(of: "+", with: " ")
            if let decoded = segment.removingPercentEncoding,
               let label = cleanPlaceLabel(decoded),
               parseLatLonPair(label) == nil {
                return label
            }
        }
        if let q = queryValue("q")?.replacingOccurrences(of: "+", with: " "),
           let label = cleanPlaceLabel(q),
           parseLatLonPair(label) == nil {
            return label
        }
        return nil
    }

    private static func extractFallbackQuery(from rawText: String, urls: [URL], html: String?) -> String? {
        for url in urls.reversed() {
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let queryItems = comps?.queryItems ?? []
            let qVal: (String) -> String? = { key in
                queryItems.first(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame })?.value
            }
            if let googleName = extractGooglePlaceName(from: url, queryValue: qVal) {
                return googleName
            }
            if let addr = cleanPlaceLabel(qVal("address") ?? qVal("q") ?? qVal("query")),
               parseLatLonPair(addr) == nil {
                return addr
            }
        }
        if let html, let title = extractHTMLTitle(from: html) {
            return title
        }
        // Check if the shared text also included a non-URL address line before/after the URL.
        let stripped = rawText.replacingOccurrences(
            of: #"https?://[^\s<>"'）)」】]+"#,
            with: "",
            options: .regularExpression
        )
        return cleanPlaceLabel(stripped)
    }

    private static func cleanPlaceLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw
            .replacingOccurrences(of: "+", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200 else { return nil }
        return trimmed
    }

    private static func geoQuery(in url: URL) -> String? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = items.first { $0.name.lowercased() == "q" }?.value?
            .replacingOccurrences(of: "+", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return query.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// `geo:lat,lon` with an optional `q`. Android shares a pin as `geo:0,0?q=lat,lon(label)`,
    /// where `0,0` only means that the position is in `q`.
    private static func parseGeo(_ url: URL) -> PlaceSearchResult? {
        func result(_ pair: (Double, Double), name: String?) -> PlaceSearchResult? {
            makeMapLinkResult(name: name, address: nil, rawLat: pair.0, rawLon: pair.1, datum: .wgs84, url: url)
        }
        let query = geoQuery(in: url)
        if let query, let pair = parseLatLonPair(query) {
            let label = query.firstIndex(of: "(").map { start -> String in
                let text = query[query.index(after: start)...]
                return String(text.hasSuffix(")") ? text.dropLast() : text)
            }
            return result(pair, name: label)
        }
        let path = url.absoluteString.dropFirst(4).prefix { $0 != "?" && $0 != ";" }
        guard let pair = parseLatLonPair(String(path)), query == nil || pair != (0, 0) else { return nil }
        return result(pair, name: query)
    }

    private static func parseLatLonPair(_ text: String, allowWideFirst: Bool = false) -> (Double, Double)? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = Self.latLonPairRegex,
              let match = regex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
              let r1 = Range(match.range(at: 1), in: cleaned),
              let r2 = Range(match.range(at: 2), in: cleaned),
              let v1 = Double(cleaned[r1]),
              let v2 = Double(cleaned[r2]) else {
            return nil
        }
        if allowWideFirst {
            return isValidCoordinate(lat: v2, lon: v1) ? (v1, v2) : nil
        }
        return isValidCoordinate(lat: v1, lon: v2) ? (v1, v2) : nil
    }

    private static func firstMatchLatLon(in text: String, regex: NSRegularExpression) -> (Double, Double)? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r1 = Range(match.range(at: 1), in: text),
              let r2 = Range(match.range(at: 2), in: text),
              let lat = Double(text[r1]),
              let lon = Double(text[r2]),
              isValidCoordinate(lat: lat, lon: lon) else {
            return nil
        }
        return (lat, lon)
    }

    private static func lastMatchLatLon(in text: String, regex: NSRegularExpression) -> (Double, Double)? {
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.reversed() {
            guard let r1 = Range(match.range(at: 1), in: text),
                  let r2 = Range(match.range(at: 2), in: text),
                  let lat = Double(text[r1]),
                  let lon = Double(text[r2]),
                  isValidCoordinate(lat: lat, lon: lon) else {
                continue
            }
            return (lat, lon)
        }
        return nil
    }

    private static func isValidCoordinate(lat: Double, lon: Double) -> Bool {
        lat.isFinite && lon.isFinite && (-90.0...90.0).contains(lat) && (-180.0...180.0).contains(lon)
    }

    private final class RedirectCollectorDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []

        var visitedURLs: [URL] {
            lock.lock()
            defer { lock.unlock() }
            return urls
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let nextURL = request.url,
                  MapShareLinkResolver.isAllowedMapURL(nextURL) else {
                completionHandler(nil)
                return
            }
            lock.lock()
            if urls.count < 8 {
                urls.append(nextURL)
            }
            let hopCount = urls.count
            lock.unlock()

            if hopCount > 6 {
                completionHandler(nil)
                return
            }
            if nextURL.scheme?.lowercased() == "http",
               var comps = URLComponents(url: nextURL, resolvingAgainstBaseURL: false) {
                comps.scheme = "https"
                var upgraded = request
                upgraded.url = comps.url ?? nextURL
                completionHandler(upgraded)
                return
            }
            completionHandler(request)
        }
    }
}
