// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import JavaScriptCore

/// The bundled upstream reader can only build a request. Swift owns transport and response validation.
actor UpstreamVideoTab {
    private let resourceDirectory: URL?
    private var context: JSContext?

    init(resourceDirectory: URL?) { self.resourceDirectory = resourceDirectory }

    private func runtime() throws -> JSContext {
        if let context { return context }
        let script = resourceDirectory?.appendingPathComponent("UpstreamVideoTab.js")
            ?? Bundle.main.url(forResource: "UpstreamVideoTab", withExtension: "js")
        guard let script, script.isFileURL, let source = try? String(contentsOf: script, encoding: .utf8),
              let runtime = JSContext() else { throw HGError.message("本机播放协议资源缺失") }
        let random: @convention(block) (Int) -> String = { count in
            guard (0...4096).contains(count) else { return "" }
            return HGCrypto.random(count).base64EncodedString()
        }
        let md5: @convention(block) (String) -> String = { encoded in
            guard encoded.utf8.count <= 87_384, let bytes = Data(base64Encoded: encoded),
                  bytes.count <= 65_536 else { return "" }
            return HGCrypto.md5(bytes).base64EncodedString()
        }
        runtime.setObject(random, forKeyedSubscript: "__hgTabRandom" as NSString)
        runtime.setObject(md5, forKeyedSubscript: "__hgTabMD5" as NSString)
        runtime.evaluateScript(source, withSourceURL: script)
        guard runtime.exception == nil else { throw HGError.message("本机播放协议初始化失败") }
        context = runtime
        return runtime
    }

    func request(episodeID: String, identity: RegisteredIdentity) throws -> SignedProtocolRequest {
        try Task.checkCancellation()
        guard ProtocolJSON.identifier(episodeID) != nil, ProtocolJSON.identifier(identity.deviceID) != nil,
              ProtocolJSON.identifier(identity.installID) != nil, UUID(uuidString: identity.cdid) != nil
        else { throw HGError.message("分集编号或匿名播放身份无效") }
        let runtime = try runtime()
        runtime.exception = nil
        let arguments = [episodeID, identity.deviceID, identity.installID, identity.cdid]
        guard let result = runtime.objectForKeyedSubscript("hgUpstreamVideoTab")?.call(withArguments: arguments),
              runtime.exception == nil, result.isString, let text = result.toString(), text.utf8.count <= 64 * 1024,
              let decoded = try? JSONDecoder().decode(Request.self, from: Data(text.utf8))
        else { throw HGError.message("无法生成本机播放请求") }
        try Task.checkCancellation()
        return try Self.validate(decoded.url, headers: decoded.headers, episodeID: episodeID, identity: identity)
    }

    private struct Request: Decodable {
        let url: String
        let headers: [String: String]
    }

    static func validate(_ address: String, headers: [String: String], episodeID: String,
                         identity: RegisteredIdentity) throws -> SignedProtocolRequest {
        let invalid = HGError.message("本机播放请求无效")
        guard address.hasPrefix(DramaAPI.videoTabV5URL + "?"),
              let parts = URLComponents(string: address), parts.fragment == nil,
              let url = parts.url, url.absoluteString == address, let items = parts.queryItems else { throw invalid }
        var values = [String: String]()
        for item in items {
            guard let value = item.value, values.updateValue(value, forKey: item.name) == nil else { throw invalid }
        }
        guard values["video_id"] == episodeID, values["device_id"] == identity.deviceID,
              values["iid"] == identity.installID, values["cdid"] == identity.cdid else { throw invalid }
        let allowed: Set<String> = ["x-khronos", "x-helios", "x-medusa", "accept", "user-agent"]
        guard headers.count == allowed.count, Set(headers.keys.map { $0.lowercased() }) == allowed,
              headers.values.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (32...126).contains($0) } })
        else { throw invalid }
        return SignedProtocolRequest(url: url, headers: headers)
    }
}
