// SPDX-License-Identifier: GPL-3.0-only
// Episode comment protocol from Amor5207/lvguo-core faa878c3 and tsukiyo-zero/hongguoTV.
import Foundation
import CoreFoundation

struct EpisodeComment: Identifiable, Equatable, Sendable {
    let id: String
    let author: String
    let avatarURL: String?
    let text: String
    let createdAt: Date?
    let likes: Int
}

struct EpisodeCommentPage: Sendable {
    let comments: [EpisodeComment]
    let nextCursor: String?
}

enum EpisodeCommentError: LocalizedError {
    case notSignedIn
    case loginExpired
    case invalidResponse
    case invalidCursor
    case mismatchedEpisode
    case rejected(Int)
    case http(Int)
    case sendUnconfirmed

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "请先登录红果账号再发表评论。"
        case .loginExpired: return "登录会话已失效，请重新登录。"
        case .invalidResponse: return "评论服务未返回有效数据，请稍后重试。"
        case .invalidCursor: return "评论分页未能继续，请刷新评论。"
        case .mismatchedEpisode: return "评论结果与当前分集不一致，请刷新评论。"
        case .rejected(let code): return "红果未接受评论请求（错误码 \(code)）。"
        case .http(let status): return "评论服务暂时不可用（HTTP \(status)）。"
        case .sendUnconfirmed: return "发送结果尚未确认，请刷新评论核对，避免重复发送。"
        }
    }
}

enum EpisodeCommentProtocol {
    static let host = "api5-normal-sinfonlinea.fqnovel.com"
    static let sendPath = "/novel/commentapi/comment/add/v1/"
    static let maximumTextLength = 200
    static let maximumResponseBytes = 2 * 1024 * 1024

    static func listPath(episodeID: String) -> String { "/novel/commentapi/comment/list/\(episodeID)/v1/" }

    static func listBody(seriesID: String, episodeID: String, cursor: String?) throws -> Data {
        try validateIDs(seriesID: seriesID, episodeID: episodeID)
        if let cursor { try validateCursor(cursor) }
        return try ProtocolJSON.data([
            "aid": 8662, "comment_source": 4, "server_channel": 18, "group_id": episodeID,
            "group_type": 30, "comment_type": 4, "sort": 1, "count": 20, "need_count": true,
            "cursor": cursor ?? "", "compliance_status": 0,
            "business_param": ["book_id": seriesID, "req_type": 0, "need_count": true]
        ])
    }

