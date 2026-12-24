// SPDX-License-Identifier: GPL-3.0-only
// Adapted from tsukiyo-zero/hongguoTV kotlin-tv/core RelatedWorks.kt and ContentRepository.kt at f22bb3f (2026-11-03)
// through hongguo-android.
import Foundation

/// Another season or same-IP work. `seasonNumber` is N when the platform labels it 第N季, otherwise 0 (such as 同IP).
struct RelatedWork: Identifiable, Sendable {
    var id: String { drama.id }
    let drama: Drama
    let season: String
    let upcoming: Bool
    let seasonNumber: Int
    /// Expected release of an upcoming work, such as 预计11月21日上线; empty until known.
    var releaseText = ""
}

/// The current season is the only item without a related card.
struct SeasonChoice: Identifiable, Sendable {
    let number: Int
    let work: RelatedWork?
    var id: Int { number }
}

/// The expected release of an upcoming work, as the official app words it ("预计11月21日上线"). The platform's own text
/// wins; otherwise `publishAtMs` is formatted in Beijing time, with the year only when it differs from `now`'s.
/// Empty when neither is known.
func releaseLabel(_ text: String, publishAtMs: Int64, now: Date = Date()) -> String {
    let clean = String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
    if !clean.isEmpty && (publishAtMs <= 0 || clean.contains(where: \.isNumber)) { return clean }
    guard publishAtMs > 0 else { return "" }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let at = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: Date(timeIntervalSince1970: Double(publishAtMs) / 1000))
    let year = at.year != calendar.component(.year, from: now) ? "\(at.year ?? 0)年" : ""
    let hour = at.hour ?? 0, minute = at.minute ?? 0
    let clock = (hour != 0 || minute != 0) ? String(format: " %02d:%02d", hour, minute) : ""
    return "预计\(year)\(at.month ?? 0)月\(at.day ?? 0)日\(clock)上线"
}

func releaseDateHeading(_ text: String, publishAtMs: Int64, now: Date = Date()) -> String {
    if publishAtMs > 0 {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let targetDate = Date(timeIntervalSince1970: Double(publishAtMs) / 1000)
        let targetDay = calendar.startOfDay(for: targetDate)
        let today = calendar.startOfDay(for: now)
        let days = calendar.dateComponents([.day], from: today, to: targetDay).day ?? 0
        let parts = calendar.dateComponents([.year, .month, .day], from: targetDate)
        let dateStr = "\(parts.month ?? 0)月\(parts.day ?? 0)日"
        if days < 0 { return "\(dateStr) · 即将上线" }
        if days == 0 { return "今日上线 · \(dateStr)" }
        if days == 1 { return "明日上线 · \(dateStr)" }
        if days <= 30 { return "\(days)天后 · \(dateStr)" }
        return parts.year != calendar.component(.year, from: now) ? "\(parts.year ?? 0)年\(dateStr)" : dateStr
    }
    let clean = String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
    return clean.isEmpty ? "上线时间待公布" : clean
}

/// Extracts a compact two-line tear-off calendar stamp from a schedule string (mirrors Android `parseScheduleTearOff`).
func parseScheduleTearOff(_ text: String) -> (top: String, bottom: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.contains("明天") || trimmed.contains("明日") { return ("即将", "明日") }
    if trimmed.contains("今天") || trimmed.contains("今日") { return ("即将", "今日") }
    if trimmed.contains("后天") { return ("即将", "后天") }
    let fullRange = NSRange(trimmed.startIndex..., in: trimmed)
    if let regex = try? NSRegularExpression(pattern: "(\\d{1,2})\\s*月\\s*(\\d{1,2})\\s*[日号]?"),
       let match = regex.firstMatch(in: trimmed, range: fullRange),
       let mRange = Range(match.range(at: 1), in: trimmed),
       let dRange = Range(match.range(at: 2), in: trimmed),
       let month = Int(trimmed[mRange]), (1...12).contains(month),
       let day = Int(trimmed[dRange]), (1...31).contains(day) {
        return ("\(month)月", String(format: "%02d", day))
    }
    if let regex = try? NSRegularExpression(pattern: "(?:\\d{4}[-/.])?(\\d{1,2})[-/.](\\d{1,2})"),
       let match = regex.firstMatch(in: trimmed, range: fullRange),
       let mRange = Range(match.range(at: 1), in: trimmed),
       let dRange = Range(match.range(at: 2), in: trimmed),
       let month = Int(trimmed[mRange]), (1...12).contains(month),
       let day = Int(trimmed[dRange]), (1...31).contains(day) {
        return ("\(month)月", String(format: "%02d", day))
    }
    if let regex = try? NSRegularExpression(pattern: "(\\d{1,2})\\s*月"),
       let match = regex.firstMatch(in: trimmed, range: fullRange),
       let mRange = Range(match.range(at: 1), in: trimmed),
       let month = Int(trimmed[mRange]), (1...12).contains(month) {
        return ("\(month)月", "待定")
    }
    return ("排期", "待定")
}

