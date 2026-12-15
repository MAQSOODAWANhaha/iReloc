import Foundation

public enum ProxyRuleFormat: String, CaseIterable, Identifiable, Sendable {
    case surge
    case shadowrocket
    case loon
    case clash

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .surge: return "Surge (.sgmodule)"
        case .shadowrocket: return "Shadowrocket (.module)"
        case .loon: return "Loon (.plugin)"
        case .clash: return "Clash / Quantumult X"
        }
    }

    public var fileExtension: String {
        switch self {
        case .surge: return "sgmodule"
        case .shadowrocket: return "module"
        case .loon: return "plugin"
        case .clash: return "txt"
        }
    }

    /// Generates safe anti-snapback rules blocking Apple's exact `gs-loc` Wi-Fi/Cell verification
    /// endpoints while preserving `ls.apple.com` so MapKit, search, and road routing remain intact.
    public var content: String {
        switch self {
        case .surge, .shadowrocket, .loon:
            return """
            #!name=iReloc Anti-Snapback
            #!desc=Block Apple Wi-Fi/Cell location verification domains (gs-loc) to stabilize long-distance virtual GPS without breaking Apple Maps.

            [Rule]
            DOMAIN,gs-loc.apple.com,REJECT
            DOMAIN,gs-loc-cn.apple.com,REJECT
            """
        case .clash:
            return """
            # iReloc Anti-Snapback (Safe Subset - preserves Apple Maps)
            # Clash / Stash / Mihomo:
            - DOMAIN,gs-loc.apple.com,REJECT
            - DOMAIN,gs-loc-cn.apple.com,REJECT

            # Quantumult X:
            host, gs-loc.apple.com, reject
            host, gs-loc-cn.apple.com, reject
            """
        }
    }

    public func writeTemporaryFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iRelocProxyRules", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("iReloc_AntiSnapback.\(fileExtension)")
        try Data(content.utf8).write(to: url, options: .atomic)
        return url
    }
}
