// SPDX-License-Identifier: GPL-3.0-only
// Ported from hongguo-android WebLogin.kt / PhoneLogin.kt (adapted from tsukiyo-zero/hongguoTV 34c7930).
import Foundation

/// A failure the website reported. `canRetryCode`: this code was definitely rejected, so the user may type a different
/// one in the same session. `needsWebsite`: the platform asks for a verification only the official page can show.
struct WebLoginFailure: LocalizedError {
    let message: String
    var canRetryCode = false
    var needsWebsite = false
    var errorDescription: String? { message }
}

/// Pure rules shared by QR and SMS login; kept separate so they run in offline tests.
enum WebLoginRules {
    static let maximumQRCharacters = 1024 * 1024

    /// Accepts mainland numbers or `+country number`; returns the official `+86 138…` form.
    static func phone(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "[()\\-]", with: "", options: .regularExpression)
        if value.hasPrefix("+") {
            let parts = value.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { throw HGError.message("国际手机号请使用 +区号 手机号 格式") }
            return try format(country: String(parts[0]), number: String(parts[1]))
        }
        let number = value.filter { !$0.isWhitespace }
        guard number.range(of: "^1[3-9][0-9]{9}$", options: .regularExpression) != nil else { throw HGError.message("请输入有效手机号") }
        return try format(country: "86", number: number)
    }
    static func format(country: String, number: String) throws -> String {
        let prefix = country.trimmingCharacters(in: .whitespaces)
        let code = prefix.hasPrefix("+") ? String(prefix.dropFirst()) : prefix
        let digits = number.filter { !$0.isWhitespace && $0 != "-" }
        guard validPhone(digits, country: code) else { throw HGError.message("请输入有效手机号") }
        return "+\(code) \(digits)"
    }
    /// Digits of a typed or autofilled number; a pasted +86 prefix is dropped rather than truncating the number.
    static func phoneDigits(_ raw: String) -> String {
        let digits = raw.filter { $0.isASCII && $0.isNumber }
        return String((digits.count > 11 && digits.hasPrefix("86") ? String(digits.dropFirst(2)) : digits).prefix(11))
    }
    static func validMainlandPhone(_ digits: String) -> Bool { digits.range(of: "^1[3-9][0-9]{9}$", options: .regularExpression) != nil }
    static func validPhone(_ digits: String, country: String) -> Bool {
        if country == "86" { return validMainlandPhone(digits) }
        return PhoneDraft.validRegion(country) && PhoneDraft.lengths(country).contains(digits.count)
            && digits.utf8.allSatisfy { (48...57).contains($0) }
    }
    static func masked(_ mobile: String) -> String {
        let parts = mobile.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).map(String.init)
        let country = parts.count == 2 && parts[0].hasPrefix("+") ? parts[0] : "+86"
        let digits = parts.last ?? ""
        let body: String
        if digits.count >= 8 {
            body = String(digits.prefix(3)) + "****" + String(digits.suffix(4))
        } else if digits.count >= 5 {
            body = String(digits.prefix(2)) + "****" + String(digits.suffix(2))
        } else {
            return "你的手机"
        }
        return country == "+86" ? body : "\(country) \(body)"
    }
    /// The website's `mix_mode` obfuscation: each UTF-8 byte XOR 5, as unpadded lowercase hex (matches Kotlin `toString(16)`).
    static func mix(_ value: String) -> String { value.utf8.map { String($0 ^ 5, radix: 16) }.joined() }

    static func failure(code: Int, needsVerification: Bool) -> String {
        let message: String
        if needsVerification { message = "红果要求完成滑块验证，请到官网登录页面完成" }
        else {
            switch code {
            case 13, 1003: message = "登录会话已失效，请重新扫码或重新获取验证码"
            case 1102: message = "验证码有误，请检查后重新输入"
            case 1103, 1104: message = "验证码已失效，请重新获取后再试"
            case 1105: message = "红果要求额外验证，请到官网登录页面完成"
            case 1106, 1107: message = "请求过于频繁，请稍后再试"
            default: message = "官网登录失败，请稍后重试"
            }
        }
        return "\(message)（错误码 \(code)）"
    }
    static func qrImage(_ field: String) throws -> Data {
        let encoded = field.components(separatedBy: "base64,").last ?? ""
        guard encoded.count <= maximumQRCharacters else { throw HGError.message("登录二维码过大") }
        var normalized = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard normalized.count % 4 != 1 else { throw HGError.message("登录二维码格式无效") }
        normalized += String(repeating: "=", count: (4 - normalized.count % 4) % 4)
        guard let image = Data(base64Encoded: normalized) else { throw HGError.message("登录二维码格式无效") }
        guard !image.isEmpty else { throw HGError.message("登录二维码为空") }
        return image
    }
    struct QRExpiry {
        enum Clock: String { case server, device, duration, fallback }
        let clock: Clock
        let reportedSeconds: Int?
        var absoluteDeadline: Date?
        // Keep the existing client safety limit. 180 is only an estimate when the field is missing.
        var lifetime: Int { min(max(reportedSeconds ?? 180, 0), 600) }

        func deadline(receivedAt: Date) -> Date {
            let localEnd = receivedAt.addingTimeInterval(TimeInterval(lifetime))
            // When the clocks agree, include time spent delivering/decoding the response.
            // If the device clock is skewed, prefer the interval from the server instead.
            guard let absoluteDeadline, abs(absoluteDeadline.timeIntervalSince(localEnd)) <= 5 else { return localEnd }
            return min(absoluteDeadline, localEnd)
        }
    }

    /// Compare an absolute expire_time with the Date header of this same response. An Apple TV
    /// with a fast or slow clock should get the same interval as a correctly set device.
    static func qrExpiry(_ raw: Any?, httpDate: String? = nil, now: Date = Date()) -> QRExpiry {
        guard let raw else { return QRExpiry(clock: .fallback, reportedSeconds: nil) }
        let value = ProtocolJSON.int64(raw)
        guard value > 1_000_000_000 else {
            return QRExpiry(clock: .duration, reportedSeconds: max(0, Int(value)))
        }
        let unix = value >= 1_000_000_000_000 ? value / 1000 : value
        let server = httpDate.flatMap { text -> Date? in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            return formatter.date(from: text)
        }
        let reference = Int64((server ?? now).timeIntervalSince1970)
        return QRExpiry(clock: server == nil ? .device : .server,
                        reportedSeconds: max(0, Int(unix - reference)),
                        absoluteDeadline: Date(timeIntervalSince1970: TimeInterval(unix)))
    }
    static func qrLifetime(_ raw: Any?, now: Date = Date()) -> Int {
        qrExpiry(raw, now: now).lifetime
    }
    enum QRStatus: Equatable { case waiting, scanned, confirmed(redirect: String), expired, refused }
    static func qrStatus(_ data: [String: Any]) -> QRStatus {
        switch ProtocolJSON.text(data["status"]).lowercased() {
        case "2", "scanned": return .scanned
        case "4", "refused", "cancelled", "canceled": return .refused
        case "5", "expired": return .expired
        case "3", "confirmed": return .confirmed(redirect: ProtocolJSON.text(data["redirect_url"]))
        default: return .waiting
        }
    }
}

