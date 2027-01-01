// SPDX-License-Identifier: GPL-3.0-only
// Run with python3 TV/scripts/test-stall.py on macOS. Only a loopback URL can be opened.
import AVFoundation
import CoreMedia
import Darwin
import Foundation

// Test-only dependencies for the unmodified ProgressivePlayback resource loader.
// Only the source of bytes is replaced. No app services, credentials or cache are used.
struct VideoTrack { let port: UInt16 }
enum MediaError: Error { case invalidMedia, transport }

private final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor ProgressiveSource {
    struct Metrics { let length: Int }
    private let session: URLSession
    private let url: URL
    private let length: Int

    private init(session: URLSession, url: URL, length: Int) {
        self.session = session
        self.url = url
        self.length = length
    }

    static func open(track: VideoTrack, episodeID: String,
                     progress: @Sendable @escaping (String, Double) -> Void) async throws -> ProgressiveSource {
        let url = URL(string: "http://127.0.0.1:\(track.port)/clip.mp4")!
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        let (_, response) = try await session.data(for: head)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let size = http.value(forHTTPHeaderField: "Content-Length"),
              let length = Int(size), length > 0 else {
            throw MediaError.invalidMedia
        }
        return ProgressiveSource(session: session, url: url, length: length)
    }

    func read(at offset: Int, count: Int) async throws -> Data {
        guard offset >= 0, count > 0, offset <= length - count else { throw MediaError.invalidMedia }
        var request = URLRequest(url: url)
        request.setValue("bytes=\(offset)-\(offset + count - 1)", forHTTPHeaderField: "Range")
        let (bytes, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 206, bytes.count == count else {
            throw MediaError.transport
        }
        return bytes
    }

    func metrics() -> Metrics { Metrics(length: length) }
    func warmRecommendation(at position: Double) async throws {}
    func trimForFeed() -> Int { 0 }
    func setPaused(_ paused: Bool) {}
    func close() { session.invalidateAndCancel() }
}

@main @MainActor
struct StallSmoke {
    static func fail(_ message: String, inconclusive: Bool = false) -> Never {
        print(inconclusive ? "INCONCLUSIVE" : "FAIL", message)
        exit(inconclusive ? 2 : 1)
    }

    static func refill() {
        print("REFILL")
        fflush(stdout)  // The Python parent releases the blocked range response.
    }

    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 3, let port = UInt16(args[1]), port > 0,
              ["automatic", "manual"].contains(args[2]) else { fail("Use the local test driver") }
        let manual = args[2] == "manual"
        let loader = try await ProgressivePlayback.open(track: VideoTrack(port: port), episodeID: "local")
        defer { loader.close() }
        let item = AVPlayerItem(asset: loader.asset)
        item.preferredForwardBufferDuration = PlaybackBufferPolicy.bufferSeconds
        let player = AVQueuePlayer(items: [item])
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = PlaybackBufferPolicy.waitsForBuffer
        defer { player.pause() }
        PlaybackBufferPolicy.start(player, rate: 1)

        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        func position() -> Double { player.currentTime().seconds }
        func ahead() -> Double {
            let time = position()
            return item.loadedTimeRanges.map { value -> Double in
                let range = value.timeRangeValue
                return range.start.seconds <= time + 0.1 ? CMTimeRangeGetEnd(range).seconds - time : 0
            }.max() ?? 0
        }
        func tick() async throws {
            try await Task.sleep(nanoseconds: 50_000_000)
            guard player.status != .failed, item.status != .failed, player.currentItem === item else {
                fail("AVFoundation reported an error or changed the active item")
            }
        }

        // Require time progression before a sustained wait. Initial startup does not count.
        let start = now()
        var started = false
        var waitingSince: Double?
        var at = 0.0
        while true {
            try await tick()
            if player.timeControlStatus == .playing && position() > 0.5 { started = true }
            if started && player.timeControlStatus == .paused { fail("Buffer starvation became a pause") }
            if started && player.timeControlStatus == .waitingToPlayAtSpecifiedRate && position().isFinite {
                if waitingSince == nil || abs(position() - at) > 0.1 {
                    waitingSince = now()
                    at = position()
                }
                if let waitingSince, now() - waitingSince >= 0.45 { break }
            } else {
                waitingSince = nil
            }
            if now() - start > 32 {
                fail("Did not observe actual playback followed by a stall", inconclusive: true)
            }
        }
        print("Observed playback then sustained waiting at", at)
        guard PlaybackBufferPolicy.requested(player, pending: false, desired: true),
              PlaybackBufferPolicy.allowsRecovery(player, desired: true, systemControls: true) else {
            fail("The waiting player lost its play request")
        }
        let before = ahead()
        if manual {
            // The native transport controls pause AVPlayer directly, including during buffering.
            player.pause()
            try await tick()
            guard player.rate == 0 && player.timeControlStatus == .paused else { fail("Pause did not take effect") }
            guard !PlaybackBufferPolicy.requested(player, pending: false, desired: true),
                  !PlaybackBufferPolicy.allowsRecovery(player, desired: true, systemControls: true) else {
                fail("A direct native pause must veto automatic recovery")
            }
            at = position()
        }
        refill()
        if manual {
            let released = now()
            var bufferedSince: Double?
            while true {
                try await tick()
                guard player.rate == 0, player.timeControlStatus == .paused, abs(position() - at) < 0.12 else {
                    fail("Manual pause was overridden during refill")
                }
                if ahead() > before + 0.5 && bufferedSince == nil { bufferedSince = now() }
                if let bufferedSince, now() - bufferedSince >= 2 { break }
                if now() - released > 12 {
                    fail("No measurable refill while paused", inconclusive: true)
                }
            }
            print("Stayed paused for two seconds after measurable refill")
            PlaybackBufferPolicy.start(player, rate: 1)
        }
        let deadline = now() + 10
        while now() < deadline {
            try await tick()
            if player.timeControlStatus == .playing && position() > at + 0.65 {
                print(manual ? "Explicit play advanced the clock" : "Playback advanced without a second play request")
                return
            }
        }
        fail(manual ? "Explicit play did not resume" : "No automatic recovery after refill")
    }
}
