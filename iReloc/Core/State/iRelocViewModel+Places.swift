import Foundation
import GeoKit

// MARK: - Favorites, Recents & Search History
extension iRelocViewModel {
    /// Shortcuts offer favorites and routes by name, so both saves report the change.
    func persistFavorites() {
        store.saveFavorites(favorites)
        onShortcutItemsChanged?()
    }

    func persistSavedRoutes() {
        store.saveSavedRoutes(savedRoutes)
        onShortcutItemsChanged?()
    }

    private static func isSamePlace(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Bool {
        abs(lat1 - lat2) < 1e-4 && abs(lon1 - lon2) < 1e-4
    }

    private func favoriteIndex(at location: TargetLocation) -> Int? {
        favorites.firstIndex { Self.isSamePlace($0.latitude, $0.longitude, location.latitude, location.longitude) }
    }

    /// Returns nil when the name is empty or the position is out of range.
    private static func makeFavorite(
        id: UUID = UUID(), name: String, subtitle: String?, group: String?, note: String?, location: TargetLocation
    ) -> FavoriteLocation? {
        func cleaned(_ text: String?) -> String? {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }
        let request = CoordinateRequest(
            latitude: location.latitude, longitude: location.longitude, altitude: location.altitude
        )
        guard let name = cleaned(name), let valid = request.location(defaultAltitude: 10) else { return nil }
        return FavoriteLocation(
            id: id, name: name, subtitle: cleaned(subtitle), group: cleaned(group), note: cleaned(note),
            latitude: valid.latitude, longitude: valid.longitude, altitude: valid.altitude
        )
    }

    public var favoriteGroups: [String] {
        let groups = favorites.compactMap { $0.group?.trimmingCharacters(in: .whitespacesAndNewlines) }
        return Set(groups.filter { !$0.isEmpty })
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public var isCurrentInspectedFavorite: Bool {
        favoriteIndex(at: inspectedLocation) != nil
    }

    public func toggleFavoriteForInspected() {
        let location = inspectedLocation
        if let index = favoriteIndex(at: location) {
            favorites.remove(at: index)
        } else {
            favorites.insert(
                FavoriteLocation(
                    name: selectedPlaceName,
                    subtitle: selectedPlaceAddress,
                    latitude: location.latitude,
                    longitude: location.longitude,
                    altitude: location.altitude
                ),
                at: 0
            )
        }
        persistFavorites()
    }

    public func addFavorite(
        name: String,
        subtitle: String? = nil,
        group: String? = nil,
        note: String? = nil,
        location: TargetLocation
    ) {
        guard let favorite = Self.makeFavorite(
            name: name, subtitle: subtitle, group: group, note: note, location: location
        ) else { return }
        if let index = favoriteIndex(at: location) { favorites.remove(at: index) }
        favorites.insert(favorite, at: 0)
        persistFavorites()
    }

    public func saveCurrentAsFavorite(name: String, group: String? = nil, note: String? = nil) {
        addFavorite(
            name: name, subtitle: selectedPlaceAddress, group: group, note: note, location: inspectedLocation
        )
    }

    public func updateFavorite(
        id: UUID,
        name: String,
        subtitle: String?,
        group: String?,
        note: String?,
        latitude: Double,
        longitude: Double,
        altitude: Double
    ) {
        guard altitude.isFinite, let index = favorites.firstIndex(where: { $0.id == id }),
              let favorite = Self.makeFavorite(
                  id: id, name: name, subtitle: subtitle, group: group, note: note,
                  location: TargetLocation(latitude: latitude, longitude: longitude, altitude: altitude)
              ) else { return }
        favorites[index] = favorite
        persistFavorites()
    }

    public func deleteFavorite(id: UUID) {
        favorites.removeAll { $0.id == id }
        persistFavorites()
    }

    public func recordRecent(
        name: String,
        subtitle: String?,
        location: TargetLocation,
        kind: RecentSimulationKind = .fixed
    ) {
        recents.removeAll {
            $0.kind == kind && Self.isSamePlace($0.latitude, $0.longitude, location.latitude, location.longitude)
        }
        recents.insert(
            RecentLocation(
                name: name.isEmpty ? String(format: "%.5f, %.5f", location.latitude, location.longitude) : name,
                subtitle: subtitle,
                latitude: location.latitude,
                longitude: location.longitude,
                altitude: location.altitude,
                kind: kind
            ),
            at: 0
        )
        if recents.count > 30 {
            recents = Array(recents.prefix(30))
        }
        store.saveRecents(recents)
    }

    public func clearRecents() {
        recents.removeAll()
        store.saveRecents([])
    }

    public func recordSearchQuery(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recentSearchQueries.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        recentSearchQueries.insert(trimmed, at: 0)
        if recentSearchQueries.count > 12 {
            recentSearchQueries = Array(recentSearchQueries.prefix(12))
        }
        store.saveRecentSearches(recentSearchQueries)
    }

    public func clearSearchQueries() {
        recentSearchQueries.removeAll()
        store.saveRecentSearches([])
    }
}
