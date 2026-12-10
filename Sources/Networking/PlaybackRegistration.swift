// SPDX-License-Identifier: GPL-3.0-only
// Adapted from hongguo-android PlaybackDevice.java; tsukiyo-zero/hongguoTV 3889318,
// jackotom/hongguo-drama 5febca2, sunnysky123/hongguo-web 79babdf.
import Foundation

struct RegisteredIdentity: Sendable, Equatable {
    let deviceID: String
    let installID: String
    let cdid: String
    let appDeviceCookie: String
    /// 注册响应下发的 `klink_egdi`（不透明设备标识）；官方播放 query 会带。可能为空。
    var egdi: String = ""
    var profile: [String: String] = PlaybackRequestProfile.parameters
    var device: [String: String] {
        var profile = self.profile
        profile["device_id"] = deviceID; profile["iid"] = installID; profile["cdid"] = cdid
        if !egdi.isEmpty { profile["klink_egdi"] = egdi }
        return profile
    }
}

extension DramaAPI.PlaybackRefusal {
    init(registration refusal: Self, status: Int, retryAt: Date?) {
        self.retryAt = retryAt
        isBackoff = refusal.isBackoff
        if status == 429 {
            errorDescription = "匿名设备注册请求过于频繁（HTTP 429），请稍后重试。"
        } else {
            errorDescription = "匿名设备注册失败，" + refusal.localizedDescription
        }
    }
}

enum PlaybackRegistration {
    static let deviceCookieNames = Set(["install_id", "ttreq", "store-region", "store-region-src"])

    struct Cooldown {
        private var failure: (until: Date, error: Error)?

        mutating func check(now: Date = Date()) throws {
            if let failure, now < failure.until { throw failure.error }
            failure = nil
        }

        mutating func record(_ error: Error, now: Date = Date()) {
            let refusal = error as? DramaAPI.PlaybackRefusal
            let until = max(now.addingTimeInterval(10), refusal?.retryAt ?? now)
            // An overlapping request must not shorten a backoff or erase a refusal.
            if let failure, failure.until > now, failure.error is DramaAPI.PlaybackRefusal,
               refusal == nil || until <= failure.until { return }
            failure = (until, error)
        }
    }
    static let salt = Data(hex: "4dd4c2e6b83162090e52b3c7a6733ba41cb2462b829ab58a196b39db57177524f49baf7f08e8d68d26a72e37c1a95a2f1f05a51892aef2949732b62a38aadd58")!
    /// Account/catalog protocol defaults; anonymous playback uses PlaybackRequestProfile.
    static let deviceProfile: [String: String] = [
        "ac":"wifi", "channel":"update_64", "aid":"8662", "app_name":"novelread", "version_code":"71332",
        "version_name":"7.1.3.32", "device_platform":"android", "os":"android", "ssmix":"a", "device_type":"25053RT47C",
        "device_brand":"Redmi", "language":"zh", "os_api":"36", "os_version":"16", "manifest_version_code":"71332",
        "resolution":"1280*2772", "dpi":"520", "update_version_code":"71332", "host_abi":"arm64-v8a",
        "dragon_device_type":"phone", "pv_player":"71332", "compliance_status":"0", "need_personal_recommend":"1",
        "player_so_load":"1", "is_android_pad_screen":"0"
    ]
    static let userAgent = PlaybackRequestProfile.mobileUserAgent
    private static let legacyAccountModel = "25053RT47C"
    static let accountAppUserAgent = "com.phoenix.read/72232 (Linux; U; Android 16; zh_CN; \(legacyAccountModel); Build/BP2A.250605.031.A3)"

    static func appUserAgent(for profile: [String: String]) -> String {
        let model = PlaybackRequestProfile.headerModel(PlaybackRequestProfile.reportedValue(profile["device_type"] ?? legacyAccountModel))
        if model == legacyAccountModel { return accountAppUserAgent }
        return "com.phoenix.read/72232 (Linux; U; Android 16; zh_CN; \(model); Build/BP2A.250605.031.A3)"
    }

    /// 匿名设备激活（`app_alert_check`）：官方客户端注册后必走一次。未激活的匿名设备在播放接口上会被当作
    /// 低质量设备，返回 HTTP 200 + 0 字节。同步自 hongguo-android c0821c6（2026-11-24）。
    static let activateURL = "https://log5-applog-lf.fqnovel.com/service/2/app_alert_check/"
    /// 激活是尽力而为的旁路请求，超时要比注册短，避免拖慢起播。
    static let activateTimeout: TimeInterval = 3

