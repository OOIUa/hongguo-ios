// SPDX-License-Identifier: GPL-3.0-only
// Offline regression checks for parsing, timed display, visual settings and buffering.
import Foundation
import zlib

private func makeTestZip(_ entries: [(String, Data, Bool)]) -> Data {
    var local = Data()
    var central = Data()
    func append16(_ data: inout Data, _ value: UInt16) {
        var v = value.littleEndian
        data.append(Data(bytes: &v, count: 2))
    }
    func append32(_ data: inout Data, _ value: UInt32) {
        var v = value.littleEndian
        data.append(Data(bytes: &v, count: 4))
    }
    func deflateRaw(_ input: Data) -> Data {
        var stream = z_stream()
        precondition(deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                                   ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
        defer { deflateEnd(&stream) }
        var out = Data(count: max(64, input.count + 64))
        let status: Int32 = input.withUnsafeBytes { inBuf in
            out.withUnsafeMutableBytes { outBuf in
                stream.next_in = UnsafeMutablePointer(mutating: inBuf.baseAddress!.assumingMemoryBound(to: Bytef.self))
                stream.avail_in = uInt(input.count)
                stream.next_out = outBuf.baseAddress!.assumingMemoryBound(to: Bytef.self)
                stream.avail_out = uInt(outBuf.count)
                return zlib.deflate(&stream, Z_FINISH)
            }
        }
        precondition(status == Z_STREAM_END)
        out.count = Int(stream.total_out)
        return out
    }
    for (name, content, compress) in entries {
        let nameData = Data(name.utf8)
        let crc: UInt32 = content.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress, !content.isEmpty else { return 0 }
            return UInt32(zlib.crc32(0, base, uInt(content.count)))
        }
        let payload = compress ? deflateRaw(content) : content
        let method: UInt16 = compress ? 8 : 0
        let offset = UInt32(local.count)
        append32(&local, 0x04034B50); append16(&local, 20); append16(&local, 0); append16(&local, method)
        append16(&local, 0); append16(&local, 0); append32(&local, crc)
        append32(&local, UInt32(payload.count)); append32(&local, UInt32(content.count))
        append16(&local, UInt16(nameData.count)); append16(&local, 0)
        local.append(nameData); local.append(payload)

        append32(&central, 0x02014B50); append16(&central, 20); append16(&central, 20); append16(&central, 0)
        append16(&central, method); append16(&central, 0); append16(&central, 0); append32(&central, crc)
        append32(&central, UInt32(payload.count)); append32(&central, UInt32(content.count))
        append16(&central, UInt16(nameData.count)); append16(&central, 0); append16(&central, 0)
        append16(&central, 0); append16(&central, 0); append32(&central, 0); append32(&central, offset)
        central.append(nameData)
    }
    let cdOffset = UInt32(local.count)
    var archive = local
    archive.append(central)
    append32(&archive, 0x06054B50); append16(&archive, 0); append16(&archive, 0)
    append16(&archive, UInt16(entries.count)); append16(&archive, UInt16(entries.count))
    append32(&archive, UInt32(central.count)); append32(&archive, cdOffset); append16(&archive, 0)
    return archive
}

