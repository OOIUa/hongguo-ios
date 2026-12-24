// SPDX-License-Identifier: GPL-3.0-only
// Adapted from N3urda/hongguoTV 6672b55, including the issue 61 capability repair.
// Preload request based on jackotom/hongguo-drama v9.9.2, src/native/app-source.js (preloadRequest).
import Foundation

/// Shared registration/query/UA profile, aligned with lvguo-core 1.1.9 (98e13a6).
enum PlaybackRequestProfile {
    static let parameters: [String: String] = [
        "device_platform":"android", "os":"android", "ssmix":"a",
        "channel":"vivo_8662_64", "aid":"8662", "app_name":"novelread",
        "version_code":"74332", "version_name":"7.4.3.32",
        "manifest_version_code":"74332", "update_version_code":"74332",
        "resolution":"1920*1080", "dpi":"280", "device_type":"PGT-AN10",
        "device_brand":"HONOR", "language":"zh", "os_api":"31", "os_version":"12",
        "ac":"wifi", "host_abi":"arm64-v8a", "dragon_device_type":"phone",
        "pv_player":"74332", "compliance_status":"0", "need_personal_recommend":"1",
        "player_so_load":"1", "is_android_pad_screen":"0", "rom_version":"V417IR+release-keys"
    ]
    static let build = "V417IR"
    static let mobileUserAgent = "com.phoenix.read/\(parameters["version_code"]!) (Linux; U; Android \(parameters["os_version"]!); zh_CN_#Hans; \(parameters["device_type"]!); Build/\(build);tt-ok/3.12.13.20)"
    static let tabUserAgent = mobileUserAgent

    /// Builds a playback User-Agent matching `device_type` in `values`, falling back to `mobileUserAgent`.
    static func userAgent(for values: [String: String]) -> String {
        let defaultModel = parameters["device_type"]!
        guard let raw = values["device_type"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw != defaultModel else { return mobileUserAgent }
        let safe = headerModel(reportedValue(raw))
        return "com.phoenix.read/\(parameters["version_code"]!) (Linux; U; Android \(parameters["os_version"]!); zh_CN_#Hans; \(safe); Build/\(build);tt-ok/3.12.13.20)"
    }

    static func reportedValue(_ value: String?) -> String {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.count <= 128,
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return "unknown" }
        return value
    }

    static func headerModel(_ value: String) -> String {
        if value.unicodeScalars.allSatisfy({ $0.value < 127 }) { return value }
        return value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "unknown"
    }
}

extension DramaAPI {
    enum MultiModelRoute {
        case preload, player, legacy
        var url: String {
            if self == .preload { return "https://reading.snssdk.com/novel/player/multi_video_model/preload/v1" }
            let base = "https://api5-normal-sinfonlinea.fqnovel.com/novel/player/multi_video_model/"
            return base + (self == .player ? "player/v1/" : "v1/")
        }
    }

    static let singleV5URL = "https://api5-normal-sinfonlinea.fqnovel.com/novel/player/video_model/v1/"
    static let mobileUserAgent = PlaybackRequestProfile.mobileUserAgent

    static let singleTabURL = "https://api5-normal-sinfonlinea.fqnovel.com/reading/bookapi/video_tab/video_model/v1/"
    static let videoTabV5URL = "https://api5-normal-sinfonlineb.fqnovel.com/reading/bookapi/video_tab/multi_video_model/v1/"

    static let videoTabV5UserAgent = PlaybackRequestProfile.tabUserAgent

