import Foundation
import GeoKit

/// Combines a backup with the items already on the device. Nothing on the device is removed,
/// each device item takes at most one update, and the merge never repeats an ID.
enum BackupArchiveMerge {
    struct Result<Item> {
        var items: [Item]
        var added = 0
        var updated = 0
    }

    static func favorites(_ incoming: [FavoriteLocation], into existing: [FavoriteLocation]) -> Result<FavoriteLocation> {
        merge(incoming, into: existing, id: \.id) { old, new in
            old.name == new.name && RouteGeometry.distanceMeters(
                lat1: old.latitude, lon1: old.longitude, lat2: new.latitude, lon2: new.longitude
            ) < 10
        }
    }

    static func routes(_ incoming: [SavedRoute], into existing: [SavedRoute]) -> Result<SavedRoute> {
        merge(incoming, into: existing, id: \.id) { old, new in
            guard old.name == new.name,
                  let oldFirst = old.points.first, let oldLast = old.points.last,
                  let newFirst = new.points.first, let newLast = new.points.last else { return false }
            return abs(old.totalDistanceMeters - new.totalDistanceMeters) < 5
                && RouteGeometry.distanceMeters(from: oldFirst, to: newFirst) < 10
                && RouteGeometry.distanceMeters(from: oldLast, to: newLast) < 10
        }
    }

    private static func merge<Item: Equatable>(
        _ incoming: [Item], into existing: [Item],
        id: WritableKeyPath<Item, UUID>, isSimilar: (Item, Item) -> Bool
    ) -> Result<Item> {
        // Earlier imports could leave two items with one ID. Keep both if they differ.
        var seen: [UUID: [Item]] = [:]
        let distinct = incoming.compactMap { item -> Item? in
            let sameID = seen[item[keyPath: id], default: []]
            guard !sameID.contains(item) else { return nil }
            seen[item[keyPath: id], default: []].append(item)
            guard !sameID.isEmpty else { return item }
            var copy = item
            copy[keyPath: id] = UUID()
            return copy
        }

        // Settle every ID before comparing contents. Otherwise an item could take the place
        // of a similar one whose own update comes later in the backup.
        var unmatched: [UUID: Int] = [:]
        for (index, item) in existing.enumerated() where unmatched[item[keyPath: id]] == nil {
            unmatched[item[keyPath: id]] = index
        }
        var targets = distinct.map { unmatched[$0[keyPath: id]] }
        var taken = Set(targets.compactMap { $0 })
        for (position, item) in distinct.enumerated() where targets[position] == nil {
            guard let index = existing.indices.first(where: {
                !taken.contains($0) && isSimilar(existing[$0], item)
            }) else { continue }
            targets[position] = index
            taken.insert(index)
        }

        var result = Result(items: existing)
        for (item, target) in zip(distinct, targets) {
            guard let target else {
                result.items.append(item)
                result.added += 1
                continue
            }
            if result.items[target] != item {
                result.items[target] = item
                result.updated += 1
            }
        }
        return result
    }
}