/// One official-website authorization session (QR or SMS). Cookies stay in memory and never leave the website origin.
@MainActor
final class WebLogin {
    nonisolated static let base = URL(string: "https://hongguoduanju.com/")!
    private let base: URL
    private let session: URLSession
    private var cookies: [HTTPCookie] = []
    private var cancelled = false
    private var token = ""
    private var mobile = ""
    private var codeSent = false
    private var nextSMSAt = Date.distantPast
    private var submittedCodes = Set<String>()

    init(base: URL = WebLogin.base, configuration: URLSessionConfiguration = .ephemeral) {
        self.base = base
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration, delegate: RedirectBlocker(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }

    func cancel() { cancelled = true; codeSent = false; session.invalidateAndCancel() }

    // MARK: QR

    struct QRCode {
        let image: Data
        let expiry: WebLoginRules.QRExpiry
        let receivedAt: Date
        var lifetime: Int { expiry.lifetime }
        var deadline: Date { expiry.deadline(receivedAt: receivedAt) }
    }

    func qr() async throws -> QRCode {
        let result = try await callWithDate("passport/web/get_qrcode/", params: ["next": base.absoluteString])
        let receivedAt = Date()
        let data = try checked(result.reply)
        token = ProtocolJSON.text(data["token"])
        guard !token.isEmpty else { throw HGError.message("登录二维码信息缺失") }
        let expiry = WebLoginRules.qrExpiry(data["expire_time"], httpDate: result.date, now: receivedAt)
        return QRCode(image: try WebLoginRules.qrImage(ProtocolJSON.text(data["qrcode"])), expiry: expiry, receivedAt: receivedAt)
    }
    /// True once the scan is confirmed and the website has issued a session.
    func poll() async throws -> Bool {
        switch try await pollStatus() {
        case .expired: throw HGError.message("二维码已过期，请重新获取")
        case .refused: throw HGError.message("手机已取消登录")
        case .waiting, .scanned: return false
        case .confirmed: return hasSession
        }
    }
    /// The TV stops showing and renewing the code before following a confirmation redirect.
    func pollStatus(onConfirmation: () -> Void = {}) async throws -> WebLoginRules.QRStatus {
        guard !token.isEmpty else { throw HGError.message("请先获取二维码") }
        let data = try checked(await call("passport/web/check_qrconnect/", params: ["next": base.absoluteString, "token": token]))
        let status = WebLoginRules.qrStatus(data)
        if case .confirmed(let redirect) = status {
            onConfirmation()
            if !redirect.isEmpty { try await finishRedirect(redirect) }
        }
        return status
    }
    private func finishRedirect(_ value: String) async throws {
        guard var url = URL(string: value, relativeTo: base)?.absoluteURL else { throw HGError.message("登录确认地址无效") }
        for _ in 0..<5 {
            var request = URLRequest(url: url)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(base.absoluteString, forHTTPHeaderField: "Referer")
            guard let next = try await execute(request).redirect else { return }
            url = next
        }
        throw HGError.message("登录确认跳转次数过多")
    }

    // MARK: SMS

    func send(_ number: String) async throws -> (masked: String, retry: Int) {
        guard Date() >= nextSMSAt else { throw HGError.message("请等待短信冷却后再试") }
        mobile = try WebLoginRules.phone(number)
        codeSent = false
        submittedCodes = []
        if !cookies.contains(where: { $0.name == "passport_csrf_token" && live($0) }) { _ = try await qr() }
        let data = try checked(await call("passport/web/send_code/", form: ["mobile": WebLoginRules.mix(mobile), "type": WebLoginRules.mix("24"), "mix_mode": "1", "fixed_mix_mode": "1"]))
        let retry = min(max(ProtocolJSON.integer(data["retry_time"]) == 0 ? 60 : ProtocolJSON.integer(data["retry_time"]), 1), 3600)
        nextSMSAt = Date().addingTimeInterval(TimeInterval(retry))
        codeSent = true
        return (WebLoginRules.masked(mobile), retry)
    }
    func verify(_ code: String) async throws -> String {
        guard codeSent else { throw HGError.message("请先重新获取验证码") }
        guard code.range(of: "^[0-9]{4,8}$", options: .regularExpression) != nil else { throw HGError.message("请输入 4—8 位验证码") }
        // Each code is submitted at most once, even if the response is lost; nothing is ever replayed automatically.
        // Only a definite rejection (1102) lets the user type a different code in this session.
        guard submittedCodes.insert(code).inserted else { throw WebLoginFailure(message: "这个验证码已提交过，请输入新的验证码", canRetryCode: true) }
        codeSent = false
        do {
            _ = try checked(await call("passport/web/sms_login/", form: ["mobile": WebLoginRules.mix(mobile), "code": WebLoginRules.mix(code), "login_only": "true", "mix_mode": "1", "fixed_mix_mode": "1"]))
        } catch let failure as WebLoginFailure {
            codeSent = failure.canRetryCode
            throw failure
        }
        return try await credentials()
    }

    // MARK: Session

    /// Confirms the website session before handing out the cookie header.
    func credentials() async throws -> String {
        guard hasSession else { throw HGError.message("官网尚未下发登录态，请先在手机确认登录") }
        let reply = try await call("passport/account/info/v2/")
        if ProtocolJSON.text(reply["message"]) != "success" { _ = try checked(reply) }
        guard AccountRules.websiteAuthenticated(reply) else { throw HGError.message("官网尚未确认登录，请重新扫码或获取验证码") }
        return header(for: base)
    }

    private var hasSession: Bool { cookies.contains { ["sessionid", "sessionid_ss"].contains($0.name) && !$0.value.isEmpty && matches($0, base) } }
    private func live(_ cookie: HTTPCookie) -> Bool { cookie.expiresDate.map { $0 > Date() } ?? true }
    private func matches(_ cookie: HTTPCookie, _ url: URL) -> Bool {
        guard live(cookie), let host = url.host else { return false }
        let path = url.path.isEmpty ? "/" : url.path
        return AccountRules.domainMatches(cookieDomain: cookie.domain, targetHost: host) && path.hasPrefix(cookie.path)
    }
    private func header(for url: URL) -> String { cookies.filter { matches($0, url) }.map { "\($0.name)=\($0.value)" }.joined(separator: "; ") }
    private func sameOrigin(_ url: URL) -> Bool { url.scheme == base.scheme && url.host == base.host && url.port == base.port }

    private func call(_ path: String, form: [String: String]? = nil, params: [String: String] = [:]) async throws -> [String: Any] {
        try await callWithDate(path, form: form, params: params).reply
    }
    private func callWithDate(_ path: String, form: [String: String]? = nil, params: [String: String] = [:]) async throws -> (reply: [String: Any], date: String?) {
        var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        let common = ["aid": "513755", "passport_jssdk_version": "3.4.10", "passport_jssdk_type": "normal",
                      "account_sdk_source": "web", "is_from_ttaccountsdk": "1", "language": "zh"]
        components.queryItems = common.merging(params) { $1 }.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: components.url!)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(base.absoluteString, forHTTPHeaderField: "Referer")
        request.setValue(String(base.absoluteString.dropLast(base.absoluteString.hasSuffix("/") ? 1 : 0)), forHTTPHeaderField: "Origin")
        request.setValue("application/json, text/javascript", forHTTPHeaderField: "Accept")
        let pairs = cookies.filter { matches($0, components.url!) }.reduce(into: [String: String]()) { $0[$1.name] = $1.value }
        if let csrf = pairs["passport_csrf_token"] ?? pairs["passport_csrf_token_default"] { request.setValue(csrf, forHTTPHeaderField: "x-tt-passport-csrf-token") }
        if let form {
            var body = URLComponents(); body.queryItems = form.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data((body.percentEncodedQuery ?? "").utf8)
        }
        let result = try await execute(request)
        guard result.redirect == nil else { throw HGError.message("登录接口返回了意外跳转") }
        return (try ProtocolJSON.object(result.body), result.date)
    }
    private func execute(_ original: URLRequest) async throws -> (body: Data, redirect: URL?, date: String?) {
        guard !cancelled else { throw CancellationError() }
        guard let url = original.url, sameOrigin(url) else { throw HGError.message("不支持的登录地址") }
        var request = original
        request.httpShouldHandleCookies = false
        let cookie = header(for: url)
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let (body, response) = try await session.data(for: request)
        guard !cancelled else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw HGError.message("官网登录返回格式异常") }
        store(http, for: url)
        if (300...399).contains(http.statusCode) {
            guard let location = http.value(forHTTPHeaderField: "Location"), let next = URL(string: location, relativeTo: url)?.absoluteURL else {
                throw HGError.message("登录确认地址无效")
            }
            guard sameOrigin(next) else { throw HGError.message("登录确认跳转到不支持的站点") }
            return (Data(), next, nil)
        }
        guard (200...299).contains(http.statusCode) else { throw HGError.message("账号请求失败（HTTP \(http.statusCode)）") }
        guard body.count <= 2 * 1024 * 1024 else { throw HGError.message("账号接口响应过大") }
        return (body, nil, http.value(forHTTPHeaderField: "Date"))
    }
    private func store(_ response: HTTPURLResponse, for url: URL) {
        let fields = response.allHeaderFields.reduce(into: [String: String]()) { result, item in
            if let key = item.key as? String, let value = item.value as? String { result[key] = value }
        }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
            cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
            if live(cookie) { cookies.append(cookie) }
        }
    }
    private func checked(_ reply: [String: Any]) throws -> [String: Any] {
        guard let data = reply["data"] as? [String: Any] else { throw HGError.message("官网登录返回格式异常") }
        guard ProtocolJSON.text(reply["message"]) == "success" else {
            let code = data["error_code"] == nil ? -1 : ProtocolJSON.integer(data["error_code"])
            let verification = data["verify_center_decision_conf"] != nil
            let needsWebsite = verification || code == 1105
            throw WebLoginFailure(message: WebLoginRules.failure(code: code, needsVerification: verification),
                                  canRetryCode: code == 1102 && !needsWebsite, needsWebsite: needsWebsite)
        }
        return data
    }

    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36"
}

