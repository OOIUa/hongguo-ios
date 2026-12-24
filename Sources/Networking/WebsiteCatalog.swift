// SPDX-License-Identifier: GPL-3.0-only
// Rank boards and search suggestions adapted from tsukiyo-zero/hongguoTV kotlin-tv/core RankBrowser.kt, ComicRank.kt and
// ContentRepository.kt at f22bb3f (2026-11-03) through hongguo-android. Only the page's serialized data is read; no script runs.
import Foundation

enum RankBoard: String, CaseIterable, Identifiable, Sendable {
    case all = "hot-drama", real = "hot-real-drama", comic = "hot-comic-drama", ai = "hot-ai-drama"
    var id: String { rawValue }
    var label: String { switch self { case .all: return "综合"; case .real: return "真人剧"; case .comic: return "漫剧"; case .ai: return "AI 剧" } }
    var loader: String { "rank_\(rawValue)/page" }
}

struct RankEntry: Identifiable, Sendable {
    var id: String { drama.id }
    let drama: Drama
    let rank: Int
    let heat: String
}

struct RankPage: Sendable {
    let entries: [RankEntry]
    let page: Int
    let totalPages: Int
}

struct UpcomingRankEntry: Identifiable, Sendable {
    var id: String { drama.id }
    let drama: Drama
    let rank: Int
    let tags: [String]
    let expectedPublishText: String
    let subscribeText: String
}

struct UpcomingRankPage: Sendable {
    let entries: [UpcomingRankEntry]
    let page: Int
    let totalPages: Int
}

/// Public website data. Anonymous: no account cookie is ever sent here.
enum WebsiteCatalog {
    static let base = "https://hongguoduanju.com"
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36"

    static let upcomingRoute = "subscribe-drama"

    /// The site answers ?page=1 with a redirect to the bare address, and redirects are not followed here.
    static func rankURL(_ board: RankBoard, page: Int) -> URL { URL(string: "\(base)/rank/\(board.rawValue)" + (page > 1 ? "?page=\(page)" : ""))! }

    static func upcomingRankURL(page: Int) -> URL {
        URL(string: "\(base)/rank/\(upcomingRoute)" + (page > 1 ? "?page=\(page)" : ""))!
    }

    static func suggestionURL(query: String, webID: String) -> URL? {
        var components = URLComponents(string: base + "/incent_resource/suggestion")
        components?.queryItems = [URLQueryItem(name: "app_id", value: "8662"), URLQueryItem(name: "web_id", value: webID), URLQueryItem(name: "query", value: query)]
        return components?.url
    }

    static func parseRank(_ html: String, board: RankBoard, page: Int) throws -> RankPage {
        try rankPage(rankContent(html, loader: board.loader), page: page)
    }

