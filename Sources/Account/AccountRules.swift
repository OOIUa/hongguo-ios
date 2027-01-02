// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CoreFoundation

/// Counters of the signed-in account; nil when the platform does not report one.
struct AccountStats: Sendable {
    var follows: Int?
    var fans: Int?
    var likes: Int?
}

struct CloudReservation: Identifiable, Codable {
    var id: String { drama.id }
    var canOpen: Bool { online && id == Self.unprefixed(id) }
    let drama: Drama
    let online: Bool
    let publishText: String
    /// `schedule_publish_time` in milliseconds; absent in data saved before 0.1.22.
    var publishAt: Int64?
    /// The list item's write identifier can differ from the playable drama ID.
    var itemID: String? = nil
    var itemType: Int? = nil

    func matches(_ id: String) -> Bool {
        let lookupID = Self.unprefixed(id)
        return Self.unprefixed(self.id) == lookupID || itemID == id || itemID == lookupID
    }

    static func unprefixed(_ id: String) -> String {
        id.hasPrefix("reservation:") ? String(id.dropFirst("reservation:".count)) : id
    }

    struct CancellationTarget {
        let itemID: String
        let online: Bool
        let displayID: String
        let isShortPlayCandidate: Bool
    }

    /// Preserve a cached wire ID when the same reservation moves into the online category.
    static func cancellationTarget(_ id: String, cached: [Self], fresh: [Self]) -> CancellationTarget? {
        let cachedIDs = Set(cached.filter { $0.matches(id) }.compactMap(\.itemID))
        let candidates = fresh.filter { $0.matches(id) || ($0.itemID.map(cachedIDs.contains) ?? false) }
        guard let first = candidates.first, let itemID = first.itemID,
              cachedIDs.isEmpty || cachedIDs == [itemID],
              candidates.allSatisfy({ $0.itemID == itemID }) else { return nil }
        let shortPlay = candidates.allSatisfy { !$0.online && ($0.itemType == nil || $0.itemType == 1) }
        return CancellationTarget(itemID: itemID, online: first.online, displayID: first.id, isShortPlayCandidate: shortPlay)
    }
}

