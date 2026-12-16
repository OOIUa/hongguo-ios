// SPDX-License-Identifier: GPL-3.0-only
// Mirrors hongguo-android 1e617a8 (InternationalSms.kt, PhoneLogin.kt and AccountLoginMethods.kt).
import Foundation

/// Keep the editable local number and selected prefix together. Never store either in preferences.
struct PhoneDraft: Equatable {
    static let regions: [(code: String, name: String, length: ClosedRange<Int>)] = [
        ("86", "中国大陆", 11...11), ("852", "中国香港", 8...8), ("853", "中国澳门", 8...8),
        ("886", "中国台湾", 9...10), ("1", "美国 / 加拿大", 10...10), ("81", "日本", 9...11),
        ("82", "韩国", 8...11), ("65", "新加坡", 8...8), ("60", "马来西亚", 9...10),
        ("62", "印度尼西亚", 10...13), ("95", "缅甸", 9...10), ("63", "菲律宾", 7...10),
        ("84", "越南", 9...10), ("855", "柬埔寨", 8...9), ("971", "阿拉伯联合酋长国", 9...9),
        ("44", "英国", 9...11), ("61", "澳大利亚", 9...10), ("49", "德国", 10...12)
    ]
    private(set) var country = "86"
    private(set) var number = ""

    static func validRegion(_ code: String) -> Bool {
        (1...4).contains(code.count) && code.first != "0" && code.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func lengths(_ country: String) -> ClosedRange<Int> {
        regions.first { $0.code == country }?.length ?? 5...max(5, 15 - country.count)
    }

    var valid: Bool { WebLoginRules.validPhone(number, country: country) }
    var forSending: String { country == "86" ? number : "+\(country) \(number)" }

    var hint: String? {
        guard !number.isEmpty, !valid else { return nil }
        if number.hasPrefix("+") { return "请先选择对应的国家或地区区号" }
        if country == "86" { return number.count >= 11 ? "请输入有效的中国大陆手机号" : nil }
        let range = Self.lengths(country)
        let length = range.lowerBound == range.upperBound ? "\(range.lowerBound)" : "\(range.lowerBound)—\(range.upperBound)"
        return "请输入 \(length) 位本地手机号，无需重复输入区号"
    }

    mutating func select(_ code: String) {
        guard Self.validRegion(code) else { return }
        country = code
        update(number, regionChanged: true)
    }

    mutating func update(_ raw: String, regionChanged: Bool = false) {
        let digits = raw.filter { $0.isASCII && $0.isNumber }
        let plus = raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("+")
        // Parse pasted prefixes before the mainland field's 11-digit cap, including when a custom code is selected.
        if plus || digits.hasPrefix("00") {
            let international = plus ? digits : String(digits.dropFirst(2))
            let codes = regionChanged ? [country] : Self.regions.map(\.code) + [country]
            guard let code = codes.filter({ international.hasPrefix($0) }).max(by: { $0.count < $1.count }) else {
                number = "+" + international // Incomplete or unknown prefixes remain visible and cannot be sent.
                return
            }
            country = code
            number = String(international.dropFirst(code.count))
            return
        }
        if country == "86", !regionChanged, !(number.count > 11 && digits.count < number.count),
           digits.hasPrefix("1") || digits.hasPrefix("86") {
            number = WebLoginRules.phoneDigits(digits)
            return
        }
        // Only strip a repeated country code if the number would otherwise be too long.
        let range = Self.lengths(country)
        if digits.hasPrefix(country), digits.count > range.upperBound, range.contains(digits.count - country.count) {
            number = String(digits.dropFirst(country.count))
        } else {
            number = digits
        }
    }
}

enum InternationalSMS {
    static let passport = URL(string: "https://api5-normal-lq.fqnovel.com/")!
    private static let profileKeys: Set<String> = [
        "ac", "aid", "app_name", "channel", "device_brand", "device_platform", "device_type",
        "dpi", "language", "os", "os_api", "os_version", "resolution", "ssmix", "cdid", "openudid"
    ]

