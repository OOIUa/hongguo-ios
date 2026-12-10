// SPDX-License-Identifier: GPL-3.0-only
// Adapted from hongguo-android GuessFeed.kt and tsukiyo-zero/hongguoTV kotlin-tv/core
// RecommendationFeed.kt at 97c5b1d15d (2026-10-30); path and card shape referenced there from Xanerix/guoapp.
// Signed-in query and host rotation synchronized from the same file at f22bb3f (2026-11-03, TV 0.1.19).
// Offset stride from hongguoTV PR #59 (open on 2026-11-04), rechecked here with an anonymous request.
// Signed registered identity, 7.4.3.32 context and the bookmall/cell/change continuation synchronized from
// hongguoTV TV 0.1.26, commits 3d319a6 and 62910e0 (2026-11-06), GPL-3.0-only — RecommendationFeed.kt.
import Foundation

/// 官方推荐卡片的曝光统计元数据，仅在内存用于向推荐服务回报曝光过滤信号，不落盘。
struct GuessImpression: Sendable, Equatable {
    let groupID: String
    let recommendInfo: String
    var contentType: Int = 1
    var showType: Int = 407
}

/// The single-column continuation the entry declared; protocol identifiers only, never credentials.
struct GuessFlow: Sendable, Equatable, Codable {
    let cellID: String
    let planID: String
    let versionTag: String
}

/// Short-lived restorable server pagination state; protocol identifiers only, never credentials.
struct GuessCheckpoint: Sendable, Equatable, Codable {
    let session: String
    let offset: Int
    let flow: GuessFlow
    let unsigned: Bool
    let deviceKey: String
    let pendingRecFilterInfo: [String]
}

/// Server pagination of one browse round. `GuessFeed.batch` advances it by the protocol in use: the
/// entry tab by the rows it served, the cell continuation by the server's own next_offset.
struct GuessCursor: Sendable, Equatable {
    var session = "" {
        didSet {
            if oldValue != session { pendingRecFilterInfo = [] }
        }
    }
    var offset = 0
    var flow: GuessFlow?
    /// A signed request was answered with an explicit 110: keep the original unsigned form for this round.
    var unsigned = false
    /// Shown series ids, sent as filter_ids on both entry and cell continuation.
    var filterIDs: [String] = []
    /// Recently shown group ids, sent as recent_impr_gid when available.
    var recentImprGIDs: [String] = []
    /// Per-round UUID matching official video_feed session_uuid.
    var sessionUUID: String = UUID().uuidString.lowercased()
    /// Pull-refresh hint: entry uses client_req_type=1026 (PullRefresh) when set.
    var pullRefresh = false
    /// Server-issued rec_filter_info records pending on this session, kept as raw JSON objects.
    var pendingRecFilterInfo: [String] = []
    /// The registered identity the server session belongs to; a change reads the entry again.
    var identityID: String?
    /// Hashed (deviceID, installID, cdid) for checkpoint verification across launches.
    var identityKey = ""
    /// Restored device key from a persisted checkpoint until the first request binds a live identity.
    var restoredDeviceKey: String?
    /// Extra requests for an empty first page or resumed checkpoint only continue the existing session.
    var continueSessionOnly = false

    var hasProgress: Bool { !session.isEmpty || offset > 0 || flow != nil }

    mutating func restartServer() {
        session = ""
        offset = 0
        flow = nil
        restoredDeviceKey = nil
        pendingRecFilterInfo = []
    }

    func checkpoint() -> GuessCheckpoint? {
        guard let flow, !session.isEmpty, (0...GuessFeed.maxOffset).contains(offset) else { return nil }
        return GuessCheckpoint(
            session: session,
            offset: offset,
            flow: flow,
            unsigned: unsigned,
            deviceKey: restoredDeviceKey ?? identityKey,
            pendingRecFilterInfo: pendingRecFilterInfo
        )
    }

    mutating func restore(_ checkpoint: GuessCheckpoint) {
        session = checkpoint.session
        offset = checkpoint.offset
        flow = checkpoint.flow
        unsigned = checkpoint.unsigned
        restoredDeviceKey = checkpoint.deviceKey
        pendingRecFilterInfo = checkpoint.pendingRecFilterInfo
    }
}

struct GuessBatch: Sendable {
    let dramas: [Drama]
    /// Server pagination token; kept in memory only.
    let session: String
    /// The server pagination was dropped (rejected, host rotated or identity changed): a new offset-0 round.
    var restarted = false
    /// Rows the server sent before local filtering: the entry's offset is counted in rows, not pages.
    var served = 0
    /// The cursor after this batch.
    var cursor = GuessCursor()
    /// Exposure metadata keyed by series_id, used only in memory for impression reporting.
    var impressionsBySeriesID: [String: GuessImpression] = [:]
}

/// The account identity a 猜你喜欢 request may carry. nil requests the anonymous feed.
struct GuessAccount: Sendable {
    let cookie: String
    let device: [String: String]
}

/// HTTP 200 with an empty body, the usual shape of a soft block.
struct GuessEmptyResponse: LocalizedError {
    var errorDescription: String? { "猜你喜欢返回空响应，请稍后重试" }
}

/// Non-200 HTTP response from recommendation gateway; exposes statusCode for 414/400 filter_ids shrinking.
struct GuessHTTPStatusError: LocalizedError {
    let statusCode: Int
    var errorDescription: String? { "猜你喜欢暂时不可用（HTTP \(statusCode)）" }
}

