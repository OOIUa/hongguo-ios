// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CoreFoundation

/// A folder references existing cloud favorites. A series can appear in multiple folders.
struct FavoriteFolder: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String
    var seriesIDs: Set<String>
    var partial = false
    var detailUnavailable = false
}

enum FavoriteFolderReader {
    private typealias Object = [String: Any]
    private static let invalid = HGError.message("收藏夹数据格式不完整")

    /// Only list and detail are read. The account transport handles compression and authentication.
    @MainActor static func read(ownerID: String, visibleIDs: Set<String>,
                                post: @MainActor (String, Data) async throws -> [String: Any]) async throws -> [FavoriteFolder] {
        try Task.checkCancellation()
        guard AccountRules.businessID(ownerID) != nil else { throw invalid }
        var remaining = 50
        func page(_ kind: String, _ body: Object) async throws -> Object {
            try Task.checkCancellation()
            guard remaining > 0 else { throw invalid }
            remaining -= 1
            let response = try await post("/reading/distribution/bookshelf_folder/\(kind)/v1/", ProtocolJSON.data(body))
            try Task.checkCancellation()
            guard let data = response["data"] as? Object else { throw invalid }
            return data
        }

        // A truncated directory must never replace the last complete one.
        var directory = [Entry](), seen = Set<Int64>()
        var offset: Int64 = 0, total: Int?
        while true {
            let first = offset == 0
            let data = try await page("list", ["offset": offset, "count": first ? -1 : 20,
                                               "has_detail": !first, "preview_items_limit": first ? -1 : 4])
            let count = try number(data["folder_count"])
            if let total, let count, total != count { throw invalid }
            total = total ?? count
            let rows = data["folders"] as? [Object]
            guard rows != nil || (count == 0 && missing(data["folders"])) else { throw invalid }
            for row in rows ?? [] {
                let entry = try Entry(row, visibleIDs: visibleIDs)
                guard seen.insert(entry.id).inserted, directory.count < 500 else { throw invalid }
                directory.append(entry)
            }
            guard let next = try nextOffset(data, after: offset) else { break }
            offset = next
        }
        if let total, directory.count != total { throw invalid }

        var folders = [FavoriteFolder]()
        for entry in directory {
            try Task.checkCancellation()
            if !entry.needsDetail || visibleIDs.isEmpty {
                folders.append(entry.preview)
                continue
            }
            var verified = Members()
            var expected = entry.count, paged = false
            var result = entry.preview
            result.detailUnavailable = true
            offset = 0
            do {
                while remaining > 0 {
                    let data = try await page("detail", ["folder_id": entry.id, "target_id": ownerID,
                                                         "offset": offset, "limit": paged ? 20 : -1, "has_detail": paged])
                    guard let folderID = try number(data["folder_id"]), folderID == entry.id else { throw invalid }
                    let count = try number(data["item_count"])
                    if offset > 0, let expected, let count, expected != count { throw invalid }
                    expected = count ?? expected
                    let before = verified.ids.count
                    verified.add(data, visibleIDs: visibleIDs)
                    if offset > 0 && verified.ids.count == before { throw invalid }
                    if let next = try nextOffset(data, after: offset) {
                        offset = next
                        paged = true
                    } else if verified.complete(data, expected: expected, paged: paged) {
                        result.seriesIDs = verified.videos
                        result.partial = verified.ids.count != verified.videos.count
                        result.detailUnavailable = false
                        break
                    } else {
                        if paged { break }
                        // A full page starting at zero replaces the lightweight snapshot.
                        verified = Members()
                        paged = true
                    }
                }
            } catch {
                try Task.checkCancellation()
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                // A failed folder does not invalidate its siblings. Stop further requests if offline.
                if error is URLError { remaining = 0 }
            }
            if result.detailUnavailable { result.seriesIDs.formUnion(verified.videos) }
            folders.append(result)
        }
        return folders
    }

    private struct Entry {
        let id: Int64
        let count: Int?
        let preview: FavoriteFolder
        let needsDetail: Bool

        init(_ row: Object, visibleIDs: Set<String>) throws {
            guard let folderID = try number(row["folder_id"]), folderID > 0,
                  let rawName = row["folder_name"] as? String else { throw invalid }
            let name = rawName.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw invalid }
            id = Int64(folderID)
            count = try number(row["item_count"])
            var members = Members()
            members.add(row, visibleIDs: visibleIDs)
            needsDetail = ProtocolJSON.bool(row["has_more"]) || !members.complete(row, expected: count)
            preview = FavoriteFolder(id: String(id), name: String(name.prefix(128)), seriesIDs: members.videos,
                                     partial: needsDetail || members.ids.count != members.videos.count)
        }
    }

    // Posts and items beyond the local shelf count toward completeness, but never add a poster.
    private struct Members {
        var ids = Set<String>()
        var videos = Set<String>()
        var malformed = false

        mutating func add(_ row: Object, visibleIDs: Set<String>) {
            guard !missing(row["items"]) else { return }
            guard let items = row["items"] as? [Any] else { malformed = true; return }
            for value in items {
                guard let item = value as? Object, !isBoolean(item["item_id"]),
                      let id = ProtocolJSON.identifier(item["item_id"]) else { malformed = true; continue }
                ids.insert(id)
                if !missing(item["post_detail"]) && missing(item["video_detail"]) { continue }
                if visibleIDs.contains(id) { videos.insert(id) }
            }
        }

        func complete(_ data: Object, expected: Int?, paged: Bool = false) -> Bool {
            if malformed { return false }
            // has_all_items was false for both a 4-item preview and the full 23-ID list.
            if let expected { return ids.count == expected }
            return !missing(data["items"]) && (paged || ProtocolJSON.bool(data["has_all_items"]))
        }
    }

    private static func missing(_ raw: Any?) -> Bool { raw == nil || raw is NSNull }

    private static func isBoolean(_ raw: Any?) -> Bool {
        guard let number = raw as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func number(_ raw: Any?) throws -> Int? {
        if missing(raw) { return nil }
        guard !isBoolean(raw), let value = Int(ProtocolJSON.text(raw)), value >= 0 else { throw invalid }
        return value
    }

    private static func nextOffset(_ data: Object, after offset: Int64) throws -> Int64? {
        switch ProtocolJSON.text(data["has_more"]).lowercased() {
        case "1", "true":
            guard let next = try number(data["next_offset"]), next > offset else { throw invalid }
            return Int64(next)
        case "0", "false": return nil
        default:
            guard missing(data["has_more"]) else { throw invalid }
            return nil
        }
    }
}
