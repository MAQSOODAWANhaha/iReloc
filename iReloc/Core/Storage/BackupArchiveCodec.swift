import Foundation
import GeoKit

// MARK: - iReloc Favorites & Routes Backup Archive (JSON)

public enum iRelocBackupError: LocalizedError, Sendable {
    case unreadableFile
    case fileTooLarge
    case invalidFormat(String)
    case emptyArchive

    public var errorDescription: String? { message(in: L10n.resources()) }

    func message(in strings: L10n.Resources) -> String {
        switch self {
        case .unreadableFile:
            return strings.tr("backup.error.unreadable")
        case .fileTooLarge:
            return strings.tr("backup.error.too_large")
        case .invalidFormat(let detail):
            return strings.format("backup.error.invalid_format", detail)
        case .emptyArchive:
            return strings.tr("backup.error.empty")
        }
    }
}

public struct iRelocBackupArchive: Codable, Equatable, Sendable {
    public static let currentSchema = "ireloc.backup"
    public static let currentVersion = 1

    public var schema: String
    public var version: Int
    public var exportedAt: Date
    public var favorites: [FavoriteLocation]
    public var savedRoutes: [SavedRoute]

    public init(
        schema: String = iRelocBackupArchive.currentSchema,
        version: Int = iRelocBackupArchive.currentVersion,
        exportedAt: Date = Date(),
        favorites: [FavoriteLocation],
        savedRoutes: [SavedRoute]
    ) {
        self.schema = schema
        self.version = version
        self.exportedAt = exportedAt
        self.favorites = favorites
        self.savedRoutes = savedRoutes
    }

    private enum CodingKeys: String, CodingKey {
        case schema, version, exportedAt, favorites, savedRoutes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schema = try c.decode(String.self, forKey: .schema)
        self.version = try c.decode(Int.self, forKey: .version)
        self.exportedAt = try c.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date()
        self.favorites = try c.decodeIfPresent([FavoriteLocation].self, forKey: .favorites) ?? []
        self.savedRoutes = try c.decodeIfPresent([SavedRoute].self, forKey: .savedRoutes) ?? []
    }
}

public struct iRelocBackupImportSummary: Equatable, Sendable {
    public let addedFavorites: Int
    public let updatedFavorites: Int
    public let addedRoutes: Int
    public let updatedRoutes: Int
}

public enum iRelocBackupCodec {
    public static let maxImportBytes = 20 * 1024 * 1024 // 20 MB
    public static let maxFavoritesCount = 2_000
    public static let maxRoutesCount = 500
    public static let maxRouteVertices = 2_000
    public static let maxTextLength = 512

    private static func cleanBoundedText(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return String(trimmed.prefix(maxTextLength))
    }

    private static func simplifyPoints(_ points: [RoutePoint], maxVertices: Int) -> [RoutePoint] {
        guard points.count > maxVertices else { return points }
        var tol = 4.0
        var simplified = points
        for _ in 0..<6 {
            simplified = RouteGeometry.rdp(simplified, epsilonMeters: tol)
            if simplified.count <= maxVertices {
                return simplified
            }
            tol *= 1.8
        }
        let step = Double(simplified.count - 1) / Double(maxVertices - 1)
        var out: [RoutePoint] = []
        out.reserveCapacity(maxVertices)
        for i in 0..<(maxVertices - 1) {
            out.append(simplified[Int((Double(i) * step).rounded())])
        }
        out.append(simplified[simplified.count - 1])
        return out
    }

