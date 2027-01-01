// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// On Apple TV, application files belong in its purgeable cache.
enum HongguoStorage {
    static var dataDirectory: FileManager.SearchPathDirectory {
        #if os(tvOS)
        return .cachesDirectory
        #else
        return .applicationSupportDirectory
        #endif
    }
}

struct Drama: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let title: String
    let coverURL: String
    let summary: String
    var episodeCount: Int
    var firstEpisodeVID: String = ""
    var commentCount: Int64 = 0
    var score: Double?
    var studio: String

    init(id: String, title: String, coverURL: String, summary: String, episodeCount: Int, firstEpisodeVID: String = "", commentCount: Int64 = 0,
         score: Double? = nil, studio: String = "") {
        self.id = id
        self.title = title
        self.coverURL = coverURL
        self.summary = summary
        self.episodeCount = episodeCount
        self.firstEpisodeVID = firstEpisodeVID
        self.commentCount = max(0, commentCount)
        self.score = score.flatMap { $0 > 0 && $0 <= 10 ? $0 : nil }
        self.studio = studio.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, coverURL, summary, episodeCount, firstEpisodeVID, commentCount, score, studio
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        title = try fields.decode(String.self, forKey: .title)
        coverURL = try fields.decode(String.self, forKey: .coverURL)
        summary = try fields.decode(String.self, forKey: .summary)
        episodeCount = try fields.decode(Int.self, forKey: .episodeCount)
        firstEpisodeVID = try fields.decodeIfPresent(String.self, forKey: .firstEpisodeVID) ?? ""
        score = try fields.decodeIfPresent(Double.self, forKey: .score).flatMap { $0 > 0 && $0 <= 10 ? $0 : nil }
        studio = try fields.decodeIfPresent(String.self, forKey: .studio) ?? ""
        commentCount = max(0, try fields.decodeIfPresent(Int64.self, forKey: .commentCount) ?? 0)
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(title, forKey: .title)
        try fields.encode(coverURL, forKey: .coverURL)
        try fields.encode(summary, forKey: .summary)
        try fields.encode(episodeCount, forKey: .episodeCount)
        if !firstEpisodeVID.isEmpty { try fields.encode(firstEpisodeVID, forKey: .firstEpisodeVID) }
        try fields.encodeIfPresent(score, forKey: .score)
        if !studio.isEmpty { try fields.encode(studio, forKey: .studio) }
        if commentCount > 0 { try fields.encode(commentCount, forKey: .commentCount) }
    }
}

struct Episode: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let index: Int
    let title: String
    var commentCount: Int64 = 0

    // Preserve the content type across offline queue and player session restoration.
    let isAlbumEpisode: Bool

    init(id: String, index: Int, title: String, commentCount: Int64 = 0, isAlbumEpisode: Bool = false) {
        self.isAlbumEpisode = isAlbumEpisode
        self.id = id
        self.index = index
        self.title = title
        self.commentCount = max(0, commentCount)
    }

    private enum CodingKeys: String, CodingKey {
        case id, index, title, commentCount, isAlbumEpisode
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        index = try fields.decode(Int.self, forKey: .index)
        isAlbumEpisode = try fields.decodeIfPresent(Bool.self, forKey: .isAlbumEpisode) ?? false
        title = try fields.decode(String.self, forKey: .title)
        commentCount = max(0, try fields.decodeIfPresent(Int64.self, forKey: .commentCount) ?? 0)
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(index, forKey: .index)
        if isAlbumEpisode { try fields.encode(true, forKey: .isAlbumEpisode) }
        try fields.encode(title, forKey: .title)
        if commentCount > 0 { try fields.encode(commentCount, forKey: .commentCount) }
    }
}

/// One entry of the cast list from the upstream detail payload (`video_data.celebrities`).
struct CastMember: Identifiable, Hashable, Sendable {
    var id: String { celebrityID.isEmpty ? nickname : celebrityID }
    let celebrityID: String
    let nickname: String
    let roleName: String
    let avatarURL: String
    let intro: String
}