    static func parseUpcomingRank(_ html: String, page: Int) throws -> UpcomingRankPage {
        let payload = try rankContent(html, loader: "rank_\(upcomingRoute)/page")
        let (rows, total) = try rankRows(payload, page: page)
        var seen = Set<String>(), entries = [UpcomingRankEntry]()
        for value in rows {
            let row = ProtocolJSON.dictionary(value)
            let series = ProtocolJSON.text(row["seriesId"])
            let id = series.isEmpty ? ProtocolJSON.text(row["id"]) : series
            let title = ProtocolJSON.text(row["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard ProtocolJSON.bool(row["reservationOnly"]), ProtocolJSON.identifier(id) != nil,
                  !title.isEmpty, seen.insert(id).inserted else { continue }
            let tags = ProtocolJSON.array(row["tags"])
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(3)
            let cover = ProtocolJSON.text(row["cover"])
                .replacingOccurrences(of: "\\/", with: "/")
                .replacingOccurrences(of: "\\u002F", with: "/")
                .replacingOccurrences(of: "&amp;", with: "&")
            entries.append(UpcomingRankEntry(
                drama: Drama(id: id, title: title, coverURL: cover, summary: tags.joined(separator: " · "), episodeCount: 0),
                rank: max(0, ProtocolJSON.integer(row["rank"])),
                tags: Array(tags),
                expectedPublishText: ProtocolJSON.text(row["expectedPublishText"]).trimmingCharacters(in: .whitespacesAndNewlines),
                subscribeText: ProtocolJSON.text(row["subscribeText"]).trimmingCharacters(in: .whitespacesAndNewlines)
            ))
        }
        return UpcomingRankPage(entries: entries, page: page, totalPages: total)
    }

    private static func rankContent(_ html: String, loader: String) throws -> [String: Any] {
        if let payload = inlineLoader(html, select: { ProtocolJSON.dictionary($0[loader])["content"] as? [String: Any] }) {
            return payload
        }
        for pattern in ["data-fn-args='([^']*)'", "data-fn-args=\"([^\"]*)\""] {
            let expression = try NSRegularExpression(pattern: pattern)
            for match in expression.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let range = Range(match.range(at: 1), in: html), let data = decodeEntities(String(html[range])).data(using: .utf8),
                      let args = (try? JSONSerialization.jsonObject(with: data)) as? [Any], args.count >= 3,
                      args[0] as? String == loader, args[1] as? String == "content" else { continue }
                if let object = args[2] as? [String: Any] { return object }
                if let text = args[2] as? String, let object = try? ProtocolJSON.object(Data(text.utf8)) { return object }
            }
        }
        throw HGError.message("榜单格式已变化")
    }

    /// Since 2026-11-11 the site renders the loader result inline as `_ROUTER_DATA = {...}`
    /// (loaderData["rank_<route>/page"].content); the streamed data-fn-args payload is gone (Android issue #8).
    static func inlineRankContent(_ html: String, board: RankBoard) -> [String: Any]? {
        inlineLoader(html) { loaders in
            ProtocolJSON.dictionary(loaders[board.loader])["content"] as? [String: Any]
        }
    }

    /// Reads serialized page data from the guest site without executing page scripts.
    static func inlineLoader<T>(_ html: String, select: ([String: Any]) -> T?) -> T? {
        let marker = Array("_ROUTER_DATA = ".utf8), bytes = Array(html.utf8)
        var at = 0
        while let start = firstIndex(of: marker, in: bytes, from: at) {
            let open = start + marker.count
            at = open
            guard open < bytes.count, bytes[open] == UInt8(ascii: "{"), let close = objectEnd(bytes, from: open),
                  let root = try? ProtocolJSON.object(Data(bytes[open...close])) else { continue }
            if let loaders = root["loaderData"] as? [String: Any], let value = select(loaders) { return value }
        }
        return nil
    }

    private static func firstIndex(of marker: [UInt8], in bytes: [UInt8], from: Int) -> Int? {
        guard !marker.isEmpty, bytes.count >= marker.count, from <= bytes.count - marker.count else { return nil }
        for index in from...(bytes.count - marker.count) where bytes[index] == marker[0] && Array(bytes[index..<index + marker.count]) == marker { return index }
        return nil
    }

    /// Index of the brace closing the JSON object that starts at `open`; strings and escapes are skipped.
    private static func objectEnd(_ bytes: [UInt8], from open: Int) -> Int? {
        var depth = 0, inString = false, escaped = false
        for index in open..<bytes.count {
            let byte = bytes[index]
            if inString {
                if escaped { escaped = false } else if byte == UInt8(ascii: "\\") { escaped = true } else if byte == UInt8(ascii: "\"") { inString = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                depth -= 1
                if depth == 0 { return index }
            default: break
            }
        }
        return nil
    }

    private static func rankRows(_ payload: [String: Any], page: Int) throws -> (rows: [Any], totalPages: Int) {
        guard ProtocolJSON.bool(payload["isSuccess"]) else { throw HGError.message("榜单暂不可用") }
        guard let rows = payload["rankList"] as? [Any] else { throw HGError.message("榜单格式已变化") }
        let paging = ProtocolJSON.dictionary(payload["pagination"]), total = ProtocolJSON.integer(paging["totalPages"])
        guard total >= 1, paging["pageNum"] == nil || ProtocolJSON.integer(paging["pageNum"]) == page else { throw HGError.message("榜单分页信息异常") }
        return (rows, min(total, 100))
    }

    private static func rankPage(_ payload: [String: Any], page: Int) throws -> RankPage {
        let (rows, total) = try rankRows(payload, page: page)
        var seen = Set<String>(), entries = [RankEntry]()
        for value in rows {
            let row = ProtocolJSON.dictionary(value), series = ProtocolJSON.text(row["seriesId"]), id = series.isEmpty ? ProtocolJSON.text(row["id"]) : series
            let title = ProtocolJSON.text(row["title"])
            guard ProtocolJSON.identifier(id) != nil, !title.isEmpty, seen.insert(id).inserted else { continue }
            let count = row["episodeCount"] != nil ? ProtocolJSON.integer(row["episodeCount"]) : ProtocolJSON.array(row["episodeVids"]).count
            entries.append(RankEntry(drama: Drama(id: id, title: title, coverURL: ProtocolJSON.text(row["cover"]), summary: ProtocolJSON.text(row["description"]), episodeCount: max(0, count),
                                                  score: SeriesMetricFormat.rating(ProtocolJSON.text(row["scoreText"]))),
                                     rank: max(0, ProtocolJSON.integer(row["rank"])), heat: ProtocolJSON.text(row["heatText"])))
        }
        return RankPage(entries: entries, page: page, totalPages: total)
    }

    static func parseSuggestions(_ object: [String: Any]) -> [String] {
        var seen = Set<String>(), result = [String]()
        for value in ProtocolJSON.array(object["suggest_list"]) {
            let row = ProtocolJSON.dictionary(value), name = ProtocolJSON.text(row["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let text = name.isEmpty ? ProtocolJSON.text(ProtocolJSON.array(row["display_words"]).first).trimmingCharacters(in: .whitespacesAndNewlines) : name
            guard !text.isEmpty, text.count <= 80, seen.insert(text).inserted, result.count < 8 else { continue }
            result.append(text)
        }
        return result
    }

    private static func decodeEntities(_ value: String) -> String {
        value.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#x27;", with: "'").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
    }
}