/// Persisted anonymous identity shared by recommendations (independent of playback identity). Reusing the same
/// identity across launches keeps recommendation checkpoints valid and skips cold-start registration RTT.
actor GuessIdentity {
    static let shared = GuessIdentity(store: PlaybackIdentityStore(file: PlaybackIdentityStore.recommendationFile))
    private let store: PlaybackIdentityStore?
    private var current: RegisteredIdentity?
    private var loadedFromDisk = false
    private var failedAt: Date?

    init(store: PlaybackIdentityStore? = nil) {
        self.store = store
    }

    func identity(session: URLSession) async throws -> RegisteredIdentity? {
        if !loadedFromDisk {
            loadedFromDisk = true
            if current == nil, let stored = store?.load() { current = stored }
        }
        if let current { return current }
        if let failedAt, Date().timeIntervalSince(failedAt) < 10 { return nil }
        do {
            let registered = try await PlaybackRegistration.register(session: session)
            failedAt = nil
            if current == nil {
                current = registered
                store?.save(registered)
            }
            return current
        } catch is CancellationError { throw CancellationError() }
        catch { try Task.checkCancellation(); failedAt = Date(); return nil }
    }

    /// Drops an identity the server soft-blocked; one another task already replaced is left alone.
    func forget(_ identity: RegisteredIdentity) {
        if current?.deviceID == identity.deviceID { current = nil }
        store?.remove(identity)
    }
}

/// Official App 书城「猜你喜欢」(bookmall tab_type=16) + 曝光过滤上报（recommend_stat/report/v1）。
///
/// Signed form (hongguoTV 0.1.26): the shared registered identity, the full App signature, version 7.4.3.32 and the
/// registration cookies; signed in, the account's own login cookie replaces them. An explicit 110 on a signed request
/// switches the round back to the original unsigned form, which carries only the account's login cookie.
///
/// When the entry declares `bottom_unlimited` with template 7 and a valid cell and plan, later batches use
/// `bookmall/cell/change/v1/` with the server's next_offset, as the official 7.4.3.32 single-column feed does.
enum GuessFeed {
    static let hosts = ["api5-normal-sinfonlinea.fqnovel.com", "api5-normal-hl.fqnovel.com", "api5-normal-lf.fqnovel.com"]
    static let maxOffset = 600
    static let entryPath = "/reading/bookapi/bookmall/tab/v1/"
    static let cellPath = "/reading/bookapi/bookmall/cell/change/v1/"
    static let reportStatPath = "/reading/distribution/recommend_stat/report/v1/"
    static let signedVersionCode = "74332", signedVersionName = "7.4.3.32"
    static let signedUserAgent = PlaybackRequestProfile.mobileUserAgent
    /// Matches RecommendationHistory.limit (540); automatically shrinks to 240 on HTTP 414/400.
    static let filterLimit = 540
    static let fallbackFilterLimit = 240
    static let recentImprLimit = 30
    static let reportBatchSize = 30
    static let pullRefreshReqType = "1026"
    private static let statSceneFilterImpression = 1
    private static let candidateVideoSeries = 9
    private static let statItemSeriesVideo = 1
    private static let deviceKeys: Set<String> = ["channel", "device_platform", "os", "ssmix", "device_type", "device_brand",
        "language", "os_api", "os_version", "resolution", "dpi", "ac"]

    typealias Sign = @Sendable (String, [[String]], [String: String]) async throws -> SignedProtocolRequest
    typealias SignWithBody = @Sendable (String, [[String]], Data?, [String: String]) async throws -> SignedProtocolRequest
    static let defaultSign: Sign = { base, query, device in
        try await ProtocolSigner.shared.signedRequest(baseURL: base, query: query, body: nil, device: device)
    }
    static let defaultSignWithBody: SignWithBody = { base, query, body, device in
        try await ProtocolSigner.shared.signedRequest(baseURL: base, query: query, body: body, device: device)
    }

    /// The 猜你喜欢 tab's own cell and plan. They identify the tab, not a session: the server returns the same pair for
    /// every entry (measured 2026-11-25), and a continuation needs neither the entry's session nor its (empty) version tag.
    static let directFlow = GuessFlow(cellID: "7294257141911650341", planID: "7294257258253254693", versionTag: "")

    static func deviceKey(_ identity: RegisteredIdentity?) -> String {
        guard let identity else { return "" }
        let raw = [identity.deviceID, identity.installID, identity.cdid].joined(separator: "\u{0}")
        return HGCrypto.sha256(Data(raw.utf8)).hexString
    }

    /// Keeps all valid numeric filter IDs within `limit`. When truncation is needed, preserves both the earliest
    /// head-of-pool items (most likely to reappear after a session reset) and the most recent items.
    static func selectFilterIDs(_ filterIDs: [String], limit: Int = filterLimit) -> [String] {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        let cleaned = filterIDs.filter { ProtocolJSON.identifier($0) != nil && seen.insert($0).inserted }
        guard cleaned.count > limit else { return cleaned }
        let headCount = limit / 2
        let tailCount = limit - headCount
        return Array(cleaned.prefix(headCount)) + Array(cleaned.suffix(tailCount))
    }

