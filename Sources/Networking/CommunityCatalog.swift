// SPDX-License-Identifier: GPL-3.0-only
// Actor boards from hongguo-android v0.8.2. Public series review protocol documented
// in Amor5207/lvguo-core content.rs at 1e6a8c4a and checked against the website.
import Foundation
import CoreFoundation

enum ActorBoard: String, CaseIterable, Identifiable {
    case drama = "ranklist_series_actor"
    case starlight = "ranklist_actor_fans"

    var id: Self { self }
    var title: String { self == .drama ? "剧星榜" : "星光榜" }
}

struct ActorRankCursor: Equatable, Sendable {
    let offset: Int
    let sessionID: String
}

struct RankedActor: Identifiable, Sendable {
    let id: String
    let name: String
    let avatar: URL?
    let rank: Int
    let popularity: String
    let intro: String
}

struct ActorRankPage: Sendable {
    let actors: [RankedActor]
    let next: ActorRankCursor?
}

struct SeriesReview: Identifiable, Sendable {
    let id: String
    let author: String
    let text: String
    let date: Date?
    let score: Double?
    let likes: Int
}

struct SeriesReviewPage: Sendable {
    let reviews: [SeriesReview]
    let total: Int?
    let nextOffset: Int?
}

enum CommunityCatalog {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 12
        return URLSession(configuration: configuration, delegate: ProtocolSessionDelegate(), delegateQueue: nil)
    }()

    static func actors(_ board: ActorBoard, cursor: ActorRankCursor?) async throws -> ActorRankPage {
        let query = [
            "cell_id": "7470092475068071998", "cell_sub_id": "0", "selected_items": "ranklist_celebrity",
            "sub_selected_items": board.rawValue, "tab_type": cursor == nil ? "26" : "18",
            "client_req_type": "2", "client_template": "2", "category_id": "0", "gender": "2",
            "limit": "20", "offset": String(cursor?.offset ?? 0), "session_id": cursor?.sessionID ?? "",
            "background_selected_items": "", "panel_selected_items": "", "filter_ids": "",
            "unlimited_selector_change_type": "0"
        ]
        var address = URLComponents(string: "https://api5-normal-sinfonlinea.fqnovel.com/reading/bookapi/bookmall/cell/change/v")
        address?.queryItems = [URLQueryItem(name: "aid", value: "8662")] + query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = address?.url else { throw HGError.message("内容地址无效") }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let result = try await get(request)
        return try actorPage(result, board: board, cursor: cursor)
    }

    static func reviews(seriesID: String, offset: Int) async throws -> SeriesReviewPage {
        let request = try reviewRequest(seriesID: seriesID, offset: offset)
        let result = try await get(request)
        return try reviewPage(result, seriesID: seriesID, offset: offset)
    }

    private static func validateReviewPage(seriesID: String, offset: Int) throws {
        guard ProtocolJSON.identifier(seriesID) == seriesID, seriesID.count >= 6, (0...1_000_000).contains(offset) else {
            throw HGError.message("剧评分页信息无效")
        }
    }

    static func reviewRequest(seriesID: String, offset: Int) throws -> URLRequest {
        try validateReviewPage(seriesID: seriesID, offset: offset)
        // The website distinguishes whole-series reviews from episode discussions by scope and group.
        var address = URLComponents(string: WebsiteCatalog.base + "/api/pc/comments")
        address?.queryItems = [
            URLQueryItem(name: "series_id", value: seriesID), URLQueryItem(name: "group_id", value: seriesID),
            URLQueryItem(name: "scope", value: "series"), URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "count", value: "20")
        ]
        guard let url = address?.url else { throw HGError.message("剧评地址无效") }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue(WebsiteCatalog.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(WebsiteCatalog.base + "/", forHTTPHeaderField: "Referer")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private static func get(_ request: URLRequest) async throws -> [String: Any] {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == request.url, http.statusCode == 200 else {
            throw HGError.message("平台暂未提供这项内容，请稍后重试")
        }
        let limit = 2 * 1024 * 1024
        guard response.expectedContentLength <= limit else { throw HGError.message("内容响应过大") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw HGError.message("内容响应过大") }
            data.append(byte)
        }
        guard !data.isEmpty else { throw HGError.message("平台暂未返回内容，请稍后重试") }
        return try ProtocolJSON.object(data)
    }

    private static func payload(_ root: [String: Any]) throws -> [String: Any] {
        guard ProtocolJSON.text(root["code"]) == "0", let data = root["data"] as? [String: Any] else {
            throw HGError.message("平台暂未提供这项内容，请稍后重试")
        }
        return data
    }

    static func actorPage(_ root: [String: Any], board: ActorBoard, cursor: ActorRankCursor?) throws -> ActorRankPage {
        let data = try payload(root)
        let offset = cursor?.offset ?? 0
        guard let view = data["cell_view"] as? [String: Any] else {
            throw HGError.message("演员榜格式已变化")
        }
        func selected(_ selector: Any?) -> [String: Any]? {
            let row = ProtocolJSON.dictionary(ProtocolJSON.dictionary(selector)["outer_row"])
            return (row["items"] as? [[String: Any]])?.first { ProtocolJSON.bool($0["is_selected"]) }
        }
        if let category = selected(view["cell_selector"]) {
            guard ProtocolJSON.text(category["selector_item_id"]) == "ranklist_celebrity" else { throw HGError.message("平台返回了其他榜单") }
            if let sub = selected(category["sub_cell_selector"]), ProtocolJSON.text(sub["selector_item_id"]) != board.rawValue {
                throw HGError.message("平台返回的演员榜与所选榜单不符")
            }
        }
        let cells: [[String: Any]]
        if let items = view["cell_data"] as? [[String: Any]] { cells = items }
        else if view["cell_data"] == nil, data["has_more"] as? Bool == false, Int(ProtocolJSON.text(data["next_offset"])) == 0 {
            cells = []
        } else { throw HGError.message("演员榜列表格式已变化") }
        let rows = cells.flatMap { $0["ugc_user_data"] as? [[String: Any]] ?? [] }
        var seen = Set<String>()
        let actors = rows.enumerated().compactMap { index, row -> RankedActor? in
            let info = ProtocolJSON.dictionary(row["user_info"]), base = ProtocolJSON.dictionary(info["base_info"])
            let name = ProtocolJSON.text(base["user_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let id = ProtocolJSON.identifier(info["user_id"]) ?? ProtocolJSON.identifier(base["user_id"]), !name.isEmpty, seen.insert(id).inserted else { return nil }
            var image = URLComponents(string: ProtocolJSON.text(base["user_avatar"]))
            if image?.scheme == "http" { image?.scheme = "https" }
            let avatar = image?.scheme == "https" && image?.host != nil && image?.user == nil ? image?.url : nil
            return RankedActor(id: id, name: name, avatar: avatar, rank: offset + index + 1,
                               popularity: ProtocolJSON.text(ProtocolJSON.dictionary(row["rec_text_item"])["RecommendText"]),
                               intro: ProtocolJSON.text(row["intro"]))
        }
        let more = ProtocolJSON.bool(data["has_more"])
        guard !actors.isEmpty || (cells.isEmpty && !more) else { throw HGError.message("未能读取演员榜中的演员资料") }
        let nextOffset = ProtocolJSON.integer(data["next_offset"])
        let sessionID = ProtocolJSON.text(data["session_id"])
        let next = more && nextOffset > offset && nextOffset <= 1_000_000
            ? ActorRankCursor(offset: nextOffset, sessionID: sessionID.isEmpty ? cursor?.sessionID ?? "" : sessionID) : nil
        return ActorRankPage(actors: actors, next: next)
    }

    static func reviewPage(_ root: [String: Any], seriesID: String, offset: Int) throws -> SeriesReviewPage {
        try validateReviewPage(seriesID: seriesID, offset: offset)
        guard jsonBoolean(root["isSuccess"]) == true, let data = root["data"] as? [String: Any] else {
            throw HGError.message("平台暂未提供剧评，请稍后重试")
        }
        func matchesSeries(_ object: [String: Any]) -> Bool {
            if let scope = object["scope"], !(scope is NSNull), ProtocolJSON.text(scope) != "series" { return false }
            for key in ["series_id", "group_id"] {
                if let id = object[key], !(id is NSNull), ProtocolJSON.identifier(id) != seriesID { return false }
            }
            return true
        }
        guard matchesSeries(root), matchesSeries(data) else { throw HGError.message("平台返回了其他剧集的剧评") }

        let total = nonnegativeInteger(data["total_count"])
        guard let more = jsonBoolean(data["has_more"]) else { throw HGError.message("剧评分页状态无效") }
        let rows: [Any]
        if let items = data["items"] as? [Any] { rows = items }
        else if total == 0, !more, data["items"] == nil || data["items"] is NSNull { rows = [] }
        else { throw HGError.message("剧评格式已变化") }
        guard rows.count <= 50 else { throw HGError.message("剧评列表超出单页上限") }
        var seen = Set<String>()
        let reviews = rows.compactMap { item -> SeriesReview? in
            guard let row = item as? [String: Any], matchesSeries(row),
                  let id = ProtocolJSON.identifier(row["id"]), id.count >= 6,
                  let content = row["content"] as? String else { return nil }
            let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, seen.insert(id).inserted else { return nil }
            let author = ((row["user_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let timestamp = nonnegativeInteger(row["create_time"]) ?? 0
            return SeriesReview(id: id, author: author.isEmpty ? "红果用户" : String(author.prefix(60)), text: String(text.prefix(2000)),
                                date: timestamp > 0 ? Date(timeIntervalSince1970: Double(timestamp > 10_000_000_000 ? timestamp / 1000 : timestamp)) : nil,
                                score: score(row["rating"]), likes: nonnegativeInteger(row["digg_count"]) ?? 0)
        }
        // Filtered and duplicate rows still occupy positions in the upstream page.
        let cursor = data["next_offset"]
        let next = cursor == nil || cursor is NSNull ? offset + rows.count : nonnegativeInteger(cursor)
        let nextOffset = next.flatMap { more && !rows.isEmpty && $0 > offset && $0 <= 1_000_000 ? $0 : nil }
        return SeriesReviewPage(reviews: reviews, total: total, nextOffset: nextOffset)
    }

    // NSNumber values 0 and 1 also bridge to Bool. Paging flags must be JSON booleans.
    private static func jsonBoolean(_ input: Any?) -> Bool? {
        guard let number = input as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func nonnegativeInteger(_ input: Any?) -> Int? {
        guard jsonBoolean(input) == nil else { return nil }
        guard let value = Int(ProtocolJSON.text(input)), value >= 0 else { return nil }
        return value
    }

    private static func score(_ input: Any?) -> Double? {
        guard jsonBoolean(input) == nil else { return nil }
        guard let value = Double(ProtocolJSON.text(input)), (1...10).contains(value) else { return nil }
        return value
    }
}
