// SPDX-License-Identifier: GPL-3.0-only
// Offline only: mirrors hongguo-android AccountProtocolTest WebLogin cases with a scripted URLProtocol.
import Foundation
import CryptoKit

final class ScriptedProtocol: URLProtocol {
    struct Reply { var status = 200; var headers: [String: String] = [:]; var body = "" }
    nonisolated(unsafe) static var replies: [Reply] = []
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var bodies: [String] = []
    static func reset(_ next: [Reply]) { replies = next; requests = []; bodies = [] }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(buffer, count: n) }
        }
        Self.bodies.append(String(decoding: body, as: UTF8.self))
        guard !Self.replies.isEmpty else { client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return }
        let reply = Self.replies.removeFirst()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct WebLoginSelfTest {
    static func check(_ value: @autoclosure () -> Bool, _ name: String) throws {
        guard value() else { throw HGError.message("FAIL " + name) }
    }
    static func fails(_ name: String, containing text: String = "", _ body: () async throws -> Void) async throws {
        do { try await body() } catch { try check(text.isEmpty || error.localizedDescription.contains(text), name + " message: " + error.localizedDescription); return }
        throw HGError.message("FAIL " + name + " did not throw")
    }
    static let base = URL(string: "https://login.test/")!
    static func json(_ body: String, _ headers: [String: String] = [:]) -> ScriptedProtocol.Reply {
        ScriptedProtocol.Reply(headers: headers.merging(["Content-Type": "application/json"]) { $1 }, body: body)
    }
    static let qr = json(#"{"message":"success","data":{"token":"offline-qr","qrcode":"data:image/png;base64,aW1hZ2U=","expire_time":180}}"#,
                         ["Set-Cookie": "passport_csrf_token=offline-csrf; Path=/; HttpOnly"])
    @MainActor static func login() -> WebLogin {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedProtocol.self]
        return WebLogin(base: base, configuration: configuration)
    }

    @MainActor static func main() async throws {
        var cases = 0
        func pass() { cases += 1 }

        // Rules
        let mainland = try WebLoginRules.phone("138 0013-8000"); try check(mainland == "+86 13800138000", "mainland-phone"); pass()
        let international = try WebLoginRules.phone("+852 9123 4567"); try check(international == "+852 91234567", "international-phone"); pass()
        try await fails("short-phone-rejected", containing: "有效手机号") { _ = try WebLoginRules.phone("12345") }; pass()
        try check(WebLoginRules.masked("+86 13800138000") == "138****8000", "masked-phone"); pass()
        try check(WebLoginRules.masked("+852 91234567") == "+852 912****4567", "masked-international-phone"); pass()
        var draft = PhoneDraft()
        draft.update("+852 9123-4567")
        try check(draft.country == "852" && draft.number == "91234567" && draft.valid, "international-phone-digits"); pass()
        draft.update("+44 7700 900123")
        try check(draft.country == "44" && draft.forSending == "+44 7700900123" && draft.valid, "paste-not-truncated"); pass()
        draft.update("")
        for digit in "008860912345678" { draft.update(draft.number + String(digit)) }
        try check(draft.country == "886" && draft.number == "0912345678" && draft.valid, "type-00-prefix"); pass()
        draft.update("886912345678")
        try check(draft.number == "912345678", "strip-repeated-prefix-when-too-long"); pass()
        draft.update("886123456")
        try check(draft.number == "886123456", "preserve-local-prefix"); pass()
        draft.update("+62 8123456789012")
        try check(draft.country == "62" && draft.valid, "added-region"); pass()
        draft.select("86")
        try check(draft.number == "8123456789012" && !draft.valid, "changing-region-does-not-truncate"); pass()
        draft.update("+354 7654321")
        try check(draft.number == "+3547654321" && !draft.valid, "unknown-prefix-not-sent"); pass()
        draft.select("354")
        try check(draft.country == "354" && draft.number == "7654321" && draft.valid, "custom-region-resolves-draft"); pass()
        draft.update("+86 138-0013-8000")
        try check(draft.country == "86" && draft.forSending == "13800138000" && draft.valid, "back-to-mainland"); pass()
        try check(PhoneDraft.regions.count == 18 && Set(PhoneDraft.regions.map(\.code)).count == 18, "region-catalog"); pass()
        try check(WebLoginRules.masked("+63 9123467") == "+63 91****67", "mask-short-local-number"); pass()
        for invalid in ["+852 1234567", "+886 91234567", "+886 886912345678", "+852 123456789", "+00 12345678",
                        "+886 9123x5678", "+354 1234567890123", "+86 12345678901"] {
            try await fails("invalid-international-number") { _ = try WebLoginRules.phone(invalid) }; pass()
        }
        for (number, grouped) in [
            ("+886 912345678", "+886912 3456 78"), ("+886 0912345678", "+886091 2345 678"),
            ("+852 61234567", "+8526123 4567"), ("+81 09012345678", "+81090 1234 5678"),
            ("+82 10123456", "+82101 2345 6"), ("+62 8123456789012", "+62812 345 678 901 2"),
            ("+971 501234567", "+971501 234 567")
        ] {
            let actual = try InternationalSMS.wirePhone(WebLoginRules.phone(number))
            try check(actual == grouped, "international-number-grouping"); pass()
        }
        try check(WebLoginRules.validPhone("91234567", country: "852") && !WebLoginRules.validPhone("1234", country: "852"), "valid-international-phone"); pass()
        try check(WebLoginRules.mix("+86 1") == "2e3d332534", "mix-hex"); pass()
        try check(WebLoginRules.mix("\u{5}") == "0", "mix-unpadded-like-kotlin"); pass()
        try check(WebLoginRules.failure(code: 1102, needsVerification: false).contains("验证码有误"), "code-1102"); pass()
        try check(WebLoginRules.failure(code: 1003, needsVerification: false).contains("会话已失效"), "code-1003"); pass()
        try check(WebLoginRules.failure(code: 1, needsVerification: true).contains("滑块验证"), "verify-center"); pass()
        try check(WebLoginRules.failure(code: 1, needsVerification: true).contains("官网"), "verify-center-points-to-website"); pass()
        try check(WebLoginRules.phoneDigits("+86 138-0013-8000") == "13800138000" && WebLoginRules.phoneDigits("138001380009") == "13800138000" && WebLoginRules.phoneDigits("86") == "86", "phone-digits"); pass()
        try check(WebLoginRules.validMainlandPhone("13800138000") && !WebLoginRules.validMainlandPhone("12800138000"), "valid-phone"); pass()
        try check(WebLoginRules.qrLifetime(nil) == 180 && WebLoginRules.qrLifetime(9999) == 600, "qr-lifetime-clamped"); pass()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try check(WebLoginRules.qrLifetime(1_800_000_120, now: now) == 120, "qr-lifetime-timestamp"); pass()
        let dateHeader = "Fri, 15 Jan 2027 08:00:00 GMT"
        let clockAhead = now.addingTimeInterval(300)
        let issued = WebLoginRules.qrExpiry(1_800_000_060, httpDate: dateHeader, now: clockAhead)
        try check(issued.clock == .server && issued.reportedSeconds == 60 && issued.lifetime == 60, "qr-server-clock"); pass()
        try check(issued.deadline(receivedAt: clockAhead) == clockAhead.addingTimeInterval(60), "qr-correct-large-clock-skew"); pass()
        let delayed = now.addingTimeInterval(1.25)
        try check(issued.deadline(receivedAt: delayed) == now.addingTimeInterval(60), "qr-delivery-does-not-extend-validity"); pass()
        let slow = now.addingTimeInterval(-2)
        try check(issued.deadline(receivedAt: slow) == slow.addingTimeInterval(60), "qr-slow-clock-no-extension"); pass()
        try check(WebLoginRules.qrExpiry("1800000060000", httpDate: dateHeader, now: clockAhead).lifetime == 60, "qr-millisecond-timestamp"); pass()
        try check(WebLoginRules.qrExpiry("1800000060", httpDate: "invalid", now: now).lifetime == 60, "qr-bad-date-header"); pass()
        try check(WebLoginRules.qrExpiry(1_799_999_999, httpDate: dateHeader).lifetime == 0, "qr-already-expired"); pass()
        try check(WebLoginRules.qrExpiry("60", httpDate: dateHeader).clock == .duration, "qr-duration-independent-of-header"); pass()
        try check(WebLoginRules.qrExpiry(nil).reportedSeconds == nil && WebLoginRules.qrLifetime("bad") == 0, "qr-estimate-only-when-absent"); pass()
        let unpadded = try WebLoginRules.qrImage("aW1hZ2U"); try check(unpadded == Data("image".utf8), "qr-unpadded-base64"); pass()
        try await fails("qr-too-large", containing: "过大") { _ = try WebLoginRules.qrImage(String(repeating: "A", count: WebLoginRules.maximumQRCharacters + 1)) }; pass()
        try check(WebLoginRules.qrStatus(["status": "3", "redirect_url": "/x"]) == .confirmed(redirect: "/x"), "status-confirmed"); pass()
        try check(WebLoginRules.qrStatus(["status": "expired"]) == .expired && WebLoginRules.qrStatus(["status": "1"]) == .waiting, "status-other"); pass()

        try check(WebLoginRules.qrStatus(["status": "scanned"]) == .scanned && WebLoginRules.qrStatus(["status": 4]) == .refused, "status-scanned-refused"); pass()

        // Exercise the same URLSession metadata and early expiry path used by the TV.
        ScriptedProtocol.reset([
            json(#"{"message":"success","data":{"token":"offline","qrcode":"aW1hZ2U=","expire_time":1800000060}}"#, ["Date": dateHeader]),
            json(#"{"message":"success","data":{"status":"2"}}"#),
            json(#"{"message":"success","data":{"status":"5"}}"#)
        ])
        let pending = login()
        let ticket = try await pending.qr()
        try check(ticket.lifetime == 60 && ticket.expiry.clock == .server && (55...60).contains(ticket.deadline.timeIntervalSince(ticket.receivedAt)), "qr-response-clock"); pass()
        var accepted = false
        let scanned = try await pending.pollStatus { accepted = true }
        let expired = try await pending.pollStatus { accepted = true }
        try check(scanned == .scanned && expired == .expired && !accepted, "qr-scanned-expired-never-confirmed"); pass()
        pending.cancel()
        ScriptedProtocol.reset([qr, json(#"{"message":"success","data":{"status":"confirmed"}}"#)])
        let missingSession = login()
        _ = try await missingSession.qr()
        _ = try await missingSession.pollStatus { accepted = true }
        try check(accepted, "qr-acknowledge-confirmation"); pass()
        try await fails("qr-requires-session", containing: "登录态") { _ = try await missingSession.credentials() }; pass()

        // QR completes a same-origin redirect and validates the website session before exposing cookies.
        ScriptedProtocol.reset([qr,
            json(#"{"message":"success","data":{"status":"3","redirect_url":"/auth/complete"}}"#),
            ScriptedProtocol.Reply(body: "ok").with(["Set-Cookie": "sessionid=offline-test; Path=/; HttpOnly"]),
            json(#"{"message":"success","has_login":true,"data":{"user":{"nickname":"官网测试"}}}"#)])
        var session = login()
        let image = try await session.qr().image; try check(image == Data("image".utf8), "qr-image"); pass()
        let confirmed = try await session.poll(); try check(confirmed, "qr-confirmed"); pass()
        let cookie = try await session.credentials()
        try check(cookie.contains("sessionid=offline-test"), "qr-cookie"); pass()
        let paths = ScriptedProtocol.requests.map { $0.url!.path }
        try check(paths == ["/passport/web/get_qrcode", "/passport/web/check_qrconnect", "/auth/complete", "/passport/account/info/v2"], "qr-request-order \(paths)"); pass()
        let infoRequest = ScriptedProtocol.requests[3]
        try check(infoRequest.value(forHTTPHeaderField: "x-tt-passport-csrf-token") == "offline-csrf", "csrf-header"); pass()
        try check(infoRequest.value(forHTTPHeaderField: "Cookie")?.contains("sessionid=offline-test") == true, "session-cookie-sent"); pass()

        // A cross-origin confirmation redirect is refused before anything is sent there.
        ScriptedProtocol.reset([qr, json(#"{"message":"success","data":{"status":"confirmed","redirect_url":"https://elsewhere.test/steal"}}"#)])
        session = login()
        _ = try await session.qr()
        try await fails("cross-origin-redirect", containing: "不支持") { _ = try await session.poll() }; pass()
        try check(!ScriptedProtocol.requests.contains { $0.url?.host == "elsewhere.test" }, "no-cross-origin-request"); pass()

        // SMS reuses the CSRF session, never replays a submitted code, and hides raw provider text.
        ScriptedProtocol.reset([qr, json(#"{"message":"success","data":{"retry_time":60}}"#),
            json(#"{"message":"error","data":{"error_code":1102,"description":"provider-raw-secret"}}"#),
            json(#"{"message":"error","data":{"error_code":1103}}"#)])
        session = login()
        let sent = try await session.send("13800138000"); try check(sent.masked == "138****8000", "sms-masked"); pass()
        try await fails("sms-wrong-code", containing: "验证码有误") { _ = try await session.verify("123456") }; pass()
        try await fails("sms-same-code-not-replayed", containing: "已提交过") { _ = try await session.verify("123456") }; pass()
        try await fails("sms-other-code-once", containing: "已失效") { _ = try await session.verify("654321") }; pass()
        try await fails("sms-ended-session", containing: "重新获取验证码") { _ = try await session.verify("111111") }; pass()
        try await fails("sms-cooldown", containing: "冷却") { _ = try await session.send("13800138000") }; pass()
        try check(ScriptedProtocol.requests.count == 4, "sms-request-count"); pass()
        try check(ScriptedProtocol.requests[1].httpMethod == "POST" && ScriptedProtocol.bodies[1].contains("mobile=\(WebLoginRules.mix("+86 13800138000"))"), "sms-form"); pass()
        try check(ScriptedProtocol.requests[1].value(forHTTPHeaderField: "x-tt-passport-csrf-token") == "offline-csrf", "sms-csrf"); pass()
        try check(ScriptedProtocol.requests[2].url!.path == "/passport/web/sms_login", "sms-login-path"); pass()

        // Expired SMS session surfaces an actionable message without raw text.
        ScriptedProtocol.reset([qr, json(#"{"message":"error","data":{"error_code":1003,"description":"raw-secret"}}"#)])
        session = login()
        try await fails("sms-expired", containing: "会话已失效") { _ = try await session.send("13800138000") }; pass()

        // App passport SMS channel.
        let deviceIdentity = AccountDeviceIdentity(deviceID: "7012345678901234", installID: "8012345678901234", profile: [
            "device_type": "Offline Phone", "resolution": "1280*2772", "cdid": "account-cdid", "openudid": "account-openudid",
            "clientudid": "account-clientudid", "apk_first_install_time": "1800000000000"
        ], appDeviceCookie: "install_id=8012345678901234; ttreq=registered-ttreq; sessionid=should-not-override")
        let smsSigner = ProtocolSigner(resourceDirectory: URL(fileURLWithPath: "Sources/Networking", isDirectory: true))
        func appLogin() -> AppPhoneLogin {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ScriptedProtocol.self]
            return AppPhoneLogin(base: URL(string: "https://passport.test/")!, identity: deviceIdentity, configuration: configuration, internationalSigner: smsSigner) { base, query, body, device in
                precondition(device["device_id"] == deviceIdentity.deviceID && device["iid"] == deviceIdentity.installID && device["version_code"] == "73932")
                for (name, value) in deviceIdentity.profile { precondition(device[name] == value) }
                var components = URLComponents(string: base)!
                components.queryItems = query.map { URLQueryItem(name: $0[0], value: $0[1]) }
                return (components.url!, ["x-gorgon": "signed"])
            }
        }
        let codeSent = json(#"{"message":"success","data":{"mobile":"138******00","retry_time":45,"mobile_ticket":"tk1"}}"#, ["Set-Cookie": "sessionid=send-stage-cookie; Path=/"])
        let error = { (code: Int) in json("{\"message\":\"error\",\"data\":{\"error_code\":\(code),\"description\":\"raw-secret\"}}") }
        let loginResponse = json(#"{"message":"success","data":{}}"#,
                                 ["Set-Cookie": "sessionid=abc; Path=/, sessionid_ss=abc-secure; Path=/, passport_csrf_token=verification-only; Path=/"])
        ScriptedProtocol.reset([codeSent, loginResponse])
        var phone = appLogin()
        let phoneSent = try await phone.send("138 0013-8000")
        try check(phoneSent.masked == "138****8000" && phoneSent.retry == 45, "passport-sent"); pass()
        let sendItems = URLComponents(url: ScriptedProtocol.requests[0].url!, resolvingAgainstBaseURL: false)!.queryItems!
        func item(_ items: [URLQueryItem], _ name: String) -> String? { items.first { $0.name == name }?.value }
        try check(ScriptedProtocol.requests[0].httpMethod == "GET" && ScriptedProtocol.requests[0].url!.path == "/passport/mobile/send_code/v1", "passport-send-path"); pass()
        try check(item(sendItems, "mobile") == "13800138000" && item(sendItems, "type") == "24", "passport-mainland-number"); pass()
        try check(item(sendItems, "device_id") == nil && item(sendItems, "iid") == nil, "passport-no-device-in-query"); pass()
        try check(item(sendItems, "openudid") == "account-openudid" && item(sendItems, "apk_first_install_time") == "1800000000000", "passport-registered-profile-in-query"); pass()
        try await fails("passport-cooldown", containing: "冷却") { _ = try await phone.send("13800138000") }; pass()
        let phoneCredentials = try await phone.verify("123456")
        try check(phoneCredentials.cookie == "sessionid=abc; sessionid_ss=abc-secure" && phoneCredentials.deviceID == deviceIdentity.deviceID && phoneCredentials.installID == deviceIdentity.installID &&
                  phoneCredentials.device == deviceIdentity.profile && phoneCredentials.appDeviceCookie == deviceIdentity.appDeviceCookie, "passport-credentials"); pass()
        let appDevice = phoneCredentials.appDevice(base: ["device_type": "PlaybackPhone"])
        try check(appDevice["device_id"] == deviceIdentity.deviceID && appDevice["iid"] == deviceIdentity.installID &&
                  appDevice["device_type"] == "Offline Phone" && appDevice["cdid"] == "account-cdid", "passport-cloud-device-binding"); pass()
        try check(AccountCredentials.cookiePairs(phoneCredentials.appRequestCookie) == ["sessionid": "abc", "sessionid_ss": "abc-secure",
                  "install_id": deviceIdentity.installID, "ttreq": "registered-ttreq"], "passport-cloud-cookie-binding"); pass()
        try check(ScriptedProtocol.requests.count == 2 && ScriptedProtocol.requests[1].httpMethod == "POST" && ScriptedProtocol.requests[1].url!.path == "/passport/mobile/sms_login", "passport-first-endpoint"); pass()
        try check(ScriptedProtocol.bodies[1].contains("code=123456") && ScriptedProtocol.bodies[1].contains("mobile_ticket=tk1"), "passport-form"); pass()
        try check(ScriptedProtocol.requests[1].value(forHTTPHeaderField: "Cookie") == nil, "passport-no-cookie-replay"); pass()
        try check(ScriptedProtocol.requests[1].value(forHTTPHeaderField: "Content-Type")?.hasPrefix("application/x-www-form-urlencoded") == true, "passport-form-type"); pass()
        // A slider request points to the official page and never shows raw provider text.
        ScriptedProtocol.reset([json(#"{"message":"error","data":{"error_code":1105,"verify_center_decision_conf":"{}","description":"raw-secret"}}"#)])
        phone = appLogin()
        do { _ = try await phone.send("13800138000"); throw HGError.message("slider-not-reported") }
        catch let failure as WebLoginFailure { try check(failure.needsWebsite && !failure.canRetryCode && failure.message.contains("滑块") && !failure.message.contains("raw-secret"), "passport-slider"); pass() }
        ScriptedProtocol.reset([json(#"{"message":"error","data":{"error_code":1101,"captcha":"image-data"}}"#)])
        phone = appLogin()
        do { _ = try await phone.send("13800138000"); throw HGError.message("captcha-not-reported") }
        catch let failure as WebLoginFailure { try check(failure.needsWebsite && !failure.message.contains("image-data"), "passport-captcha"); pass() }
        // Closed and rejected sessions stop after a single verification request.
        ScriptedProtocol.reset([codeSent, error(1)])
        phone = appLogin(); _ = try await phone.send("13800138000")
        try await fails("passport-all-expired", containing: "会话已失效") { _ = try await phone.verify("123456") }; pass()
        try check(ScriptedProtocol.requests.count == 2, "passport-expired-one-endpoint"); pass()
        try await fails("passport-attempt-ended", containing: "重新获取") { _ = try await phone.verify("654321") }; pass()
        ScriptedProtocol.reset([codeSent, json(#"{"message":"success","data":{"error_code":2046}}"#, ["Set-Cookie": "sessionid=rejected; Path=/"])])
        phone = appLogin(); _ = try await phone.send("13800138000")
        try await fails("passport-device-rejection", containing: "2046") { _ = try await phone.verify("123456") }; pass()
        try await fails("passport-device-rejection-ended", containing: "重新获取") { _ = try await phone.verify("654321") }; pass()
        try check(ScriptedProtocol.requests.count == 2, "passport-device-rejection-one-endpoint"); pass()
        ScriptedProtocol.reset([codeSent, json(#"{"message":"success","data":{"verify_center_decision_conf":{}}}"#, ["Set-Cookie": "sessionid=challenged; Path=/"])])
        phone = appLogin(); _ = try await phone.send("13800138000")
        do { _ = try await phone.verify("123456"); throw HGError.message("verify-slider-not-reported") }
        catch let failure as WebLoginFailure { try check(failure.needsWebsite && !failure.canRetryCode, "passport-verify-slider-stops"); pass() }
        try check(ScriptedProtocol.requests.count == 2, "passport-slider-one-endpoint"); pass()
        ScriptedProtocol.reset([codeSent, json(#"{"message":"success","data":{}}"#)])
        phone = appLogin(); _ = try await phone.send("13800138000")
        try await fails("passport-no-session-from-send", containing: "没有下发登录态") { _ = try await phone.verify("123456") }; pass()
        // A wrong code stops at once, allows only a different code; 1203 ends the attempt.
        ScriptedProtocol.reset([codeSent, json(#"{"message":"error","data":{"error_code":1202,"mobile_ticket":"tk2"}}"#), json(#"{"message":"success","data":{}}"#, ["Set-Cookie": "sessionid=abc; Path=/"])])
        phone = appLogin(); _ = try await phone.send("13800138000")
        try await fails("passport-wrong-code", containing: "验证码有误") { _ = try await phone.verify("123456") }; pass()
        try check(ScriptedProtocol.requests.count == 2, "passport-wrong-code-stops"); pass()
        try await fails("passport-same-code", containing: "已提交过") { _ = try await phone.verify("123456") }; pass()
        _ = try await phone.verify("654321")
        try check(ScriptedProtocol.requests[2].url!.path == "/passport/mobile/sms_login" && ScriptedProtocol.bodies[2].contains("mobile_ticket=tk2"), "passport-corrected-code-same-endpoint"); pass()
        ScriptedProtocol.reset([codeSent, error(1203)])
        phone = appLogin(); _ = try await phone.send("13800138000")
        try await fails("passport-too-many", containing: "错误次数过多") { _ = try await phone.verify("123456") }; pass()
        try await fails("passport-too-many-ended", containing: "重新获取") { _ = try await phone.verify("654321") }; pass()
        // A redirect carrying the code is not followed.
        ScriptedProtocol.reset([codeSent, ScriptedProtocol.Reply(status: 302, headers: ["Location": "https://elsewhere.test/steal"], body: "")])
        phone = appLogin(); _ = try await phone.send("13800138000")
        try await fails("passport-redirect", containing: "HTTP 302") { _ = try await phone.verify("123456") }; pass()
        try check(!ScriptedProtocol.requests.contains { $0.url?.host == "elsewhere.test" }, "passport-no-redirect-request"); pass()

        // Non-mainland requests use the real local signer with an offline URLProtocol and a reserved test host.
        ScriptedProtocol.reset([codeSent, loginResponse])
        phone = appLogin()
        let foreign = try await phone.send("+886 0912345678")
        try check(foreign.masked == "+886 091****5678" && foreign.retry == 45, "outside-mainland-sent"); pass()
        try await fails("shared-cooldown", containing: "冷却") { _ = try await phone.send("13800138000") }; pass()
        let foreignLogin = try await phone.verify("012345")
        try check(foreignLogin.cookie == phoneCredentials.cookie && foreignLogin.deviceID == deviceIdentity.deviceID &&
                  foreignLogin.installID == deviceIdentity.installID, "outside-mainland-session-device"); pass()
        try check(ScriptedProtocol.requests.count == 2, "outside-mainland-one-send-one-verify"); pass()
        for (index, request) in ScriptedProtocol.requests.enumerated() {
            let address = request.url!.absoluteString
            let path = index == 0 ? "send_code/v1" : "sms_login"
            try check(request.httpMethod == "POST" && address.hasPrefix("https://passport.test/passport/mobile/\(path)/?_rticket="), "outside-mainland-post"); pass()
            try check(address.contains("device_type=Offline+Phone") && address.contains("resolution=1280%2A2772") &&
                      address.contains("version_code=73532") && address.contains("device_id=\(deviceIdentity.deviceID)") &&
                      address.contains("iid=\(deviceIdentity.installID)") && !address.contains("clientudid") &&
                      !address.contains("mobile=") && !address.contains("mobile_ticket"), "outside-mainland-query"); pass()
            let form = ScriptedProtocol.bodies[index]
            let expected = index == 0 ? "auto_read=0&" : "code=353437363130&"
            let suffix = index == 0 ? "&type=3731&unbind_exist=34" : ""
            try check(form == "account_sdk_source=app&" + expected +
                      "mix_mode=1&mobile=\(WebLoginRules.mix("+886091 2345 678"))&passport_support_flow=captcha%2Cverify" + suffix,
                      "outside-mainland-mixed-form"); pass()
            try check(request.value(forHTTPHeaderField: "Cookie") == "install_id=8012345678901234; ttreq=registered-ttreq" &&
                      request.value(forHTTPHeaderField: "User-Agent")?.contains("Offline Phone") == true, "outside-mainland-registration-only"); pass()
            let hash = HGCrypto.md5(Data(form.utf8)).hexString.uppercased()
            let args = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            try check(request.value(forHTTPHeaderField: "X-SS-STUB") == hash &&
                      request.value(forHTTPHeaderField: "X-SS-Req-Ticket") == item(args, "_rticket") &&
                      request.value(forHTTPHeaderField: "X-Gorgon")?.count == 52 &&
                      request.value(forHTTPHeaderField: "X-Medusa") == nil, "outside-mainland-signed-body"); pass()
        }
        ScriptedProtocol.reset([codeSent, error(1202), loginResponse])
        phone = appLogin(); _ = try await phone.send("+852 61234567")
        try await fails("foreign-wrong-code", containing: "验证码有误") { _ = try await phone.verify("123456") }; pass()
        try await fails("foreign-repeat", containing: "已提交过") { _ = try await phone.verify("123456") }; pass()
        _ = try await phone.verify("654321")
        try check(ScriptedProtocol.requests.count == 3, "foreign-retry-only-manual-new-code"); pass()
        for malformed in [
            #"{"message":"success","data":{},"error_code":7}"#,
            #"{"message":"success","data":{"error_code":"unknown"}}"#,
            #"{"message":"success","error_code":false,"data":{}}"#,
            #"{"message":"success"}"#
        ] {
            ScriptedProtocol.reset([json(malformed)])
            phone = appLogin()
            try await fails("foreign-reject-malformed", containing: "获取验证码失败") { _ = try await phone.send("+886 912345678") }; pass()
            try await fails("foreign-not-sent", containing: "重新获取") { _ = try await phone.verify("654321") }; pass()
        }
        for challenge in [
            #"{"message":"success","data":{"verify_ways":[{"type":"sms"}]}}"#,
            #"{"message":"success","data":{"sms_code_key":"private","encrypt_uid":"private"}}"#,
            #"{"message":"success","verify_center_decision_conf":{},"data":{"error_code":1202}}"#,
            #"{"message":"success","captcha":"private","data":{}}"#
        ] {
            ScriptedProtocol.reset([codeSent, json(challenge, ["Set-Cookie": "sessionid=unverified; Path=/"])])
            phone = appLogin(); _ = try await phone.send("+852 61234567")
            do { _ = try await phone.verify("123456"); throw HGError.message("foreign-challenge-not-reported") }
            catch let failure as WebLoginFailure {
                try check(failure.needsWebsite && !failure.canRetryCode && !failure.message.contains("private"), "foreign-challenge"); pass()
            }
            try await fails("foreign-challenge-stops", containing: "重新获取") { _ = try await phone.verify("654321") }; pass()
            try check(ScriptedProtocol.requests.count == 2, "foreign-no-fallback"); pass()
        }
        ScriptedProtocol.reset([ScriptedProtocol.Reply(status: 503, headers: ["Retry-After": "0"]), codeSent])
        phone = appLogin()
        try await fails("foreign-failed-send", containing: "HTTP 503") { _ = try await phone.send("+852 61234567") }; pass()
        try check(ScriptedProtocol.requests.count == 1, "foreign-no-replay"); pass()

        let legacyJSON = #"{"cookie":"sessionid=legacy","source":"APP","deviceID":"1905892595378490","installID":"1905892595382586","device":{},"appDeviceCookie":""}"#
        let legacy = try JSONDecoder().decode(AccountCredentials.self, from: Data(legacyJSON.utf8))
        let reopened = try JSONDecoder().decode(AccountCredentials.self, from: JSONEncoder().encode(legacy))
        try check(reopened.appDevice(base: appDevice)["device_id"] == legacy.deviceID && reopened.appDevice(base: appDevice)["iid"] == legacy.installID &&
                  AccountCredentials.cookiePairs(reopened.appRequestCookie) == ["sessionid": "legacy", "install_id": legacy.installID], "legacy-session-retains-binding"); pass()

        let storeDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let identityFile = storeDirectory.appendingPathComponent("identity.enc")
        let key = SymmetricKey(size: .bits256)
        let store = AccountDeviceStore(file: identityFile) { _ in key }
        let registration = TestRegistration(identity: deviceIdentity)
        async let first = store.identity { try await registration.issue() }
        async let second = store.identity { try await registration.issue() }
        let (firstIdentity, secondIdentity) = try await (first, second)
        let attempts = await registration.attempts
        try check(firstIdentity == deviceIdentity && secondIdentity == deviceIdentity && attempts == 1, "device-store-single-registration"); pass()
        let reloadedStore = AccountDeviceStore(file: identityFile) { _ in key }
        let fromDisk = try await reloadedStore.identity { throw HGError.message("unexpected re-registration") }
        let storedBytes = try Data(contentsOf: identityFile)
        try check(fromDisk == deviceIdentity && storedBytes.range(of: Data(deviceIdentity.deviceID.utf8)) == nil, "device-store-encrypted-reuse"); pass()
        let lockedStore = AccountDeviceStore(file: identityFile) { _ in throw HGError.message("账号安全存储暂不可用") }
        try await fails("device-store-keychain-unavailable", containing: "账号安全存储暂不可用") {
            _ = try await lockedStore.identity { throw HGError.message("unexpected re-registration") }
        }; pass()
        let preservedBytes = try Data(contentsOf: identityFile)
        try check(preservedBytes == storedBytes, "device-store-keychain-failure-preserves-file"); pass()
        let unavailableStore = AccountDeviceStore(file: storeDirectory.appendingPathComponent("locked.enc")) {
            _ in throw HGError.message("账号安全存储暂不可用")
        }
        try await fails("device-store-no-registration-without-key", containing: "账号安全存储暂不可用") {
            _ = try await unavailableStore.identity { throw HGError.message("unexpected registration") }
        }; pass()

        try await snapshotRecovery(in: storeDirectory)
        print("PASS web login: \(cases) offline cases (phone rules, mix encoding, error codes, QR decode/expiry, redirects, CSRF, one-shot SMS codes, App passport channel)")
    }

    private static func snapshotRecovery(in root: URL) async throws {
        let file = root.appendingPathComponent("cache/account-v1.enc")
        let key = SymmetricKey(size: .bits256)
        var allowCreate = [Bool]()
        var cleared = false
        var available = true
        let vault = AccountSnapshotFile(url: file, key: { create in
            allowCreate.append(create)
            guard available else { throw HGError.message("locked") }
            return key
        }, clearKey: { cleared = true })
        try vault.save("saved")
        let original = try Data(contentsOf: file)
        available = false
        try await fails("locked-read") { _ = try vault.load(String.self) }
        try await fails("locked-write") { try vault.save("replacement") }
        try check(allowCreate == [true, false, false] && !cleared, "existing-file-keeps-original-key")
        available = true
        let restored = try vault.load(String.self)
        try check(restored == "saved", "unlocked-read")
        try await fails("oversized-envelope", containing: "过大") {
            try vault.save(String(repeating: "a", count: 8 * 1024 * 1024 - 8))
        }
        let preserved = try Data(contentsOf: file)
        try check(original == preserved, "oversized-save-preserves-account")
        var damaged = original
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: file)
        try await fails("invalid-snapshot-rejected") { _ = try vault.load(String.self) }
        let unchanged = try Data(contentsOf: file)
        try check(unchanged == damaged && !cleared, "read-failure-never-clears")
        try vault.clear()
        try check(cleared && !FileManager.default.fileExists(atPath: file.path), "explicit-clear")
        try vault.clear()
        print("PASS account snapshot: locked key, unlock recovery, size limit, integrity and explicit clear")
    }
}

private actor TestRegistration {
    private let identity: AccountDeviceIdentity
    private(set) var attempts = 0

    init(identity: AccountDeviceIdentity) { self.identity = identity }

    func issue() async throws -> AccountDeviceIdentity {
        attempts += 1
        try await Task.sleep(for: .milliseconds(25))
        return identity
    }
}

private extension ScriptedProtocol.Reply {
    func with(_ headers: [String: String]) -> Self { var copy = self; copy.headers.merge(headers) { $1 }; return copy }
}