    /// Reads one batch. A non-zero `code` is retried on the next host from offset 0; HTTP 414/400 shrinks `filter_ids`
    /// once to `fallbackFilterLimit`; an empty reply to a signed request drops that identity and rotates host.
    static func batch(account: GuessAccount?, cursor input: GuessCursor,
                      identity: () async throws -> RegisteredIdentity? = { nil },
                      forget: (RegisteredIdentity) async -> Void = { _ in },
                      sign: Sign = defaultSign,
                      directFlow: GuessFlow? = nil,
                      fetch: (URLRequest) async throws -> [String: Any]) async throws -> GuessBatch {
        guard (0...maxOffset).contains(input.offset) else { throw HGError.message("猜你喜欢分页超出范围") }
        var cursor = input, restarted = false
        for (attempt, host) in hosts.enumerated() {
            let last = attempt == hosts.count - 1
            if attempt > 0 { cursor.restartServer(); restarted = true }
            let registered = cursor.unsigned ? nil : try await identity()
            let currentKey = deviceKey(registered)
            // The direct continuation is bound to the identity it is sent with, so the check below keeps it.
            if attempt == 0, let directFlow, cursor.flow == nil {
                cursor.flow = directFlow
                cursor.identityID = registered?.deviceID
                cursor.identityKey = currentKey
                cursor.restoredDeviceKey = nil
            }
            let changedDevice: Bool
            if let savedKey = cursor.restoredDeviceKey {
                changedDevice = savedKey != currentKey
            } else {
                changedDevice = registered?.deviceID != cursor.identityID
            }
            if changedDevice && cursor.hasProgress {
                if cursor.continueSessionOnly { throw HGError.message("猜你喜欢会话已变化，请刷新") }
                cursor.restartServer(); restarted = true
            }
            cursor.identityID = registered?.deviceID
            cursor.identityKey = currentKey
            cursor.restoredDeviceKey = nil
            let flow = cursor.flow
            let sentRecFilterInfo = cursor.pendingRecFilterInfo

            func buildRequest(filterCap: Int) async throws -> URLRequest {
                if let registered {
                    return try await signedRequest(account: account, cursor: cursor, identity: registered, host: host, sign: sign, filterCap: filterCap)
                } else {
                    return try self.request(account: account, cursor: cursor, host: host, filterCap: filterCap)
                }
            }

            let object: [String: Any]
            do {
                let firstRequest = try await buildRequest(filterCap: filterLimit)
                object = try await fetch(firstRequest)
            } catch let httpError as GuessHTTPStatusError where (httpError.statusCode == 414 || httpError.statusCode == 400) && cursor.filterIDs.count > fallbackFilterLimit {
                let shrunkRequest = try await buildRequest(filterCap: fallbackFilterLimit)
                object = try await fetch(shrunkRequest)
            } catch is GuessEmptyResponse where !cursor.continueSessionOnly && registered != nil && !last {
                await forget(registered!)
                continue
            }
            let code = ProtocolJSON.integer(object["code"] ?? -1)
            if (object["code"] == nil || code != 0) && !last && !cursor.continueSessionOnly {
                if registered != nil && code == 110 { cursor.unsigned = true }
                continue
            }
            var batch = try flow == nil ? parse(object) : parseCell(object)
            if cursor.continueSessionOnly && !batch.session.isEmpty && batch.session != cursor.session {
                throw HGError.message("猜你喜欢会话已变化，请刷新")
            }
            if flow != nil {
                let next = ProtocolJSON.integer(ProtocolJSON.dictionary(object["data"])["next_offset"] ?? -1)
                guard next > cursor.offset, next <= 1_000_000 else { throw HGError.message("猜你喜欢续页游标未前进，请刷新") }
                cursor.offset = next
            } else if let discovered = cellFlow(object) {
                cursor.flow = discovered; cursor.offset = 0
            } else {
                cursor.offset += max(1, batch.served)
            }
            if !batch.session.isEmpty { cursor.session = batch.session }
            if !batch.dramas.isEmpty && !sentRecFilterInfo.isEmpty {
                let sentSet = Set(sentRecFilterInfo)
                cursor.pendingRecFilterInfo.removeAll { sentSet.contains($0) }
            }
            if !cursor.session.isEmpty {
                let incoming = recFilterInfo(from: object, cell: flow != nil)
                for raw in incoming where !cursor.pendingRecFilterInfo.contains(raw) {
                    cursor.pendingRecFilterInfo.append(raw)
                }
            }
            batch.restarted = restarted
            batch.cursor = cursor
            return batch
        }
        throw HGError.message("猜你喜欢暂不可用，请稍后刷新")
    }