    /// Both requests use the same grouping determined by the region's maximum local length.
    static func wirePhone(_ formatted: String) throws -> String {
        let parts = formatted.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].first == "+", parts[0] != "+86" else { throw HGError.message("请输入有效手机号") }
        let country = String(parts[0].dropFirst())
        guard WebLoginRules.validPhone(String(parts[1]), country: country) else { throw HGError.message("请输入有效手机号") }
        let maxLength = PhoneDraft.lengths(country).upperBound
        var digits = parts[1]
        var width = maxLength % 4 == 0 ? 4 : 3
        var groups = [String]()
        while !digits.isEmpty {
            groups.append(String(digits.prefix(width)))
            digits = digits.dropFirst(width)
            if maxLength == 10 || maxLength == 11 { width = 4 }
        }
        return String(parts[0]) + groups.joined(separator: " ")
    }

    private static func encode(_ fields: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")
        return fields.sorted { $0.key < $1.key }.map { key, value in
            let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return key + "=" + encoded.replacingOccurrences(of: "%20", with: "+")
        }.joined(separator: "&")
    }

    static func request(address: String, identity: AccountDeviceIdentity, mobile: String, code: String?,
                        signer: ProtocolSigner) async throws -> URLRequest {
        var form = [
            "account_sdk_source": "app", "passport_support_flow": "captcha,verify",
            "mix_mode": "1", "mobile": WebLoginRules.mix(try wirePhone(mobile))
        ]
        if let code {
            form["code"] = WebLoginRules.mix(code)
        } else {
            form["auto_read"] = "0"
            form["unbind_exist"] = "34"
            form["type"] = WebLoginRules.mix("24")
        }
        let body = Data(encode(form).utf8)
        var query = identity.profile.filter { profileKeys.contains($0.key) }
        query["device_id"] = identity.deviceID
        query["iid"] = identity.installID
        for key in ["version_code", "manifest_version_code", "update_version_code"] { query[key] = "73532" }
        query["version_name"] = "7.3.5.32"
        let signed = try await signer.signedInternationalSMS(baseURL: address, query: encode(query), body: body)
        var request = URLRequest(url: signed.url)
        request.httpShouldHandleCookies = false
        request.httpMethod = "POST"
        request.httpBody = body
        // Reuse only the installation's registration cookies. Neither an account nor a send-stage session is forwarded.
        let cookie = identity.credentials(cookie: "").appRequestCookie
        let region = AccountCredentials.cookiePairs(cookie)["store-region"] ?? "cn"
        let model = query["device_type"] ?? "25053RT47C"
        let headers = [
            "User-Agent": "com.phoenix.read/73532 (Linux; U; Android 16; zh_CN; \(model); Build/BP2A.250605.031.A3; Cronet/TTNetVersion:04657795 2026-01-23 QuicVersion:c67e9834 2025-09-08)",
            "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8", "Accept": "application/json",
            "Cookie": cookie, "X-XS-From-Web": "0", "Sdk-Version": "2", "Passport-Sdk-Version": "5051452",
            "X-SS-DP": "8662", "X-Tt-Store-Region": region, "X-Tt-Store-Region-Src": "did",
            "X-Vc-Bdturing-Sdk-Version": "4.0.3.cn", "Lc": "101"
        ]
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        for (key, value) in signed.headers { request.setValue(value, forHTTPHeaderField: key) }
        return request
    }

    /// Missing error codes are normal. A malformed code must not be treated as zero.
    static func status(_ reply: [String: Any], data: [String: Any]) -> Int? {
        func code(_ body: [String: Any]) -> Int? {
            guard let raw = body["error_code"] else { return 0 }
            if let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() { return nil }
            return Int(ProtocolJSON.text(raw))
        }
        let nested = code(data)
        return nested == 0 ? code(reply) : nested
    }

    static func needsVerification(_ body: [String: Any]) -> Bool {
        func present(_ key: String) -> Bool {
            !ProtocolJSON.text(body[key]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return present("captcha") || !ProtocolJSON.array(body["verify_ways"]).isEmpty ||
            (present("sms_code_key") && present("encrypt_uid"))
    }
}
