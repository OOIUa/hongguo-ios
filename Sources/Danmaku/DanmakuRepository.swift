// SPDX-License-Identifier: GPL-3.0-only
// Ported from hongguo-android 0.7.32 (PR #13, GPL-3.0-only), danmaku/DanmakuRepository.kt;
// endpoint, payload and risk-control handling are unchanged. Signing uses this app's own
// ProtocolSigner (app 形态完整签名头) 与 v5 player 形态，请求设备身份与播放保持一致。
import Foundation

/// One official bullet comment, anchored to a playback offset within its episode.
struct Danmaku: Equatable, Sendable {
    let id: String
    let offsetMs: Int64
    let text: String
    let diggCount: Int
}

/// 评论接口的地址与请求体字段集中在这里。接口本身变化（路径、字段、主机）时只改这一个枚举，
/// 渲染、加载与缓存逻辑都不用动。
enum CommentProtocol {
    /// 评论列表路径模板。
    static let pathTemplate = "/novel/commentapi/comment/list/%@/v1/"

    /// 历史可用主机；与播放共用同一网关，主程序换域时优先跟随它。
    static let primaryHost = "https://api5-normal-sinfonlinea.fqnovel.com"
    static let fallbackHost = "https://api5-normal-hl.fqnovel.com"

    static let commentSource = 601
    static let serverChannel = 1000
    static let groupType = 30
    static let commentType = 20
    static let sort = 1
    static let count = 90
    static let aid = 8662
    static let complianceStatus = 0

    static func path(_ vid: String) -> String { String(format: pathTemplate, vid) }

    /// 依次尝试的主机：历史主域在前，随后是播放当前使用的主域，最后是历史备用域。
    static func hosts() -> [String] {
        [primaryHost, "https://" + DramaAPI.playbackHost, fallbackHost].deduplicated()
    }
}

private extension Array where Element == String {
    func deduplicated() -> [String] {
        var seen = Set<String>()
        return filter { seen.insert($0).inserted }
    }
}

/// 评论窗口：一页评论加服务端建议的下一窗口起点。
struct DanmakuWindow: Sendable {
    let comments: [Danmaku]
    let nextStartMs: Int64
}