    static func register(session: URLSession, existing: RegisteredIdentity? = nil) async throws -> RegisteredIdentity {
        try Task.checkCancellation()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let cdid = existing?.cdid ?? UUID().uuidString.lowercased()
        let profile = existing?.profile ?? PlaybackRequestProfile.parameters
        let ua = PlaybackRequestProfile.userAgent(for: profile)
        var identity = try await register(session: session, profile: profile, now: now,
                                          cdid: cdid, build: PlaybackRequestProfile.build, userAgent: ua, existing: existing)
        if identity.appDeviceCookie.isEmpty, let existing,
           identity.deviceID == existing.deviceID, identity.installID == existing.installID, identity.cdid == existing.cdid {
            identity = RegisteredIdentity(deviceID: identity.deviceID, installID: identity.installID, cdid: cdid,
                                          appDeviceCookie: existing.appDeviceCookie, egdi: identity.egdi, profile: identity.profile)
        }
        await activate(identity, session: session)
        return identity
    }

    static func registerAccount(session: URLSession) async throws -> RegisteredIdentity {
        try Task.checkCancellation()
        let now = Int64(Date().timeIntervalSince1970 * 1000), cdid = UUID().uuidString.lowercased()
        var profile = deviceProfile
        for key in ["version_code", "manifest_version_code", "update_version_code", "pv_player"] { profile[key] = "73932" }
        profile["version_name"] = "7.3.9.32"
        profile["cdid"] = cdid
        profile["openudid"] = HGCrypto.random(8).hexString
        profile["clientudid"] = UUID().uuidString.lowercased()
        profile["apk_first_install_time"] = String(now)
        return try await register(session: session, profile: profile, now: now, cdid: cdid, build: "eng.root.20231116.160340",
                                  userAgent: appUserAgent(for: profile), existing: nil)
    }

