// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct Episode { let id: String; let isAlbumEpisode = false; var index: Int { Int(id)! } }
struct Series { let id = "series" }
struct Detail { let drama = Series(); let episodes = (0...4).map { Episode(id: String($0)) } }
struct VideoTrack { let definition = "1080p" }
struct Clock { var seconds: Double }
struct Asset { let url = URL(string: "https://example.invalid/stream")! }
enum ItemState { case readyToPlay }
enum Transport { case paused, playing, waitingToPlayAtSpecifiedRate }
enum EndAction { case pause, advance }
enum Pitch { case spectral }
enum EnhancementFailure: Error { case unsupported, tooHot, input, timeout, encoder, invalid }
final class AVPlayerItem {
    let url: URL
    var preferredForwardBufferDuration = 0.0
    var audioTimePitchAlgorithm = Pitch.spectral
    init(url: URL) { self.url = url }
    init(asset: Asset) { self.url = asset.url }
    var status = ItemState.readyToPlay
    var duration = Clock(seconds: 60)
    func currentTime() -> Clock { Clock(seconds: 5) }
}
@MainActor final class Player: PlaybackTransport {
    var automaticallyWaitsToMinimizeStalling = true
    var currentItem: AVPlayerItem? = AVPlayerItem(asset: Asset())
    var timeControlStatus = Transport.playing
    var rate: Float = 1 { didSet { timeControlStatus = rate == 0 ? .paused : .playing } }
    var actionAtItemEnd = EndAction.pause
    var next: AVPlayerItem?
    func pause() { rate = 0 }
    func canInsert(_ item: AVPlayerItem, after: AVPlayerItem) -> Bool { next == nil }
    func insert(_ item: AVPlayerItem, after: AVPlayerItem) { next = item }
    func remove(_ item: AVPlayerItem) { if next === item { next = nil } }
}
struct DownloadLibrary {
    static let shared = DownloadLibrary()
    func local(_ series: Series, _ episode: Episode) -> (URL,String)? { nil }
}
struct DramaAPI {
    static let shared = DramaAPI()
    func track(episodeID: String, seriesID: String, quality: String, isAlbumEpisode: Bool) async throws -> VideoTrack { .init() }
}
@MainActor final class Source {
    var blocked = false
    var filled = 0
    func fillForPlayback(from: Double) async throws {
        // ProgressiveSource waits while setPaused(true) is in effect.
        while blocked { try await Task.sleep(nanoseconds:1_000_000) }
        try Task.checkCancellation()
        filled += 1
    }
    func metrics() async -> (length:Int,availableBytes:Int) { (1,1) }
}
@MainActor final class ProgressivePlayback {
    var asset = Asset(), source = Source()
    func resume() { source.blocked=false }
    func pause() { source.blocked=true }
    func close() {}
    static func open(track: VideoTrack, episodeID: String, progress: @escaping (Int,Double)->Void) async throws -> ProgressivePlayback { fatalError("fallback stream should be unreachable") }
}
@MainActor final class MediaPreparer {
    static let shared = MediaPreparer()
    var started:[String] = [], cancelled:[String]=[], released = false
    var pins:[URL:Int] = [:]
    func pin(_ url: URL) async { pins[url,default:0] += 1 }
    func unpin(_ url: URL) async { pins[url,default:0] -= 1 }
    func cachedPlayback(track: VideoTrack, episodeID: String) async throws -> URL? { nil }
    func prepare(track: VideoTrack, episodeID: String, progress: (Int,Double)->Void) async throws -> URL {
        started.append(episodeID)
        do {
            while episodeID == "3" && !released { try await Task.sleep(nanoseconds: 1_000_000) }
            try Task.checkCancellation()
        } catch { cancelled.append(episodeID); throw error }
        let url = URL(fileURLWithPath: "input-" + episodeID)
        try Data([1]).write(to: url)
        return url
    }
}
final class EnhancedMovie: Sendable {
    let url: URL
    let label = "test"
    init(_ url: URL) { self.url = url }
}
@MainActor enum EnhancementExport {
    static var started:[String] = [], cancelled:[String] = [], released=false, cool=true
    static func make(_ url: URL, mode: EnhancementMode, started onStart: ((AVPlayerItem)->Void)? = nil) async throws -> EnhancedMovie {
        let id = String(url.lastPathComponent.suffix(1))
        started.append(id)
        onStart?(AVPlayerItem(url: url))
        do {
            while id == "2" && !released { try await Task.sleep(nanoseconds:1_000_000) }
            try Task.checkCancellation()
        } catch { cancelled.append(id); throw error }
        let output = url.appendingPathExtension("mov")
        try Data([1]).write(to: output)
        return EnhancedMovie(output)
    }
}
struct PlaybackAudioMix { static func install(on: AVPlayerItem) async {} }
struct PlaybackUpscaler { static func activeLabel(on: AVPlayerItem) -> String? { nil } }
struct WatchTimeTracker {
    static let shared = WatchTimeTracker()
    func update(_ token: UUID?, playing: Bool) {}
}
struct AccountService { static let shared=AccountService(); let playbackToken=1, historyOwner=1 }
struct SleepTimer {
    var blocksAutoAdvance = false
    func refresh() {}
}
struct App {
    var backgroundPlayback=false, preloadNext=true, autoNext=true
    var preloadDepth=4, playbackQuality="1080p"
    var enhancement = EnhancementPreferences(.standard,prefix:"test-")
}

