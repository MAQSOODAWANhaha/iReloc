import CoreLocation
import Foundation
import MapKit

public enum PlaceSearchScope: String, CaseIterable, Sendable {
    case global
    case nearby

    public var localizedTitle: String { localizedTitle(in: L10n.resources()) }

    func localizedTitle(in strings: L10n.Resources) -> String {
        switch self {
        case .global: return strings.tr("search.scope.global")
        case .nearby: return strings.tr("search.scope.nearby")
        }
    }
}

public enum PlaceSearchSource: String, Sendable {
    case apple
    case photon
    case nominatim
    case mapLink
}

/// Unified place search result supporting Apple `MKLocalSearch`, Komoot Photon, and OSM Nominatim.
public struct PlaceSearchResult: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let address: String?
    public let latitude: Double
    public let longitude: Double
    public let isoCountryCode: String?
    /// True when the coordinate is guaranteed pure WGS-84 (e.g. OSM Photon/Nominatim) and must NOT undergo GCJ-02 reversal.
    public let isPureWGS84: Bool
    public let isOSMResult: Bool
    public let source: PlaceSearchSource

    public var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    public init(
        id: String,
        name: String,
        address: String?,
        latitude: Double,
        longitude: Double,
        isoCountryCode: String?,
        isPureWGS84: Bool,
        isOSMResult: Bool,
        source: PlaceSearchSource? = nil
    ) {
        self.id = id
        self.name = name
        self.address = address
        self.latitude = latitude
        self.longitude = longitude
        self.isoCountryCode = isoCountryCode
        self.isPureWGS84 = isPureWGS84
        self.isOSMResult = isOSMResult
        self.source = source ?? (isOSMResult ? .nominatim : .apple)
    }
}

enum SearchHTTPConfig {
    static let userAgent = "iReloc/\(AppUpdateChecker.currentAppVersion) (+https://ireloc.com)"
}

/// Normalizes mixed-script international addresses (e.g. `"85 Westcombe Ave, Croydon CR0 3DF英国"`)
/// so global geocoders (Apple CLGeocoder / Photon / Nominatim) can match street + country cleanly.
public enum SearchQueryNormalizer {
    private static let cjkCountryMap: [(token: String, english: String)] = [
        ("印度尼西亚", "Indonesia"),
        ("马来西亚", "Malaysia"),
        ("澳大利亚", "Australia"),
        ("澳大利亞", "Australia"),
        ("新西兰", "New Zealand"),
        ("新西蘭", "New Zealand"),
        ("阿联酋", "United Arab Emirates"),
        ("阿聯酋", "United Arab Emirates"),
        ("菲律宾", "Philippines"),
        ("菲律賓", "Philippines"),
        ("爱尔兰", "Ireland"),
        ("愛爾蘭", "Ireland"),
        ("葡萄牙", "Portugal"),
        ("比利时", "Belgium"),
        ("比利時", "Belgium"),
        ("奥地利", "Austria"),
        ("奧地利", "Austria"),
        ("俄罗斯", "Russia"),
        ("俄羅斯", "Russia"),
        ("土耳其", "Turkey"),
        ("新加坡", "Singapore"),
        ("意大利", "Italy"),
        ("義大利", "Italy"),
        ("西班牙", "Spain"),
        ("加拿大", "Canada"),
        ("匈牙利", "Hungary"),
        ("英国", "United Kingdom"),
        ("英國", "United Kingdom"),
        ("美国", "United States"),
        ("美國", "United States"),
        ("法国", "France"),
        ("法國", "France"),
        ("德国", "Germany"),
        ("德國", "Germany"),
        ("荷兰", "Netherlands"),
        ("荷蘭", "Netherlands"),
        ("瑞士", "Switzerland"),
        ("瑞典", "Sweden"),
        ("挪威", "Norway"),
        ("波兰", "Poland"),
        ("波蘭", "Poland"),
        ("希腊", "Greece"),
        ("希臘", "Greece"),
        ("捷克", "Czechia"),
        ("丹麦", "Denmark"),
        ("丹麥", "Denmark"),
        ("芬兰", "Finland"),
        ("芬蘭", "Finland"),
        ("日本", "Japan"),
        ("韩国", "South Korea"),
        ("韓國", "South Korea"),
        ("泰国", "Thailand"),
        ("泰國", "Thailand"),
        ("越南", "Vietnam"),
        ("印度", "India"),
        ("巴西", "Brazil"),
        ("墨西哥", "Mexico"),
        ("澳洲", "Australia"),
        ("印尼", "Indonesia"),
        ("中国", "China"),
        ("中國", "China"),
        ("香港", "Hong Kong"),
        ("澳门", "Macau"),
        ("澳門", "Macau"),
        ("台湾", "Taiwan"),
        ("台灣", "Taiwan"),
    ]