    private static func register(session: URLSession, profile: [String: String], now: Int64, cdid: String,
                                 build: String, userAgent: String, existing: RegisteredIdentity? = nil) async throws -> RegisteredIdentity {
        let random = HGCrypto.random(32)
        let compressed = try HGCrypto.gzip(ProtocolJSON.data(payload(now: now, cdid: cdid, profile: profile, build: build, existing: existing)))
        let derived = HGCrypto.sha512(HGCrypto.sha512(random) + salt)
        let encrypted = try HGCrypto.aesCBCEncrypt(HGCrypto.sha512(compressed) + compressed, key: Data(derived.prefix(16)), iv: Data(derived.dropFirst(16).prefix(16)))
        let body = Data(hex: "746305100000")! + random + encrypted
        let url = URL(string: "https://log5-applog-lf.fqnovel.com/service/2/device_register/?tt_data=a&cronet_version=8d40f833_2026-03-03&ttnet_version=4.2.243.31-douyin&use_store_region_cookie=1")!
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "POST"; request.httpBody = body; request.httpShouldHandleCookies = false
        let headers = ["User-Agent":userAgent,
                       "Accept":"application/json", "Content-Type":"application/octet-stream;tt-data=a", "log-encode-type":"gzip",
                       "x-ss-dp":"8662", "x-ss-req-ticket":String(now), "x-vc-bdturing-sdk-version":"4.0.3.cn", "lc":"101",
                       "sdk-version":"2", "passport-sdk-version":"5051452", "x-neptune":"-8|50:51:59:30:40:47:49:39",
                       "x-ss-stub":HGCrypto.md5(body).hexString.uppercased()]
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let deadline = DramaAPI.playbackDeadline
        let (data, response) = try await session.data(for: DramaAPI.boundedRequest(request, until: deadline))
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw HGError.message("匿名设备注册响应无效") }
        let (deviceID, installID, object) = try registrationResponse(data, http: http)
        var responseHeaders = [String: String]()
        for (key, value) in http.allHeaderFields { responseHeaders[String(describing: key)] = String(describing: value) }
        let cookieList = HTTPCookie.cookies(withResponseHeaderFields: responseHeaders, for: url).filter {
            let domain = $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let target = "api5-normal-sinfonlinea.fqnovel.com"
            return deviceCookieNames.contains($0.name) && $0.path == "/" && ($0.expiresDate == nil || $0.expiresDate! > Date()) && (target == domain || target.hasSuffix("." + domain))
        }
        let cookies = cookieList.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        return RegisteredIdentity(deviceID: deviceID, installID: installID, cdid: cdid, appDeviceCookie: cookies,
                                  egdi: responseEgdi(object), profile: profile)
    }

    static func registrationResponse(_ data: Data, http: HTTPURLResponse, now: Date = Date()) throws -> (String, String, [String: Any]) {
        let status = http.statusCode
        do {
            try DramaAPI.checkPlaybackHTTP(http)
            try DramaAPI.checkPlaybackBusinessRejection(data)
        } catch let refusal as DramaAPI.PlaybackRefusal {
            let until = retryDate(http.value(forHTTPHeaderField: "Retry-After"), now: now)
            throw DramaAPI.PlaybackRefusal(registration: refusal, status: status, retryAt: until)
        }
        guard status == 200 else {
            throw HGError.message("匿名设备注册服务暂时不可用（HTTP \(status)），请稍后重试。")
        }
        guard !data.isEmpty else { throw HGError.message("匿名设备注册服务返回空响应，请稍后重试。") }
        guard let object = try? ProtocolJSON.object(data) else { throw HGError.message("匿名设备注册响应格式无效，请稍后重试。") }
        if let code = object["code"] ?? object["Code"], Int(ProtocolJSON.text(code)) != 0 {
            throw HGError.message("匿名设备注册未成功，请稍后重试。")
        }
        guard let deviceID = ProtocolJSON.identifier(object["device_id_str"] ?? object["device_id"]),
              let installID = ProtocolJSON.identifier(object["install_id_str"] ?? object["install_id"]) else {
            throw HGError.message("匿名设备注册服务未返回有效设备信息，请稍后重试。")
        }
        return (deviceID, installID, object)
    }

    private static func retryDate(_ value: String?, now: Date) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if let seconds = UInt32(value) { return now.addingTimeInterval(TimeInterval(seconds)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: value)
    }

    /// 注册响应里的 `klink_egdi`：不透明字符串，可能直接给，也可能包在 `data` 里。
    static func responseEgdi(_ object: [String: Any]) -> String {
        let candidates = [object["klink_egdi"], ProtocolJSON.dictionary(object["data"])["klink_egdi"]]
        return candidates.compactMap { $0 as? String }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
    }

    /// 注册后立刻做一次 `app_alert_check` 激活。失败不阻断取流：只记一行诊断，签名照常进行。
    static func activate(_ identity: RegisteredIdentity, session: URLSession) async {
        guard !identity.deviceID.isEmpty, !identity.installID.isEmpty else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let request = activationRequest(identity, now: now)
        do {
            let (_, response) = try await session.data(for: request)
            print("app_alert_check -> \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        } catch {
            print("app_alert_check -> failed \((error as? URLError)?.code ?? .unknown)")
        }
    }

    static func activationRequest(_ identity: RegisteredIdentity, now: Int64) -> URLRequest {
        var values = PlaybackRequestProfile.parameters
        for (key, value) in identity.profile where key != "device_manufacturer" && key != "user_agent" {
            values[key] = value
        }
        var url = URLComponents(string: activateURL)!
        values["device_id"] = identity.deviceID; values["iid"] = identity.installID
        values["cdid"] = identity.cdid; values["_rticket"] = String(now)
        url.queryItems = values.keys.sorted().map { URLQueryItem(name: $0, value: values[$0]) }
        var request = URLRequest(url: url.url!, timeoutInterval: activateTimeout)
        request.httpMethod = "GET"; request.httpShouldHandleCookies = false
        request.setValue(PlaybackRequestProfile.userAgent(for: values), forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func payload(now: Int64, cdid: String, profile p: [String: String] = PlaybackRequestProfile.parameters,
                        build: String = PlaybackRequestProfile.build, existing: RegisteredIdentity? = nil) -> [String: Any] {
        var header: [String: Any] = [
            "display_name":"红果免费短剧",
            "aid":8662, "package":"com.phoenix.read",
            "sdk_version":"3.7.0-rc.34-fanqie-xiaoshuo", "sdk_target_version":29, "git_hash":"3a88f4e", "os":"Android",
            "cpu_abi":"arm64-v8a", "release_build":"b5e187f", "display_density":"mdpi",
            "language":"zh", "timezone":8, "access":"wifi", "not_request_sender":0, "carrier":"CHINA MOBILE", "mcc_mnc":"46000",
            "rom":build, "rom_version":p["rom_version"] ?? "W528JS release-keys", "cdid":cdid, "sig_hash":"56a962410c494bbaf0b58dba20cae56f",
            "openudid":p["openudid"] ?? HGCrypto.random(8).hexString, "clientudid":p["clientudid"] ?? UUID().uuidString.lowercased(), "ipv6_list":[String](), "region":"CN",
            "tz_name":"Asia/Shanghai", "tz_offset":28800, "sim_region":"cn", "sim_serial_number":[String](), "oaid_may_support":false,
            "req_id":UUID().uuidString.lowercased(), "device_platform":"android", "custom":["account_region_src":"fallback", "account_region":"cn", "host_bit":64, "dragon_device_type":"phone"],
            "pre_installed_channel":"", "apk_first_install_time":Int64(p["apk_first_install_time"] ?? "") ?? now,
            "is_system_app":0, "sdk_flavor":"china", "guest_mode":0
        ]
        if let existing {
            header["device_id"] = existing.deviceID
            header["install_id"] = existing.installID
        }
        for key in ["version_code", "manifest_version_code", "update_version_code", "os_api"] {
            header[key] = Int(p[key]!)!
        }
        for key in ["channel", "device_brand", "os_version"] { header[key] = p[key]! }
        header["app_version"] = p["version_name"]!; header["app_version_minor"] = p["version_name"]!
        header["device_model"] = p["device_type"]!
        header["device_manufacturer"] = p["device_manufacturer"] ?? p["device_brand"]!
        header["density_dpi"] = Int(p["dpi"]!)!
        header["resolution"] = p["resolution"]!.replacingOccurrences(of: "*", with: "x")
        return ["magic_tag":"ss_app_log", "header":header, "_gen_time":now]
    }
}