@MainActor final class PlayerSession {
    var app = App(), detail = Detail(), sleepTimer=SleepTimer()
    var queuePlayer: Player? = Player()
    var player: Player? { queuePlayer }
    lazy var activeItem = queuePlayer?.currentItem
    var accountToken=1, historyOwner=1, index=0
    var latestSeekTicket: UUID?
    var playID=UUID(), watchToken: UUID?, temporaryPause:UUID?
    var endMessage: String?, error: String?, portraitScrub: Int?
    var pictureInPicture=false, stopped=false, finished=false, preparing=false, buffering=false
    var initialSeekPending=false, scrubbing=false, resumeAfterGesture=false, surfaceDisplayed=true
    var desiredAutoPlay=true, isPlaying=true, sceneActive=true, rendered=true, offlineOnly=false
    var fillFailed=false, prefetchStarted=false, bufferedEpisodes=0
    var playbackRate:Float=1, duration=60.0, position=5.0, progress=1.0
    var bufferedPosition=60.0, currentPlaybackPosition=5.0
    var uninterruptedSince:Double?, currentStream: ProgressivePlayback?
    var fillTask:Task<Void,Never>?, warmTask:Task<Void,Never>?, warmQueueTask: Task<Void,Never>?
    var warmSwap:Task<Void,Never>?, warmSource: Task<VideoTrack,Error>?
    var warmItem:AVPlayerItem?, queuedItem:AVPlayerItem?
    var warmStream:ProgressivePlayback?, warmStreamTicket:UUID?
    var warmURL:URL?, warmDownload:URL?, warmEpisodeID:String?, warmDefinition="", warmQuality=""
    var activeEnhanced:EnhancedMovie?, warmEnhanced:EnhancedMovie?, queuedEnhancementMode: EnhancementMode?
    var enhancementProgress="", enhancementLabel="", lastExportFailure:String?
    let enhancements=EnhancementQueue<EnhancedMovie>()
    let episodeBuffer=EpisodeBuffer { file in Task { await MediaPreparer.shared.unpin(file.url) } }
    init() { app.enhancement.mode = .clear; app.enhancement.timing = .ahead; app.enhancement.jobs=1 }
    func refreshEnhancementHUD() {}
    func refreshWatchTime() {}
    func cancelSpeedPreview() {}
    func cancelAutomaticRetry() {}
    func showNotice(_ message: String) {}
    func saveProgress(flush: Bool) {}
    func updateNowPlayingInfo() {}
    func endHold() {}
    func firstFrame(ticket: UUID) {}
    func applyPlaybackRate() { if player?.rate != playbackRate { player?.rate=playbackRate } }
    func retry() { fatalError() }
    func load(index: Int,startAt: Double,autoPlay: Bool,seamless: Bool) { fatalError() }

    // METHODS