/// Pulls the platform's official time-anchored comments (弹幕) for one episode, one 30-second
/// window per request. Requests are serialized and throttled because the endpoint is
/// gateway-policed; a risk-control reply carries a server-dictated cooldown that is honored
/// before retrying. An invalid reply leaves the window eligible for a later retry.
///
/// 遇到空正文或传输失败时换下一个主机重试；签名形态固定为 App 形态（评论接口只认这一种，
/// v5 形态固定返回 110001）。进程内首次遇到稀疏弹幕窗口时做一次候选身份择优。
actor DanmakuRepository {
    static let windowMs: Int64 = 30_000
    static let videoUserAgent = "com.phoenix.read/71332 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; Cronet/TTNetVersion:04657795 2026-01-23 QuicVersion:c67e9834 2025-09-08)"

    typealias Transport = @Sendable (URLRequest) async throws -> Data

    private let signer: ProtocolSigner
    /// 评论是匿名面，用每进程固定的随机安装身份，不用播放身份；查询与 medusa 必须一致。
    private var device: [String: String]
    /// 身份择优用的候选身份生成器；为 nil 时不启用（便于离线测试精确控制）。
    private let identityCandidates: (@Sendable () -> [String: String])?
    private let transport: Transport?
    /// 当前使用的主机；成功后保持不变，失败或空正文时轮换。
    private var hostIndex = 0
    /// 每个进程只做一次身份比较，避免反复抽奖。
    private var identityChecked = false
    /// Negative means "no request yet": the first call must not sleep.
    private var lastRequestAt: TimeInterval = -1
    private let clock: @Sendable () -> TimeInterval
    private let nowMs: @Sendable () -> Int64
    private let sleeper: @Sendable (TimeInterval) async throws -> Void

    init(signer: ProtocolSigner = .shared,
         device: [String: String]? = nil,
         identityCandidates: (@Sendable () -> [String: String])? = nil,
         transport: Transport? = nil,
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
         sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.signer = signer
        self.device = device ?? Self.freshAnonymousDevice()
        self.identityCandidates = identityCandidates
        self.transport = transport
        self.clock = clock
        self.nowMs = nowMs
        self.sleeper = sleeper
    }

    static func freshAnonymousDevice() -> [String: String] {
        // Anonymous comment identity: the platform bans identities it sees abused, so comments get
        // fresh install ids once per process instead of the playback identity.
        var profile = PlaybackRegistration.deviceProfile
        profile["version_code"] = "71332"; profile["manifest_version_code"] = "71332"
        profile["update_version_code"] = "71332"; profile["version_name"] = "7.1.3.32"
        profile["device_id"] = Self.randomInstallID()
        profile["iid"] = Self.randomInstallID()
        profile["cdid"] = UUID().uuidString.lowercased()
        return profile
    }

    /// Expose each page immediately so a later failure cannot hide rows already received.
    func window(seriesID: String, vid: String, durationMs: Int64, startMs: Int64,
                onPage: @Sendable ([Danmaku]) -> Void = { _ in }) async throws -> DanmakuWindow {
        var comments: [Danmaku] = []
        var cursor = ""
        var nextStart: Int64 = -1
        var pages = 0
        while true {
            var page = try await fetchWithRetry(seriesID: seriesID, vid: vid, durationMs: durationMs, startMs: startMs, cursor: cursor)
            if pages == 0 {
                page = await maybeImproveIdentity(seriesID: seriesID, vid: vid, durationMs: durationMs, startMs: startMs, cursor: cursor, page: page)
            }
            onPage(page.comments)
            comments += page.comments
            if nextStart < 0 { nextStart = page.nextStartMs }
            cursor = page.cursor
            pages += 1
            if !page.hasMore || cursor.isEmpty || pages >= Self.maxPagesPerWindow { break }
        }
        let start = nextStart > startMs ? nextStart : startMs + Self.windowMs
        return DanmakuWindow(comments: Self.dedupe(comments), nextStartMs: start)
    }

    /// 身份择优：首次遇到“有弹幕但不多”（1..19 条）的窗口时，用同一个窗口再请求一个候选身份，
    /// 留条数多的那个。服务端按匿名身份分配弹幕子集，同一窗口换身份可差 3~6 倍。
    private func maybeImproveIdentity(seriesID: String, vid: String, durationMs: Int64, startMs: Int64, cursor: String, page: DanmakuPage) async -> DanmakuPage {
        guard let provider = identityCandidates, !identityChecked else { return page }
        let current = page.comments.count
        if current <= 0 { return page }
        if current > Self.identityCompareMax {
            identityChecked = true
            return page
        }
        identityChecked = true
        let candidate = provider()
        do {
            let payload = try Self.body(seriesID: seriesID, vid: vid, durationMs: durationMs, startMs: startMs, cursor: cursor)
            let text = try await send(vid: vid, body: payload, using: candidate)
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return page }
            let candidatePage = try parse(text, startMs: startMs)
            if candidatePage.comments.count > current {
                device = candidate
                return candidatePage
            }
        } catch { }
        return page
    }

    private func fetchWithRetry(seriesID: String, vid: String, durationMs: Int64, startMs: Int64, cursor: String) async throws -> DanmakuPage {
        var attempt = 0
        while true {
            do {
                let raw = try await post(vid: vid, body: try Self.body(seriesID: seriesID, vid: vid, durationMs: durationMs, startMs: startMs, cursor: cursor))
                return try parse(raw, startMs: startMs)
            } catch let cooldown as Cooldown {
                guard attempt < Self.maxCooldownRetries else { throw HGError.message("弹幕接口风控中，请稍后再试") }
                attempt += 1
                try await sleeper(cooldown.seconds + Double(Int.random(in: 0..<1000)) / 1000)
            }
        }
    }

    private struct DanmakuPage {
        let comments: [Danmaku]
        let nextStartMs: Int64
        let cursor: String
        let hasMore: Bool
    }

    private struct Cooldown: Error { let seconds: TimeInterval }

    private static func body(seriesID: String, vid: String, durationMs: Int64, startMs: Int64, cursor: String) throws -> Data {
        let business: [String: Any] = ["book_id": seriesID, "start_offset_time": max(0, startMs),
            "playlet_item_duration": max(0, durationMs), "need_danmaku_guide_type": [1, 3, 4, 2]]
        let payload: [String: Any] = ["comment_source": CommentProtocol.commentSource, "server_channel": CommentProtocol.serverChannel,
            "group_id": vid, "group_type": CommentProtocol.groupType, "comment_type": CommentProtocol.commentType,
            "sort": CommentProtocol.sort, "business_param": business, "count": CommentProtocol.count,
            "cursor": cursor, "aid": CommentProtocol.aid, "compliance_status": CommentProtocol.complianceStatus]
        return try ProtocolJSON.data(payload)
    }

    /// 取一页评论。先用当前主机；遇到空正文（网关软拦截的固定表现）或传输失败时，
    /// 换下一个主机再试一次。
    private func post(vid: String, body: Data) async throws -> String {
        try await throttle()
        var firstFailure: Error?
        for _ in 0..<Self.maxTransportTries {
            do {
                let text = try await send(vid: vid, body: body, using: device)
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
            advanceHost()
        }
        if let firstFailure { throw firstFailure }
        return ""
    }

    private func send(vid: String, body: Data, using identity: [String: String]) async throws -> String {
        let hosts = CommentProtocol.hosts()
        let base = hosts[hostIndex % hosts.count] + CommentProtocol.path(vid)
        var params = identity
        params["ts"] = String(nowMs() / 1000)
        let query = params.keys.sorted().map { [$0, params[$0]!] }
        let signed = try await signer.signedRequest(baseURL: base, query: query, body: body, device: identity)
        var headers = signed.headers
        headers["User-Agent"] = Self.videoUserAgent
        headers["Accept"] = "application/json; charset=utf-8,application/x-protobuf"
        headers["x-tt-request-tag"] = "t=0;n=0"
        headers["passport-sdk-version"] = "50561"
        headers["sdk-version"] = "2"
        headers["x-xs-from-web"] = "0"
        headers["x-tt-dt"] = ""
        headers["x-vc-bdturing-sdk-version"] = "3.7.2.cn"
        headers["comment-source"] = String(CommentProtocol.commentSource)
        headers["server-channel"] = String(CommentProtocol.serverChannel)
        if headers["Content-Type"] == nil { headers["Content-Type"] = "application/json; charset=UTF-8" }
        var request = URLRequest(url: signed.url, timeoutInterval: 30)
        request.httpMethod = "POST"; request.httpBody = body; request.httpShouldHandleCookies = false
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let data: Data
        if let transport {
            data = try await transport(request)
        } else {
            data = try await DramaAPI.responseData(for: request, playback: false) { attempt in
                try await Self.session.data(for: attempt)
            }
        }
        guard data.count <= Self.maxBytes else { throw HGError.message("弹幕响应过大") }
        return String(decoding: data, as: UTF8.self)
    }

    /// 空正文或失败时换下一个主机：协议与签名形态固定为 App 形态，只换域名。
    private func advanceHost() {
        hostIndex = (hostIndex + 1) % CommentProtocol.hosts().count
    }

    private func throttle() async throws {
        let now = clock()
        if lastRequestAt >= 0 {
            let wait = Self.throttleSeconds + Double(Int.random(in: 0..<240)) / 1000 - (now - lastRequestAt)
            if wait > 0 { try await sleeper(wait) }
        }
        lastRequestAt = clock()
    }

    private func parse(_ raw: String, startMs: Int64) throws -> DanmakuPage {
        guard let payload = try? ProtocolJSON.object(Data(raw.utf8)) else {
            throw HGError.message("弹幕响应无效")
        }
        if ProtocolJSON.integer(payload["code"]) != 0 {
            let cooldown = Self.cooldownSeconds(ProtocolJSON.text(payload["message"] ?? payload["msg"]))
            if cooldown > 0 { throw Cooldown(seconds: cooldown) }
            throw HGError.message("弹幕接口暂不可用")
        }
        let data = ProtocolJSON.dictionary(payload["data"])
        guard let rows = data["data_list"] as? [Any] else { throw HGError.message("弹幕响应缺少列表") }
        let comments = rows.compactMap(Self.decodeComment)
        let listInfo = ProtocolJSON.dictionary(data["common_list_info"])
        var nextStart = Int64(ProtocolJSON.integer(ProtocolJSON.dictionary(data["extra"])["next_query_danmaku_list_time"]))
        if nextStart == 0 { nextStart = -1 }
        if nextStart <= startMs { nextStart = startMs + Self.windowMs }
        return DanmakuPage(comments: comments, nextStartMs: nextStart, cursor: ProtocolJSON.text(listInfo["cursor"]),
                           hasMore: ProtocolJSON.bool(listInfo["has_more"]))
    }

    // MARK: - Shared helpers

    static func decodeComment(_ row: Any) -> Danmaku? {
        let comment = ProtocolJSON.dictionary(ProtocolJSON.dictionary(row)["comment"])
        let common = ProtocolJSON.dictionary(comment["common"])
        let text = ProtocolJSON.text(ProtocolJSON.dictionary(common["content"])["text"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawOffset = ProtocolJSON.dictionary(comment["expand"])["offset_time"]
        if let number = rawOffset as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        guard !text.isEmpty, let offset = Int64(ProtocolJSON.text(rawOffset)), offset >= 0 else { return nil }
        let stat = ProtocolJSON.dictionary(comment["stat"])
        let rawDigg = stat["digg_count"]
        let digg: Int
        if let nested = rawDigg as? [String: Any] {
            digg = ProtocolJSON.integer(nested["value"])
        } else {
            digg = ProtocolJSON.integer(rawDigg)
        }
        return Danmaku(id: ProtocolJSON.text(comment["comment_id"]), offsetMs: offset, text: text, diggCount: max(0, digg))
    }

    static func dedupe(_ rows: [Danmaku]) -> [Danmaku] {
        var seen = [String: Danmaku]()
        for row in rows { seen[row.id.isEmpty ? "anonymous:\(row.offsetMs):\(row.text)" : "id:\(row.id)"] = row }
        return seen.values.sorted { ($0.offsetMs, $0.id, $0.text) < ($1.offsetMs, $1.id, $1.text) }
    }

    /// The risk-control reply message embeds a JSON payload with ban seconds.
    static func cooldownSeconds(_ message: String) -> TimeInterval {
        guard let detail = try? ProtocolJSON.object(Data(message.utf8)) else { return 0 }
        let minSeconds = ProtocolJSON.integer(detail["min_ban_time"])
        let maxSeconds = ProtocolJSON.integer(detail["max_ban_time"])
        let seconds = minSeconds > 0 ? minSeconds : maxSeconds
        return TimeInterval(max(0, seconds))
    }

    static func randomInstallID() -> String {
        "1" + String((0..<15).map { _ in Character(String(Int.random(in: 0...9))) })
    }

    private static let maxTransportTries = 2
    private static let maxPagesPerWindow = 3
    /// 身份择优的比较上限：1..19 条才值得比较，≥20 视为当前身份已经够密。
    private static let identityCompareMax = 19
    private static let maxCooldownRetries = 2
    private static let throttleSeconds: TimeInterval = 0.18
    private static let maxBytes = 2 * 1024 * 1024

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 45
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()
}

/// One shared repository for every episode the player opens.
enum DanmakuAPI {
    static let repository = DanmakuRepository(identityCandidates: { DanmakuRepository.freshAnonymousDevice() })
}