func checkDanmakuLogic(signer: ProtocolSigner) async throws {
    // Emoji expansion: known codes, unknown codes kept, stickers dropped, plain text untouched.
    precondition(DanmakuEmoji.display("哈哈[大笑]") == "哈哈😄")
    precondition(DanmakuEmoji.display("[doge][666]") == "🐶🙌")
    precondition(DanmakuEmoji.display("[吐][赶稿中][码住][求关注]") == "🤮✍️📌🙏")
    precondition(DanmakuEmoji.display("[没见过的]") == "[没见过的]", "Unknown codes stay literal")
    precondition(DanmakuEmoji.display("前面\u{FFFC}贴纸") == "前面贴纸", "U+FFFC placeholders are dropped")
    precondition(DanmakuEmoji.display("普通文本不改") == "普通文本不改")
    precondition(DanmakuEmoji.display("[OPEN") == "[OPEN", "Unclosed bracket stays")
    precondition(DanmakuEmoji.display("[大笑") == "[大笑", "Missing close stays")
    // Case-insensitive lookup.
    precondition(DanmakuEmoji.display("[DOGE]") == "🐶")
    precondition(DanmakuEmoji.display("[飞吻][敬礼][求爆更][KISS][打call]") == "😘🫡🙏😘🙌")
    // Emoji cluster ranges: composite sequences stay one cluster for the stroke pass.
    let composite = DanmakuEmoji.display("[爱心]")
    let ranges = DanmakuEmoji.emojiRanges(in: composite)
    precondition(ranges.count == 1, "❤️ plus VS16 is one cluster")

    // Tokenization & official CDN pack extraction + disk cache reuse + alias resolution.
    let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
    let samplePlist = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><array><dict><key>cover_pic</key><string>cover</string><key>emoticons</key><array>
      <dict><key>desc</key><string>微笑</string><key>image</key><string>weixiao</string></dict>
      <dict><key>desc</key><string>爱慕</string><key>image</key><string>aimu</string></dict>
      <dict><key>desc</key><string>看</string><key>image</key><string>kan</string></dict>
      <dict><key>desc</key><string>玫瑰</string><key>image</key><string>meigui</string></dict>
      <dict><key>desc</key><string>bad</string><key>image</key><string>../escape</string></dict>
    </array></dict></array></plist>
    """.utf8)
    let zipData = makeTestZip([
        ("emoticon.plist", samplePlist, true),
        ("__MACOSX/._emoticon.plist", Data([0x01, 0x02]), false),
        ("Emoticons.bundle/weixiao@2x.png", pngHeader, false),
        ("Emoticons.bundle/aimu@2x.png", pngHeader, true),
        ("Emoticons.bundle/kan@2x.png", pngHeader, true),
        ("Emoticons.bundle/meigui@2x.png", pngHeader, false),
    ])
    let tempCache = FileManager.default.temporaryDirectory.appendingPathComponent("DanmakuEmojiPackTest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempCache) }
    final class Counter: @unchecked Sendable { var fetches = 0; var updates = 0 }
    let counter = Counter()
    let pack = DanmakuEmojiPack(cacheDirectory: tempCache, fetcher: { _ in
        counter.fetches += 1
        return zipData
    }, postUpdate: {
        counter.updates += 1
    })
    let firstReady = await pack.prepare()
    precondition(firstReady, "Synthetic CDN pack must unpack cleanly")
    precondition(counter.fetches == 1 && counter.updates == 1 && pack.entryCount == 4)
    precondition(pack.imageName(for: "微笑") == "weixiao", "First plist entry must not be skipped")
    precondition(pack.imageName(for: "爱慕") == "aimu")
    precondition(pack.imageName(for: "狗头") == "kan" && pack.imageName(for: "doge") == "kan", "Aliases resolve to canonical archive image")
    precondition(pack.imageName(for: "送花") == "meigui")
    precondition(pack.imageName(for: "bad") == nil, "Unsafe image keys must be rejected")
    precondition(pack.pngData(for: "aimu") == pngHeader)

    let tokenized = DanmakuEmoji.tokenize("好[爱慕]\u{FFFC}[DOGE][没看够][未知]") { pack.imageName(for: $0) }
    precondition(tokenized == [
        .text("好"),
        .image(imageName: "aimu", code: "爱慕"),
        .image(imageName: "kan", code: "DOGE"),
        .text("🥺[未知]"),
    ], "Tokens must combine CDN images, Unicode fallbacks, sticker stripping and verbatim unknowns")

    // Second pack instance reuses the extracted cache on disk without hitting the network.
    let cachedPack = DanmakuEmojiPack(cacheDirectory: tempCache, fetcher: { _ in
        counter.fetches += 1
        throw URLError(.notConnectedToInternet)
    }, postUpdate: {})
    let cachedReady = await cachedPack.prepare()
    precondition(cachedReady && counter.fetches == 1 && cachedPack.imageName(for: "微笑") == "weixiao")

    // Network failure degrades cleanly to Unicode fallback.
    let failCache = FileManager.default.temporaryDirectory.appendingPathComponent("DanmakuEmojiFail-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: failCache) }
    let offlinePack = DanmakuEmojiPack(cacheDirectory: failCache, fetcher: { _ in throw URLError(.notConnectedToInternet) }, postUpdate: {})
    let offlineReady = await offlinePack.prepare()
    precondition(!offlineReady && !offlinePack.isReady && offlinePack.imageName(for: "爱慕") == nil)

    // Dedupe keeps the last of duplicate ids, sorts by offset.
    let duplicated = [
        Danmaku(id: "a", offsetMs: 3000, text: "first", diggCount: 0),
        Danmaku(id: "a", offsetMs: 3000, text: "second", diggCount: 1),
        Danmaku(id: "b", offsetMs: 1000, text: "early", diggCount: 0),
        Danmaku(id: "", offsetMs: 2000, text: "anon", diggCount: 0),
        Danmaku(id: "", offsetMs: 2000, text: "anon", diggCount: 0),
    ]
    let deduped = DanmakuRepository.dedupe(duplicated)
    precondition(deduped.count == 3, "Duplicate ids and anonymous rows collapse")
    precondition(deduped.first?.text == "early", "Sorted by offset")
    precondition(deduped.last?.text == "second", "Last write wins for a repeated id")

    // Risk-control cooldown: server JSON inside the message carries ban seconds (top-level keys).
    let cooldown = DanmakuRepository.cooldownSeconds("{\"min_ban_time\":7,\"max_ban_time\":30}")
    precondition(cooldown == 7, "min_ban_time wins when positive")
    precondition(DanmakuRepository.cooldownSeconds("plain text refusal") == 0, "Non-JSON message means no cooldown")
    precondition(DanmakuRepository.cooldownSeconds("{\"min_ban_time\":0,\"max_ban_time\":9}") == 9, "max used when min is zero")

    // Loader backoff ladder.
    precondition(DanmakuLoader.backoffSeconds(1) == 1)
    precondition(DanmakuLoader.backoffSeconds(2) == 4)
    precondition(DanmakuLoader.backoffSeconds(10) == 15)
    precondition(DanmakuRepository.randomInstallID().count == 16 && DanmakuRepository.randomInstallID().hasPrefix("1"))

    // Settings normalization clamps arbitrary integers from older stores.
    let clamped = DanmakuSettings(enabled: false, coverage: 99, font: -3, opacity: 80, effect: 7, speed: 2).normalized()
    precondition(clamped.coverage == DanmakuPrefs.coverageLabels.count - 1 && clamped.font == 0)
    precondition(clamped.opacity == 75, "80 snaps to the 75 step")
    precondition(clamped.effect == DanmakuPrefs.effectLabels.count - 1 && clamped.speed == 2)
    precondition(DanmakuPrefs.coveragePermille(DanmakuPrefs.coverageDefault) == 200, "1/4 stores as 200 permille")
    precondition(DanmakuPrefs.coverageFromPermille(133) == 0, "133 permille snaps back to 1/6")

    precondition(DanmakuBadge.label(19) == nil)
    let badges = [20: "20+", 99: "90+", 100: "100+", 456: "400+", 999: "900+",
                  1000: "1.0K", 3485: "3.5K", 10_000: "1.0W", 12_333: "1.2W"]
    for (count, label) in badges { precondition(DanmakuBadge.label(count) == label) }

    func row(_ offset: Any?, digg: Any? = nil) -> [String: Any] {
        var expand: [String: Any] = [:]
        expand["offset_time"] = offset
        var comment: [String: Any] = ["common": ["content": ["text": "开场"]], "expand": expand]
        if let digg { comment["stat"] = ["digg_count": digg] }
        return ["comment": comment]
    }
    precondition(DanmakuRepository.decodeComment(row(0))?.offsetMs == 0)
    precondition(DanmakuRepository.decodeComment(row("0"))?.offsetMs == 0)
    precondition(DanmakuRepository.decodeComment(row(1200, digg: 456))?.diggCount == 456, "Integer stat.digg_count must be parsed directly")
    precondition(DanmakuRepository.decodeComment(row(1200, digg: ["value": 120]))?.diggCount == 120, "Nested stat.digg_count.value fallback stays supported")
    for invalid: Any? in [nil, "no time", -1, false, NSNull()] {
        precondition(DanmakuRepository.decodeComment(row(invalid)) == nil)
    }

    // Repository protocol: full App headers, host rotation on empty reply, and one-time identity picking.
    @Sendable func windowPayload(start: Int64, next: Int64, count: Int, digg: Int = 45) -> Data {
        let items = (0..<count).map { i in
            #"{"comment":{"comment_id":"c\#(i)","common":{"content":{"text":"弹幕\#(i)"}},"expand":{"offset_time":\#(start + Int64(i) * 100)},"stat":{"digg_count":\#(digg)}}}"#
        }.joined(separator: ",")
        return Data(#"{"code":0,"data":{"data_list":[\#(items)],"common_list_info":{"cursor":"","has_more":false},"extra":{"next_query_danmaku_list_time":\#(next)}}}"#.utf8)
    }
    final class Recorder: @unchecked Sendable {
        var requests: [URLRequest] = []
        var candidateIndex = 0
    }
    @Sendable func testIdentity(_ iid: String) -> [String: String] {
        var d = DanmakuRepository.freshAnonymousDevice()
        d["iid"] = iid; d["device_id"] = "1000000000000099"
        return d
    }

    // 1. Headers & empty reply host rotation.
    let rotRecorder = Recorder()
    let rotRepo = DanmakuRepository(signer: signer, device: testIdentity("1000000000000001"), transport: { request in
        rotRecorder.requests.append(request)
        if rotRecorder.requests.count == 1 { return Data() }
        return windowPayload(start: 0, next: 30_000, count: 1, digg: 320)
    }, clock: { 0 }, nowMs: { 1_792_016_000_000 }, sleeper: { _ in })
    let rotWindow = try await rotRepo.window(seriesID: "123", vid: "999", durationMs: 120_000, startMs: 0)
    precondition(rotWindow.comments.count == 1 && rotWindow.comments[0].diggCount == 320)
    precondition(rotRecorder.requests.count == 2 && rotRecorder.requests[0].url?.host != rotRecorder.requests[1].url?.host)
    let req0 = rotRecorder.requests[0]
    precondition(req0.value(forHTTPHeaderField: "User-Agent") == DanmakuRepository.videoUserAgent)
    precondition(req0.value(forHTTPHeaderField: "x-tt-request-tag") == "t=0;n=0")
    precondition(req0.value(forHTTPHeaderField: "passport-sdk-version") == "50561")
    precondition(req0.value(forHTTPHeaderField: "sdk-version") == "2")
    precondition(req0.value(forHTTPHeaderField: "x-vc-bdturing-sdk-version") == "3.7.2.cn")
    precondition(req0.value(forHTTPHeaderField: "comment-source") == "601" && req0.value(forHTTPHeaderField: "server-channel") == "1000")
    precondition(URLComponents(url: req0.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "ts" } == true)

    // 2. Identity picking adopts richer candidate once and reuses it on later windows.
    let pickRecorder = Recorder()
    let pickRepo = DanmakuRepository(signer: signer, device: testIdentity("1000000000000001"), identityCandidates: {
        pickRecorder.candidateIndex += 1
        return testIdentity("200000000000000\(pickRecorder.candidateIndex)")
    }, transport: { request in
        pickRecorder.requests.append(request)
        let iid = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "iid" }?.value ?? ""
        let count = iid == "2000000000000001" ? 8 : 2
        return windowPayload(start: 0, next: 30_000, count: count)
    }, clock: { 0 }, nowMs: { 1_792_016_000_000 }, sleeper: { _ in })
    let picked = try await pickRepo.window(seriesID: "123", vid: "999", durationMs: 120_000, startMs: 0)
    precondition(picked.comments.count == 8 && pickRecorder.requests.count == 2)
    _ = try await pickRepo.window(seriesID: "123", vid: "999", durationMs: 120_000, startMs: 30_000)
    let laterIID = URLComponents(url: pickRecorder.requests.last!.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "iid" }?.value
    precondition(pickRecorder.requests.count == 3 && laterIID == "2000000000000001", "Winning identity must be reused without comparing again")

    // 3. Dense window (>=20) skips identity comparison entirely.
    let denseRecorder = Recorder()
    let denseRepo = DanmakuRepository(signer: signer, device: testIdentity("1000000000000001"), identityCandidates: {
        testIdentity("2000000000000002")
    }, transport: { request in
        denseRecorder.requests.append(request)
        return windowPayload(start: 0, next: 30_000, count: 25)
    }, clock: { 0 }, nowMs: { 1_792_016_000_000 }, sleeper: { _ in })
    let denseWindow = try await denseRepo.window(seriesID: "123", vid: "999", durationMs: 120_000, startMs: 0)
    precondition(denseWindow.comments.count == 25 && denseRecorder.requests.count == 1)
    await checkDanmakuWindows(signer: signer)
    var buffer = DanmakuBuffer()
    let opening = Danmaku(id: "zero", offsetMs: 0, text: "开场", diggCount: 0)
    let later = Danmaku(id: "later", offsetMs: 500, text: "稍后", diggCount: 100)
    let first = buffer.read(fromMs: 0, toMs: 300, lateFromMs: 0, previousCount: 0)
    precondition(first.comments.isEmpty)
    buffer.append([later, opening])
    let arrived = buffer.read(fromMs: 300, toMs: 500, lateFromMs: 0, previousCount: first.count)
    precondition(arrived.comments.map(\.source) == [opening], "a delayed 0ms comment enters once at its current position")
    buffer.append([opening])
    let next = buffer.read(fromMs: 500, toMs: 600, lateFromMs: 0, previousCount: arrived.count)
    precondition(next.comments.map(\.source) == [later] && next.count == 2, "half-open frames include the exact lower bound")
    buffer.append([Danmaku(id: "old", offsetMs: 100, text: "已过期", diggCount: 0)])
    let expired = buffer.read(fromMs: 10_100, toMs: 10_200, lateFromMs: 1200, previousCount: next.count)
    precondition(expired.comments.isEmpty)
    precondition(buffer.read(fromMs: 600, toMs: 700, lateFromMs: 0, previousCount: expired.count).comments.isEmpty)
    checkDanmakuMerging()

    // A comment posted at 10 seconds enters at the right edge, then reaches the midpoint.
    precondition(DanmakuLayout.left(width: 390, positionMs: 10_000, anchorMs: 10_000, crossingMs: 9000) == 390)
    precondition(DanmakuLayout.left(width: 390, positionMs: 14_500, anchorMs: 10_000, crossingMs: 9000) == 195)
    precondition(DanmakuLayout.left(width: 844, positionMs: 14_500, anchorMs: 10_000, crossingMs: 9000) == 422)
    precondition(DanmakuLayout.left(width: 844, positionMs: 19_000, anchorMs: 10_000, crossingMs: 9000) == 0)
    precondition(DanmakuPrefs.gap(0) == 36 && DanmakuPrefs.gap(1) == 24)
    precondition(DanmakuLayout.trackCount(band: 100, pitch: 18 * DanmakuPrefs.linePitch(0)) == 4)
    precondition(DanmakuLayout.trackCount(band: 100, pitch: 18 * DanmakuPrefs.linePitch(1)) == 5)
    var tracks = DanmakuTracks()
    for _ in 0..<4 {
        let round = (0..<8).compactMap { _ in tracks.pick(count: 8) { _ in true } }
        precondition(Set(round) == Set(0..<8), "Each shuffle must use every free track before reuse")
    }
    for _ in 0..<3 { precondition(tracks.pick(count: 6) { $0 == 3 } == 3) }
    precondition(tracks.pick(count: 6) { _ in false } == nil)
    let remaining = (0..<5).compactMap { _ in tracks.pick(count: 6) { _ in true } }
    precondition(Set(remaining) == [0, 1, 2, 4, 5], "Occupied tracks stay eligible after clearing")
    precondition(tracks.pick(count: 1) { _ in true } == 0)
    precondition(tracks.pick(count: 1) { _ in false } == nil)
    precondition(DanmakuSettings(density: 9).normalized().density == DanmakuPrefs.densityDefault)
    let domain = "HongguoTests.Danmaku." + UUID().uuidString
    let defaults = UserDefaults(suiteName: domain)!
    defer { defaults.removePersistentDomain(forName: domain) }
    precondition(DanmakuSettings.load(from: defaults) == DanmakuSettings())
    defaults.set(0, forKey: "danmaku_font")
    defaults.set(25, forKey: "danmaku_opacity")
    let legacy = DanmakuSettings.load(from: defaults)
    precondition(legacy.mergeDuplicates && legacy.font == 0 && legacy.opacity == 25 && legacy.density == DanmakuPrefs.densityDefault)
    let customized = DanmakuSettings(enabled: false, mergeDuplicates: false, coverage: 3, font: 4, opacity: 100, effect: 2, speed: 0, density: 0, blockedWords: ["剧透", "Spoiler", "spoiler", " 水军 "])
    customized.store(in: defaults)
    let loaded = DanmakuSettings.load(from: defaults)
    precondition(!loaded.mergeDuplicates && loaded == customized.normalized() && loaded.blockedWords == ["剧透", "Spoiler", "水军"])
    precondition(DanmakuPrefs.parseBlockedInput("剧透，Spoiler、广告;水军\n结尾") == ["剧透", "Spoiler", "广告", "水军", "结尾"])
    precondition(DanmakuPrefs.isBlocked("这里有个大剧透", words: loaded.blockedWords))
    precondition(DanmakuPrefs.isBlocked("NO SPOILER", words: loaded.blockedWords))
    precondition(!DanmakuPrefs.isBlocked("正常评论", words: loaded.blockedWords))
    let capped = DanmakuSettings(blockedWords: (1...250).map { "w\($0)" }).normalized().blockedWords
    precondition(capped.count == DanmakuPrefs.maxBlockedWords && capped.first == "w1" && capped.last == "w200")

    print("PASS danmaku badges, density, clock units, late opening comments, resize progress and preferences")
    print("PASS danmaku logic: emoji expansion and clusters, dedupe order, cooldown parsing, backoff ladder, settings clamps, permille round trip")
}

private func checkDanmakuWindows(signer: ProtocolSigner) async {
    // Only accessed by one loader at a time. Every transport is synthetic.
    final class Fixture: @unchecked Sendable {
        var starts: [Int64] = []
        var cursors: [String] = []
        var now: TimeInterval = 0
        var failures = 0
        var reply: @Sendable (Int64, String) -> Data

        init(reply: @escaping @Sendable (Int64, String) -> Data) { self.reply = reply }

        func loader(_ signer: ProtocolSigner, duration: Int64) -> DanmakuLoader {
            let repo = DanmakuRepository(signer: signer, transport: { [self] request in
                let payload = try ProtocolJSON.object(request.httpBody!)
                let start = ProtocolJSON.int64(ProtocolJSON.dictionary(payload["business_param"])["start_offset_time"])
                let cursor = ProtocolJSON.text(payload["cursor"])
                starts.append(start)
                cursors.append(cursor)
                return reply(start, cursor)
            }, clock: { 0 }, sleeper: { _ in })
            return DanmakuLoader(repository: repo, seriesID: "123", vid: "999", durationMs: duration,
                                 clock: { self.now }, onFailure: { _ in self.failures += 1 })
        }
    }
    @Sendable func emptyPage(_ next: Int64) -> Data {
        Data(#"{"code":0,"data":{"data_list":[],"extra":{"next_query_danmaku_list_time":\#(next)}}}"#.utf8)
    }

    let resume = Fixture { start, _ in emptyPage(start + 30_000) }
    let resumed = resume.loader(signer, duration: 120_000)
    for position: Int64 in [95_000, 36_000, 0, 95_000] { await resumed.loadUpTo(position) }
    precondition(resume.starts == [90_000, 30_000, 60_000, 0], "Only fetch missing intervals on rewind")

    let duration = Fixture { start, _ in emptyPage(start + 20_000) }
    let growing = duration.loader(signer, duration: 0)
    await growing.loadUpTo(0)
    precondition(duration.starts.isEmpty)
    growing.durationMs = 35_000
    await growing.loadUpTo(0)
    growing.durationMs = 100_000
    await growing.loadUpTo(37_000)
    await growing.loadUpTo(38_000)
    precondition(duration.starts == [0, 20_000, 40_000, 60_000, 80_000])

    let invalid = Fixture { _, _ in Data() }
    let retry = invalid.loader(signer, duration: 30_000)
    await retry.loadUpTo(0)
    await retry.loadUpTo(500)
    precondition(invalid.starts == [0, 0] && invalid.failures == 1)
    for (instant, value) in [(1.0, "<html>"), (5.0, "{}"), (20.0, #"{"code":0,"data":null}"#)] {
        invalid.now = instant
        invalid.reply = { _, _ in Data(value.utf8) }
        await retry.loadUpTo(1_000)
    }
    invalid.now = 35
    invalid.reply = { _, _ in emptyPage(30_000) }
    await retry.loadUpTo(1_000)
    await retry.loadUpTo(2_000)
    precondition(invalid.starts == Array(repeating: 0, count: 6) && invalid.failures == 4,
                 "An invalid response backs off; only a valid empty page marks the window loaded")

    let first = Data(#"{"code":0,"data":{"data_list":[{"comment":{"comment_id":"a","common":{"content":{"text":"第一条"}},"expand":{"offset_time":1100}}}],"common_list_info":{"cursor":"p2","has_more":true}}}"#.utf8)
    let second = Data(#"{"code":0,"data":{"data_list":[{"comment":{"comment_id":"b","common":{"content":{"text":"第二条"}},"expand":{"offset_time":1600}}}]}}"#.utf8)
    let partial = Fixture { _, cursor in cursor.isEmpty ? first : Data("invalid".utf8) }
    let pages = partial.loader(signer, duration: 30_000)
    await pages.loadUpTo(1_000)
    let paused = pages.read(fromMs: 1_850, toMs: 1_850, lateFromMs: 1_000, previousCount: 0, mergeDuplicates: false)
    precondition(paused.comments.map(\.text) == ["第一条"] && partial.failures == 1)
    partial.now = 1
    partial.reply = { _, cursor in cursor.isEmpty ? first : second }
    await pages.loadUpTo(1_850)
    let late = pages.read(fromMs: 1_850, toMs: 1_850, lateFromMs: 1_000, previousCount: paused.count, mergeDuplicates: false)
    precondition(late.comments.map(\.text) == ["第二条"] && late.count == 2)
    precondition(partial.cursors == ["", "p2", "", "p2"])
    print("PASS danmaku rewind, corrected duration, failed windows, partial pages and late arrivals while paused")
}

private func checkDanmakuMerging() {
    var buffer = DanmakuBuffer()
    let first = Danmaku(id: "a", offsetMs: 28_000, text: "  好看[赞]  ", diggCount: 28)
    let other = Danmaku(id: "b", offsetMs: 28_000, text: "好 看[赞]", diggCount: 0)
    let middle = Danmaku(id: "c", offsetMs: 29_900, text: "好看[赞]", diggCount: 99)
    let boundary = Danmaku(id: "d", offsetMs: 31_000, text: "好看[赞]\n", diggCount: 1_200)
    let newGroup = Danmaku(id: "e", offsetMs: 31_001, text: "好看[赞]", diggCount: 0)
    buffer.append([first, other, first, middle])
    let early = buffer.read(fromMs: 28_000, toMs: 30_000, lateFromMs: 28_000, previousCount: 0)
    precondition(early.count == 3 && early.comments.map(\.text) == ["好看[赞] ×2", other.text])
    buffer.append([middle, boundary, newGroup])
    let late = buffer.read(fromMs: 30_000, toMs: 31_002, lateFromMs: 28_000, previousCount: early.count)
    precondition(late.replaceVisible && late.comments.map(\.text) == ["好看[赞] ×3", other.text, newGroup.text])
    precondition(late.comments.map(\.source) == [first, other, newGroup] && late.count == 5)
    precondition(DanmakuBadge.label(late.comments[0].source.diggCount) == "20+")
    let original = buffer.read(fromMs: 28_000, toMs: 31_002, lateFromMs: 28_000, previousCount: 0, mergeDuplicates: false)
    precondition(original.comments.map(\.source) == [first, other, middle, boundary, newGroup])
    precondition(original.comments.allSatisfy { $0.text == $0.source.text && $0.repetitions == 1 })
    let merged = buffer.read(fromMs: 28_000, toMs: 31_002, lateFromMs: 28_000, previousCount: 0)
    precondition(merged.comments.map(\.text) == late.comments.map(\.text))
    let oldest = Danmaku(id: "f", offsetMs: 27_000, text: "好看[赞]", diggCount: 0)
    buffer.append([oldest])
    let revised = buffer.read(fromMs: 31_002, toMs: 31_003, lateFromMs: 27_000, previousCount: merged.count)
    precondition(revised.replaceVisible && revised.comments.map(\.source) == [oldest, other, boundary])
    precondition(revised.comments.map(\.repetitions) == [3, 1, 2])
    print("PASS danmaku first-anchored 3s groups, ID dedupe, late pages, unmodified badges and instant toggle")
}
