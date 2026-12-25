// SPDX-License-Identifier: GPL-3.0-only
import Foundation

func checkFavoriteFolderCache() throws {
    var cache = FavoriteFolderCache()
    let weekend = FavoriteFolder(id: "12", name: "周末", seriesIDs: ["101", "102"])
    let shared = FavoriteFolder(id: "13", name: "周末", seriesIDs: ["101", "103"])
    let shelf: Set<String> = ["101", "102", "103", "104"]
    cache.update([weekend, shared], on: shelf)
    cache.update(nil, on: shelf)
    precondition(cache.unavailable && cache.folders == [weekend, shared])

    // Confirmed removals clear every matching membership, including a later remove/re-add.
    cache.retain(on: shelf.subtracting(["101"]), fullShelf: true)
    cache.retain(on: shelf)
    precondition(cache.folders.map(\.seriesIDs) == [["102"], ["103"]])
    precondition(!cache.folders.contains(where: \.partial))

    // A failed detail merges only that ID's surviving cache, even after a rename.
    let changed = FavoriteFolder(id: "12", name: "周六", seriesIDs: ["104"], partial: true, detailUnavailable: true)
    let empty = FavoriteFolder(id: "13", name: "周末", seriesIDs: [])
    cache.update([changed, empty], on: shelf)
    precondition(!cache.unavailable && cache.folders[0].seriesIDs == ["102", "104"])
    precondition(cache.folders[0].name == "周六" && cache.folders[0].partial && cache.folders[1] == empty)
    let data = try JSONEncoder().encode(cache.folders)
    let restored = try JSONDecoder().decode([FavoriteFolder].self, from: data)
    precondition(restored == cache.folders)
    cache.update(nil, on: ["104"])
    precondition(cache.folders[0].seriesIDs == ["104"])
    cache.update([], on: shelf)
    precondition(cache.folders.isEmpty && !cache.unavailable)

    let initial = (1...200).map(String.init)
    let expanded = ["201"] + initial
    let last = FavoriteFolder(id: "14", name: "已完结", seriesIDs: ["200"])
    cache.update([last], on: Set(initial))
    precondition(!AccountRules.favoriteWindow(expanded, checking: "201").contains("200"))
    cache.retain(on: Set(expanded), fullShelf: true)
    cache.retain(on: Set(initial), fullShelf: true)
    precondition(cache.folders == [last])
}