    public static func encode(
        favorites: [FavoriteLocation],
        savedRoutes: [SavedRoute],
        exportedAt: Date = Date()
    ) throws -> Data {
        let archive = iRelocBackupArchive(
            exportedAt: exportedAt,
            favorites: favorites,
            savedRoutes: savedRoutes
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(archive)
    }

    public static func decode(data: Data) throws -> iRelocBackupArchive {
        guard !data.isEmpty else { throw iRelocBackupError.unreadableFile }
        guard data.count <= maxImportBytes else { throw iRelocBackupError.fileTooLarge }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let raw: iRelocBackupArchive
        do {
            raw = try decoder.decode(iRelocBackupArchive.self, from: data)
        } catch {
            // Fallback for standard Date numeric timestamps if edited externally.
            let fallbackDecoder = JSONDecoder()
            do {
                raw = try fallbackDecoder.decode(iRelocBackupArchive.self, from: data)
            } catch {
                throw iRelocBackupError.invalidFormat(error.localizedDescription)
            }
        }

        guard raw.schema == iRelocBackupArchive.currentSchema else {
            throw iRelocBackupError.invalidFormat("Unsupported schema: \(raw.schema)")
        }
        guard (1...iRelocBackupArchive.currentVersion).contains(raw.version) else {
            throw iRelocBackupError.invalidFormat("Unsupported backup version: \(raw.version)")
        }

        let validFavorites: [FavoriteLocation] = raw.favorites.prefix(maxFavoritesCount).compactMap { fav in
            guard let name = cleanBoundedText(fav.name),
                  fav.latitude.isFinite, fav.longitude.isFinite,
                  (-90.0...90.0).contains(fav.latitude),
                  (-180.0...180.0).contains(fav.longitude) else {
                return nil
            }
            let alt = fav.altitude.isFinite ? min(50_000.0, max(-500.0, fav.altitude)) : 10.0
            return FavoriteLocation(
                id: fav.id,
                name: name,
                subtitle: cleanBoundedText(fav.subtitle),
                group: cleanBoundedText(fav.group),
                note: cleanBoundedText(fav.note),
                latitude: fav.latitude,
                longitude: fav.longitude,
                altitude: alt
            )
        }

        let validRoutes: [SavedRoute] = raw.savedRoutes.prefix(maxRoutesCount).compactMap { route in
            guard let name = cleanBoundedText(route.name) else { return nil }
            let rawCleanPoints: [RoutePoint] = route.points.compactMap { pt in
                guard pt.latitude.isFinite, pt.longitude.isFinite,
                      (-90.0...90.0).contains(pt.latitude),
                      (-180.0...180.0).contains(pt.longitude) else {
                    return nil
                }
                let alt = pt.altitude.isFinite ? min(50_000.0, max(-500.0, pt.altitude)) : 10.0
                return RoutePoint(latitude: pt.latitude, longitude: pt.longitude, altitude: alt)
            }
            guard rawCleanPoints.count >= 2 else { return nil }
            let cleanPoints = simplifyPoints(rawCleanPoints, maxVertices: maxRouteVertices)
            let cleanWaypoints: [RouteWaypoint] = route.waypoints.prefix(128).compactMap { wp in
                guard wp.latitude.isFinite, wp.longitude.isFinite,
                      (-90.0...90.0).contains(wp.latitude),
                      (-180.0...180.0).contains(wp.longitude) else {
                    return nil
                }
                let alt = wp.altitude.isFinite ? min(50_000.0, max(-500.0, wp.altitude)) : 10.0
                return RouteWaypoint(
                    id: wp.id,
                    name: cleanBoundedText(wp.name) ?? "",
                    latitude: wp.latitude,
                    longitude: wp.longitude,
                    altitude: alt
                )
            }
            let dist = RouteGeometry.totalDistance(of: cleanPoints)
            guard dist >= 1.0 else { return nil }
            return SavedRoute(
                id: route.id,
                name: name,
                waypoints: cleanWaypoints,
                points: cleanPoints,
                preset: route.preset,
                speedMetersPerSecond: max(0.3, min(50.0, route.speedMetersPerSecond.isFinite ? route.speedMetersPerSecond : route.preset.defaultSpeedMps)),
                loopMode: route.loopMode,
                totalDistanceMeters: dist,
                isFreehand: route.isFreehand,
                targetDistanceMeters: route.targetDistanceMeters.flatMap { ($0.isFinite && $0 >= 10.0) ? $0 : nil },
                targetLaps: route.targetLaps.flatMap { $0 >= 1 ? $0 : nil },
                createdAt: route.createdAt
            )
        }

        guard !validFavorites.isEmpty || !validRoutes.isEmpty else {
            throw iRelocBackupError.emptyArchive
        }

        return iRelocBackupArchive(
            schema: raw.schema,
            version: raw.version,
            exportedAt: raw.exportedAt,
            favorites: validFavorites,
            savedRoutes: validRoutes
        )
    }

    public static func decode(fileURL: URL) throws -> iRelocBackupArchive {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }
        let data = try readBackupData(from: fileURL)
        return try decode(data: data)
    }

    private static func readBackupData(from fileURL: URL) throws -> Data {
        func loadDirect(_ url: URL) throws -> Data {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            if let size = (attrs?[.size] as? NSNumber)?.intValue, size > maxImportBytes {
                throw iRelocBackupError.fileTooLarge
            }
            let data = try Data(contentsOf: url)
            if data.count > maxImportBytes {
                throw iRelocBackupError.fileTooLarge
            }
            return data
        }

        do {
            return try loadDirect(fileURL)
        } catch let backupErr as iRelocBackupError {
            throw backupErr
        } catch {
            var coordError: NSError?
            var result: Result<Data, Error>?
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(readingItemAt: fileURL, options: [], error: &coordError) { readableURL in
                do {
                    result = .success(try loadDirect(readableURL))
                } catch {
                    result = .failure(error)
                }
            }
            if let result {
                switch result {
                case .success(let data):
                    return data
                case .failure(let err as iRelocBackupError):
                    throw err
                case .failure:
                    throw iRelocBackupError.unreadableFile
                }
            }
            throw iRelocBackupError.unreadableFile
        }
    }

    private static let filenameDateFormatterLock = NSLock()
    private static let filenameDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd_HHmm"
        return df
    }()

    public static func writeTemporaryBackupFile(data: Data, date: Date = Date()) throws -> URL {
        filenameDateFormatterLock.lock()
        let stamp = filenameDateFormatter.string(from: date)
        filenameDateFormatterLock.unlock()
        let filename = "iReloc_Backup_\(stamp).json"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iRelocBackupExport", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
        return url
    }
}