    /// 官方播放 query 的完整设备上下文（2026-11-24 对齐 hongguo-android c0821c6 / lvguo-tv 的可用形态）。
    ///
    /// 此前只发 12～21 个参数，缺 resolution / dpi / os_api / rom_version / host_abi /
    /// dragon_device_type / compliance_status / player_so_load 等分量。签名本身合法，
    /// 但上游把这些当作「设备画像不完整」，同样回 200 + 0 字节。注册下发 klink_egdi 时附带
    /// （空值不写，避免污染签名串）。
    static func deviceQuery(_ identity: RegisteredIdentity) -> [String: String] {
        var values = PlaybackRequestProfile.parameters
        values["cdid"] = identity.cdid
        values["iid"] = identity.installID
        values["device_id"] = identity.deviceID
        if !identity.egdi.isEmpty { values["klink_egdi"] = identity.egdi }
        return values
    }

    /// Core 1.1.9 的单集接口用布尔文本，旧版多集接口用数字。
    static func videoTabV5Query(_ identity: RegisteredIdentity, episodeID: String, single: Bool = false) throws -> [[String]] {
        guard ProtocolJSON.identifier(episodeID) != nil else { throw HGError.message("分集编号无效") }
        var values = deviceQuery(identity)
        for (name, value) in [("video_id",episodeID),("video_id_type","0"),("device_level","1"),
                              ("need_all_video_definition",single ? "true" : "1"),
                              ("need_mp4_align",single ? "false" : "0"),("use_os_player",single ? "false" : "0"),
                              ("video_platform","1024"),("source","0"),("from_video_id","")] { values[name] = value }
        return values.keys.sorted().map { [$0, values[$0]!] }
    }

    /// medusa 信封的 `who`（设备画像）。签名器从中取 device_id / device_type / device_brand / os_version /
    /// version_name / channel；键按字母排序，保证同一台设备每次生成相同顺序。
    static func mobileDevice(_ identity: RegisteredIdentity) -> [String: String] {
        deviceQuery(identity)
    }

    static func multiModelPayload(episodeID: String, route: MultiModelRoute, isAlbumEpisode: Bool = false) throws -> [String: Any] {
        guard ProtocolJSON.identifier(episodeID) != nil else { throw HGError.message("分集编号无效") }
        var options: [String: Any] = ["detail_page_version":0, "device_level":route == .preload ? 2 : 1, "disable_digg_stat":false,
            "disable_video_relate_book":false, "need_all_video_definition":true, "need_mp4_align":false,
            "use_os_player":false, "use_server_dns":false, "video_platform":1024]
        let contentType = isAlbumEpisode ? "1001" : (route == .preload ? "1004" : "1")
        var payload: [String: Any] = ["mixed_video_id_map":[contentType:[episodeID]]]
        switch route {
        case .preload:
            payload["dr_scene"] = "preload"
        case .player:
            options["caller_scene"] = "player"
            payload["dr_scene"] = "player"
        case .legacy:
            payload["video_id"] = episodeID
            payload["content_type"] = isAlbumEpisode ? 1001 : 1
        }
        payload["biz_param"] = options
        return payload
    }

    static func mobileBody(episodeID: String, route: MultiModelRoute = .player, isAlbumEpisode: Bool = false) throws -> Data {
        try HGCrypto.gzip(ProtocolJSON.data(multiModelPayload(episodeID: episodeID, route: route, isAlbumEpisode: isAlbumEpisode)))
    }

    static func multiModelRequest(episodeID: String, route: MultiModelRoute, identity: RegisteredIdentity,
                                  signer: ProtocolSigner, now: Int64, isAlbumEpisode: Bool = false) async throws -> (request: SignedProtocolRequest, body: Data) {
        let body = try mobileBody(episodeID: episodeID, route: route, isAlbumEpisode: isAlbumEpisode)
        let device = deviceQuery(identity)
        let signed = try await signer.signedPlaybackV5(baseURL: route.url,
            query: device.keys.sorted().map { [$0, device[$0]!] }, body: body, device: device, now: now)
        var headers = signed.headers
        headers["User-Agent"] = mobileUserAgent
        headers["Accept"] = "application/json"
        headers["Content-Type"] = "application/json; charset=utf-8"
        headers["Content-Encoding"] = "gzip"
        return (SignedProtocolRequest(url: signed.url, headers: headers), body)
    }