    func runIncomplete(native: Bool) async -> Bool {
        let media = MediaPreparer.shared
        let stream = ProgressivePlayback()
        currentStream = stream
        bufferedPosition = 0
        progress = 0.15
        media.released = true
        EnhancementExport.released = true
        if native { player?.pause() } else { toggle() }
        refreshPlaybackState()
        refreshPlaybackState()
        // AVPlayer produces no periodic ticks at rate zero.
        let ready = await until { self.enhancements.readyCount == 4 }
        let stillPaused = player?.rate == 0 && !isPlaying && !playbackRequested && !desiredAutoPlay
        let target = ["1","2","3","4"]
        let filled = ready && progress == 1 && stream.source.filled == 1 && media.started == target &&
            EnhancementExport.started == target && enhancements.readyCount == 4 && stillPaused
        print("   filled=\(stream.source.filled), ready=\(enhancements.readyCount), stopped=\(stillPaused)")
        if native { player?.rate = 1 } else { toggle() }
        refreshPlaybackState()
        prefetchIfReady()
        let adopted = await until { self.warmEnhanced != nil }
        return filled && adopted && isPlaying && playbackRequested && !stream.source.blocked
    }

    func run(_ scenario: String) async -> Bool {
        if scenario.hasSuffix("-fill") { return await runIncomplete(native: scenario.hasPrefix("remote")) }
        let media = MediaPreparer.shared
        if scenario == "disabled" {
            app.preloadNext = false
            player?.pause()
            refreshPlaybackState()
            prefetchIfReady()
            return !desiredAutoPlay && player?.rate == 0 && media.started.isEmpty &&
                EnhancementExport.started.isEmpty && episodeBuffer.keys.isEmpty
        }
        if scenario == "dual-roll" { app.enhancement.jobs = 2 }
        // Hold export 2 and download 3 after file 1 is ready and in the queue.
        prefetchIfReady()
        let expected = ["1","2","3","4"]
        let prepared = await until {
            self.warmEnhanced != nil && EnhancementExport.started == ["1","2"] && media.started == ["1","2","3"]
        }
        guard prepared, let ready = warmEnhanced, let playingItem = activeItem,
              enhancements.runningCount == 1, let queued = queuedItem else {
            print("SETUP FAILED", media.started, EnhancementExport.started)
            return false
        }
        let control = ["temporary", "sleep", "stall", "background", "thermal", "later-stall",
                       "later-sleep", "later-background", "old-item", "interruption"].contains(scenario)
        let native = scenario.hasPrefix("remote")
        let rolling = scenario.hasSuffix("-roll")
        let transient = scenario.contains("wait") || scenario == "resume-blip"
        switch scenario {
        case "later-stall":
            player?.pause(); refreshPlaybackState()
            player?.rate=1; refreshPlaybackState()
            uninterruptedSince = ProcessInfo.processInfo.systemUptime - 4
            prefetchIfReady()  // A periodic tick after playback has stabilized.
            player?.timeControlStatus = .waitingToPlayAtSpecifiedRate
        case "later-background":
            player?.pause(); refreshPlaybackState()
            setSceneActive(false)
        case "old-item":
            player?.pause(); refreshPlaybackState()
            playID = UUID()
        case "interruption":
            player?.pause(); refreshPlaybackState()
            pausePlayback(allowPreload:false)
        case "repeated":
            for _ in 0..<5 {
                player?.pause(); refreshPlaybackState()
                player?.rate = 1; refreshPlaybackState(); prefetchIfReady()
            }
            toggle()
        case "later-sleep":
            player?.pause(); refreshPlaybackState()
            pauseForSleepTimer("sleep")
        case "temporary": _ = pauseTemporarily()
        case "sleep": pauseForSleepTimer("sleep")
        case "stall": player?.timeControlStatus = .waitingToPlayAtSpecifiedRate
        case "background": setSceneActive(false)
        case "thermal": EnhancementExport.cool = false; enhancementThermalChanged()
        default:
            if native { player?.pause() } else { toggle() }
        }
        // Repeated live KVO notifications must not transform the recorded intent.
        refreshPlaybackState()
        refreshPlaybackState()
        try? await Task.sleep(nanoseconds:8_000_000)
        func retained() -> Bool {
            warmEnhanced === ready && preparedMovie(key:bufferKey(detail.episodes[1]),url:warmURL) === ready &&
                player?.currentItem === playingItem && queuedItem === queued
        }
        if scenario == "thermal-recover" {
            EnhancementExport.cool = false
            enhancementThermalChanged()
            let aborted = await until { EnhancementExport.cancelled == ["2"] }
            guard aborted, enhancements.runningCount == 0, retained(), player?.rate == 0 else { return false }
            EnhancementExport.cool = true
            enhancementThermalChanged()
            media.released=true; EnhancementExport.released=true
            let ready = await until { self.enhancements.readyCount == 4 }
            return ready && retained() && player?.rate == 0 && !playbackRequested &&
                media.started == expected && EnhancementExport.started == ["1","2","2","3","4"]
        }
        if control {
            _ = await until { EnhancementExport.cancelled == ["2"] &&
                (["background","thermal"].contains(scenario) || media.cancelled == ["3"]) }
            let suspended = enhancements.runningCount == 0 && EnhancementExport.cancelled == ["2"]
            let network = ["background","thermal"].contains(scenario) || media.cancelled == ["3"]
            let paused = ["temporary","sleep","later-sleep"].contains(scenario)
            return suspended && network && retained() && (!paused || (!playbackRequested && player?.rate == 0))
        }
        let running = enhancements.runningCount
        let stayedPaused = player?.rate == 0 && !playbackRequested && !desiredAutoPlay && !isPlaying
        var ok = stayedPaused && retained() && running == 1 && media.cancelled.isEmpty
        func release() { media.released=true; EnhancementExport.released=true }
        if rolling {
            media.released = true
            if scenario == "dual-roll" {
                // Hold export 2 until the other worker has handled both later files.
                let parallel = await until { self.enhancements.readyCount == 3 }
                ok = ok && parallel && enhancements.runningCount == 1 && EnhancementExport.started == expected
            }
            EnhancementExport.released = true
            // Only job-completion callbacks can roll forward. No playback ticks.
            let full = await until { self.enhancements.readyCount == 4 }
            ok = ok && full && !playbackRequested && !desiredAutoPlay && player?.rate == 0 && retained()
            if !full { print("   paused ready=\(enhancements.readyCount), downloads=\(media.started), exports=\(EnhancementExport.started)") }
        }
        if native { player?.rate = 1 } else { toggle() }
        if scenario == "resume-blip" { refreshPlaybackState(); prefetchIfReady() }
        if scenario == "zero-wait" { player?.rate = 0 }
        if transient { player?.timeControlStatus = .waitingToPlayAtSpecifiedRate }
        refreshPlaybackState()
        if transient {
            refreshPlaybackState()
            try? await Task.sleep(nanoseconds:8_000_000)
            ok = ok && desiredAutoPlay && enhancements.runningCount == 1 && media.cancelled.isEmpty
            player?.rate = 1
            refreshPlaybackState()
        }
        prefetchIfReady()
        release()
        let allReady = await until { self.enhancements.readyCount == 4 }
        try? await Task.sleep(nanoseconds:8_000_000)
        ok = ok && allReady && retained() && isPlaying && player?.rate == 1 &&
            media.started == expected && EnhancementExport.started == expected &&
            media.cancelled.isEmpty && EnhancementExport.cancelled.isEmpty
        print("   paused running=\(running), retained=\(retained()), stopped=\(stayedPaused), cancelled download/export=\(media.cancelled)/\(EnhancementExport.cancelled), downloads=\(media.started), exports=\(EnhancementExport.started), ready=\(enhancements.readyCount)")
        return ok
    }

    func until(_ ready: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if ready() { return true }
            try? await Task.sleep(nanoseconds:1_000_000)
        }
        return ready()
    }
}
@main struct Test {
    @MainActor static func main() async {
        let scenario = CommandLine.arguments[1]
        let ok=await PlayerSession().run(scenario)
        print(ok ? "PASS" : "FAIL", scenario); if !ok { exit(1) }
    }
}