    static func sendBody(seriesID: String, episodeID: String, text: String) throws -> Data {
        try validateIDs(seriesID: seriesID, episodeID: episodeID)
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw HGError.message("请输入评论。") }
        guard clean.unicodeScalars.count <= maximumTextLength else {
            throw HGError.message("评论不能超过 \(maximumTextLength) 字。")
        }
        return try ProtocolJSON.data([
            "aid": 8662, "commit_source": 3, "data_type": 4, "group_type": 30,
            "group_id": episodeID, "text": clean, "rich_text": [String](), "image_data": [String](),
            "business_param": [
                "book_id": seriesID, "has_aigc_content": false, "ignore_urge_rule": false,
                "log_extra": [String: String](), "offset": 0, "preset_text_id": "",
                "shark_param": ["enter_from": "MainFragmentActivity", "page_list": "MainFragmentActivity", "previous_page": ""],
                "text_feature": [String: String]()
            ]
        ])
    }

    static func page(_ root: [String: Any], seriesID: String, episodeID: String, cursor: String?) throws -> EpisodeCommentPage {
        try validateIDs(seriesID: seriesID, episodeID: episodeID)
        try checkResult(root, malformed: .invalidResponse)
        let data = ProtocolJSON.dictionary(root["data"])
        let info = ProtocolJSON.dictionary(data["common_list_info"])
        guard let hasMore = hasMorePages(info["has_more"]) else { throw EpisodeCommentError.invalidResponse }
        let rows: [Any]
        if let list = data["data_list"] as? [Any] { rows = list }
        else if !hasMore, ProtocolJSON.text(info["total"]) == "0", data["data_list"] == nil || data["data_list"] is NSNull { rows = [] }
        else { throw EpisodeCommentError.invalidResponse }

        var candidates: [(comment: EpisodeComment, episode: ScopeMatch)] = []
        var hasConflictingRows = false
        for row in rows.prefix(100) {
            let comment = ProtocolJSON.dictionary(ProtocolJSON.dictionary(row)["comment"])
            guard let parsed = parseComment(comment, visibleOnly: true) else { continue }
            let scope = commentScope(comment, seriesID: seriesID, episodeID: episodeID, checkEveryEpisodeField: true)
            // An exact video ID identifies the episode even when the book metadata comes from another edition.
            if scope.episode == .conflicting || (scope.episode == .unreported && scope.series == .conflicting) {
                hasConflictingRows = true
                continue
            }
            candidates.append((parsed, scope.episode))
        }
        if hasConflictingRows && !candidates.contains(where: { $0.episode == .matching }) {
            throw EpisodeCommentError.mismatchedEpisode
        }
        var seen = Set<String>()
        let comments = candidates.compactMap { candidate -> EpisodeComment? in
            // On a mixed page, only rows that identify the requested episode are safe to keep.
            guard !hasConflictingRows || candidate.episode == .matching,
                  seen.insert(candidate.comment.id).inserted else { return nil }
            return candidate.comment
        }

        guard hasMore else { return EpisodeCommentPage(comments: comments, nextCursor: nil) }
        let next = ProtocolJSON.text(info["cursor"])
        try validateCursor(next)
        guard next != cursor else { throw EpisodeCommentError.invalidCursor }
        if let offset = cursorOffset(next), offset <= (cursor.flatMap(cursorOffset) ?? 0) {
            throw EpisodeCommentError.invalidCursor
        }
        return EpisodeCommentPage(comments: comments, nextCursor: next)
    }

    static func postedComment(_ root: [String: Any], seriesID: String, episodeID: String) throws -> EpisodeComment? {
        try validateIDs(seriesID: seriesID, episodeID: episodeID)
        try checkResult(root, malformed: .sendUnconfirmed)
        let data = ProtocolJSON.dictionary(root["data"])
        let comment = ProtocolJSON.dictionary(data["comment_info"] ?? data["comment"] ?? root["comment"] ?? data)
        let scope = commentScope(comment, seriesID: seriesID, episodeID: episodeID)
        guard scope.episode != .conflicting, scope.series != .conflicting else { return nil }
        return parseComment(comment, visibleOnly: false)
    }

    private static func validateIDs(seriesID: String, episodeID: String) throws {
        guard ProtocolJSON.identifier(seriesID) != nil, ProtocolJSON.identifier(episodeID) != nil else {
            throw HGError.message("剧集或分集编号无效。")
        }
    }

    private static func validateCursor(_ cursor: String) throws {
        guard !cursor.isEmpty, cursor.utf8.count <= 8192,
              !cursor.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw EpisodeCommentError.invalidCursor
        }
    }

    private static func cursorOffset(_ cursor: String) -> Int64? {
        let object = ProtocolJSON.dictionary(cursor)
        return Int64(ProtocolJSON.text(object["offset"]))
    }

    private static func hasMorePages(_ value: Any?) -> Bool? {
        switch ProtocolJSON.text(value).lowercased() {
        case "1", "true": return true
        case "0", "false": return false
        default: return nil
        }
    }

    private static func checkResult(_ root: [String: Any], malformed: EpisodeCommentError) throws {
        guard let code = statusCode(root["code"]) else { throw malformed }
        if code == 1003 || code == 103006 { throw EpisodeCommentError.loginExpired }
        guard code == 0 else { throw EpisodeCommentError.rejected(code) }
        if let raw = ProtocolJSON.dictionary(root["BaseResp"])["StatusCode"] {
            guard let status = statusCode(raw) else { throw malformed }
            if status == 1003 || status == 103006 { throw EpisodeCommentError.loginExpired }
            guard status == 0 else { throw EpisodeCommentError.rejected(status) }
        }
    }

    private static func statusCode(_ value: Any?) -> Int? {
        // JSON booleans bridge to NSNumber. They are not integer status codes.
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        return Int(ProtocolJSON.text(value))
    }

    private enum ScopeMatch { case unreported, matching, conflicting }

    private static func commentScope(_ comment: [String: Any], seriesID: String, episodeID: String,
                                     checkEveryEpisodeField: Bool = false)
        -> (episode: ScopeMatch, series: ScopeMatch) {
        let common = ProtocolJSON.dictionary(comment["common"])
        let expand = ProtocolJSON.dictionary(comment["expand"])
        return (matchScope(episodeID, fields: [common["group_id"], comment["group_id"]], checkEveryField: checkEveryEpisodeField),
                matchScope(seriesID, fields: [expand["book_id"], common["book_id"], comment["book_id"]]))
    }

    private static func matchScope(_ expected: String, fields: [Any?], checkEveryField: Bool = false) -> ScopeMatch {
        var reported = false
        for field in fields {
            guard let field, !(field is NSNull) else { continue }
            if let number = field as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return .conflicting }
            let text = ProtocolJSON.text(field)
            // Some episode-scoped replies leave the optional book ID unset as "0".
            if text == "0" || (field as? String)?.isEmpty == true { continue }
            guard ProtocolJSON.identifier(field) == expected else { return .conflicting }
            if !checkEveryField { return .matching }
            reported = true
        }
        return reported ? .matching : .unreported
    }

    private static func parseComment(_ comment: [String: Any], visibleOnly: Bool) -> EpisodeComment? {
        let common = ProtocolJSON.dictionary(comment["common"])
        if visibleOnly, let status = common["status"], ProtocolJSON.integer(status) != 1 { return nil }
        let content = ProtocolJSON.dictionary(common["content"])
        let text = ProtocolJSON.text(content["text"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = ProtocolJSON.identifier(comment["comment_id"] ?? comment["id"]), !text.isEmpty else { return nil }
        let user = ProtocolJSON.dictionary(common["user_info"])
        let base = ProtocolJSON.dictionary(user["base_info"])
        let author = ProtocolJSON.text(base["user_name"] ?? user["user_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let timestamp = ProtocolJSON.int64(common["create_timestamp"])
        let likes = ProtocolJSON.integer(ProtocolJSON.dictionary(comment["stat"])["digg_count"])
        return EpisodeComment(id: id, author: author.isEmpty ? "红果用户" : String(author.prefix(120)),
                              avatarURL: avatarURL(base: base, user: user),
                              text: String(text.prefix(2000)), createdAt: timestamp > 0 ? Date(timeIntervalSince1970: Double(timestamp)) : nil,
                              likes: max(0, likes))
    }

    private static func avatarURL(base: [String: Any], user: [String: Any]) -> String? {
        let keys = ["expand_user_avatar", "user_avatar", "avatar",
                    "avatar_url", "avatar_large_url", "avatar_large", "avatar_medium", "avatar_thumb"]
        for node in [base, user] {
            for key in keys {
                let value = node[key]
                let candidates: [Any] = (value as? String).map { [$0] } ?? ProtocolJSON.array(ProtocolJSON.dictionary(value)["url_list"])
                if let url = candidates.lazy.compactMap({ ProtocolJSON.safeImageURL($0) }).first { return url }
            }
        }
        return nil
    }
}