    /// 与 Android v0.8.5 共用单集请求格式。复用本地组件，不附带账号 Cookie。
    static func singleV5Request(episodeID: String, identity: RegisteredIdentity, signer: ProtocolSigner,
                                now: Int64, isAlbumEpisode: Bool = false) async throws -> (request: SignedProtocolRequest, body: Data) {
        guard ProtocolJSON.identifier(episodeID) != nil else { throw HGError.message("分集编号无效") }
        let options: [String: Any] = ["detail_page_version":0, "device_level":1, "need_all_video_definition":true,
            "need_mp4_align":false, "use_os_player":false, "use_server_dns":false, "video_platform":3]
        var payload: [String: Any] = ["biz_param": options, "video_id": episodeID]
        if isAlbumEpisode { payload["content_type"] = 1001 }
        let body = try HGCrypto.gzip(ProtocolJSON.data(payload))
        let values = deviceQuery(identity)
        let signed = try await signer.signedPlaybackV5(baseURL: singleV5URL,
            query: values.keys.sorted().map { [$0, values[$0]!] }, body: body, device: mobileDevice(identity), now: now)
        guard let url = URLComponents(url: signed.url, resolvingAgainstBaseURL: false),
              let query = url.percentEncodedQuery, let ticket = url.queryItems?.first(where: { $0.name == "_rticket" })?.value
        else { throw HGError.message("单集播放请求无效") }
        var headers = try PlayerSign.headers(query: query, body: body, nowMs: now, deviceID: identity.deviceID)
        headers.merge(signed.headers) { $1 }
        headers["x-ss-req-ticket"] = ticket
        headers["User-Agent"] = mobileUserAgent
        headers["Accept"] = "application/json"
        headers["Content-Type"] = "application/json; charset=utf-8"
        headers["Content-Encoding"] = "gzip"
        return (SignedProtocolRequest(url: signed.url, headers: headers), body)
    }

    private static func playbackRowMatches(_ row: [String: Any], episodeID: String, isAlbumEpisode: Bool = false) throws -> Bool {
        try checkPlaybackBusinessRejection(row)
        if isAlbumEpisode {
            if albumUnavailable(row) { throw PlaybackRefusal() }
            guard matchesSeries(row, id: episodeID),
                  row["content_type"] == nil || ProtocolJSON.text(row["content_type"]) == "1001" else { return false }
        }
        for key in ["code", "Code"] where row[key] != nil {
            guard ProtocolJSON.text(row[key]) == "0" else { return false }
        }
        for key in ["vid", "episode_id"] where row[key] != nil {
            guard ProtocolJSON.identifier(row[key]) == episodeID else { return false }
        }
        // Media models also use video_id for an opaque clip identifier.
        if let value = row["video_id"] {
            let id = ProtocolJSON.text(value).trimmingCharacters(in: .whitespacesAndNewlines)
            if id.utf8.allSatisfy({ (48...57).contains($0) }) && id != episodeID { return false }
        }
        return true
    }

    private static func episodePayload(_ data: Data, episodeID: String, isAlbumEpisode: Bool = false) throws -> [String: Any]? {
        guard data.count <= 2 * 1024 * 1024 else { throw HGError.message("播放信息过大") }
        guard ProtocolJSON.identifier(episodeID) != nil, let root = try? ProtocolJSON.object(data),
              try playbackRowMatches(root, episodeID: episodeID, isAlbumEpisode: isAlbumEpisode),
              root["code"] != nil || root["Code"] != nil else { return nil }
        let payload = ProtocolJSON.dictionary(root["data"])
        guard !payload.isEmpty, try playbackRowMatches(payload, episodeID: episodeID, isAlbumEpisode: isAlbumEpisode) else { return nil }
        return payload
    }

