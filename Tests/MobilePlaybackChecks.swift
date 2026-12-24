// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import JavaScriptCore

func checkMobilePlayback(context: JSContext, root: URL) async throws {
    try await checkPlaybackHTTPResponses()
    try await checkBatchVideoTab(resources: root.appendingPathComponent("Sources/Networking"))
    context.evaluateScript(try String(contentsOf: root.appendingPathComponent("Sources/Networking/PlayerSignV5.js"), encoding: .utf8))
    precondition(context.exception == nil, "v5 runtime initialization")
    precondition(context.evaluateScript("CLEAN_DEVICE_FLAGS.toString('hex')")?.toString() == "0000000000000000", "v5 medusa flags must be zeroed")
    for kind in ["carrier", "f13"] {
        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/signing-v5-\(kind).json"))) as! [[String: Any]]
        for row in rows {
            let args: [Any] = [kind, row["key"] ?? row["query"]!, row["source"] ?? row["body"]!, row["iv"] ?? "", row["ts"]!]
            let actual = context.objectForKeyedSubscript("hgV5Fixture")!.call(withArguments: args)!.toString()!
            precondition(context.exception == nil)
            precondition(kind == "carrier" ? actual == row["encrypted"] as! String : String(actual.prefix(32)) == row["digest"] as! String, "Independent v5 vector mismatch")
        }
    }
    let identity = RegisteredIdentity(deviceID: "1234567890123456789", installID: "9876543210987654321", cdid: "synthetic", appDeviceCookie: "never-forward")
    let device = DramaAPI.mobileDevice(identity), body = try DramaAPI.mobileBody(episodeID: "1234")
    let profile = PlaybackRequestProfile.parameters
    let registration = ProtocolJSON.dictionary(PlaybackRegistration.payload(now: 1_800_000_000_000, cdid: identity.cdid)["header"])
    for (header, query) in [("version_code", "version_code"), ("manifest_version_code", "manifest_version_code"),
                            ("update_version_code", "update_version_code"), ("app_version", "version_name"),
                            ("app_version_minor", "version_name"), ("channel", "channel"), ("device_model", "device_type"),
                            ("device_brand", "device_brand"), ("device_manufacturer", "device_brand"),
                            ("os_version", "os_version"), ("os_api", "os_api"), ("density_dpi", "dpi"), ("rom_version", "rom_version")] {
        precondition(ProtocolJSON.text(registration[header]) == profile[query], "Registration/query mismatch: \(header)")
    }
    precondition(registration["resolution"] as? String == "1920x1080")
    let activation = PlaybackRegistration.activationRequest(identity, now: 1_800_000_000_000)
    let activationValues = Dictionary(uniqueKeysWithValues: URLComponents(url: activation.url!, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) })
    for (key, value) in profile { precondition(device[key] == value && activationValues[key] == value) }
    precondition(identity.device == device && DramaAPI.playbackDevice(identity) == device)
    for ua in [DramaAPI.mobileUserAgent, DramaAPI.videoTabV5UserAgent, DramaAPI.singleUserAgent,
               PlaybackRegistration.userAgent, activation.value(forHTTPHeaderField: "User-Agent")!] {
        precondition(ua == "com.phoenix.read/74332 (Linux; U; Android 12; zh_CN_#Hans; PGT-AN10; Build/V417IR;tt-ok/3.12.13.20)")
    }
    // Legacy Medusa must consume the supplied profile too, including non-default devices.
    let protoHex = context.evaluateScript("deviceProto({device_id:'42',device_type:'test-model',device_brand:'test-brand',os_version:'99'}).toString('hex')")!.toString()!
    let protoBytes = Data(hex: protoHex)!
    precondition(protoBytes.range(of: Data("test-model".utf8)) != nil && protoBytes.range(of: Data("test-brand".utf8)) != nil)
    precondition(protoBytes.range(of: Data("25053RT47C".utf8)) == nil)
    precondition(DramaAPI.playbackHeaders(identity, post: true)["User-Agent"] == DramaAPI.mobileUserAgent)
    let argusQuery = DramaAPI.singleQuery(identity, nowMs: 1_800_000_000_000)
    let argusBytes = Data(PlayerSign.argusMessage(query: argusQuery, body: body, timestamp: 1_800_000_000,
        deviceID: identity.deviceID, nonce: [UInt8](repeating: 0, count: 11)))
    for text in ["PGT-AN10", "12", "vivo_8662_64", "7.4.3.32"] {
        precondition(argusBytes.range(of: Data(text.utf8)) != nil, "Argus profile missing \(text)")
    }
    for text in ["25053RT47C", "7.3.5.32", "update_64"] { precondition(argusBytes.range(of: Data(text.utf8)) == nil) }
    precondition(body.starts(with: [31,139]), "Model request must be gzip")
    let tab = try DramaAPI.videoTabV5Query(identity, episodeID: "1234", single: true)
    precondition(DramaAPI.singleTabURL.hasSuffix("/video_tab/video_model/v1/"))
    for pair in [["need_all_video_definition", "true"], ["need_mp4_align", "false"],
                 ["use_os_player", "false"], ["video_id", "1234"]] {
        precondition(tab.contains(pair))
    }
    for route in [DramaAPI.MultiModelRoute.preload, .player, .legacy] {
        let payload = try DramaAPI.multiModelPayload(episodeID: "1234", route: route)
        let upload = try DramaAPI.multiModelPayload(episodeID: "1234", route: route, isAlbumEpisode: true)
        precondition(upload["mixed_video_id_map"] as? [String: [String]] == ["1001":["1234"]])
        if route == .legacy { precondition(upload["content_type"] as? Int == 1001) }
        let options = ProtocolJSON.dictionary(payload["biz_param"])
        let contentType = route == .preload ? "1004" : "1"
        precondition(payload["mixed_video_id_map"] as? [String: [String]] == [contentType:["1234"]])
        precondition(options["device_level"] as? Int == (route == .preload ? 2 : 1))
        precondition(options["video_platform"] as? Int == 1024)
        switch route {
        case .preload:
            precondition(route.url == "https://reading.snssdk.com/novel/player/multi_video_model/preload/v1")
            precondition(payload["dr_scene"] as? String == "preload" && payload.count == 3)
            precondition(options["caller_scene"] == nil && options["need_all_video_definition"] as? Bool == true)
        case .player:
            precondition(route.url.hasSuffix("/player/v1/") && payload["dr_scene"] as? String == "player")
            precondition(options["caller_scene"] as? String == "player" && payload["content_type"] == nil && payload["video_id"] == nil)
        case .legacy:
            precondition(route.url.hasSuffix("/multi_video_model/v1/") && payload["dr_scene"] == nil)
            precondition(options["caller_scene"] == nil && payload["content_type"] as? Int == 1 && payload["video_id"] as? String == "1234")
        }
    }
    let signer = ProtocolSigner(resourceDirectory: root.appendingPathComponent("Sources/Networking"))
    let (preload, preloadBody) = try await DramaAPI.multiModelRequest(episodeID: "1234", route: .preload,
        identity: identity, signer: signer, now: 1_800_000_000_000)
    precondition(preload.url.absoluteString.hasPrefix(DramaAPI.MultiModelRoute.preload.url + "?"))
    let preloadQuery = URLComponents(url: preload.url, resolvingAgainstBaseURL: false)!.queryItems!
    for (key, value) in device { precondition(preloadQuery.first { $0.name == key }?.value == value) }
    let expected = try HGCrypto.gzip(ProtocolJSON.data(DramaAPI.multiModelPayload(episodeID: "1234", route: .preload)))
    precondition(preloadBody == expected && preload.headers["Content-Encoding"] == "gzip")
    precondition(preload.headers["x-ss-stub"] == HGCrypto.md5(preloadBody).hexString.uppercased())
    precondition(preload.headers["User-Agent"] == DramaAPI.mobileUserAgent)
    precondition(preload.headers.keys.allSatisfy { $0.lowercased() != "cookie" })
    for name in ["x-khronos", "x-helios", "x-medusa"] { precondition(preload.headers[name]?.isEmpty == false) }
    for invalid in ["", "0", "1234,5678", " 1234"] {
        do {
            _ = try DramaAPI.mobileBody(episodeID: invalid, route: .preload)
            preconditionFailure("Invalid preload episode accepted")
        } catch is HGError {}
    }
    let (single, compressed) = try await DramaAPI.singleV5Request(episodeID: "1234", identity: identity,
        signer: signer, now: 1_800_000_000_000)
    precondition(single.url.absoluteString.hasPrefix(DramaAPI.singleV5URL + "?"))
    precondition(compressed.starts(with: [31, 139]) && single.headers["Content-Encoding"] == "gzip")
    precondition(single.headers["x-ss-stub"] == HGCrypto.md5(compressed).hexString.uppercased())
    let requestItems = URLComponents(url: single.url, resolvingAgainstBaseURL: false)!.queryItems!
    precondition(requestItems.first { $0.name == "_rticket" }?.value == single.headers["x-ss-req-ticket"])
    precondition(single.headers.keys.allSatisfy { $0.lowercased() != "cookie" })
    for name in ["x-argus", "x-ladon", "x-gorgon", "x-helios", "x-medusa"] {
        precondition(single.headers[name]?.isEmpty == false)
    }
    for list in ["[{}]", #"{"0":{}}"#] {
        let data = Data(#"{"code":0,"data":{"video_id":"clip","video_duration":60,"video_list":\#(list)}}"#.utf8)
        guard case .model(let model) = try DramaAPI.singlePlaybackRead(data, episodeID: "1234") else { preconditionFailure() }
        precondition(model["video_id"] as? String == "clip" && model["video_duration"] as? Int == 60)
    }
    precondition(DramaAPI.singleVideoModel(Data(#"{"code":0,"data":{"video_list":[{}],"video_model":"{"}}"#.utf8)) == nil)
    precondition(DramaAPI.singleVideoModel(Data(#"{"code":0,"data":{"video_list":"[]","video_model":null}}"#.utf8)) == nil)
    let nestedSingle = Data(#"{"code":0,"data":{"video_list":[{}],"video_model":{"video_id":"nested"}}}"#.utf8)
    precondition(DramaAPI.singleVideoModel(nestedSingle)?["video_id"] as? String == "nested")
    let signed = try await signer.signedPlaybackV5(baseURL: "https://example.test/model", query: device.keys.sorted().map { [$0, device[$0]!] }, body: body, device: device, now: 1_800_000_000_000)
    let values = URLComponents(url: signed.url, resolvingAgainstBaseURL: false)!.queryItems!
    precondition(values.first { $0.name == "device_id" }?.value == identity.deviceID)
    precondition(values.first { $0.name == "iid" }?.value == identity.installID)
    precondition(values.first { $0.name == "ts" } == nil)
    precondition(signed.headers["x-khronos"] == "1800000000" && signed.headers["x-medusa"] != nil && signed.headers["x-helios"] != nil)
    precondition(signed.headers["x-ss-stub"] == HGCrypto.md5(body).hexString.uppercased())
    precondition(signed.headers["Cookie"] == nil && signed.headers["x-argus"] == nil && signed.headers["x-ladon"] == nil)
    let tabSigned = try await signer.signedPlaybackGetV5(baseURL: "https://example.test/tab",
        query: try DramaAPI.videoTabV5Query(identity, episodeID: "1234"), device: device,
        now: 1_800_000_000_000)
    let tabValues = URLComponents(url: tabSigned.url, resolvingAgainstBaseURL: false)!.queryItems!
    precondition(tabValues.first { $0.name == "video_id" }?.value == "1234")
    precondition(tabValues.first { $0.name == "aid" }?.value == "8662" && tabValues.first { $0.name == "version_name" }?.value == "7.4.3.32")
    precondition(tabValues.first { $0.name == "device_level" }?.value == "1" && tabValues.first { $0.name == "from_video_id" }?.value == "")
    precondition(tabValues.first { $0.name == "ts" } == nil)
    precondition(tabSigned.headers["x-khronos"] == "1800000000" && tabSigned.headers["x-medusa"] != nil && tabSigned.headers["x-helios"] != nil)
    precondition(tabSigned.headers["x-ss-stub"] == nil, "Bodyless GET must not carry x-ss-stub")
    precondition(tabSigned.headers["Cookie"] == nil && tabSigned.headers["x-argus"] == nil && tabSigned.headers["x-ladon"] == nil)
    // 2026-11-24 (hongguo-android c0821c6): the official 28-item device context must be in the signed query.
    for name in ["resolution", "dpi", "os_api", "rom_version", "host_abi", "dragon_device_type", "compliance_status",
                 "player_so_load", "is_android_pad_screen", "manifest_version_code", "device_brand", "os", "ssmix", "ac"] {
        precondition(tabValues.contains { $0.name == name }, "Missing device context field \(name)")
    }
    precondition(tabValues.first { $0.name == "resolution" }?.value == "1920*1080" && tabValues.first { $0.name == "device_brand" }?.value == "HONOR")
    precondition(tabValues.first { $0.name == "klink_egdi" } == nil, "No klink_egdi must be written when registration did not send one")
    let activated = RegisteredIdentity(deviceID: identity.deviceID, installID: identity.installID, cdid: identity.cdid,
                                       appDeviceCookie: identity.appDeviceCookie, egdi: "opaque-token")
    precondition(activated.device == DramaAPI.deviceQuery(activated))
    let activatedQuery = try DramaAPI.videoTabV5Query(activated, episodeID: "1234")
    precondition(activatedQuery.first { $0[0] == "klink_egdi" }?[1] == "opaque-token", "klink_egdi must ride the signed query when present")
    // Compare like with like: tabValues is read back from the signed URL and carries the signer's _rticket.
    let plainQuery = try DramaAPI.videoTabV5Query(identity, episodeID: "1234")
    precondition(plainQuery.count == 38 && activatedQuery.count == 39, "29 device fields + 9 tab fields (+ klink_egdi)")
    precondition(Set(activatedQuery.map { $0[0] }) == Set(plainQuery.map { $0[0] }).union(["klink_egdi"]))
    // The medusa envelope's device profile carries device_brand so the signer can fill the 38-field deviceInfo.
    precondition(device["device_brand"] == "HONOR" && device["channel"] == "vivo_8662_64")
    precondition(PlaybackRegistration.responseEgdi(["klink_egdi": " abc "]) == "abc")
    precondition(PlaybackRegistration.responseEgdi(["data": ["klink_egdi": "nested"]]) == "nested")
    precondition(PlaybackRegistration.responseEgdi(["klink_egdi": "", "data": ["klink_egdi": "later"]]) == "later")
    precondition(PlaybackRegistration.responseEgdi(["device_id": 1]).isEmpty && PlaybackRegistration.responseEgdi(["klink_egdi": 42]).isEmpty)
    let model: [String: Any] = ["video_list":[["main_url":"https://example.test/video", "codec_type":"h264"]]]
    for entries: [String: Any] in [["1234":["video_model":model]], ["1004":["1234":["video_model":model]]],
                                   ["1":["1234":["video_model":model]]]] {
        let bytes = try ProtocolJSON.data(["code":0,"data":entries])
        let exact = try DramaAPI.mobileVideoModel(bytes, episodeID: "1234")
        let unrelated = try DramaAPI.mobileVideoModel(bytes, episodeID: "5678")
        precondition(exact != nil && unrelated == nil)
    }
    let modelText = String(decoding: try ProtocolJSON.data(model), as: UTF8.self)
    try checkPreloadModels(model: model, modelText: modelText)
    for payload: [String: Any] in [
        ["video_model_data":["1234":["video_model":modelText]], "video_model":["video_id":"5678"]],
        ["video_id":"1234", "video_model":modelText],
        ["video_id":"clip", "video_list":["0":["codec_type":"h264"]]]
    ] {
        let result = try DramaAPI.singleTabVideoModel(ProtocolJSON.data(["Code":0,"data":payload]), episodeID: "1234")
        precondition(result?["video_list"] != nil)
    }
    for payload: [String: Any] in [
        ["video_model_data":["5678":["video_model":model]], "video_model":model],
        ["video_model_data":["1234":["vid":"5678","video_model":model]]],
        ["video_model":["video_id":5678,"video_list":[[:]]]],
        ["episode_id":"5678", "video_model":model],
        ["video_model":"{", "video_list":[[:]]],
        ["video_list":[]], ["code":123, "video_model":model]
    ] {
        let result = try DramaAPI.singleTabVideoModel(ProtocolJSON.data(["code":0,"data":payload]), episodeID: "1234")
        precondition(result == nil)
    }
    for response: [String: Any] in [
        ["code":101144], ["code":0,"data":["has_permission":false, "video_model":model]],
        ["code":0,"data":["video_model_data":["1234":["can_play":0,"video_model":model]]]]
    ] {
        do {
            _ = try DramaAPI.singleTabVideoModel(ProtocolJSON.data(response), episodeID: "1234")
            preconditionFailure("Single-episode refusal accepted")
        } catch is DramaAPI.PlaybackRefusal { }
    }
    let conflicting = try ProtocolJSON.data(["code":0,"data":["1":["1234":["vid":"5678","video_model":model]],
                                                              "1004":["1234":["video_model":model]]]])
    let mismatched = try DramaAPI.mobileVideoModel(conflicting, episodeID: "1234")
    precondition(mismatched == nil)
    do { _ = try DramaAPI.mobileVideoModel(Data(#"{"code":101144}"#.utf8), episodeID: "1234"); preconditionFailure("Business refusal accepted") }
    catch is DramaAPI.PlaybackRefusal { }
    do { _ = try DramaAPI.mobileVideoModel(Data(repeating: 0, count: 2 * 1024 * 1024 + 1), episodeID: "1234"); preconditionFailure("Oversized model accepted") }
    catch is HGError { }
    print("PASS mobile v5: 32 independent digest vectors, 4 carriers, exact gzip/identity binding, both model maps, refusal and size limits; bodyless video_tab GET carries only khronos/helios/medusa with the 7.4.3.32 tab query, the full official device context and klink_egdi when registered")
}

private final class BatchTabFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.absoluteString.hasPrefix(DramaAPI.videoTabV5URL + "?"),
              request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              request.value(forHTTPHeaderField: "Cookie") == nil,
              request.value(forHTTPHeaderField: "Authorization") == nil,
              request.value(forHTTPHeaderField: "Content-Type") == nil,
              request.value(forHTTPHeaderField: "Content-Encoding") == nil,
              let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "video_id" })?.value else { fatalError("Unexpected batch request") }
        let body: String
        switch id {
        case "1234":
            body = #"{"code":0,"data":{"video_model_data":{"1234":{"video_model":{"video_list":[{}]}}}}}"#
        case "1235":
            body = #"{"code":0,"data":{"video_model_data":{"1235":{"can_play":false,"video_model":{"video_list":[{}]}}}}}"#
        case "1236":
            body = #"{"code":0,"data":{"video_model_data":{"1236":{"vid":"1237","video_model":{"video_list":[{}]}}}}}"#
        default: fatalError("Unexpected batch episode")
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func checkBatchVideoTab(resources: URL) async throws {
    let identity = RegisteredIdentity(deviceID: "1111111111111111111", installID: "2222222222222222222",
        cdid: UUID().uuidString.lowercased(), appDeviceCookie: "never-forward", egdi: "unused")
    let builder = UpstreamVideoTab(resourceDirectory: resources)
    let request = try await builder.request(episodeID: "1234", identity: identity)
    let address = request.url.absoluteString
    let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)!.queryItems!
    precondition(query.first { $0.name == "need_all_video_definition" }?.value == "1")
    precondition(!address.contains("never-forward") && !address.contains("unused"))
    func reject(_ url: String, extraHeaders: [String: String] = [:]) {
        do {
            _ = try UpstreamVideoTab.validate(url, headers: request.headers.merging(extraHeaders) { $1 },
                                              episodeID: "1234", identity: identity)
            fatalError("Unsafe batch request accepted")
        } catch {}
    }
    reject(address.replacingOccurrences(of: DramaAPI.videoTabV5URL, with: DramaAPI.singleTabURL))
    reject(address.replacingOccurrences(of: "https://", with: "http://"))
    reject(address.replacingOccurrences(of: ".fqnovel.com/", with: ".fqnovel.com.example/"))
    reject(address.replacingOccurrences(of: "video_id=1234", with: "video_id=1235"))
    reject(address.replacingOccurrences(of: identity.installID, with: "3333333333333333333"))
    reject(address + "&video_id=1234")
    reject(address + "#extra")
    reject(address, extraHeaders: ["Cookie": "forbidden"])
    reject(address, extraHeaders: ["User-Agent": "a\r\nb"])

    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [BatchTabFixture.self]
    let api = DramaAPI(resourceDirectory: resources, configuration: config)
    guard case .model = try await api.readBatchTabV5(episodeID: "1234", identity: identity) else {
        fatalError("Batch model missing")
    }
    do {
        _ = try await api.readBatchTabV5(episodeID: "1235", identity: identity)
        fatalError("Batch reader ignored nested refusal")
    } catch is DramaAPI.PlaybackRefusal {}
    guard case .invalid = try await api.readBatchTabV5(episodeID: "1236", identity: identity) else {
        fatalError("Batch reader accepted an unrelated episode")
    }
    var count = 0
    do {
        _ = try await DramaAPI.responseData(for: URLRequest(url: request.url), playback: true, retryTransientGET: false) { _ in
            count += 1
            throw URLError(.networkConnectionLost)
        }
        fatalError("Unexpected successful batch response")
    } catch let error as URLError { precondition(error.code == .networkConnectionLost && count == 1) }
    print("PASS batch video_tab: local JS request, destination, session binding, nested refusal and one GET")
}

private func checkPreloadModels(model: [String: Any], modelText: String) throws {
    func read(_ payload: [String: Any]) throws -> [String: Any]? {
        let bytes = try ProtocolJSON.data(["code":0, "data":payload])
        return try DramaAPI.mobileVideoModel(bytes, episodeID: "1234", route: .preload)
    }
    let row = ["video_model":modelText]
    for route in [DramaAPI.MultiModelRoute.preload, .player] {
        func upload(_ payload: [String: Any]) throws -> [String: Any]? {
            let bytes = try ProtocolJSON.data(["code": 0, "data": payload])
            return try DramaAPI.mobileVideoModel(bytes, episodeID: "1234", route: route, isAlbumEpisode: true)
        }
        let valid = try upload(["1001": ["1234": row]])
        let wrongType = try upload(["1004": ["1234": row]])
        let wrongID = try upload(["1001": ["5678": row], "video_model_data": ["1234": row]])
        let wrongChild = try upload(["1001": ["1234": ["episode_id": "5678", "video_model": model]]])
        let wrongSeries = try upload(["1001": ["1234": ["series_id_str": "5678", "video_model": model]]])
        let wrongIndex = try upload(["1004": [:], "video_model_data": ["1234": row]])
        let singleData = try ProtocolJSON.data(["code": 0, "data": ["video_model": model, "content_type": 1001]])
        let single = try DramaAPI.albumVideoModel(singleData, episodeID: "1234", single: true)
        let missingIndex = try DramaAPI.albumVideoModel(singleData, episodeID: "1234")
        precondition(valid?["video_list"] != nil && wrongType == nil && wrongID == nil && wrongChild == nil)
        precondition(wrongSeries == nil && wrongIndex == nil && single?["video_list"] != nil && missingIndex == nil)
        do {
            _ = try upload(["1001": ["1234": ["is_private": true, "video_model": model]]])
            preconditionFailure("Private album upload accepted")
        } catch is DramaAPI.PlaybackRefusal {}
        do {
            _ = try upload(["1001": ["1234": ["can_play": false, "video_model": model]]])
            preconditionFailure("Restricted album upload accepted")
        } catch is DramaAPI.PlaybackRefusal {}
    }
    for payload: [String: Any] in [
        ["1004":["1234":row], "1":["1234":["episode_id":"5678"]]],
        ["video_model_data":["1234":["video_model":model]]],
        ["1234":row]
    ] {
        let result = try read(payload)
        precondition(result?["video_list"] != nil)
    }
    for payload: [String: Any] in [
        ["1004":["5678":row], "video_model_data":["1234":row], "1234":row],
        ["video_model_data":["5678":row], "1234":row],
        ["1":["1234":row]],
        ["1004":["1234":["episode_id":"5678", "video_model":model]]],
        ["video_model_data":["1234":["video_model":["video_id":5678, "video_list":[[:]]]]]]
    ] {
        let result = try read(payload)
        precondition(result == nil, "Preload accepted a mismatched episode")
    }
    for payload: [String: Any] in [
        ["1004":["1234":["can_play":false, "video_model":model]], "1234":row],
        ["video_model_data":["has_permission":false], "1234":row],
        ["video_model_data":["1234":["video_model":["code":101144]]]]
    ] {
        do {
            _ = try read(payload)
            preconditionFailure("Nested preload refusal accepted")
        } catch is DramaAPI.PlaybackRefusal {}
    }
}

private func checkPlaybackHTTPResponses() async throws {
    let url = URL(string: "https://example.test/episodes/2?quality=hd")!
    var request = URLRequest(url: url, timeoutInterval: 1)
    request.httpShouldHandleCookies = false
    request.setValue("episode-2", forHTTPHeaderField: "X-Request-ID")
    let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:])!
    let payload = Data("second episode".utf8)

    for code in [URLError.Code.cannotConnectToHost, .networkConnectionLost] {
        var calls = 0
        let recovered = try await DramaAPI.responseData(for: request, playback: true) { attempt in
            calls += 1
            precondition(attempt.url == request.url && attempt.httpMethod == "GET" && attempt.httpBody == nil)
            precondition(attempt.allHTTPHeaderFields == request.allHTTPHeaderFields && !attempt.httpShouldHandleCookies)
            if calls == 1 { throw URLError(code) }
            precondition(attempt.timeoutInterval > 0 && attempt.timeoutInterval <= request.timeoutInterval)
            return (payload, ok)
        }
        precondition(recovered == payload && calls == 2)
    }

    func expectTransportFailure(_ attempt: URLRequest, playback: Bool, code: URLError.Code,
                                expectedCalls: Int, delay: UInt64 = 0, retryDeadline: TimeInterval? = nil,
                                expectedCode: URLError.Code? = nil) async throws {
        var calls = 0
        do {
            _ = try await DramaAPI.$playbackDeadline.withValue(retryDeadline) {
                try await DramaAPI.responseData(for: attempt, playback: playback) { _ in
                    calls += 1
                    if delay > 0 { try await Task.sleep(nanoseconds: delay) }
                    throw URLError(code)
                }
            }
            preconditionFailure("Transport failure accepted")
        } catch is CancellationError { precondition(code == .cancelled && calls == expectedCalls) }
        catch let error as URLError { precondition(error.code == (expectedCode ?? code) && calls == expectedCalls) }
    }
    try await expectTransportFailure(request, playback: true, code: .cannotConnectToHost, expectedCalls: 2)
    try await expectTransportFailure(request, playback: true, code: .cannotDecodeRawData, expectedCalls: 1)
    try await expectTransportFailure(request, playback: true, code: .cancelled, expectedCalls: 1)
    try await expectTransportFailure(request, playback: true, code: .timedOut, expectedCalls: 1)
    try await expectTransportFailure(request, playback: false, code: .networkConnectionLost, expectedCalls: 1)
    var post = request
    post.httpMethod = "POST"
    post.httpBody = payload
    try await expectTransportFailure(post, playback: true, code: .networkConnectionLost, expectedCalls: 1)
    var expiring = request
    expiring.timeoutInterval = 0.001
    try await expectTransportFailure(expiring, playback: true, code: .cannotConnectToHost,
                                     expectedCalls: 1, delay: 10_000_000, expectedCode: .timedOut)
    // The episode lookup can run out of time while the individual GET still has most of its second left.
    try await expectTransportFailure(request, playback: true, code: .cannotConnectToHost, expectedCalls: 1,
                                     delay: 10_000_000, retryDeadline: ProcessInfo.processInfo.systemUptime + 0.001,
                                     expectedCode: .timedOut)

    for initial in [request, post] {
        _ = try await DramaAPI.withPlaybackBudget(0.25) {
            try await DramaAPI.responseData(for: initial, playback: true) { attempt in
                precondition(attempt.timeoutInterval > 0 && attempt.timeoutInterval <= 0.25)
                return (payload, ok)
            }
        }
        try await expectTransportFailure(initial, playback: true, code: .timedOut, expectedCalls: 0,
                                         retryDeadline: ProcessInfo.processInfo.systemUptime - 1)
    }
    // The request can stay active longer than its timeout interval when data arrives in small chunks.
    do {
        try await DramaAPI.withPlaybackBudget(0.03) {
            do { try await Task.sleep(for: .seconds(2)) }
            catch { precondition(Task.isCancelled); throw error }
            preconditionFailure("The active request outlived the episode deadline")
        } as Void
        preconditionFailure("A late response was accepted")
    } catch let error as URLError { precondition(error.code == .timedOut) }

    let cancelled = Task {
        var calls = 0
        do {
            _ = try await DramaAPI.responseData(for: request, playback: true) { _ in
                calls += 1
                withUnsafeCurrentTask { $0?.cancel() }
                throw URLError(.networkConnectionLost)
            }
            preconditionFailure("Cancelled GET continued")
        } catch is CancellationError { precondition(calls == 1) }
    }
    try await cancelled.value

    for (status, headers) in [(200, ["Retry-After": "5"]), (503, ["Retry-After": "5"]),
                              (502, ["Retry-After": "5"]), (401, [:]), (403, [:]), (429, [:])] {
        let reply = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        var calls = 0
        do {
            _ = try await DramaAPI.responseData(for: request, playback: true) { _ in calls += 1; return (payload, reply) }
            preconditionFailure("Server backoff or refusal accepted")
        } catch is DramaAPI.PlaybackRefusal { precondition(calls == 1) }
    }
    let gzip = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                               headerFields: ["Content-Length": "0", "Content-Encoding": "gzip"])!
    let empty = try await DramaAPI.responseData(for: request, playback: true) { _ in (Data(), gzip) }
    precondition(empty.isEmpty)
    print("PASS playback HTTP: bounded same-request GET retry, cancellation, timeout, gzip, server backoff and POST protection")
}
