import Foundation

public enum AppLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case system
    case en
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case ja
    case ko
    case ar

    public var id: String { rawValue }

    public var title: String { title(in: L10n.resources()) }

    func title(in strings: L10n.Resources) -> String {
        switch self {
        case .system: return strings.tr("settings.language.system")
        case .en: return "English"
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .ar: return "العربية"
        }
    }

    public var locale: Locale {
        switch self {
        case .system: return .autoupdatingCurrent
        case .en: return Locale(identifier: "en")
        case .zhHans: return Locale(identifier: "zh-Hans")
        case .zhHant: return Locale(identifier: "zh-Hant")
        case .ja: return Locale(identifier: "ja")
        case .ko: return Locale(identifier: "ko")
        case .ar: return Locale(identifier: "ar")
        }
    }

    public var resolvedCode: String {
        switch self {
        case .en:
            return "en"
        case .zhHans:
            return "zh-Hans"
        case .zhHant:
            return "zh-Hant"
        case .ja:
            return "ja"
        case .ko:
            return "ko"
        case .ar:
            return "ar"
        case .system:
            let preferred = Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en"
            let lower = preferred.lowercased()
            if lower.hasPrefix("zh") {
                if lower.contains("hant") || lower.contains("tw") || lower.contains("hk") || lower.contains("mo") {
                    return "zh-Hant"
                }
                return "zh-Hans"
            }
            if lower.hasPrefix("ja") {
                return "ja"
            }
            if lower.hasPrefix("ko") {
                return "ko"
            }
            if lower.hasPrefix("ar") {
                return "ar"
            }
            return "en"
        }
    }

    public var isRTL: Bool {
        Locale.Language(identifier: resolvedCode).characterDirection == .rightToLeft
    }
}

public enum L10n {
    public static let languageDefaultsKey = "ireloc.language"

    struct Resources: Sendable {
        let language: AppLanguage
        let resolvedCode: String
        let isRTL: Bool
        let bundle: Bundle
        let locale: Locale

        func tr(_ key: String) -> String {
            bundle.localizedString(forKey: key, value: nil, table: nil)
        }

        func format(_ key: String, _ args: CVarArg...) -> String {
            String(format: tr(key), locale: locale, arguments: args)
        }

        func parseDouble(_ raw: String) -> Double? {
            L10n.parseDouble(raw, locale: locale)
        }

        var nominatimAcceptLanguage: String {
            switch resolvedCode {
            case "zh-Hans": return "zh-CN,en"
            case "zh-Hant": return "zh-TW,zh-HK,en"
            case "ja": return "ja,en"
            case "ko": return "ko,en"
            case "ar": return "ar,en"
            default: return "en,zh-CN"
            }
        }

        var bigDataCloudLanguage: String {
            switch resolvedCode {
            case "zh-Hans": return "zh"
            case "zh-Hant": return "zh-Hant"
            case "ja": return "ja"
            case "ko": return "ko"
            case "ar": return "ar"
            default: return "en"
            }
        }
    }

    private static let cacheLock = NSLock()
    private static var standardLanguage: AppLanguage?
    private static var byLanguage: [AppLanguage: Resources] = [:]
    private static var localeObserverInstalled = false

    static func resources(for language: AppLanguage? = nil) -> Resources {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if !localeObserverInstalled {
            localeObserverInstalled = true
            _ = NotificationCenter.default.addObserver(
                forName: NSLocale.currentLocaleDidChangeNotification,
                object: nil,
                queue: nil
            ) { _ in
                invalidateCache()
            }
        }
        // Explicit languages never read or replace the app-wide preference.
        if language == nil && standardLanguage == nil {
            standardLanguage = UserDefaults.standard.string(forKey: languageDefaultsKey)
                .flatMap(AppLanguage.init(rawValue:)) ?? .system
        }
        let lang = language ?? standardLanguage ?? .system
        if let cached = byLanguage[lang] { return cached }
        let code = lang.resolvedCode
        let bundle: Bundle
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let loaded = Bundle(path: path) {
            bundle = loaded
        } else {
            bundle = .main
        }
        let state = Resources(
            language: lang,
            resolvedCode: code,
            isRTL: lang.isRTL,
            bundle: bundle,
            locale: lang.locale
        )
        byLanguage[lang] = state
        return state
    }

    public static func invalidateCache() {
        cacheLock.lock()
        standardLanguage = nil
        byLanguage.removeAll()
        cacheLock.unlock()
    }

    public static var currentLanguage: AppLanguage {
        resources().language
    }

    public static var resolvedLanguageCode: String {
        resources().resolvedCode
    }

    public static var isRTL: Bool {
        resources().isRTL
    }

    public static var isChinese: Bool {
        resolvedLanguageCode.lowercased().hasPrefix("zh")
    }

    public static var nominatimAcceptLanguage: String {
        resources().nominatimAcceptLanguage
    }

    public static var bigDataCloudLanguage: String {
        resources().bigDataCloudLanguage
    }

    public static var activeBundle: Bundle {
        resources().bundle
    }

    public static func tr(_ key: String) -> String {
        resources().tr(key)
    }

    public static func format(_ key: String, _ args: CVarArg...) -> String {
        let state = resources()
        let template = state.tr(key)
        return String(format: template, locale: state.locale, arguments: args)
    }

    /// Normalizes localized digits (Arabic-Indic / Extended Arabic-Indic / fullwidth) and decimal/minus punctuation into ASCII,
    /// while stripping invisible BiDi control marks pasted from RTL apps or web pages.
    public static func normalizeNumericString(_ raw: String) -> String {
        var out = String()
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x200E, 0x200F, 0x061C, 0x202A...0x202E, 0x2066...0x2069:
                continue
            case 0x0660...0x0669:
                out.unicodeScalars.append(UnicodeScalar(0x30 + (scalar.value - 0x0660))!)
            case 0x06F0...0x06F9:
                out.unicodeScalars.append(UnicodeScalar(0x30 + (scalar.value - 0x06F0))!)
            case 0xFF10...0xFF19:
                out.unicodeScalars.append(UnicodeScalar(0x30 + (scalar.value - 0xFF10))!)
            case 0x066B, 0xFF0E:
                out.append(".")
            case 0x2212, 0xFF0D:
                out.append("-")
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    public static func parseDouble(_ raw: String) -> Double? {
        parseDouble(raw, locale: resources().locale)
    }

    static func parseDouble(_ raw: String, locale: Locale) -> Double? {
        var trimmed = normalizeNumericString(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("."), trimmed.contains(",") {
            let unsigned = trimmed.hasPrefix("-") || trimmed.hasPrefix("+") ? String(trimmed.dropFirst()) : trimmed
            let groups = unsigned.split(separator: ",", omittingEmptySubsequences: false)
            let isThousandsGrouped = groups.count >= 2
                && (1...3).contains(groups[0].count)
                && groups[0].allSatisfy(\.isASCII) && groups[0].allSatisfy(\.isNumber)
                && groups.dropFirst().allSatisfy { $0.count == 3 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
            let decimalIsComma = (locale.decimalSeparator == ",")
            if isThousandsGrouped && (!decimalIsComma || groups.count > 2) {
                trimmed = trimmed.replacingOccurrences(of: ",", with: "")
            } else if groups.count == 2 {
                trimmed = trimmed.replacingOccurrences(of: ",", with: ".")
            }
        }
        return Double(trimmed)
    }
}