    // A creator upload can be indexed under 1001, under video_model_data or directly by ID.
    // A denial or an explicit index without this child must never fall through to another partition.
    static func albumVideoModel(_ data: Data, episodeID: String, single: Bool = false) throws -> [String: Any]? {
        guard let payload = try episodePayload(data, episodeID: episodeID, isAlbumEpisode: true) else { return nil }
        let group: [String: Any]
        if let uploads = payload["1001"] {
            group = ProtocolJSON.dictionary(uploads)
        } else if payload["1004"] != nil || payload["1"] != nil {
            return nil
        } else if let entries = payload["video_model_data"] {
            group = ProtocolJSON.dictionary(entries)
        } else if single && payload[episodeID] == nil {
            group = [episodeID: payload]
        } else {
            group = payload
        }
        guard try playbackRowMatches(group, episodeID: episodeID, isAlbumEpisode: true) else { return nil }
        let child = ProtocolJSON.dictionary(group[episodeID])
        guard !child.isEmpty, try playbackRowMatches(child, episodeID: episodeID, isAlbumEpisode: true),
              let model = singleVideoModel(child),
              try playbackRowMatches(model, episodeID: episodeID, isAlbumEpisode: true) else { return nil }
        return model
    }

    /// An indexed response is authoritative. Never substitute a sibling or an unindexed model.
    static func singleTabVideoModel(_ data: Data, episodeID: String) throws -> [String: Any]? {
        guard let payload = try episodePayload(data, episodeID: episodeID) else { return nil }
        let entry: [String: Any]
        if let indexed = payload["video_model_data"], !(indexed is NSNull) {
            let rows = ProtocolJSON.dictionary(indexed)
            guard try playbackRowMatches(rows, episodeID: episodeID) else { return nil }
            entry = ProtocolJSON.dictionary(rows[episodeID])
            guard !entry.isEmpty, try playbackRowMatches(entry, episodeID: episodeID) else { return nil }
        } else {
            entry = payload
        }
        guard let model = singleVideoModel(entry), try playbackRowMatches(model, episodeID: episodeID) else { return nil }
        let list = model["video_list"]
        guard (list as? [Any])?.isEmpty == false || (list as? [String: Any])?.isEmpty == false
                || !ProtocolJSON.text(model["fallback_api"]).isEmpty else { return nil }
        return model
    }

    static func mobileVideoModel(_ data: Data, episodeID: String, route: MultiModelRoute = .player, isAlbumEpisode: Bool = false) throws -> [String: Any]? {
        if isAlbumEpisode { return try albumVideoModel(data, episodeID: episodeID) }
        return try indexedVideoModel(data, episodeID: episodeID, preferContentType: route == .preload)
    }

    static func indexedVideoModel(_ data: Data, episodeID: String, preferContentType: Bool = true) throws -> [String: Any]? {
        guard let payload = try episodePayload(data, episodeID: episodeID) else { return nil }
        let entries: [String: Any]
        if preferContentType {
            // hongguo-drama v9.9.2 app-race-source.js chooses one index before looking up the episode.
            // A missing episode in the selected index must not be replaced from a different partition.
            let index = ["1004", "video_model_data"].first { payload[$0] != nil && !(payload[$0] is NSNull) }
            entries = index.map { ProtocolJSON.dictionary(payload[$0]) } ?? payload
        } else {
            let maps = [ProtocolJSON.dictionary(payload["1"]), ProtocolJSON.dictionary(payload["1004"]), payload]
            guard let matching = maps.first(where: { $0[episodeID] != nil }) else { return nil }
            entries = matching
        }
        guard try playbackRowMatches(entries, episodeID: episodeID), let raw = entries[episodeID] else { return nil }
        let entry = ProtocolJSON.dictionary(raw)
        guard try playbackRowMatches(entry, episodeID: episodeID) else { return nil }
        let model = ProtocolJSON.dictionary(entry["video_model"])
        guard !model.isEmpty, try playbackRowMatches(model, episodeID: episodeID) else { return nil }
        return model
    }
}