/// SMS login over the official App's passport channel; the website channel now demands a slider before sending.
/// Adapted from tsukiyo-zero/hongguoTV PhoneLogin.kt at f22bb3f (2026-11-03, TV 0.1.17–0.1.19) through hongguo-android.
/// Each SMS attempt uses one registered identity and submits each code at most once.
@MainActor
final class AppPhoneLogin {
    typealias Signer = @Sendable (String, [[String]], Data?, [String: String]) async throws -> (url: URL, headers: [String: String])
    nonisolated static let passport = URL(string: "https://security.snssdk.com/")!
    private static let codeType = "24", verifyField = "verify_center_decision_conf"
    private static let sessionCookieNames = Set(["sessionid", "sessionid_ss"])
    private let base: URL?
    private let identity: AccountDeviceIdentity
    private let sign: Signer
    private let internationalSigner: ProtocolSigner
    private let session: URLSession
    private var submittedCodes = Set<String>()
    private var mobile = ""
    private var international: Bool { mobile.hasPrefix("+") }
    private var inFlight = false
    private var ticket = ""
    private var codeSent = false
    private var cancelled = false
    private var nextSMSAt = Date.distantPast

    init(base: URL? = nil, identity: AccountDeviceIdentity, configuration: URLSessionConfiguration = .ephemeral,
         internationalSigner: ProtocolSigner = .shared, sign: @escaping Signer) {
        self.base = base; self.identity = identity; self.sign = sign
        self.internationalSigner = internationalSigner
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration, delegate: RedirectBlocker(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }

    func cancel() { cancelled = true; codeSent = false; session.invalidateAndCancel() }

    func send(_ number: String) async throws -> (masked: String, retry: Int) {
        guard !inFlight, Date() >= nextSMSAt else { throw HGError.message("请等待短信冷却后再试") }
        let formatted = try WebLoginRules.phone(number)
        mobile = formatted.hasPrefix("+86 ") ? String(formatted.dropFirst(4)) : formatted
        inFlight = true
        defer { inFlight = false }
        codeSent = false; ticket = ""; submittedCodes = []
        let (reply, _) = try await call(code: nil)
        let data = ProtocolJSON.dictionary(reply["data"])
        if let failure = failure(reply, data: data, sending: true) { throw failure }
        if !international { ticket = ProtocolJSON.text(data["mobile_ticket"]) }
        let raw = ProtocolJSON.integer(data["retry_time"]), retry = min(max(raw == 0 ? 60 : raw, 1), 3600)
        nextSMSAt = Date().addingTimeInterval(TimeInterval(retry))
        codeSent = true
        return (WebLoginRules.masked(formatted), retry)
    }

    func verify(_ code: String) async throws -> AccountCredentials {
        guard !inFlight, codeSent else { throw HGError.message("请先重新获取验证码") }
        guard code.range(of: "^[0-9]{4,8}$", options: .regularExpression) != nil else { throw HGError.message("请输入 4—8 位验证码") }
        guard submittedCodes.insert(code).inserted else { throw WebLoginFailure(message: "这个验证码已提交过，请输入新的验证码", canRetryCode: true) }
        inFlight = true
        defer { inFlight = false }
        codeSent = false
        let (reply, cookies) = try await call(code: code)
        let data = ProtocolJSON.dictionary(reply["data"])
        if let failure = failure(reply, data: data, sending: false) {
            codeSent = failure.canRetryCode
            if !international, codeSent, let fresh = data["mobile_ticket"] as? String, !fresh.isEmpty { ticket = fresh }
            throw failure
        }
        guard !cookies.isEmpty else {
            throw WebLoginFailure(message: "登录没有成功，平台没有下发登录态")
        }
        let header = cookies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        return identity.credentials(cookie: header)
    }

    /// Raw provider text is never shown.
    private func failure(_ reply: [String: Any], data: [String: Any], sending: Bool) -> WebLoginFailure? {
        let status = international ? InternationalSMS.status(reply, data: data) : ProtocolJSON.integer(data["error_code"])
        let verification = data[Self.verifyField] != nil || (international && reply[Self.verifyField] != nil)
        let captcha = !ProtocolJSON.text(data["captcha"]).isEmpty ||
            (international && (InternationalSMS.needsVerification(data) || InternationalSMS.needsVerification(reply)))
        if ProtocolJSON.text(reply["message"]) == "success", status == 0, !verification, !captcha,
           !international || reply["data"] is [String: Any] { return nil }
        let code = international ? (status == 0 ? nil : status) : (data["error_code"] == nil ? -1 : status)
        let needsWebsite = verification || captcha || code == 1105
        let message: String
        if verification { message = "红果要求完成滑块验证，请到官网登录页面完成" }
        else if captcha { message = "红果要求额外验证，请到官网登录页面完成" }
        else {
            switch code {
            case 1102, 1202: message = "验证码有误，请检查后重新输入"
            case 1, 1003: message = "登录会话已失效，请重新获取验证码"
            case 1103, 1104: message = "验证码已失效，请重新获取后再试"
            case 1105: message = "红果要求额外验证，请到官网登录页面完成"
            case 1106, 1107: message = "请求过于频繁，请稍后再试"
            case 1203: message = "错误次数过多或验证码已过期，请重新获取验证码"
            default: message = international && sending ? "获取验证码失败" : "手机号登录失败，请稍后重试"
            }
        }
        let detail = code.map { "\(message)（错误码 \($0)）" } ?? message
        return WebLoginFailure(message: detail, canRetryCode: !sending && !needsWebsite && (code == 1102 || code == 1202), needsWebsite: needsWebsite)
    }

    private func mainlandRequest(address: String, code: String?) async throws -> URLRequest {
        let form = code != nil
        var params = ["mobile": mobile, "type": Self.codeType]
        if let code { params["code"] = code; params["mobile_ticket"] = ticket }
        var device = identity.profile
        device["device_id"] = identity.deviceID; device["iid"] = identity.installID
        for key in ["version_code", "manifest_version_code", "update_version_code", "pv_player"] { device[key] = "73932" }
        device["version_name"] = "7.3.9.32"
        device["ts"] = String(Int64(Date().timeIntervalSince1970))
        let passport = ["aid": "8662", "app_name": "novelread", "device_platform": "android"].merging(params.filter { !$0.value.isEmpty }) { _, new in new }
        let body = form ? Data(passport.sorted { $0.key < $1.key }.map { "\(Self.encode($0.key))=\(Self.encode($0.value))" }.joined(separator: "&").utf8) : nil
        // The official App identifies the device outside the query; sending these two here is judged an abnormal device.
        var query = device.filter { $0.key != "device_id" && $0.key != "iid" }
        if !form { query.merge(passport) { _, new in new } }
        let signed = try await sign(address, query.sorted { $0.key < $1.key }.map { [$0.key, $0.value] }, body, device)
        var request = URLRequest(url: signed.url)
        request.httpShouldHandleCookies = false
        request.httpMethod = form ? "POST" : "GET"
        request.httpBody = body
        for (key, value) in signed.headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue(form
            ? "com.phoenix.read/71332 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; Cronet/TTNetVersion:04657795 2026-01-23 QuicVersion:c67e9834 2025-09-08)"
            : "com.phoenix.read/72232 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json; charset=utf-8,application/x-protobuf", forHTTPHeaderField: "Accept")
        for (key, value) in ["x-tt-request-tag": "t=0;n=0", "sdk-version": "2", "passport-sdk-version": "50561", "x-xs-from-web": "0", "x-tt-dt": ""] { request.setValue(value, forHTTPHeaderField: key) }
        if form {
            request.setValue("3.7.2.cn", forHTTPHeaderField: "x-vc-bdturing-sdk-version")
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func call(code: String?) async throws -> ([String: Any], [String: String]) {
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        let path = code == nil ? "passport/mobile/send_code/v1/" : "passport/mobile/sms_login/"
        let host = base ?? (international ? InternationalSMS.passport : Self.passport)
        let address = host.appendingPathComponent(path, isDirectory: true).absoluteString
        let request: URLRequest
        if international {
            request = try await InternationalSMS.request(address: address, identity: identity, mobile: mobile,
                                                         code: code, signer: internationalSigner)
        } else {
            request = try await mainlandRequest(address: address, code: code)
        }
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        guard let url = request.url, url.scheme == host.scheme, url.host == host.host, url.port == host.port else {
            throw HGError.message("不支持的登录地址")
        }
        // The send-stage cookies are never forwarded to verification, even when the provider returns a session.
        let (bytes, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw HGError.message("手机号登录返回格式异常") }
        guard (200...299).contains(http.statusCode) else { throw HGError.message("账号请求失败（HTTP \(http.statusCode)）") }
        guard bytes.count <= 2 * 1024 * 1024 else { throw HGError.message("账号接口响应过大") }
        let fields = http.allHeaderFields.reduce(into: [String: String]()) { result, item in
            if let key = item.key as? String, let value = item.value as? String { result[key] = value }
        }
        var cookies: [String: String] = [:]
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        where Self.sessionCookieNames.contains(cookie.name) && !cookie.value.isEmpty {
            cookies[cookie.name] = cookie.value
        }
        do { return (try ProtocolJSON.object(bytes), cookies) } catch { throw HGError.message("手机号登录返回格式异常") }
    }

    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")) ?? ""
    }
}

/// Redirects are inspected by `WebLogin` so cookies are captured and cross-origin hops are refused.
private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