enum AccountRules {
    private static let whitespaceAndControls = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)

    /// Account lists may contain only IDs/progress. Detail rows may also be incomplete.
    static func metadataDrama(row: [String: Any], video: [String: Any], detailBookID: String? = nil) -> Drama? {
        func first(_ values: Any?...) -> String {
            values.map { ProtocolJSON.text($0).trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
        }
        let id = detailBookID ?? first(video["series_id"], row["series_id"], row["book_id"], video["book_id"])
        guard ProtocolJSON.identifier(id) != nil else { return nil }
        let title = first(row["book_name"], row["series_title"], video["series_title"], video["book_name"], video["title"], row["title"])
        let urls = [row["thumb_url"], row["series_cover_url"], row["series_cover"], video["series_cover_url"], video["series_cover"], video["cover"], video["cover_url"], video["thumb_url"]]
        let cover = urls.compactMap { ($0 as? String).map { $0.replacingOccurrences(of: "\\/", with: "/") } }.compactMap(safeImageURL).first ?? ""
        // The shelf's drama_chapter_number can exceed the published catalogue even for completed series.
        let counts = [video["chapter_number"], row["chapter_number"], row["episode_cnt"], row["episode_count"],
                      video["episode_cnt"], video["episode_count"]]
        let count = counts.lazy.compactMap { value -> Int? in
            if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            return Int(ProtocolJSON.text(value).trimmingCharacters(in: .whitespacesAndNewlines))
        }.first { $0 > 0 } ?? 0
        return Drama(id: id, title: title, coverURL: cover,
                     summary: first(row["abstract"], row["series_intro"], video["series_intro"], video["video_desc"]), episodeCount: count)
    }

    /// Merge fields separately: a title-only detail row must not erase a known poster.
    static func mergingMetadata(_ fallback: Drama, update: Drama?) -> Drama {
        guard let update, update.id == fallback.id else { return fallback }
        func usefulTitle(_ title: String) -> Bool {
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title != "剧集" && title != "剧集 \(fallback.id)"
        }
        func cover(_ value: String) -> String { safeImageURL(value.replacingOccurrences(of: "\\/", with: "/")) ?? "" }
        return Drama(id: fallback.id, title: usefulTitle(update.title) ? update.title : fallback.title,
                     coverURL: cover(update.coverURL).isEmpty ? cover(fallback.coverURL) : cover(update.coverURL),
                     summary: update.summary.isEmpty ? fallback.summary : update.summary,
                     episodeCount: update.episodeCount > 0 ? update.episodeCount : fallback.episodeCount,
                     firstEpisodeVID: update.firstEpisodeVID.isEmpty ? fallback.firstEpisodeVID : update.firstEpisodeVID,
                     commentCount: update.commentCount > 0 ? update.commentCount : fallback.commentCount,
                     score: update.score ?? fallback.score,
                     studio: update.studio.isEmpty ? fallback.studio : update.studio)
    }

    /// Whether a cached or raw drama still lacks a real title or cover and should be enriched.
    static func needsMetadata(_ drama: Drama) -> Bool {
        let title = drama.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty || title == "剧集" || title == "剧集 \(drama.id)" ||
            drama.coverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A user refresh also checks cached positive counts, which can change as episodes come out.
    static func favoritesToEnrich(_ shelf: [Drama], reloadCounts: Bool) -> [Drama] {
        reloadCounts ? shelf : shelf.filter { $0.episodeCount <= 0 || needsMetadata($0) }
    }

    /// Retain only the current list's IDs and order. Never resurrect removed rows from cached metadata.
    /// Uses 20-ID batches (larger batches can exceed response limits or be dropped) and splits a failed batch in half.
    static func enrichDramas(_ values: [Drama], previous: [Drama],
                             batchSize: Int = 20,
                             load: ([String]) async throws -> [String: Any]) async throws -> [Drama] {
        var known = [String: Drama]()
        for drama in previous {
            known[drama.id] = known[drama.id].map { mergingMetadata(drama, update: $0) } ?? drama
        }
        var result = values.map { mergingMetadata(known[$0.id] ?? $0, update: $0) }
        var seen = Set<String>()
        let ids = values.map(\.id).filter { ProtocolJSON.identifier($0) != nil && seen.insert($0).inserted }
        let step = max(1, batchSize)

        func applyBatch(_ batch: [String], depth: Int) async throws {
            try Task.checkCancellation()
            let requested = Set(batch)
            let raw = try await load(batch)
            try Task.checkCancellation()
            var matched = 0
            for value in ProtocolJSON.array(raw["data"]) {
                let row = ProtocolJSON.dictionary(value)
                let video = ProtocolJSON.dictionary(row["video_data"] ?? row)
                // multi-detail is keyed by book_id. Its series_id can identify a different series.
                let bookID = ProtocolJSON.identifier(row["book_id"])
                guard let drama = metadataDrama(row: row, video: video, detailBookID: bookID),
                      requested.contains(drama.id) else { continue }
                matched += 1
                for index in result.indices where result[index].id == drama.id {
                    result[index] = mergingMetadata(result[index], update: drama)
                }
            }
            if matched == 0, batch.count > 1, depth < 2 {
                let mid = batch.count / 2
                try await applyBatch(Array(batch[..<mid]), depth: depth + 1)
                try await applyBatch(Array(batch[mid...]), depth: depth + 1)
            }
        }

        for start in stride(from: 0, to: ids.count, by: step) {
            let batch = Array(ids[start..<min(start + step, ids.count)])
            try await applyBatch(batch, depth: 0)
        }
        return result
    }

    /// Progress timestamps choose the resume point; older read records can still supply missing metadata.
    static func mergingHistory(_ values: [LibraryEntry], limit: Int = 200, mergePlayed: Bool = false) -> [LibraryEntry] {
        var byID = [String: LibraryEntry](), order = [String]()
        for entry in values {
            guard let old = byID[entry.id] else { byID[entry.id] = entry; order.append(entry.id); continue }
            let latest = entry.updatedAt > old.updatedAt ? entry : old
            let other = entry.updatedAt > old.updatedAt ? old : entry
            let drama = mergingMetadata(other.drama, update: latest.drama)
            let sameObservation = !latest.episodeID.isEmpty && latest.episodeID == other.episodeID &&
                latest.updatedAt == other.updatedAt && latest.position == other.position
            var merged = latest
            merged.drama = drama
            merged.completed = latest.completed || (sameObservation && other.completed)
            if mergePlayed { merged.includePlays(from: other) }
            byID[entry.id] = merged
        }
        return Array(order.compactMap { byID[$0] }.sorted { $0.updatedAt > $1.updatedAt }.prefix(limit))
    }

    // Only the shelf read immediately before a removal supplies its wire type.
    // Catalogue content_type (e.g. 1003) is a different field and is never a book_type.
    struct FavoriteShelf {
        var ids = [String]()
        var legacy = [String: Drama]()
        var bookTypes = [String: Int]()
        var ambiguous = Set<String>()
        var incomplete = false
        var canReplaceSnapshot: Bool { !incomplete && ambiguous.isEmpty }

        // Partial results can confirm presence, never absence. Preserve older
        // rows and any pending operation until its membership is known.
        func displayIDs(previous: [String], checking target: String?) -> [String] {
            var visible = ids
            if !canReplaceSnapshot {
                let seen = Set(ids)
                visible += previous.filter { !seen.contains($0) }
            }
            return AccountRules.favoriteWindow(visible, checking: target)
        }

        func contains(_ id: String) throws -> Bool {
            let present = ids.contains(id)
            guard !ambiguous.contains(id), present || !incomplete else {
                throw HGError.message("无法核对这部作品的收藏状态，请刷新收藏后重试。")
            }
            return present
        }
    }

    /// Both bookshelf/video/list and the legacy video/info can return a creator
    /// album. A preview's nested series ID must not replace the shelf's parent ID.
    static func favoriteList(_ raw: [String: Any], legacy: Bool = false) throws -> FavoriteShelf {
        guard let data = raw["data"] as? [String: Any] else { throw HGError.message("账户收藏数据格式发生变化") }
        guard let value = data["video_shelf_info"] else { throw HGError.message("账户收藏列表格式发生变化") }
        var shelf = FavoriteShelf(incomplete: ProtocolJSON.bool(data["has_more"]))
        if value is NSNull { return shelf }
        guard let rows = value as? [Any] else { throw HGError.message("账户收藏列表格式发生变化") }
        var seen = Set<String>(), times = [String: Int64]()
        func identifier(_ source: [String: Any], _ key: String) -> String? {
            func valid(_ value: Any?) -> String? {
                if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
                return ProtocolJSON.identifier(value)
            }
            let exact = valid(source[key + "_str"]), raw = valid(source[key])
            if let exact, let raw, exact != raw { shelf.ambiguous.formUnion([exact, raw]) }
            return exact ?? raw
        }
        for value in rows {
            let row = ProtocolJSON.dictionary(value)
            let video = ProtocolJSON.dictionary(row["video_data"])
            let series = identifier(row, "series_id"), book = identifier(row, "book_id")
            // An individual upload (1001) can also carry its parent's album_info.
            let content = ProtocolJSON.text(row["content_type"] ?? video["content_type"])
            let shelfID = series ?? book
            let id: String?
            if content == "1003" {
                let info = ProtocolJSON.dictionary(video["album_info"] ?? row["album_info"])
                let album = identifier(row, "album_id") ?? identifier(info, "album_id") ?? identifier(video, "album_id")
                id = album ?? shelfID ?? identifier(video, "series_id")
            } else {
                let album = content.isEmpty ? identifier(row, "album_id") : nil
                id = shelfID ?? album ?? identifier(video, "series_id") ?? identifier(video, "book_id")
            }
            guard let id else {
                shelf.incomplete = true
                continue
            }
            if let book, book != id { shelf.ambiguous.formUnion([book, id]) }
            if let series, series != id { shelf.ambiguous.formUnion([series, id]) }
            if let type = row["book_type"], !(type is NSNull) {
                if let n = type as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
                    shelf.ambiguous.insert(id)
                } else if let number = Int(ProtocolJSON.text(type)), (1...Int(Int32.max)).contains(number),
                          shelf.bookTypes[id] == nil || shelf.bookTypes[id] == number {
                    shelf.bookTypes[id] = number
                } else {
                    shelf.ambiguous.insert(id)
                }
            }
            guard seen.insert(id).inserted else { continue }
            shelf.ids.append(id)
            if legacy {
                if let drama = metadataDrama(row: row, video: video, detailBookID: id), !drama.title.isEmpty {
                    shelf.legacy[id] = drama
                }
            } else {
                let collected = ProtocolJSON.int64(row["collect_time"])
                times[id] = collected > 0 ? collected : ProtocolJSON.int64(row["last_operate_time"])
            }
        }
        guard rows.isEmpty || !shelf.ids.isEmpty else { throw HGError.message("账户收藏条目格式发生变化") }
        if !legacy { shelf.ids.sort { times[$0, default: 0] > times[$1, default: 0] } }
        return shelf
    }

    /// Check membership against the complete response, even when the UI only
    /// keeps 200 recent rows. Otherwise an older favorite may be submitted twice.
    static func favoriteWindow(_ ids: [String], checking target: String?) -> [String] {
        let visible = ids.prefix(200)
        guard let target, !visible.contains(target), ids.contains(target) else { return Array(visible) }
        return [target] + visible.prefix(199)
    }

    /// A POST is never retried. Only an acknowledged write with a stale read
    /// needs a second read. Both closures verify the account before accessing it.
    @MainActor static func updateFavorite(
        id: String, add: Bool, read: () async throws -> FavoriteShelf,
        submit: (WriteRequest) async throws -> Void
    ) async throws -> FavoriteShelf {
        guard ProtocolJSON.identifier(id) != nil else { throw HGError.message("作品编号无效") }
        let before = try await read()
        if try before.contains(id) == add { return before }
        try Task.checkCancellation()
        let bookType = add ? 2 : before.bookTypes[id] ?? 2
        try await submit(favoriteWrite(id: id, add: add, bookType: bookType, modifiedAt: Int64(Date().timeIntervalSince1970 * 1000)))
        let confirmed = try await read()
        if try confirmed.contains(id) == add { return confirmed }
        try await Task.sleep(for: .milliseconds(600))
        return try await read()
    }

    struct WriteRequest {
        let path: String
        let body: Data
        let gzip: Bool
    }

    static func favoriteWrite(id: String, add: Bool, bookType: Int = 2, modifiedAt: Int64) throws -> WriteRequest {
        var entry: [String: Any] = [
            "book_id": id, "book_type": bookType, "modify_time": modifiedAt, "video_shelf_operate_type": add ? 0 : 1,
        ]
        if !add { entry["group_name"] = "" }
        var body: [String: Any] = ["is_cancelled": false, "update_bookshelf_video_list": [entry]]
        if add {
            body["shark_extra"] = [
                "enter_from": "RootView", "previous_page": "", "page_list": "RootView",
                "is_active_behavior": "true", "inactive_type": "0",
            ]
        }
        return try WriteRequest(path: "/reading/bookapi/bookshelf/video/update/v", body: ProtocolJSON.data(body), gzip: true)
    }

    enum ReservationSource {
        case standard, shortPlayCalendar

        static func calendar(tags: [String]) -> Self {
            // The mixed upcoming board puts the format first. Genre tags alone do not identify a live-action drama.
            guard tags.first == "真人剧" else { return .standard }
            let otherTypes = ["漫剧", "漫画", "动漫", "动画", "AI", "合集"]
            let excluded = tags.contains { tag in otherTypes.contains { tag.uppercased().contains($0) } }
            return excluded ? .standard : .shortPlayCalendar
        }
    }

    /// Select one write before submitting. Never follow a refused or uncertain write with a different endpoint.
    static func reservationWrite(id: String, source: ReservationSource,
                                 cancelling target: CloudReservation.CancellationTarget? = nil) throws -> WriteRequest {
        let numeric = Int64(id).flatMap { $0 > 0 && (source == .standard || String($0) == id) ? $0 : nil }
        if let target, source != .shortPlayCalendar || !target.isShortPlayCandidate || target.itemID != id || numeric == nil {
            let body = try reservationDeleteBody(itemID: target.itemID, online: target.online)
            return WriteRequest(path: reservationDeletePath, body: body, gzip: false)
        }
        guard let itemID = numeric else { throw HGError.message("无法识别这条预约") }
        switch source {
        case .shortPlayCalendar:
            let body: [String: Any] = [
                "item_id": itemID, "item_type": 1, "op_type": target == nil ? 1 : 2, "wish_list_all_del": 0,
                "shark_param": ["enter_from": "NewDramaCalendarView", "previous_page": "", "page_list": "NewDramaCalendarView"],
            ]
            return try WriteRequest(path: "/reading/bookapi/search/uncover_subscribe/v", body: ProtocolJSON.data(body), gzip: true)
        case .standard:
            let body: [String: Any] = ["item_id": itemID, "item_type": 3, "op_type": 1, "subscribe_source": 0]
            return try WriteRequest(path: "/reading/bookapi/search/uncover_subscribe/v1/", body: ProtocolJSON.data(body), gzip: true)
        }
    }

    /// A non-zero business code is a definite refusal of the write, not an unknown outcome (Android issue #7).
    static func reserveRefusal(code: Int) -> String {
        code == 101144 ? "红果风控拒绝了本次预约（错误码 101144），未写入账号；可稍后重试或在官方 App 预约"
            : "红果拒绝了本次预约（错误码 \(code)），未写入账号"
    }

    static func reservationItemID(_ raw: Any?) -> String? {
        if let value = raw as? String { return businessID(value) }
        if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        return ProtocolJSON.identifier(raw)
    }

    static func reservationItemID(in row: [String: Any]) -> String? {
        let exact = (row["item_id_str"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return businessID(exact) ?? reservationItemID(row["item_id"])
    }

    static let reservationDeletePath = "/reading/user/subscribe/delete/v0/"

    static func reservationDeleteBody(itemID: String, online: Bool) throws -> Data {
        guard reservationItemID(itemID) != nil else { throw HGError.message("无法识别这条预约") }
        return try ProtocolJSON.data([
            "item_id": [itemID], "all_select": false, "not_del_item_id": [String](),
            "is_online": online, "tab_type": 13,
        ])
    }

    static func reservationDeleteRejected(_ reply: [String: Any]) throws -> Bool {
        guard let value = ProtocolJSON.dictionary(reply["data"])["del_fail_list"], !(value is NSNull) else { return false }
        guard let failures = value as? [Any] else { throw HGError.message("取消预约结果格式发生变化") }
        return !failures.isEmpty
    }

    /// A short page ends only a legacy response without the official continuation fields.
    static func nextReservationOffset(_ data: [String: Any], offset: Int, rowCount: Int, pageSize: Int,
                                      addedRows: Bool) throws -> Int? {
        let hasMore: Bool?
        switch ProtocolJSON.text(data["has_more"]).lowercased() {
        case "true", "1": hasMore = true
        case "false", "0": hasMore = false
        default:
            guard data["has_more"] == nil else { throw HGError.message("预约列表分页格式发生变化") }
            hasMore = nil
        }
        if !(hasMore ?? (rowCount >= pageSize)) { return nil }
        if let next = Int(ProtocolJSON.text(data["next_offset"])), next > offset { return next }
        if hasMore == nil, addedRows {
            let (next, overflow) = offset.addingReportingOverflow(pageSize)
            if !overflow, next > offset { return next }
        }
        throw HGError.message("预约列表未读取完整")
    }

    static func favoriteRefusal(code: Int) -> String {
        code == 101144 ? "红果风控拒绝了本次收藏操作（错误码 101144），未写入账号；可稍后重试或在官方 App 操作"
            : "红果拒绝了本次收藏操作（错误码 \(code)），未写入账号"
    }

    /// Protocol reference: charlie901208/HGTV AccountParser.likes.
    static func likes(_ raw: [String: Any]) -> [Drama] {
        var seen = Set<String>(), rows = [(drama: Drama, at: Int64)]()
        for value in ProtocolJSON.array(ProtocolJSON.dictionary(raw["data"])["mixed_data_list"]) {
            let row = ProtocolJSON.dictionary(value)
            let video = ProtocolJSON.dictionary(row["video_data"] ?? row["book_data"])
            func first(_ values: Any?...) -> String { values.map { ProtocolJSON.text($0) }.first { !$0.isEmpty } ?? "" }
            let id = first(video["series_id"], row["series_id"], row["book_id"]), title = first(row["series_title"], video["title"], row["book_name"])
            guard !video.isEmpty, ProtocolJSON.identifier(id) != nil, !title.isEmpty, seen.insert(id).inserted else { continue }
            let count = [video["episode_cnt"], video["episode_count"], row["episode_cnt"]].map { ProtocolJSON.integer($0) }.first { $0 > 0 } ?? 0
            let liked = Int64(ProtocolJSON.integer(video["user_digg_timestamp_ms"]))
            let drama = Drama(id: id, title: title, coverURL: first(row["series_cover_url"], video["cover"], video["cover_url"], video["thumb_url"]).replacingOccurrences(of: "\\/", with: "/"),
                              summary: first(row["series_intro"], video["video_desc"]), episodeCount: count)
            rows.append((drama, liked > 0 ? liked : Int64(ProtocolJSON.integer(video["create_time"])) * 1000))
        }
        return rows.sorted { $0.at > $1.at }.map(\.drama)
    }

    /// Watch records, newest per work. Upstream reference: jackotom/hongguo-drama 5.6 account-session.js parseHistory.
    static func readHistory(_ raw: [String: Any]) throws -> [LibraryEntry] {
        guard let rows = (ProtocolJSON.dictionary(raw["data"])["data_list"] ?? raw["data_list"]) as? [Any] else { throw HGError.message("账户观看记录格式发生变化") }
        var newest = [String: LibraryEntry]()
        for value in rows {
            let row = ProtocolJSON.dictionary(value)
            func first(_ values: Any?...) -> String { values.map { ProtocolJSON.text($0) }.first { !$0.isEmpty } ?? "" }
            let id = first(row["book_id_str"], row["book_id"], row["series_id"]), episode = first(row["vid"], row["item_id"])
            guard !ProtocolJSON.bool(row["is_delete"]), ProtocolJSON.identifier(id) != nil, ProtocolJSON.identifier(episode) != nil else { continue }
            var stamp = Double(first(row["read_timestamp_ms"], row["last_watch_time"])) ?? 0
            if stamp > 1e10 { stamp /= 1000 }
            let title = first(row["series_title"], row["book_name"]), position = max(0, Double(first(row["current_play_position"], row["current_play_time"])) ?? 0) / 1000
            let drama = Drama(id: id, title: title.isEmpty ? "剧集" : title, coverURL: first(row["series_cover_url"], row["thumb_url"], row["cover"]).replacingOccurrences(of: "\\/", with: "/"),
                              summary: "", episodeCount: max(0, [row["episode_cnt"], row["episode_count"]].map { ProtocolJSON.integer($0) }.first { $0 > 0 } ?? 0))
            let entry = LibraryEntry(drama: drama, episodeID: episode, episodeIndex: max(1, ProtocolJSON.integer(row["vid_index"])), position: position, updatedAt: Date(timeIntervalSince1970: stamp))
            if let current = newest[id], current.updatedAt >= entry.updatedAt { continue }
            newest[id] = entry
        }
        return Array(newest.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(50))
    }

    /// Protocol reference: charlie901208/HGTV AccountParser.profile.
    static func stats(_ raw: [String: Any]) -> AccountStats {
        let data = ProtocolJSON.dictionary(raw["data"])
        func count(_ key: String) -> Int? { data[key] == nil || data[key] is NSNull ? nil : max(0, ProtocolJSON.integer(data[key])) }
        return AccountStats(follows: count("follow_user_num"), fans: count("fans_num"), likes: count("recv_digg_num"))
    }

    static func businessID(_ raw: Any?) -> String? {
        // A boolean/number must never become an authenticated identity through string conversion.
        guard let value = raw as? String, !value.isEmpty, value.count <= 1024,
              !["0","null","undefined","none"].contains(value.lowercased()),
              !value.unicodeScalars.contains(where: whitespaceAndControls.contains) else { return nil }
        return value
    }
    static func websiteAuthenticated(_ reply: [String:Any]) -> Bool {
        guard ProtocolJSON.text(reply["message"]) == "success" else { return false }
        let data = ProtocolJSON.dictionary(reply["data"])
        let nodes = [reply, data, ProtocolJSON.dictionary(data["user_info"]), ProtocolJSON.dictionary(data["user"])]
        for node in nodes {
            if let flag = node["has_login"], !ProtocolJSON.bool(flag) { return false }
        }
        return nodes.contains { row in
            ProtocolJSON.bool(row["has_login"]) || ["user_id","user_id_str","uid","uid_str","id","biz_user_id"].contains {
                businessID(row[$0]) != nil
            }
        }
    }
    /// First usable avatar in a profile reply: a plain URL string or a `{url_list: [...]}` image object.
    /// Only https (upgraded from http or scheme-relative) so ATS never blocks it and nothing else is fetched.
    static func avatarURL(_ data: [String:Any]) -> String? {
        let nodes = [data, ProtocolJSON.dictionary(data["user"]), ProtocolJSON.dictionary(data["user_info"])]
        let keys = ["avatar_url", "avatar_large_url", "avatar_large", "avatar_medium", "avatar_thumb", "avatar"]
        for node in nodes {
            for key in keys {
                let value = node[key]
                let candidates: [Any] = (value as? String).map { [$0] } ?? ProtocolJSON.array(ProtocolJSON.dictionary(value)["url_list"])
                for candidate in candidates { if let url = safeImageURL(candidate) { return url } }
            }
        }
        return nil
    }
    /// Display name from a website profile reply (`screen_name` and friends), trimmed and bounded.
    static func displayName(_ data: [String:Any]) -> String? {
        let nodes = [data, ProtocolJSON.dictionary(data["user"]), ProtocolJSON.dictionary(data["user_info"])]
        for node in nodes {
            for key in ["screen_name", "nickname", "user_name", "name"] {
                guard let raw = node[key] as? String else { continue }
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty, value.count <= 64, !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return value }
            }
        }
        return nil
    }
    static func safeImageURL(_ raw: Any?) -> String? {
        ProtocolJSON.safeImageURL(raw)
    }
    static func domainMatches(cookieDomain: String, targetHost: String) -> Bool {
        let domain = cookieDomain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let target = targetHost.lowercased()
        return !domain.isEmpty && (target == domain || target.hasSuffix("." + domain))
    }
}
