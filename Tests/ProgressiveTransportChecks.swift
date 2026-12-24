// SPDX-License-Identifier: GPL-3.0-only
import Foundation

private final class RangeProbeProtocol: URLProtocol {
    static var mode = "valid"
    static var lastRequest: URLRequest?
    static var failures = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lastRequest = request
        var mode = Self.mode
        if mode == "fail-twice" { if Self.failures < 2 { Self.failures += 1; mode = "ignore-range" } else { mode = "valid" } }
        var headers = ["Content-Range":"bytes 0-1023/4096"]
        if mode == "wrong-range" { headers["Content-Range"] = "bytes 1-1024/4096" }
        if mode == "bad-total" { headers["Content-Range"] = "bytes 0-1023/512" }
        let response = HTTPURLResponse(url: request.url!, statusCode: mode == "ignore-range" ? 200 : 206,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if mode == "hang" { return }
        let count = mode == "truncated" ? 1023 : (mode == "overflow" ? 1025 : 1024)
        client?.urlProtocol(self, didLoad: Data(repeating: 7, count: count))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

private final class MirrorProbe: URLProtocol {
    static var hosts: [String] = []
    static var status = 206
    static var backoff = false
    static var primaryDigest: String?
    static var backupDigest: String?
    static var backupSize = 4096
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!, host = url.host!
        Self.hosts.append(host)
        let primary = host == "main.qznovelvod.com"
        let span = String(request.value(forHTTPHeaderField: "Range")!.dropFirst(6))
        let bounds = span.split(separator: "-").compactMap { Int($0) }
        var headers = ["Content-Range": "bytes " + span + "/" + String(primary ? 4096 : Self.backupSize)]
        headers["Repr-Digest"] = primary ? Self.primaryDigest : Self.backupDigest
        if primary && Self.backoff { headers["Retry-After"] = "8" }
        let status = primary ? Self.status : 206
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status == 206 { client?.urlProtocol(self, didLoad: Data(repeating: 7, count: bounds[1] - bounds[0] + 1)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private func mirrorTransportChecks() async throws {
    let primary = URL(string: "https://main.qznovelvod.com/movie.mp4")!
    let backup = URL(string: "https://spare.fqnovelvod.com/movie.mp4")!
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MirrorProbe.self]
    let hash = "sha-256=:" + Data(repeating: 9, count: 32).base64EncodedString() + ":"
    func session() -> MediaRangeSession {
        MirrorProbe.hosts = []; MirrorProbe.status = 206; MirrorProbe.backoff = false
        MirrorProbe.primaryDigest = hash; MirrorProbe.backupDigest = hash; MirrorProbe.backupSize = 4096
        return MediaRangeSession(url: primary, backups: [URL(string: "https://untrusted.test/m.mp4")!, backup], configuration: config)
    }

    let same = session()
    _ = try await same.read(0..<16)
    MirrorProbe.status = 502
    _ = try await same.read(16..<32)
    _ = try await same.read(32..<48)
    precondition(MirrorProbe.hosts == [primary.host!, primary.host!, backup.host!, backup.host!])
    let first = session()
    MirrorProbe.status = 504; MirrorProbe.backupDigest = nil
    _ = try await first.read(0..<16)
    precondition(MirrorProbe.hosts == [primary.host!, backup.host!])

    for reason in ["digest", "size", "no-full-digest"] {
        let different = session()
        if reason == "no-full-digest" { MirrorProbe.primaryDigest = nil }
        _ = try await different.read(0..<16)
        MirrorProbe.status = 502
        if reason == "digest" { MirrorProbe.backupDigest = "sha-256=:" + Data(repeating: 1, count: 32).base64EncodedString() + ":" }
        if reason == "size" { MirrorProbe.backupSize = 8192 }
        do { _ = try await different.read(16..<32, attempts: 2); throw NSError(domain: "MixedRepresentations", code: 1) }
        catch is MediaError {}
        if reason == "no-full-digest" { precondition(!MirrorProbe.hosts.contains(backup.host!)) }
    }

    for status in [401, 403, 429, 503] {
        let denied = session()
        MirrorProbe.status = status; MirrorProbe.backoff = status == 503
        do { _ = try await denied.read(0..<16); throw NSError(domain: "IgnoredRefusal", code: status) }
        catch MediaError.requestRefused {}
        do { _ = try await denied.read(0..<16); throw NSError(domain: "ForgotRefusal", code: status) }
        catch MediaError.requestRefused {}
        precondition(MirrorProbe.hosts == [primary.host!])
    }
    for status in [404, 408, 410] {
        let stale = session()
        MirrorProbe.status = status
        do { _ = try await stale.read(0..<16); throw NSError(domain: "StaleMedia", code: status) }
        catch MediaError.unavailable {}
        precondition(MirrorProbe.hosts == [primary.host!])
    }
    print("PASS authorized clear-media mirrors: startup and mid-stream failover, full digest and byte length, no cross-host reads on refusal or missing identity")
}

func progressiveTransportChecks(root: URL) async throws {
    let url = URL(string: "https://test.qznovelvod.com/movie.mp4")!
    func configuration() -> URLSessionConfiguration {
        let value = URLSessionConfiguration.ephemeral; value.protocolClasses = [RangeProbeProtocol.self]; return value
    }
    precondition(MediaRangeHTTP.allowedAfterRedirect(URL(string: "https://a1.vegslb.com/v.mp4?x=1")!) && MediaRangeHTTP.allowedAfterRedirect(URL(string: "https://a1.bdcgslb.com/v.mp4")!))
    precondition(!MediaRangeHTTP.allowed(URL(string: "https://a1.vegslb.com/v.mp4")!), "a scheduling domain is accepted only after a redirect")
    for followed in ["https://v3-a.idouyinvod.com/v.mp4", "https://x1.smtcdns.com/v.mp4?k=1", "https://cdn.example.com:443/v.mp4"] {
        precondition(MediaRangeHTTP.allowedAfterRedirect(URL(string: followed)!), "CDN load-balancing redirect must be followed: " + followed)
    }
    for refused in ["http://a1.vegslb.com/v.mp4", "https://u:p@a1.smtcdns.com/v.mp4", "https://a1.smtcdns.com:8443/v.mp4",
                    "https://10.0.0.1/v.mp4", "https://192.168.1.2/v.mp4", "https://[::1]/v.mp4", "https://localhost/v.mp4",
                    "https://media.local/v.mp4", "https://intranet/v.mp4"] {
        precondition(!MediaRangeHTTP.allowedAfterRedirect(URL(string: refused)!), "redirect must be refused: " + refused)
    }
    precondition(!MediaRangeHTTP.allowed(URL(string: "https://x1.smtcdns.com/v.mp4")!), "a redirect target is never accepted as the first URL")
    RangeProbeProtocol.mode = "fail-twice"; RangeProbeProtocol.failures = 0
    let recovered = try await MediaRangeSession(url: url, configuration: configuration()).read(0..<1024)
    guard recovered.data.count == 1024, RangeProbeProtocol.failures == 2 else { throw NSError(domain: "RetryDidNotRecover", code: 1) }
    RangeProbeProtocol.mode = "truncated"
    do { _ = try await MediaRangeSession(url: url, configuration: configuration()).read(0..<1024, attempts: 2); throw NSError(domain: "RetryHidPersistentFailure", code: 1) }
    catch is MediaError { }
    RangeProbeProtocol.mode = "valid"
    let good = try await MediaRangeHTTP.fetch(url, range: 0..<1024, configuration: configuration())
    guard good.total == 4096, good.data == Data(repeating: 7, count: 1024),
          RangeProbeProtocol.lastRequest?.value(forHTTPHeaderField: "Range") == "bytes=0-1023",
          RangeProbeProtocol.lastRequest?.value(forHTTPHeaderField: "Cookie") == nil,
          RangeProbeProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization") == nil else { throw MediaError.invalidMedia }
    for mode in ["ignore-range", "wrong-range", "bad-total", "truncated", "overflow"] {
        RangeProbeProtocol.mode = mode
        do { _ = try await MediaRangeHTTP.fetch(url, range: 0..<1024, configuration: configuration()); throw NSError(domain: "InvalidRangeAccepted-" + mode, code: 1) }
        catch is MediaError { }
    }
    RangeProbeProtocol.mode = "hang"
    let hanging = Task { try await MediaRangeHTTP.fetch(url, range: 0..<1024, configuration: configuration()) }
    try await Task.sleep(nanoseconds: 30_000_000); hanging.cancel()
    do { _ = try await hanging.value; throw NSError(domain: "RangeCancellationIgnored", code: 1) } catch is CancellationError { }
    for invalid in ["http://test.qznovelvod.com/movie", "https://test.qznovelvod.com.evil.example/movie", "https://user:pass@test.qznovelvod.com/movie", "https://test.qznovelvod.com:8443/movie"] {
        guard !MediaRangeHTTP.allowed(URL(string: invalid)!) else { throw MediaError.invalidMedia }
    }
    for invalid in ["bytes 0-100/*", "bytes 0-100/50", "bytes -1-50/100", "bytes 0-2/9999999999999999999999999999"] {
        guard MediaRangeHTTP.contentRange(invalid) == nil else { throw MediaError.invalidMedia }
    }
    print("PASS production HTTP ranges: exact 206/body/total, ignored Range rejected, malformed/short/oversized data, cancellation, URL policy")

    try await mirrorTransportChecks()

    let cache = ProgressiveCache(root: root, limit: 700)
    let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64), c = String(repeating: "c", count: 64)
    let bytes = Data(repeating: 8, count: 256)
    await cache.acquire(a)
    try await cache.store(bytes, key: a, block: 0)
    try await cache.clear()
    guard await cache.read(key: a, block: 0, expected: 256) == bytes else { throw MediaError.invalidMedia }
    try await cache.store(bytes, key: b, block: 0)
    try await cache.store(bytes, key: c, block: 0)
    guard await cache.read(key: a, block: 0, expected: 256) == bytes,
          await cache.read(key: b, block: 0, expected: 256) == nil else { throw MediaError.invalidMedia }
    let corrupt = root.appendingPathComponent(c).appendingPathComponent("0.chunk")
    var envelope = try Data(contentsOf: corrupt); envelope[40] ^= 1; try envelope.write(to: corrupt)
    guard await cache.read(key: c, block: 0, expected: 256) == nil,
          !FileManager.default.fileExists(atPath: corrupt.path) else { throw MediaError.invalidMedia }
    await cache.release(a); try await cache.clear()
    guard await cache.read(key: a, block: 0, expected: 256) == nil else { throw MediaError.invalidMedia }
    print("PASS cache hash corruption rejection, active leases, eviction quota and clear")
}