/// The 相关作品 cell of the reading plan. Anonymous, signed and read-only.
enum RelatedWorks {
    static let hosts = ["api5-normal-sinfonlinec.fqnovel.com", "api5-normal-hl.fqnovel.com", "api5-normal-lf.fqnovel.com"]
    static let path = "/reading/bookapi/plan/v:version/"
    /// Observed on 2026-11-04: 1004/1007 and 1/1002 are the on-line/upcoming pairs of the two playable drama families.
    private static let onlineTypes: Set<Int> = [1, 1004], upcomingTypes: Set<Int> = [1002, 1007]
    private static let parameters = ["scene":"10", "from":"detail_page_more_related", "new_search_middle_page":"false", "bookstore_tab_type":"0",
        "query_history_removed":"false", "user_is_login":"0", "bookstore_tab":"0", "search_middle_page_version":"0", "pad_column_detail":"0",
        "hot_word_exchange":"false", "device_level":"3", "limit":"0", "offset":"0", "is_horizontal_screen":"false", "reader_single_col_from_ip_strategy":"false"]

    static func device() -> [String: String] {
        var device = PlaybackRegistration.deviceProfile
        device["device_id"] = "1905892595378490"; device["iid"] = "1905892595382586"
        for key in ["version_code", "manifest_version_code", "update_version_code", "pv_player"] { device[key] = "72232" }
        device["version_name"] = "7.2.2.32"
        device["ts"] = String(Int64(Date().timeIntervalSince1970))
        return device
    }

    static func query(id: String, device: [String: String]) -> [[String]] {
        device.merging(parameters) { _, new in new }.merging(["book_id": id]) { _, new in new }.sorted { $0.key < $1.key }.map { [$0.key, $0.value] }
    }

    static func parse(_ object: [String: Any], currentID: String) throws -> [RelatedWork] {
        guard object["code"] != nil, ProtocolJSON.integer(object["code"]) == 0 else { throw HGError.message("相关作品暂不可用") }
        guard let cells = object["data"] as? [Any] else { throw HGError.message("相关作品数据格式已变化") }
        var seen = Set<String>(), works = [RelatedWork]()
        for cell in cells.map(ProtocolJSON.dictionary) where ProtocolJSON.integer(cell["show_type"]) == 547 || ProtocolJSON.text(cell["cell_name"]) == "相关作品" {
            for value in ProtocolJSON.array(cell["video_data"]) {
                let row = ProtocolJSON.dictionary(value)
                let id = ProtocolJSON.text(row["series_id"]), title = ProtocolJSON.text(row["title"]), type = ProtocolJSON.integer(row["content_type"])
                let upcoming = upcomingTypes.contains(type), episodes = max(0, ProtocolJSON.integer(row["episode_cnt"]))
                guard id != currentID, ProtocolJSON.identifier(id) != nil, !title.isEmpty else { continue }
                guard upcoming || (onlineTypes.contains(type) && !ProtocolJSON.bool(row["disable_play"]) && episodes > 0) else { continue }
                guard works.count < 30, seen.insert(id).inserted else { continue }
                let tag = ProtocolJSON.text(ProtocolJSON.dictionary(row["tag_info"])["text"]).trimmingCharacters(in: .whitespacesAndNewlines)
                let rawIndex = ProtocolJSON.integer(row["season_index"])
                let seasonNumber: Int
                if isSameIP(tag) {
                    seasonNumber = 0
                } else {
                    let fromTag = parseSeasonNumber(tag)
                    if fromTag > 0 { seasonNumber = fromTag }
                    else if (1...999).contains(rawIndex) { seasonNumber = rawIndex }
                    else { seasonNumber = parseSeasonNumber(title) }
                }
                let season = !tag.isEmpty ? tag : (seasonNumber > 0 ? "第\(seasonNumber)季" : "")
                works.append(RelatedWork(drama: Drama(id: id, title: title, coverURL: ProtocolJSON.text(row["cover"]).replacingOccurrences(of: "\\/", with: "/"),
                    summary: ProtocolJSON.text(row["video_desc"]), episodeCount: episodes,
                    studio: ProtocolJSON.text(row["copyright"])), season: season, upcoming: upcoming, seasonNumber: seasonNumber))
            }
        }
        return works
    }

