import Foundation

/// Combines a backup with the items already on the device. Only an item with the same ID is
/// updated. Anything else is added unless the device already has it, so no other item is lost.
enum BackupArchiveMerge {
    struct Result<Item> {
        var items: [Item]
        var added = 0
        var updated = 0
    }

    static func favorites(_ incoming: [FavoriteLocation], into existing: [FavoriteLocation]) -> Result<FavoriteLocation> {
        merge(incoming, into: existing, id: \.id, isSame: isSame)
    }

    static func routes(_ incoming: [SavedRoute], into existing: [SavedRoute]) -> Result<SavedRoute> {
        merge(incoming, into: existing, id: \.id, isSame: isSame)
    }

    // Imports up to 1.0.2 could leave two items with one ID. Deleting either removed both.
    // Copies are dropped, and different items are kept under a new ID.

    static func repairingIDs(_ favorites: [FavoriteLocation]) -> [FavoriteLocation] {
        repairingIDs(favorites, id: \.id, isSame: isSame)
    }

    static func repairingIDs(_ routes: [SavedRoute]) -> [SavedRoute] {
        repairingIDs(routes, id: \.id, isSame: isSame)
    }

    // MARK: - Content

    private static func isSame(_ lhs: FavoriteLocation, _ rhs: FavoriteLocation) -> Bool {
        var rhs = rhs
        rhs.id = lhs.id
        return lhs == rhs
    }

    /// A backup rounds the date to seconds and measures the length again from the same points.
    private static func isSame(_ lhs: SavedRoute, _ rhs: SavedRoute) -> Bool {
        var rhs = rhs
        rhs.id = lhs.id
        rhs.createdAt = lhs.createdAt
        rhs.totalDistanceMeters = lhs.totalDistanceMeters
        return lhs == rhs
    }

    // MARK: - Shared rules

    private static func repairingIDs<Item>(
        _ items: [Item], id: WritableKeyPath<Item, UUID>, isSame: (Item, Item) -> Bool
    ) -> [Item] {
        var seen: [UUID: [Item]] = [:]
        return items.compactMap { item in
            let sameID = seen[item[keyPath: id], default: []]
            guard !sameID.contains(where: { isSame($0, item) }) else { return nil }
            seen[item[keyPath: id], default: []].append(item)
            guard !sameID.isEmpty else { return item }
            var copy = item
            copy[keyPath: id] = UUID()
            return copy
        }
    }

    private static func merge<Item>(
        _ incoming: [Item], into existing: [Item],
        id: WritableKeyPath<Item, UUID>, isSame: (Item, Item) -> Bool
    ) -> Result<Item> {
        let incoming = repairingIDs(incoming, id: id, isSame: isSame)
        let existing = repairingIDs(existing, id: id, isSame: isSame)
        let positions = Dictionary(uniqueKeysWithValues: existing.enumerated().map { ($1[keyPath: id], $0) })
        // An item that its own ID claims cannot also stand in for another one.
        var unclaimed = Set(existing.indices).subtracting(incoming.compactMap { positions[$0[keyPath: id]] })

        var result = Result(items: existing)
        for item in incoming {
            if let position = positions[item[keyPath: id]] {
                guard !isSame(existing[position], item) else { continue }
                result.items[position] = item
                result.updated += 1
            } else if let copy = unclaimed.first(where: { isSame(existing[$0], item) }) {
                unclaimed.remove(copy)
            } else {
                result.items.append(item)
                result.added += 1
            }
        }
        return result
    }
}