    /// 上报官方单列推荐的曝光过滤统计（POST /reading/distribution/recommend_stat/report/v1/，scene=1 FilterImpression）。
    /// 尽力而为：仅在有注册身份且有可上报项时发送，任何异常均静默忽略，绝不阻塞推荐展示。
    @discardableResult
    static func reportImpressions(
        account: GuessAccount?,
        impressions: [GuessImpression],
        identity: () async throws -> RegisteredIdentity? = { nil },
        sign: SignWithBody = defaultSignWithBody,
        clock: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        send: (URLRequest) async throws -> [String: Any]
    ) async -> Bool {
        guard !impressions.isEmpty else { return false }
        guard let registered = try? await identity() else { return false }
        guard let host = hosts.first else { return false }
        var seenGroups = Set<String>()
        let unique = impressions.filter { !$0.groupID.isEmpty && seenGroups.insert($0.groupID).inserted }
        guard !unique.isEmpty else { return false }

        let device = DramaAPI.deviceQuery(registered)
        let pairs = DramaAPI.playbackQuery(device)
        let cookie = account?.cookie ?? registered.appDeviceCookie
        var reportedAny = false

        for start in stride(from: 0, to: unique.count, by: reportBatchSize) {
            let chunk = unique[start..<min(start + reportBatchSize, unique.count)]
            let nowMS = clock()
            let payload: [String: Any] = [
                "scene": statSceneFilterImpression,
                "stat_data": chunk.map { item -> [String: Any] in
                    [
                        "recommend_info": item.recommendInfo,
                        "group_id": item.groupID,
                        "candidate_data_type": candidateVideoSeries,
                        "content_type": item.contentType,
                        "show_type": item.showType,
                        "stat_item_type": statItemSeriesVideo,
                        "client_time": nowMS,
                    ]
                },
            ]
            guard let bodyData = try? ProtocolJSON.data(payload) else { continue }
            do {
                let signed = try await sign("https://\(host)\(reportStatPath)", pairs, bodyData, device)
                var request = URLRequest(url: signed.url, timeoutInterval: 5)
                request.httpMethod = "POST"
                request.httpBody = bodyData
                request.httpShouldHandleCookies = false
                for (name, value) in signed.headers { request.setValue(value, forHTTPHeaderField: name) }
                request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                request.setValue(PlaybackRequestProfile.userAgent(for: device), forHTTPHeaderField: "User-Agent")
                request.setValue("application/json; charset=utf-8,application/x-protobuf", forHTTPHeaderField: "Accept")
                request.setValue("0", forHTTPHeaderField: "x-xs-from-web")
                request.setValue("2", forHTTPHeaderField: "sdk-version")
                if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
                let reply = try await send(request)
                if reply["code"] != nil && ProtocolJSON.integer(reply["code"]) == 0 { reportedAny = true }
            } catch {
                continue
            }
        }
        return reportedAny
    }

    /// Query pairs shared by both forms; the signed form overrides only the version.
    static func query(account: GuessAccount?, cursor: GuessCursor, signed: Bool, rticket: Int64?, filterCap: Int = filterLimit) -> [(String, String)] {
        var query: [(String, String)] = [("aid","8662"), ("app_name","novelread"), ("channel","update_64"), ("device_platform","android"),
            ("os","android"), ("ssmix","a"), ("device_type","25053RT47C"), ("device_brand","Redmi"), ("language","zh"),
            ("os_api","36"), ("os_version","16"), ("resolution","1280*2772"), ("dpi","520"), ("ac","wifi")]
        func put(_ key: String, _ value: String) {
            if let index = query.firstIndex(where: { $0.0 == key }) { query[index].1 = value } else { query.append((key, value)) }
        }
        if let account {
            for key in account.device.keys.sorted() where deviceKeys.contains(key) { put(key, account.device[key]!) }
        }
        let version = signed ? signedVersionCode : "73532"
        for (key, value) in [("version_code",version), ("version_name",signed ? signedVersionName : "7.3.5.32"), ("manifest_version_code",version),
                             ("update_version_code",version), ("tab_type","16"), ("bottom_tab_type","7"), ("landing_bottom_tab_type","7"),
                             ("offset",String(cursor.offset)), ("client_req_type", cursor.offset == 0 ? "1" : "2"),
                             ("client_template","7")] { put(key, value) }
        if let rticket { put("_rticket", String(rticket)) }
        if !cursor.session.isEmpty { put("session_id", cursor.session) }
        if !cursor.sessionUUID.isEmpty { put("session_uuid", cursor.sessionUUID) }
        if cursor.flow == nil && cursor.pullRefresh && cursor.offset == 0 {
            put("client_req_type", pullRefreshReqType)
        }
        if let flow = cursor.flow {
            for (key, value) in [("cell_id",flow.cellID), ("plan_id",flow.planID), ("version_tag",flow.versionTag), ("client_template","7"),
                                 ("change_type","0"), ("client_req_type","2"),
                                 ("filter_ids",selectFilterIDs(cursor.filterIDs, limit: filterCap).joined(separator: ","))] { put(key, value) }
        } else if !cursor.filterIDs.isEmpty {
            put("filter_ids", selectFilterIDs(cursor.filterIDs, limit: filterCap).joined(separator: ","))
        }
        if !cursor.recentImprGIDs.isEmpty {
            put("recent_impr_gid", Array(cursor.recentImprGIDs.suffix(recentImprLimit)).joined(separator: ","))
        }
        if !cursor.pendingRecFilterInfo.isEmpty {
            put("rec_filter_info_list", "[" + cursor.pendingRecFilterInfo.joined(separator: ",") + "]")
        }
        return query
    }