    static func parseSeasonNumber(_ text: String) -> Int {
        if let range = text.range(of: "第[0-9]{1,3}[季部]", options: .regularExpression),
           let value = Int(text[range].filter(\.isNumber)), value > 0 {
            return value
        }
        if let range = text.range(of: "第[一二两三四五六七八九十]{1,4}[季部]", options: .regularExpression) {
            let matched = text[range]
            let inner = String(matched.dropFirst().dropLast())
            return parseChineseNumber(inner)
        }
        return 0
    }

    private static func parseChineseNumber(_ text: String) -> Int {
        func digit(_ ch: Character) -> Int {
            switch ch {
            case "一": return 1
            case "二", "两": return 2
            case "三": return 3
            case "四": return 4
            case "五": return 5
            case "六": return 6
            case "七": return 7
            case "八": return 8
            case "九": return 9
            default: return -1
            }
        }
        let chars = Array(text)
        guard let ten = chars.firstIndex(of: "十") else {
            return chars.count == 1 ? max(0, digit(chars[0])) : 0
        }
        let tens: Int
        if ten == 0 {
            tens = 1
        } else if ten == 1 {
            let value = digit(chars[0])
            guard value > 0 else { return 0 }
            tens = value
        } else {
            return 0
        }
        let rest = chars[(ten + 1)...]
        let ones: Int
        if rest.isEmpty {
            ones = 0
        } else if rest.count == 1, let first = rest.first {
            let value = digit(first)
            guard value > 0 else { return 0 }
            ones = value
        } else {
            return 0
        }
        return tens * 10 + ones
    }

    private static func isSameIP(_ text: String) -> Bool {
        text.range(of: #"同\s*IP"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Zero means unlabelled. Invalid or contradictory labels must never trigger inference.
    private static let seasonPattern = try! NSRegularExpression(pattern: "第[0-9零〇一二两三四五六七八九十百千万]+[季部]")
    private static func labelledSeason(_ text: String) -> Int? {
        var number = 0
        for match in seasonPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { return nil }
            let parsed = parseSeasonNumber(String(text[range]))
            guard parsed > 0, number == 0 || number == parsed else { return nil }
            number = parsed
        }
        return number
    }

    private static func inferredSeason(_ numbers: Set<Int>) -> Int? {
        guard !numbers.isEmpty, numbers.count < 999 else { return nil }
        let valid = 1...(numbers.count + 1)
        guard numbers.allSatisfy(valid.contains) else { return nil }
        return valid.first { !numbers.contains($0) }
    }

    static func seasonChoices(currentID: String, title: String, works: [RelatedWork],
                              validateRelatedTitles: Bool = true) -> [SeasonChoice] {
        var byID = [String: Int]()
        var seasons = [Int: RelatedWork]()
        for work in works {
            let number = work.seasonNumber
            guard work.id != currentID, !work.id.isEmpty, (1...999).contains(number), !isSameIP(work.season) else { continue }
            for text in validateRelatedTitles ? [work.season, work.drama.title] : [work.season] {
                guard let label = labelledSeason(text), label == 0 || label == number else { return [] }
            }
            if let previous = byID[work.id] {
                guard previous == number else { return [] }
                continue
            }
            guard seasons[number] == nil else { return [] }
            byID[work.id] = number
            seasons[number] = work
        }
        guard !seasons.isEmpty, let label = labelledSeason(title),
              let current = label > 0 ? label : inferredSeason(Set(seasons.keys)), seasons[current] == nil else { return [] }
        return (Array(seasons.keys) + [current]).sorted().map { SeasonChoice(number: $0, work: seasons[$0]) }
    }

    /// Use the same evidence as the picker. A labelled season may have a partial
    /// list of related works. Never jump over a missing season or choose a spin-off.
    static func nextSeason(_ works: [RelatedWork], currentID: String = "", title: String = "") -> RelatedWork? {
        // Preserve the existing unlabelled-series rule: the server's season_index
        // takes precedence over a related title when inferring one gap in the list.
        let choices = seasonChoices(currentID: currentID, title: title, works: works,
                                    validateRelatedTitles: labelledSeason(title) != 0)
        guard let current = choices.first(where: { $0.work == nil }) else { return nil }
        return choices.first { $0.number == current.number + 1 }?.work
    }
}
