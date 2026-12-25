// SPDX-License-Identifier: GPL-3.0-only
import Foundation

@main
struct FavoriteFoldersSelfTest {
    private typealias Object = [String: Any]

    @MainActor static func main() async throws {
        func check(_ ok: Bool, _ name: String) throws {
            if !ok { throw HGError.message("FAIL favorite-folder-" + name) }
        }
        let ownerID = "7000000000000000001"
        let folderID: Int64 = 9_123_456_789_012_345_678
        let ids = (1...23).map { String(7_000_000_000_000_000_000 + $0) }
        let visible = Set(ids + ["72"])
        let expected = FavoriteFolder(id: String(folderID), name: "周末", seriesIDs: Set(ids))
        let empty: Object = ["folder_id": 13, "folder_name": "空夹", "item_count": 0, "items": NSNull()]
        let emptyFolder = FavoriteFolder(id: "13", name: "空夹", seriesIDs: [])
        let listPath = "/reading/distribution/bookshelf_folder/list/v1/"
        let detailPath = "/reading/distribution/bookshelf_folder/detail/v1/"

        // Synthetic IDs, with the directory, lightweight detail and 20+3 response shapes seen on 7.4.9.32.
        func folder(_ members: [String], count: Int = 23, next: Int = 0, detailed: Bool = false) -> Object {
            let items = members.map { id -> Object in
                var row: Object = ["item_id": id, "book_type": 2]
                if detailed { row["video_detail"] = ["video_data": ["series_id": id]] }
                return row
            }
            return ["folder_id": folderID, "folder_name": "周末", "item_count": count, "items": items,
                    "has_all_items": false, "has_more": next > 0, "next_offset": next]
        }
        func directory(_ rows: [Object]) -> Object {
            ["folders": rows, "folder_count": rows.count, "has_more": false, "next_offset": 0]
        }
        var paths = [String](), requests = [Object]()
        func read(_ pages: [Object], shelf: Set<String>? = nil) async throws -> [FavoriteFolder] {
            paths = []; requests = []
            return try await FavoriteFolderReader.read(ownerID: ownerID, visibleIDs: shelf ?? visible) { path, body in
                guard requests.count < pages.count else { fatalError("Unexpected request \(path)") }
                let page = pages[requests.count]
                paths.append(path)
                // Inspect outgoing numbers directly; ProtocolJSON.object quotes 19-digit response IDs.
                requests.append(try JSONSerialization.jsonObject(with: body) as? Object ?? [:])
                return try ProtocolJSON.object(ProtocolJSON.data(["data": page]))
            }
        }

        let full = try await read([directory([folder(ids), empty])])
        try check(full == [expected, emptyFolder] && paths == [listPath], "complete-lightweight-directory")
        try check(requests[0]["offset"] as? Int == 0 && requests[0]["count"] as? Int == -1 &&
                  requests[0]["preview_items_limit"] as? Int == -1 && requests[0]["target_id"] == nil &&
                  requests[0]["has_detail"] as? Bool == false, "directory-body")
        try check(try await read([directory([empty])], shelf: []) == [emptyFolder], "empty-shelf")
        try check(try await read([["folder_count": 0, "folders": NSNull()]]) == [], "empty-directory")

        let preview = directory([folder(Array(ids.prefix(4)))])
        try check(try await read([preview, folder(ids)]) == [expected], "preview-to-light-detail")
        try check(paths == [listPath, detailPath] && requests[1]["folder_id"] as? Int64 == folderID &&
                  requests[1]["target_id"] as? String == ownerID && requests[1]["limit"] as? Int == -1 &&
                  requests[1]["offset"] as? Int == 0 && requests[1]["has_detail"] as? Bool == false, "detail-body")
        let first = folder(Array(ids.prefix(20)), next: 20, detailed: true)
        let last = folder(Array(ids.suffix(3)), detailed: true)
        let stale = folder(Array(ids.prefix(3)) + ["72"])
        try check(try await read([preview, stale, first, last]) == [expected], "full-pages-replace-stale-snapshot")
        try check(requests.compactMap { $0["offset"] as? Int } == [0, 0, 0, 20] &&
                  requests.compactMap { $0["limit"] as? Int } == [-1, 20, 20] &&
                  requests.compactMap { $0["has_detail"] as? Bool } == [false, false, true, true], "restart-and-advance")

        let pageOne: Object = ["folders": [folder(["72"], count: 1)], "folder_count": 2, "has_more": true, "next_offset": 31]
        let pageTwo: Object = ["folders": [empty], "folder_count": 2, "has_more": false]
        let directoryPages = try await read([pageOne, pageTwo])
        try check(directoryPages.map(\.id) == [String(folderID), "13"] && requests[1]["offset"] as? Int == 31 &&
                  requests[1]["count"] as? Int == 20 && requests[1]["preview_items_limit"] as? Int == 4 &&
                  requests[1]["has_detail"] as? Bool == true, "directory-cursor")
        let mixed: Object = ["folder_id": folderID, "item_count": 3, "items": [
            ["item_id": "72", "post_detail": [:]], ["item_id": ids[0], "video_detail": [:]], ["item_id": "404"]
        ] as [Object]]
        let filtered = try await read([preview, mixed])[0]
        try check(filtered.seriesIDs == [ids[0]] && filtered.partial && !filtered.detailUnavailable, "post-and-off-shelf")
        let malformed = directory([folder(Array(ids.dropLast()) + ["bad"]), empty])
        try check(try await read([malformed, folder(ids)]) == full, "broken-preview-refetches-only-its-own-members")
        let cleared = try await read([preview, stale, folder([], count: 0)])[0]
        try check(cleared.seriesIDs.isEmpty && !cleared.partial && !cleared.detailUnavailable, "confirmed-empty")

        for short in [folder([]), folder(Array(ids.suffix(2))), folder(Array(ids.suffix(2)) + [ids[0]]), folder([], count: 0)] {
            let row = try await read([preview, stale, first, short])[0]
            try check(row.partial && row.detailUnavailable && !row.seriesIDs.contains("72"), "incomplete-final-page")
        }
        let wrong: Object = ["folder_id": 99, "items": [["item_id": "72"]]]
        let repeated: Object = ["folder_id": 15, "items": [["item_id": "72"]], "has_more": true, "next_offset": 0]
        let second: Object = ["folder_id": 15, "folder_name": "周末", "item_count": 2]
        let groups = directory([folder([]), second, empty])
        let broken = try await read([groups, wrong, repeated])
        try check(broken[0].detailUnavailable && broken[0].seriesIDs.isEmpty && broken[1].detailUnavailable &&
                  broken[1].seriesIDs == ["72"] && broken[2] == emptyFolder, "failure-isolated-by-id")
        let changed = try await read([preview, first, folder([], count: 0)])[0]
        try check(changed.detailUnavailable && changed.seriesIDs == Set(ids.prefix(20)), "changed-total-on-next-page")
        let invalidPages: [Object] = [[:], ["folders": [[:]]], ["folders": [], "folder_count": 1],
                                      ["folders": [], "has_more": true, "next_offset": 0], directory([empty, empty]),
                                      ["folders": NSNull(), "folder_count": false]]
        for data in invalidPages {
            let invalid = try? await read([data])
            try check(invalid == nil, "malformed-directory")
        }

        var count = 0
        let offline = try await FavoriteFolderReader.read(ownerID: ownerID, visibleIDs: visible) { path, _ in
            count += 1
            if path == listPath { return ["data": groups] }
            throw URLError(.notConnectedToInternet)
        }
        try check(count == 2 && offline.map(\.detailUnavailable) == [true, true, false], "offline-stops-detail-reads")
        let many = (1...51).map { ["folder_id": $0, "folder_name": "同名夹", "item_count": 1] as Object }
        count = 0
        let limited = try await FavoriteFolderReader.read(ownerID: ownerID, visibleIDs: visible) { path, _ in
            count += 1
            if path == listPath { return ["data": directory(many)] }
            return ["data": ["folder_id": count - 1, "items": [["item_id": "72"]]] as Object]
        }
        try check(count == 50 && limited.count == 51 && limited.prefix(49).allSatisfy { $0.seriesIDs == ["72"] } &&
                  limited.suffix(2).allSatisfy(\.detailUnavailable), "shared-request-budget")
        do {
            _ = try await FavoriteFolderReader.read(ownerID: ownerID, visibleIDs: visible) { path, _ in
                if path == listPath { return ["data": groups] }
                throw CancellationError()
            }
            throw HGError.message("FAIL favorite-folder-cancellation")
        } catch is CancellationError {}
        try checkFavoriteFolderCache()
        print("PASS favorite folders: directory, exact IDs, 23 members, 20+3 paging, partial reads, cancellation and cache")
    }
}
