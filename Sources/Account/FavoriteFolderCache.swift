// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Membership belongs to the verified cloud shelf, never to a matching local favorite.
struct FavoriteFolderCache {
    private(set) var folders: [FavoriteFolder] = []
    private(set) var unavailable = false

    /// A confirmed removal is final. A missing ID in a display window might just be beyond its limit.
    mutating func retain(on shelf: Set<String>, fullShelf: Bool = false) {
        for index in folders.indices where !folders[index].seriesIDs.isSubset(of: shelf) {
            folders[index].seriesIDs.formIntersection(shelf)
            if !fullShelf { folders[index].partial = true }
        }
    }

    /// A missing directory preserves the previous snapshot. An empty directory clears it.
    mutating func update(_ directory: [FavoriteFolder]?, on shelf: Set<String>) {
        unavailable = directory == nil
        if let directory {
            let previous = Dictionary(folders.map { ($0.id, $0.seriesIDs) }, uniquingKeysWith: { first, _ in first })
            folders = directory.map { row in
                guard row.detailUnavailable else { return row }
                var result = row
                result.seriesIDs.formUnion(previous[row.id] ?? [])
                result.partial = true
                return result
            }
        }
        retain(on: shelf)
    }
}