    static func request(account: GuessAccount?, session: String, offset: Int, host: String = hosts[0], rticket: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> URLRequest {
        var cursor = GuessCursor(); cursor.session = session; cursor.offset = offset
        return try request(account: account, cursor: cursor, host: host, rticket: rticket)
    }

    static func request(account: GuessAccount?, cursor: GuessCursor, host: String = hosts[0], rticket: Int64 = Int64(Date().timeIntervalSince1970 * 1000), filterCap: Int = filterLimit) throws -> URLRequest {
        guard (0...maxOffset).contains(cursor.offset) else { throw HGError.message("猜你喜欢分页超出范围") }
        var components = URLComponents()
        components.scheme = "https"; components.host = host; components.path = cursor.flow == nil ? entryPath : cellPath
        components.percentEncodedQuery = query(account: account, cursor: cursor, signed: false, rticket: rticket, filterCap: filterCap)
            .map { encode($0.0) + "=" + encode($0.1) }.joined(separator: "&")
        var request = URLRequest(url: components.url!, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
        request.setValue("com.dragon.read/73532 (Linux; U; Android 16; zh_CN; 25053RT47C)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("0", forHTTPHeaderField: "X-XS-From-Web")
        request.setValue("2", forHTTPHeaderField: "Sdk-Version")
        if let account { request.setValue(account.cookie, forHTTPHeaderField: "Cookie") }
        return request
    }

    /// The registered profile goes first in the official order; feed pagination adds only non-device fields.
    /// The signer appends the jittered `_rticket` it signs.
    static func signedRequest(account: GuessAccount?, cursor: GuessCursor, identity: RegisteredIdentity, host: String, sign: Sign, filterCap: Int = filterLimit) async throws -> URLRequest {
        let device = DramaAPI.deviceQuery(identity)
        var pairs = DramaAPI.playbackQuery(device)
        // The anonymous registered device owns all device claims; account contributes only its cookie.
        for (key, value) in query(account: account, cursor: cursor, signed: true, rticket: nil, filterCap: filterCap) where device[key] == nil {
            if let index = pairs.firstIndex(where: { $0[0] == key }) { pairs[index][1] = value } else { pairs.append([key, value]) }
        }
        let signed = try await sign("https://\(host)\(cursor.flow == nil ? entryPath : cellPath)", pairs, device)
        var request = URLRequest(url: signed.url, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
        for (name, value) in signed.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue(PlaybackRequestProfile.userAgent(for: device), forHTTPHeaderField: "User-Agent")
        request.setValue("application/json; charset=utf-8,application/x-protobuf", forHTTPHeaderField: "Accept")
        request.setValue("0", forHTTPHeaderField: "x-xs-from-web")
        request.setValue("2", forHTTPHeaderField: "sdk-version")
        let cookie = account?.cookie ?? identity.appDeviceCookie
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        return request
    }

    private static func recommendTab(_ object: [String: Any]) -> [String: Any]? {
        ProtocolJSON.array(ProtocolJSON.dictionary(object["data"])["tab_item"]).map(ProtocolJSON.dictionary)
            .first(where: { ProtocolJSON.text($0["tab_type"]) == "16" })
    }

    /// Only an explicitly enabled single-column continuation with complete identifiers is used.
    static func cellFlow(_ object: [String: Any]) -> GuessFlow? {
        guard let tab = recommendTab(object), (tab["bottom_unlimited"] as? Bool) == true || ProtocolJSON.text(tab["bottom_unlimited"]) == "1",
              ProtocolJSON.integer(tab["client_template"] ?? -1) == 7 else { return nil }
        let cell = ProtocolJSON.dictionary(ProtocolJSON.array(tab["cell_data"]).first)
        let cellID = first(cell["cell_id_str"], cell["cell_id"]), planID = first(tab["bookstore_id"])
        let version = ProtocolJSON.text(tab["version_tag"])
        func numeric(_ value: String) -> Bool { value.count <= 30 && value.first != "0" && !value.isEmpty && value.allSatisfy { $0.isASCII && $0.isNumber } }
        guard numeric(cellID), numeric(planID), version.count <= 4096,
              !version.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return nil }
        return GuessFlow(cellID: cellID, planID: planID, versionTag: version)
    }

    /// Normalizes a cell continuation reply into the entry shape so parsing stays the same. Its has_more=false still
    /// brings new works; the pager's request cap and dedupe end the round.
    static func parseCell(_ object: [String: Any]) throws -> GuessBatch {
        let code = ProtocolJSON.integer(object["code"] ?? -1)
        guard object["code"] != nil, code == 0 else { throw HGError.message("猜你喜欢续刷暂不可用（错误码 \(code)），请稍后刷新") }
        let data = ProtocolJSON.dictionary(object["data"])
        guard let view = data["cell_view"] as? [String: Any] else { throw HGError.message("猜你喜欢续刷单元缺失") }
        let cell: [String: Any] = view["cell_data"] != nil ? view : ["cell_data": [view]]
        let tab: [String: Any] = ["tab_type": 16, "session_id": ProtocolJSON.text(data["session_id"]), "cell_data": [cell]]
        return try parse(["code": 0, "data": ["tab_item": [tab]]])
    }

    static func parse(_ object: [String: Any]) throws -> GuessBatch {
        let code = ProtocolJSON.integer(object["code"] ?? -1)
        guard object["code"] != nil, code == 0 else { throw HGError.message("猜你喜欢暂不可用（错误码 \(code)），请稍后刷新") }
        guard let tab = recommendTab(object) else { throw HGError.message("猜你喜欢数据格式已变化") }
        let session = ProtocolJSON.text(tab["session_id"])
        guard session.count <= 4096, !session.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw HGError.message("猜你喜欢分页标记无效")
        }
        // No 30-card cap: a large batch keeps every valid work after the thirtieth (hongguoTV 3d319a6).
        var seen = Set<String>(), dramas = [Drama](), impressions = [String: GuessImpression](), served = 0
        for cell in ProtocolJSON.array(tab["cell_data"]).map(ProtocolJSON.dictionary) {
            let cellShowType = ProtocolJSON.integer(cell["show_type"])
            for card in ProtocolJSON.array(cell["cell_data"]).map(ProtocolJSON.dictionary) {
                let rawShowType = ProtocolJSON.integer(card["show_type"])
                let showType = rawShowType > 0 ? rawShowType : (cellShowType > 0 ? cellShowType : 407)
                let cardRecFilter = nonEmptyDict(card["rec_filter_info"])
                    ?? nonEmptyDict(ProtocolJSON.dictionary(card["cell_extra_data"])["rec_filter_info"])
                let cardRecInfo = first(card["recommend_info"])
                for value in ProtocolJSON.array(card["video_data"]) {
                    served += 1
                    let raw = ProtocolJSON.dictionary(value), detail = ProtocolJSON.dictionary(raw["video_detail"])
                    let row = detail.isEmpty ? raw : detail
                    let id = first(row["series_id"], row["book_id"]), title = first(row["series_title"], row["book_name"], row["title"])
                    guard id.count <= 24, ProtocolJSON.identifier(id) != nil, !title.isEmpty, seen.insert(id).inserted else { continue }
                    let firstVID = extractFirstEpisodeVID(raw: raw, detail: detail)
                    let commentCount = extractFirstEpisodeCommentCount(raw: raw, detail: detail)
                    dramas.append(Drama(
                        id: id,
                        title: title,
                        coverURL: clean(first(row["series_cover"], row["cover"])),
                        summary: first(row["series_intro"], row["video_desc"]),
                        episodeCount: max(0, ProtocolJSON.integer(row["episode_cnt"])),
                        firstEpisodeVID: firstVID,
                        commentCount: commentCount
                    ))
                    let recFilter = nonEmptyDict(raw["rec_filter_info"]) ?? nonEmptyDict(detail["rec_filter_info"]) ?? cardRecFilter
                    let groupID = first(raw["recommend_group_id"], detail["recommend_group_id"], recFilter?["rec_group_id"], id)
                    let recInfo = first(raw["recommend_info"], detail["recommend_info"], cardRecInfo)
                    if !groupID.isEmpty || !recInfo.isEmpty {
                        let rowContentType = ProtocolJSON.integer(row["content_type"])
                        let rawContentType = ProtocolJSON.integer(raw["content_type"])
                        let contentType = rowContentType > 0 ? rowContentType : (rawContentType > 0 ? rawContentType : 1)
                        impressions[id] = GuessImpression(groupID: groupID, recommendInfo: recInfo, contentType: contentType, showType: showType)
                    }
                }
            }
        }
        return GuessBatch(dramas: dramas, session: session, served: served, impressionsBySeriesID: impressions)
    }

    private static func extractFirstEpisodeVID(raw: [String: Any], detail: [String: Any]) -> String {
        let detailList = ProtocolJSON.array(detail["video_list"])
        let list = detailList.isEmpty ? ProtocolJSON.array(raw["video_list"]) : detailList
        var bestVID = ""
        var bestIndex = Int.max
        for item in list {
            let episode = ProtocolJSON.dictionary(item)
            guard let vid = ProtocolJSON.identifier(episode["vid"]) else { continue }
            let index = ProtocolJSON.integer(episode["vid_index"])
            if bestVID.isEmpty || (index > 0 && index < bestIndex) {
                bestVID = vid
                if index > 0 { bestIndex = index }
                if bestIndex == 1 { return bestVID }
            }
        }
        if !bestVID.isEmpty { return bestVID }
        return ProtocolJSON.identifier(raw["vid"]) ?? ProtocolJSON.identifier(detail["vid"]) ?? ""
    }

    private static func extractFirstEpisodeCommentCount(raw: [String: Any], detail: [String: Any]) -> Int64 {
        let direct = max(ProtocolJSON.int64(raw["comment_count"]), ProtocolJSON.int64(detail["comment_count"]))
        if direct > 0 { return direct }
        let detailList = ProtocolJSON.array(detail["video_list"])
        let list = detailList.isEmpty ? ProtocolJSON.array(raw["video_list"]) : detailList
        var bestCount: Int64 = 0
        var bestIndex = Int.max
        for item in list {
            let episode = ProtocolJSON.dictionary(item)
            let count = ProtocolJSON.int64(episode["comment_count"])
            guard count > 0 else { continue }
            let index = ProtocolJSON.integer(episode["vid_index"])
            if bestCount == 0 || (index > 0 && index < bestIndex) {
                bestCount = count
                if index > 0 { bestIndex = index }
                if bestIndex == 1 { return bestCount }
            }
        }
        return bestCount
    }

    private static func recFilterInfo(from object: [String: Any], cell: Bool) -> [String] {
        let data = ProtocolJSON.dictionary(object["data"])
        let section: [String: Any]? = cell ? nonEmptyDict(data["cell_view"]) : recommendTab(object)
        guard let root = section else { return [] }
        var queue: [[String: Any]] = [root]
        var cursor = 0
        var seen = Set<String>()
        var result = [String]()
        while cursor < queue.count {
            let node = queue[cursor]; cursor += 1
            for candidate in [nonEmptyDict(node["rec_filter_info"]),
                              nonEmptyDict(ProtocolJSON.dictionary(node["cell_extra_data"])["rec_filter_info"])] {
                if let candidate, let bytes = try? ProtocolJSON.data(candidate),
                   let raw = String(data: bytes, encoding: .utf8), seen.insert(raw).inserted {
                    result.append(raw)
                }
            }
            for child in ProtocolJSON.array(node["cell_data"]) {
                if let dict = nonEmptyDict(child) { queue.append(dict) }
            }
            for child in ProtocolJSON.array(node["video_data"]) {
                if let dict = nonEmptyDict(child) { queue.append(dict) }
            }
            if let detail = nonEmptyDict(node["video_detail"]) { queue.append(detail) }
        }
        return result
    }

    private static func nonEmptyDict(_ value: Any?) -> [String: Any]? {
        let dict = ProtocolJSON.dictionary(value)
        return dict.isEmpty ? nil : dict
    }

    private static func first(_ values: Any?...) -> String {
        values.map { ProtocolJSON.text($0).trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
    }
    private static func clean(_ value: String) -> String {
        value.replacingOccurrences(of: "\\/", with: "/").replacingOccurrences(of: "\\u002F", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&").replacingOccurrences(of: "&amp;", with: "&")
    }
    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")) ?? ""
    }
}

/// One browse round of 猜你喜欢 for one owner. Supports active-session continuation on manual refresh, short-lived
/// persisted checkpoints across launches, impression reporting, oldest-fallback on empty pools, and direct-flow
/// continuation-first opening when no active checkpoint is available.
actor GuessPager {
    nonisolated let owner: UUID?
    private let fetch: @Sendable (GuessCursor) async throws -> GuessBatch
    /// The continuation-first form of `fetch`; nil disables the fast path and reads the entry as before.
    private let directFetch: (@Sendable (GuessCursor) async throws -> GuessBatch)?
    private var cursor = GuessCursor()
    private var seen = [String]()
    private var recentImprGIDs = [String]()
    private var inherit: GuessPager?
    private var batches = 0
    private let history: RecommendationHistory?
    private let historyKey: String
    private let restoreCheckpoint: Bool
    private let initialCheckpoint: GuessCheckpoint?
    private let fallbackOldestOnEmpty: Bool
    private let onImpressions: (@Sendable ([GuessImpression]) -> Void)?
    private var restored = false

    static let emptyFirstPageExtraRequests = 6

    init(owner: UUID?, previous: GuessPager? = nil, history: RecommendationHistory? = nil, historyKey: String = "anonymous",
         restoreCheckpoint: Bool = false, initialCheckpoint: GuessCheckpoint? = nil, pullRefresh: Bool = false,
         fallbackOldestOnEmpty: Bool = false, onImpressions: (@Sendable ([GuessImpression]) -> Void)? = nil,
         fetch: @escaping @Sendable (GuessCursor) async throws -> GuessBatch,
         direct: (@Sendable (GuessCursor) async throws -> GuessBatch)? = nil) {
        self.owner = owner; self.fetch = fetch; self.directFetch = direct
        self.history = history; self.historyKey = historyKey
        self.restoreCheckpoint = restoreCheckpoint
        self.initialCheckpoint = initialCheckpoint
        self.fallbackOldestOnEmpty = fallbackOldestOnEmpty
        self.onImpressions = onImpressions
        cursor.pullRefresh = pullRefresh
        inherit = previous?.owner == owner ? previous : nil
    }

    /// Where a round opens on the continuation. The server pages about six works per offset step, so a start as far in
    /// as this owner has already seen reaches works that are new to it; nothing seen yet opens at the start.
    static func openingOffset(seen: Int) -> Int {
        min(maxOffsetStep * (seen / maxOffsetStep), GuessFeed.maxOffset - maxOffsetStep)
    }
    /// One server page of the continuation, in offset units (measured 2026-11-25: next_offset advances by 6).
    static let maxOffsetStep = 6

    var seenIDs: [String] { get async { _ = await restoreState(); return seen } }
    var recentImpressionGIDs: [String] { get async { _ = await restoreState(); return recentImprGIDs } }
    func activeCheckpoint() -> GuessCheckpoint? { cursor.checkpoint() }

    private func restoreState() async -> Bool {
        guard !restored else { return false }
        var resuming = false
        if let previous = inherit {
            seen = await previous.seenIDs
            recentImprGIDs = await previous.recentImpressionGIDs
            inherit = nil
        }
        var savedCheckpoint: GuessCheckpoint?
        if let history {
            seen = RecommendationHistory.normalized(await history.recent(for: historyKey) + seen)
            if restoreCheckpoint && initialCheckpoint == nil {
                savedCheckpoint = await history.recentCheckpoint(for: historyKey)
            }
        }
        if let checkpoint = initialCheckpoint ?? savedCheckpoint {
            cursor.restore(checkpoint)
            resuming = true
        }
        restored = true
        return resuming
    }

    func next() async throws -> DramaPage {
        var resuming = await restoreState()
        try Task.checkCancellation()
        let firstPage = batches == 0
        let requestLimit = firstPage ? (3 + Self.emptyFirstPageExtraRequests) : 3
        var dramas = [Drama](), deliveredImpressions = [GuessImpression](), requests = 0
        var fallbackOrder = [String](), fallbackDramas = [String: Drama](), fallbackImpressions = [String: GuessImpression]()
        var nextCursor = cursor
        var nextSeen = seen
        var nextRecentImpr = recentImprGIDs
        var received = 0
        var sessionAdvanced = false
        var saveCheckpoint = true
        var restartedFromResumed = false

        func recordBatch(_ batch: GuessBatch) {
            for drama in batch.dramas {
                if fallbackDramas[drama.id] == nil {
                    fallbackOrder.append(drama.id)
                    fallbackDramas[drama.id] = drama
                }
                if let imp = batch.impressionsBySeriesID[drama.id] {
                    fallbackImpressions[drama.id] = imp
                    if !imp.groupID.isEmpty {
                        nextRecentImpr.removeAll { $0 == imp.groupID }
                        nextRecentImpr.append(imp.groupID)
                        if nextRecentImpr.count > GuessFeed.recentImprLimit {
                            nextRecentImpr.removeFirst(nextRecentImpr.count - GuessFeed.recentImprLimit)
                        }
                    }
                }
                if !nextSeen.contains(drama.id) {
                    nextSeen.append(drama.id)
                    dramas.append(drama)
                    if let imp = batch.impressionsBySeriesID[drama.id] { deliveredImpressions.append(imp) }
                }
            }
            if nextSeen.count > RecommendationHistory.limit {
                nextSeen.removeFirst(nextSeen.count - RecommendationHistory.limit)
            }
        }

        if firstPage, !resuming, let directFetch, cursor.offset <= GuessFeed.maxOffset {
            var opening = cursor
            opening.filterIDs = nextSeen
            opening.recentImprGIDs = nextRecentImpr
            opening.offset = Self.openingOffset(seen: nextSeen.count)
            do {
                let batch = try await directFetch(opening)
                try Task.checkCancellation()
                requests += 1; received += 1
                nextCursor = batch.cursor
                sessionAdvanced = !nextCursor.session.isEmpty && nextCursor.offset > opening.offset && !batch.restarted
                recordBatch(batch)
            } catch is CancellationError { throw CancellationError() }
            catch { requests += 1 } // The continuation did not answer: the entry below reads the round as before.
        }

        while dramas.count < (firstPage ? 1 : 6) && requests < requestLimit && nextCursor.offset <= GuessFeed.maxOffset {
            let continuingEmpty = requests >= 3
            if continuingEmpty && !sessionAdvanced { break }
            let prevOffset = nextCursor.offset
            let prevSession = nextCursor.session
            let resumedRequest = resuming
            resuming = false
            var request = nextCursor
            request.filterIDs = nextSeen
            request.recentImprGIDs = nextRecentImpr
            request.continueSessionOnly = resumedRequest || continuingEmpty
            let batch: GuessBatch
            do { batch = try await fetch(request) }
            catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                if resumedRequest {
                    nextCursor.restartServer()
                    nextCursor.unsigned = false
                    restartedFromResumed = true
                    if let history { await history.remember(nextSeen, checkpoint: nil, for: historyKey) }
                    continue
                }
                if dramas.isEmpty && !continuingEmpty { throw error }
                saveCheckpoint = false
                break
            }
            try Task.checkCancellation()
            requests += 1; received += 1
            nextCursor = batch.cursor
            nextCursor.continueSessionOnly = false
            sessionAdvanced = !nextCursor.session.isEmpty && nextCursor.offset > prevOffset && !batch.restarted
            if continuingEmpty && (!sessionAdvanced || nextCursor.session != prevSession) { break }
            recordBatch(batch)
            if dramas.isEmpty && firstPage && nextCursor.offset > GuessFeed.maxOffset && !restartedFromResumed && requests < requestLimit {
                nextCursor.restartServer()
                restartedFromResumed = true
            }
        }
        try Task.checkCancellation()

        if dramas.isEmpty && firstPage && fallbackOldestOnEmpty && !fallbackOrder.isEmpty {
            var orderIndex = [String: Int]()
            for (idx, id) in nextSeen.enumerated() { orderIndex[id] = idx }
            let recycledIDs = fallbackOrder.sorted { (orderIndex[$0] ?? Int.max) < (orderIndex[$1] ?? Int.max) }.prefix(6)
            for id in recycledIDs {
                guard let drama = fallbackDramas[id] else { continue }
                dramas.append(drama)
                if let imp = fallbackImpressions[id] { deliveredImpressions.append(imp) }
                nextSeen.removeAll { $0 == id }
                nextSeen.append(id)
            }
            if nextSeen.count > RecommendationHistory.limit {
                nextSeen.removeFirst(nextSeen.count - RecommendationHistory.limit)
            }
        }

        cursor = nextCursor
        seen = nextSeen
        recentImprGIDs = nextRecentImpr
        batches += received
        let savedCheckpoint = saveCheckpoint ? cursor.checkpoint() : nil
        if let history { await history.remember(seen, checkpoint: savedCheckpoint, for: historyKey) }
        if !dramas.isEmpty && !deliveredImpressions.isEmpty {
            onImpressions?(deliveredImpressions)
        }
        if firstPage && dramas.isEmpty && !seen.isEmpty {
            throw HGError.message("推荐接口暂未返回新作品（最近已去重 \(seen.count) 部），可稍后刷新，或切换其他分类继续发现。")
        }
        return DramaPage(dramas: dramas, hasMore: !dramas.isEmpty && cursor.offset <= GuessFeed.maxOffset, nextOffset: batches)
    }
}
