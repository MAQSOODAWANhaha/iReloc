import Combine
import Foundation

// MARK: - Manual GitHub Releases Update Checker

enum AppUpdateCheckResult: Equatable, Sendable {
    case updateAvailable(AppReleaseInfo)
    case upToDate
    case noRelease
    case failed(String)
}

struct AppReleaseInfo: Identifiable, Equatable, Sendable {
    var id: String { version }
    let version: String
    let title: String?
    let body: String
    let releasePageURL: URL
    let publishedAt: String?
    let fileSizeBytes: Int64?

    private static let isoDateParser = ISO8601DateFormatter()

    var formattedPublishedDate: String? {
        guard let publishedAt, let date = Self.isoDateParser.date(from: publishedAt) else { return nil }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    var formattedFileSize: String? {
        guard let bytes = fileSizeBytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct GitHubReleaseAsset: Decodable {
    let name: String
    let size: Int64
}

private struct GitHubReleaseResponse: Decodable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: String
    let publishedAt: String?
    let assets: [GitHubReleaseAsset]?

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case publishedAt = "published_at"
        case assets
    }
}

@MainActor
final class AppUpdateChecker: ObservableObject {
    nonisolated static let githubOwner = "MAQSOODAWANhaha"
    nonisolated static let githubRepo = "iReloc"
    nonisolated static let githubReleasesAPIURL = URL(string: "https://api.github.com/repos/\(githubOwner)/\(githubRepo)/releases/latest")!
    nonisolated static let githubReleasesPageURL = URL(string: "https://github.com/\(githubOwner)/\(githubRepo)/releases")!

    static var currentAppVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let trimmed = version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "1.0.0" : trimmed
    }

    static var formattedVersionLabel: String {
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return build.isEmpty ? "v\(currentAppVersion)" : "v\(currentAppVersion) (\(build))"
    }

    @Published private(set) var isChecking = false

    /// Manually checks GitHub Releases for a newer version. Never runs automatically on launch.
    func checkNow() async -> AppUpdateCheckResult {
        guard !isChecking else { return .failed(L10n.tr("settings.update.checking")) }
        isChecking = true
        defer { isChecking = false }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 12
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: Self.githubReleasesAPIURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("iReloc/\(Self.currentAppVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return .failed(L10n.tr("settings.update.error_title"))
            }
            if httpResponse.statusCode == 404 {
                return .noRelease
            }
            guard httpResponse.statusCode == 200 else {
                return .failed("HTTP \(httpResponse.statusCode)")
            }

            let decoded = try JSONDecoder().decode(GitHubReleaseResponse.self, from: data)
            let remoteVersion = Self.normalizedVersion(decoded.tagName)
            let currentVersion = Self.normalizedVersion(Self.currentAppVersion)
            guard !remoteVersion.isEmpty else {
                return .noRelease
            }

            guard Self.isVersion(remoteVersion, newerThan: currentVersion) else {
                return .upToDate
            }

            let ipaSize = decoded.assets?
                .first(where: { $0.name.lowercased().hasSuffix(".ipa") })?
                .size
            let pageURL = Self.validatedReleasePageURL(from: decoded.htmlURL)
            let trimmedTitle = decoded.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let info = AppReleaseInfo(
                version: remoteVersion,
                title: trimmedTitle,
                body: (decoded.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                releasePageURL: pageURL,
                publishedAt: decoded.publishedAt,
                fileSizeBytes: ipaSize
            )
            return .updateAvailable(info)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    nonisolated static func validatedReleasePageURL(from raw: String) -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com" else {
            return githubReleasesPageURL
        }
        let expectedPrefix = "/\(githubOwner)/\(githubRepo)/releases".lowercased()
        let pathLower = url.path.lowercased()
        guard pathLower == expectedPrefix || pathLower.hasPrefix(expectedPrefix + "/") else {
            return githubReleasesPageURL
        }
        return url
    }

    nonisolated static func normalizedVersion(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasPrefix("v") || result.hasPrefix("V") {
            result.removeFirst()
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let lhs = parseSemVer(candidate)
        let rhs = parseSemVer(current)
        let count = max(lhs.numbers.count, rhs.numbers.count)
        for index in 0..<count {
            let l = index < lhs.numbers.count ? lhs.numbers[index] : 0
            let r = index < rhs.numbers.count ? rhs.numbers[index] : 0
            if l != r {
                return l > r
            }
        }
        // Equal core version numbers: stable release > prerelease; compare prerelease tokens lexically/numerically.
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, .some):
            return true
        case (.some, nil), (nil, nil):
            return false
        case (.some(let lp), .some(let rp)):
            return comparePrerelease(lp, rp) > 0
        }
    }

    private nonisolated static func parseSemVer(_ raw: String) -> (numbers: [Int], prerelease: String?) {
        let clean = normalizedVersion(raw)
        let withoutBuild = clean.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? clean
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreStr = String(parts[0])
        let numbers = coreStr.split(separator: ".").map { token -> Int in
            let digits = token.prefix { $0.isNumber }
            return Int(digits) ?? 0
        }
        let prerelease: String? = (parts.count > 1 && !parts[1].isEmpty) ? String(parts[1]) : nil
        return (numbers, prerelease)
    }

    private nonisolated static func comparePrerelease(_ lhs: String, _ rhs: String) -> Int {
        let lTokens = lhs.split(separator: ".").map(String.init)
        let rTokens = rhs.split(separator: ".").map(String.init)
        let count = max(lTokens.count, rTokens.count)
        for index in 0..<count {
            if index >= lTokens.count { return -1 }
            if index >= rTokens.count { return 1 }
            let l = lTokens[index]
            let r = rTokens[index]
            if let li = Int(l), let ri = Int(r) {
                if li != ri { return li < ri ? -1 : 1 }
            } else {
                let cmp = l.compare(r, options: .caseInsensitive)
                if cmp != .orderedSame {
                    return cmp == .orderedAscending ? -1 : 1
                }
            }
        }
        return 0
    }
}