    private static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0x3040...0x30FF, 0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }

    private static func isASCIIAlphaNum(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
            return true
        default:
            return false
        }
    }

    public static func normalizeForGlobalSearch(_ raw: String) -> String {
        let collapsed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !collapsed.isEmpty else { return "" }

        var spaced = String()
        spaced.reserveCapacity(collapsed.count + 8)
        var prevScalar: UnicodeScalar?
        for scalar in collapsed.unicodeScalars {
            if let prev = prevScalar {
                if (isCJK(prev) && isASCIIAlphaNum(scalar)) || (isASCIIAlphaNum(prev) && isCJK(scalar)) {
                    spaced.append(" ")
                }
            }
            spaced.unicodeScalars.append(scalar)
            prevScalar = scalar
        }

        let hasLatinLetters = spaced.unicodeScalars.contains {
            (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value)
        }
        guard hasLatinLetters else {
            return spaced.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var result = spaced
        for entry in cjkCountryMap where result.contains(entry.token) {
            let escaped = NSRegularExpression.escapedPattern(for: entry.token)
            let boundaryPattern = "(?<=^|[\\s,，、])" + escaped + "(?=$|[\\s,，、])"
            result = result.replacingOccurrences(
                of: boundaryPattern,
                with: ", \(entry.english), ",
                options: .regularExpression
            )
        }
        result = expandStreetAbbreviations(result)
        result = result
            .replacingOccurrences(of: #"(?:\s*,\s*)+"#, with: ", ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        return result
    }

    public static func expandStreetAbbreviations(_ input: String) -> String {
        let unconditional: [(pattern: String, full: String)] = [
            (#"\bAve\.?(?=\s|,|$)"#, "Avenue"),
            (#"\bRd\.?(?=\s|,|$)"#, "Road"),
            (#"\bLn\.?(?=\s|,|$)"#, "Lane"),
            (#"\bCt\.?(?=\s|,|$)"#, "Court"),
            (#"\bPl\.?(?=\s|,|$)"#, "Place"),
            (#"\bBlvd\.?(?=\s|,|$)"#, "Boulevard"),
            (#"\bSq\.?(?=\s|,|$)"#, "Square"),
            (#"\bCres\.?(?=\s|,|$)"#, "Crescent"),
            (#"\bGdns\.?(?=\s|,|$)"#, "Gardens"),
            (#"\bTerr?\.?(?=\s|,|$)"#, "Terrace"),
            (#"\bPkwy\.?(?=\s|,|$)"#, "Parkway"),
            (#"\bHwy\.?(?=\s|,|$)"#, "Highway"),
            (#"\bCir\.?(?=\s|,|$)"#, "Circle"),
        ]
        var out = input
        for entry in unconditional {
            out = out.replacingOccurrences(
                of: entry.pattern,
                with: entry.full,
                options: [.regularExpression, .caseInsensitive]
            )
        }
        // Context-safe expansion for St / Dr / Cl so "St Paul's" or "10 St James's" is not rewritten.
        let contextual: [(abbr: String, full: String)] = [
            ("st", "Street"),
            ("dr", "Drive"),
            ("cl", "Close"),
        ]
        for entry in contextual {
            let pattern = #"(?<=\s)(?i:"# + entry.abbr + #")\.?(?=$|\s*,|\s+\d|\s+[a-z])"#
            out = out.replacingOccurrences(of: pattern, with: entry.full, options: .regularExpression)
        }
        return out
    }

    private static let leadingHouseNumberRegex = try? NSRegularExpression(
        pattern: #"^(\d+[A-Za-z]?(?:-\d+[A-Za-z]?)?)\s+(.+)$"#
    )

    public static func stripLeadingHouseNumber(_ input: String) -> (houseNumber: String, streetQuery: String)? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = leadingHouseNumberRegex,
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let numRange = Range(match.range(at: 1), in: trimmed),
              let restRange = Range(match.range(at: 2), in: trimmed) else {
            return nil
        }
        let remainder = String(trimmed[restRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        let latinLetterCount = remainder.unicodeScalars.filter {
            (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value)
        }.count
        guard latinLetterCount >= 3 else { return nil }
        return (String(trimmed[numRange]), remainder)
    }

    public static func significantTokens(from input: String) -> [String] {
        let stopWords: Set<String> = ["in", "at", "on", "of", "the", "and", "to", "for", "near"]
        return input
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 && !stopWords.contains($0) }
    }
}

actor SearchResponseCache {
    private struct Entry {
        let results: [PlaceSearchResult]
        let storedAt: TimeInterval
    }

    private var entries: [String: Entry] = [:]
    private var lruKeys: [String] = []
    private let maxEntries: Int
    private let ttl: TimeInterval

    init(maxEntries: Int = 64, ttl: TimeInterval = 300.0) {
        self.maxEntries = maxEntries
        self.ttl = ttl
    }

    func get(_ key: String) -> [PlaceSearchResult]? {
        guard let entry = entries[key] else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if now - entry.storedAt > ttl {
            entries.removeValue(forKey: key)
            lruKeys.removeAll { $0 == key }
            return nil
        }
        lruKeys.removeAll { $0 == key }
        lruKeys.append(key)
        return entry.results
    }

    func set(_ key: String, results: [PlaceSearchResult]) {
        let now = ProcessInfo.processInfo.systemUptime
        entries[key] = Entry(results: results, storedAt: now)
        lruKeys.removeAll { $0 == key }
        lruKeys.append(key)
        while lruKeys.count > maxEntries {
            let evicted = lruKeys.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }
}