struct DramaDetail: Sendable {
    let drama: Drama
    let episodes: [Episode]
    /// Empty when the platform returns no cast data (also true for the web fallback).
    var cast: [CastMember] = []
    var tags: [String] = []
    var hotScore: Int64 = 0
    var heatText: String = ""
    var favorites: Int64 = 0
    /// Only known when the catalogue explicitly reports a running or completed series.
    var serializing: Bool? = nil
    var updateFrequency: String = ""

    /// The announced episode count may include episodes that cannot be played yet.
    var latestEpisodeIndex: Int {
        let last = episodes.lazy.map(\.index).max() ?? 0
        return last > 0 ? last : episodes.count
    }

    var followDrama: Drama {
        Drama(id: drama.id, title: drama.title, coverURL: drama.coverURL, summary: drama.summary,
              episodeCount: latestEpisodeIndex,
              firstEpisodeVID: episodes.first?.isAlbumEpisode == true ? "" : episodes.first?.id ?? drama.firstEpisodeVID,
              commentCount: drama.commentCount, score: drama.score, studio: drama.studio)
    }
}

enum SeriesMetricFormat {
    /// Display ratings have a ten-point scale. The catalogue's raw "score" differs from its review rating.
    static func rating(_ label: String) -> Double? {
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = text.hasSuffix("分") ? String(text.dropLast()).trimmingCharacters(in: .whitespaces) : text
        guard number.range(of: #"^[0-9]{1,2}(?:[.][0-9]{1,2})?$"#, options: .regularExpression) != nil,
              let value = Double(number), value > 0, value <= 10 else { return nil }
        return value
    }

    /// Keep the visible ranking score. Saved library cards may predate the current catalogue.
    static func displayRating(for card: Drama, detail: DramaDetail?, fromRanking: Bool) -> Double? {
        let cardScore = card.score.flatMap { $0 > 0 && $0 <= 10 ? $0 : nil }
        guard let drama = detail?.drama, drama.id == card.id,
              let score = drama.score, score > 0, score <= 10 else { return cardScore }
        return fromRanking ? (cardScore ?? score) : score
    }

    /// Detail-page counters: `8480 万`, `59 万`, `1 亿`; returns empty string for non-positive values.
    static func compactWan(_ value: Int64) -> String {
        guard value > 0 else { return "" }
        if value >= 100_000_000 {
            return "\((value + 50_000_000) / 100_000_000) 亿"
        }
        if value >= 10_000 {
            return "\((value + 5_000) / 10_000) 万"
        }
        return "\(value)"
    }

    static func heatDisplay(hotScore: Int64, heatText: String) -> String {
        if hotScore > 0 { return compactWan(hotScore) }
        var text = heatText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("红果热度值") { text = String(text.dropFirst("红果热度值".count)) }
        if text.hasSuffix("热度") { text = String(text.dropLast("热度".count)) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Compact count formatter for vertical action rails (e.g. `856`, `5.9万`, `1.2亿`); falls back when unavailable.
    static func railCount(_ count: Int64, fallback: String) -> String {
        guard count > 0 else { return fallback }
        if count >= 100_000_000 {
            let tenths = (count + 5_000_000) / 10_000_000
            return tenths % 10 == 0 ? "\(tenths / 10)亿" : "\(tenths / 10).\(tenths % 10)亿"
        }
        if count >= 10_000 {
            let tenths = (count + 500) / 1_000
            return tenths % 10 == 0 ? "\(tenths / 10)万" : "\(tenths / 10).\(tenths % 10)万"
        }
        return "\(count)"
    }
}

struct DramaPage: Sendable {
    let dramas: [Drama]
    let hasMore: Bool
    let nextOffset: Int
}

enum HomeChannel: String, CaseIterable, Sendable {
    case liveAction = "live_action"
    case comic
    case recommendation = "guess"

    static let preferred = Self.recommendation

    var title: String {
        switch self {
        case .liveAction: "真人剧"
        case .comic: "漫剧"
        case .recommendation: "推荐"
        }
    }
}

enum WebEpisodeDuration: Equatable, Sendable {
    case declared(Double)
    case unlisted
}

struct VideoTrack: Sendable {
    let url: URL
    let spadeA: String
    let encrypted: Bool
    let definition: String
    var backupURLs: [URL] = []
    /// Only website tracks need to distinguish a full episode from a preview.
    var expectedDuration: WebEpisodeDuration? = nil
}

extension VideoTrack {
    static func allowsMediaURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), url.port == nil || url.port == 443 else { return false }
        return ["qznovelvod.com", "fqnovelvod.com", "douyinvod.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

enum PlaybackSpeed {
    static let range: ClosedRange<Float> = 0.5...3
    static let step: Float = 0.01
    static let presets: [Float] = [0.75, 1, 1.25, 1.5, 2]

    static func normalize(_ raw: Float) -> Float {
        guard range.contains(raw) else { return 1 }
        return (raw * 100).rounded() / 100
    }

    static func holdRate(for currentSpeed: Float) -> Float {
        max(2, currentSpeed)
    }

    static func label(_ speed: Float) -> String {
        String(format: "%g×", normalize(speed))
    }
}

enum PlayerAspectMode: String, CaseIterable, Sendable {
    case fit, zoom, fill

    var label: String {
        switch self {
        case .fit: return "原始比例"
        case .zoom: return "等比铺满"
        case .fill: return "拉伸填充"
        }
    }

    var hint: String {
        switch self {
        case .fit: return "完整显示，可能留边"
        case .zoom: return "保持比例，可能裁切"
        case .fill: return "不裁切，画面可能变形"
        }
    }

    func effective(commentsVisible: Bool, pictureInPicture: Bool) -> Self {
        commentsVisible || pictureInPicture ? .fit : self
    }
}

struct PlayerAspectModes: Equatable, Sendable {
    var portrait: PlayerAspectMode = .fit
    var landscape: PlayerAspectMode = .fit

    subscript(landscape isLandscape: Bool) -> PlayerAspectMode {
        get { isLandscape ? landscape : portrait }
        set {
            if isLandscape { landscape = newValue }
            else { portrait = newValue }
        }
    }

    // Keep the old shared choice for landscape so portrait starts with the complete frame.
    private static let landscapeKey = "playerAspectMode"
    private static let portraitKey = "playerAspectModePortrait"

    static func load(from defaults: UserDefaults) -> Self {
        func read(_ key: String) -> PlayerAspectMode {
            defaults.string(forKey: key).flatMap(PlayerAspectMode.init(rawValue:)) ?? .fit
        }
        return Self(portrait: read(portraitKey), landscape: read(landscapeKey))
    }

    func store(in defaults: UserDefaults) {
        defaults.set(portrait.rawValue, forKey: Self.portraitKey)
        defaults.set(landscape.rawValue, forKey: Self.landscapeKey)
    }
}

enum PlaybackQuality {
    static let options: [String] = ["", "480p", "720p", "1080p"]

    static func normalize(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return options.contains(trimmed) ? trimmed : ""
    }

    static func label(_ quality: String) -> String {
        let normalized = normalize(quality)
        return normalized.isEmpty ? "自动" : normalized
    }

    /// 取字符串里第一组连续数字（如 `1080p` / `超清 720P` -> 1080 / 720）；无则 0。
    static func pixels(of text: String) -> Int {
        guard let range = text.range(of: "[0-9]+", options: .regularExpression) else { return 0 }
        return Int(text[range]) ?? 0
    }

    /// 手动切换清晰度后若本集缺档发生了就近回退，返回一次轻量提示文案；无需提示时返回 nil。
    static func fallbackNotice(requested: String, actualDefinition: String) -> String? {
        let normalized = normalize(requested)
        let actual = actualDefinition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !actual.isEmpty else { return nil }
        let wantedPx = pixels(of: normalized)
        let actualPx = pixels(of: actual)
        guard wantedPx > 0, actualPx > 0, abs(actualPx - wantedPx) > 48 else { return nil }
        let isPureDigits = !actual.isEmpty && actual.utf8.allSatisfy { (48...57).contains($0) }
        let display = isPureDigits ? "\(actual)p" : actual
        return "本集无 \(normalized)，已自动切换为 \(display)"
    }
}

/// Configurable action for a vertical swipe in a landscape playback region.
enum LandscapeVerticalGesture: String, CaseIterable, Identifiable, Codable, Sendable {
    case brightness
    case volume
    case switchEpisode
    case none

    var id: String { rawValue }

    var label: String {
        switch self {
        case .brightness: return "调节亮度"
        case .volume: return "调节音量"
        case .switchEpisode: return "切换剧集"
        case .none: return "关闭"
        }
    }

    static func fromStored(_ raw: String?, default fallback: LandscapeVerticalGesture) -> LandscapeVerticalGesture {
        raw.flatMap(LandscapeVerticalGesture.init(rawValue:)) ?? fallback
    }
}

/// Configurable action for direct horizontal swipe (without holding first) during landscape full-screen playback.
enum LandscapeHorizontalGesture: String, CaseIterable, Identifiable, Codable, Sendable {
    case seek
    case none

    var id: String { rawValue }

    var label: String {
        switch self {
        case .seek: return "调节进度"
        case .none: return "关闭"
        }
    }

    static func fromStored(_ raw: String?, default fallback: LandscapeHorizontalGesture) -> LandscapeHorizontalGesture {
        raw.flatMap(LandscapeHorizontalGesture.init(rawValue:)) ?? fallback
    }
}

/// Persisted landscape full-screen gesture assignments; portrait keeps vertical episode paging untouched.
struct PlayerGestureSettings: Equatable, Sendable {
    var leftVertical: LandscapeVerticalGesture = .brightness
    var middleVertical: LandscapeVerticalGesture = .switchEpisode
    var rightVertical: LandscapeVerticalGesture = .volume
    var horizontal: LandscapeHorizontalGesture = .seek

    static let leftVerticalKey = "playerGestureLeftVertical"
    static let middleVerticalKey = "playerGestureMiddleVertical"
    static let rightVerticalKey = "playerGestureRightVertical"
    static let horizontalKey = "playerGestureHorizontal"

    var hasAnyEnabled: Bool {
        leftVertical != .none || middleVertical != .none || rightVertical != .none || horizontal != .none
    }

    static func load(from defaults: UserDefaults) -> PlayerGestureSettings {
        let left = LandscapeVerticalGesture.fromStored(defaults.string(forKey: leftVerticalKey), default: .brightness)
        let right = LandscapeVerticalGesture.fromStored(defaults.string(forKey: rightVerticalKey), default: .volume)
        // Preserve the choice to disable vertical swipes in installations that only had two regions.
        let middleDefault: LandscapeVerticalGesture = left == .none && right == .none ? .none : .switchEpisode
        return PlayerGestureSettings(
            leftVertical: left,
            middleVertical: LandscapeVerticalGesture.fromStored(defaults.string(forKey: middleVerticalKey), default: middleDefault),
            rightVertical: right,
            horizontal: LandscapeHorizontalGesture.fromStored(defaults.string(forKey: horizontalKey), default: .seek)
        )
    }

    func store(in defaults: UserDefaults) {
        defaults.set(leftVertical.rawValue, forKey: Self.leftVerticalKey)
        defaults.set(middleVertical.rawValue, forKey: Self.middleVerticalKey)
        defaults.set(rightVertical.rawValue, forKey: Self.rightVerticalKey)
        defaults.set(horizontal.rawValue, forKey: Self.horizontalKey)
    }
}

/// Active landscape drag gesture kind once direction is locked.
enum LandscapeGestureKind: Equatable, Sendable {
    case brightness
    case volume
    case switchEpisode
    case horizontalSeek
}

/// Pure gesture arbitration and scaling math shared between UIKit gesture handling and offline tests.
enum PlayerGestureRules {
    /// One axis per long press. A diagonal tail cannot turn a seek into a speed lock.
    struct PortraitHold {
        enum Action: Equatable {
            case seek(Double)
            case toggleSpeedLock
        }
        private enum Axis { case undecided, horizontal, downward, finished }
        private var axis = Axis.undecided
        private(set) var seekFraction: Double?

        mutating func move(dx: Double, dy: Double, width: Double, canSeek: Bool) -> Action? {
            let slop = 16.0
            if axis == .undecided {
                if abs(dx) >= 2 * abs(dy) {
                    guard abs(dx) >= slop else { return nil }
                    axis = canSeek ? .horizontal : .finished
                } else {
                    guard abs(dy) >= slop else { return nil }
                    axis = dy >= abs(dx) ? .downward : .finished
                }
            }
            switch axis {
            case .downward:
                guard dy >= 56 else { return nil }
                axis = .finished
                return .toggleSpeedLock
            case .horizontal:
                let fraction = (dx - min(max(dx, -slop), slop)) / max(width, 1)
                seekFraction = fraction
                return .seek(fraction)
            case .undecided, .finished:
                return nil
            }
        }
    }

    static func episodeDirection(translation: Double, velocity: Double, height: Double) -> Int {
        guard height > 0 else { return 0 }
        let projected = translation + velocity * 0.18
        if projected <= -height * 0.3 { return 1 }
        if projected >= height * 0.3 { return -1 }
        return 0
    }

    static func portraitEpisodeDirection(dx: Double, dy: Double, velocity: Double, height: Double) -> Int {
        let distance = abs(dy)
        // A quick release still needs some real vertical motion before changing episodes.
        guard height > 0, distance >= 24, distance > abs(dx) else { return 0 }
        let threshold = min(max(height / 8, 48), 120)
        let upward = dy < 0
        let forwardVelocity = upward ? -velocity : velocity
        let projected = distance + max(0, forwardVelocity) * 0.18
        guard projected >= threshold else { return 0 }
        return upward ? 1 : -1
    }

    static func mayStartLandscapeDrag(
        downX: Double,
        downY: Double,
        width: Double,
        height: Double,
        leftEdge: Double,
        rightEdge: Double,
        topEdge: Double,
        bottomEdge: Double
    ) -> Bool {
        width > 0 && height > 0 &&
            downX >= leftEdge && downX <= width - rightEdge &&
            downY >= topEdge && downY <= height - bottomEdge
    }

    static func resolveLandscapeGestureKind(
        downX: Double,
        width: Double,
        dx: Double,
        dy: Double,
        settings: PlayerGestureSettings
    ) -> LandscapeGestureKind? {
        guard width > 0 else { return nil }
        if abs(dy) >= abs(dx) {
            let boundary = width / 3
            let action: LandscapeVerticalGesture
            if downX < boundary { action = settings.leftVertical }
            else if downX < boundary * 2 { action = settings.middleVertical }
            else { action = settings.rightVertical }
            switch action {
            case .brightness: return .brightness
            case .volume: return .volume
            case .switchEpisode: return .switchEpisode
            case .none: return nil
            }
        } else {
            switch settings.horizontal {
            case .seek: return .horizontalSeek
            case .none: return nil
            }
        }
    }

    static func adjustedVerticalLevel(
        startLevel: Double,
        totalDy: Double,
        containerHeight: Double,
        maxSpan: Double = 360
    ) -> Double {
        let span = max(1, min(containerHeight * 0.65, maxSpan))
        let clampedStart = min(max(startLevel, 0), 1)
        return min(max(clampedStart - totalDy / span, 0), 1)
    }

    static func batteryPercent(from level: Float) -> Int? {
        guard level.isFinite, level >= 0 else { return nil }
        return min(max(Int((level * 100).rounded()), 0), 100)
    }

    static func formatClock(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

struct FilterOption: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
}

struct FilterGroup: Identifiable, Sendable {
    let id: String
    let name: String
    let options: [FilterOption]
}

enum HGError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

struct LibraryEntry: Identifiable, Codable, Hashable, Sendable {
    var id: String { drama.id }
    var drama: Drama
    var episodeID: String
    var episodeIndex: Int
    var position: Double
    var updatedAt: Date
    var completed = false
    // Earlier first frames, newest first. Old snapshots already identify their latest played episode.
    var previousEpisodeIDs: [String]?

    func hasPlayed(_ episode: Episode) -> Bool {
        !episode.id.isEmpty && (episode.id == episodeID || previousEpisodeIDs?.contains(episode.id) == true)
    }

    mutating func includePlays(from older: LibraryEntry) {
        guard older.id == id else { return }
        var seen: Set<String> = [episodeID, ""]
        var earlier = [String]()
        for value in (previousEpisodeIDs ?? []) + [older.episodeID] + (older.previousEpisodeIDs ?? []) {
            guard value.utf8.count <= 128, seen.insert(value).inserted else { continue }
            earlier.append(value)
            if earlier.count == 512 { break }
        }
        previousEpisodeIDs = earlier.isEmpty ? nil : earlier
    }

    var seriesCompleted: Bool { completed && drama.episodeCount > 0 && episodeIndex >= drama.episodeCount }

    func resumeIndex(in episodes: [Episode]) -> Int? {
        guard let index = episodes.firstIndex(where: { $0.id == episodeID })
                ?? episodes.firstIndex(where: { $0.index == episodeIndex }) else { return nil }
        return completed && index + 1 < episodes.count ? index + 1 : index
    }
}

/// Only progress that affects playback is relevant. A title or timestamp refresh shouldn't reset a preview.
struct FeedWatchPoint: Equatable {
    let id: String
    let index: Int
    let completed: Bool
    let position: Double

    init(_ entry: LibraryEntry) {
        id = entry.episodeID
        index = entry.episodeIndex
        completed = entry.completed
        position = entry.position
    }

    /// Older records only store an episode number. When both IDs are present, they are authoritative.
    func matches(_ other: FeedWatchPoint) -> Bool {
        guard completed == other.completed, position == other.position else { return false }
        if !id.isEmpty && !other.id.isEmpty { return id == other.id }
        return index > 0 && index == other.index
    }

    static func unchanged(_ saved: FeedWatchPoint?, _ current: LibraryEntry?) -> Bool {
        guard let saved, let current else { return saved == nil && current == nil }
        return saved.matches(FeedWatchPoint(current))
    }
}

extension DramaDetail {
    func feedSelection(_ resume: LibraryEntry?) -> (episode: Episode, position: Double)? {
        guard let first = episodes.first else { return nil }
        guard let resume, resume.id == drama.id, let index = resume.resumeIndex(in: episodes) else { return (first, 0) }
        return (episodes[index], resume.completed ? 0 : max(0, resume.position))
    }
}

extension LibraryEntry {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        drama = try fields.decode(Drama.self, forKey: .drama)
        episodeID = try fields.decode(String.self, forKey: .episodeID)
        episodeIndex = try fields.decode(Int.self, forKey: .episodeIndex)
        position = try fields.decode(Double.self, forKey: .position)
        updatedAt = try fields.decode(Date.self, forKey: .updatedAt)
        completed = try fields.decodeIfPresent(Bool.self, forKey: .completed) ?? false
        previousEpisodeIDs = try fields.decodeIfPresent([String].self, forKey: .previousEpisodeIDs)
    }
}
