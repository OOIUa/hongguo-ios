import AVFoundation
import Combine
import Foundation
import MediaToolbox

// Host-only doubles for the iOS shell and transport. FeedPreview, PlayerSession and AVQueuePlayer
// are the production ones, playing a locally generated, nine-second H.264 movie with silent AAC.
struct PlaybackRequest {
    let detail: DramaDetail
    var index = 0
    var position = 0.0
    var recordsLocalHistory = true
    var onClose: (@MainActor (LibraryEntry) -> Void)? = nil
    var feedHandoff: FeedPlaybackHandoff? = nil
}
@MainActor final class AppModel {
    let recommendationPreloads = RecommendationPreloads()
    var preloadNext = true, autoNext = true, backgroundPlayback = false
    var preloadDepth = 4
    var enhancement = EnhancementPreferences(.standard, prefix: "selftest.", disabled: true)
    var speed: Float = 1.5
    var playbackQuality = "auto"
    let library: LibraryStore
    init(root: URL) { library = LibraryStore(directory: root) }
    var loadingSeason = false
    var seasonDelay: Duration?
    func libraryDetail(_ drama: Drama) async throws -> DramaDetail {
        loadingSeason = true
        defer { loadingSeason = false }
        if let seasonDelay { try await Task.sleep(for: seasonDelay) }
        return try DramaAPI.shared.detail(drama: drama)
    }
    func progress(for id: String) -> LibraryEntry? { library.progress(for: id) }
    func updateFollowingDetail(_ detail: DramaDetail) {}
}
let AVAudioSessionInterruptionTypeKey = "test-interruption-type"
struct AVAudioSession {
    enum InterruptionType: UInt { case ended, began }
    enum Category { case playback }
    enum Mode { case moviePlayback }
    struct CategoryOptions: OptionSet {
        let rawValue: Int
        static let mixWithOthers = CategoryOptions(rawValue: 1)
    }
    @MainActor static var lastOptions: CategoryOptions = []
    enum Options { case notifyOthersOnDeactivation }
    static let interruptionNotification = Notification.Name("test-interruption")
    static func sharedInstance() -> Self { Self() }
    @MainActor func setCategory(_ category: Category, mode: Mode, options: CategoryOptions) { Self.lastOptions = options }
    func setActive(_ active: Bool, options: Options? = nil) {}
}
@MainActor final class AccountService {
    static let shared = AccountService()
    let playbackToken = UUID()
    var historyOwner: String? { nil }
    var forcedSaves = 0
    func observePlayback(drama: Drama, episode: Episode, position: Double, duration: Double, token: UUID, force: Bool) {
        if force { forcedSaves += 1 }
    }
}
enum Haptics { static func holdSpeedBegan() {} }
func friendlyError(_ error: Error) -> String { error.localizedDescription }
enum PlaybackRegistration { static let deviceProfile: [String: String] = [:] }
enum PublicEpisodeSource { struct Failure: Error {} }
@MainActor final class DramaAPI {
    struct PlaybackRefusal: Error {}
    static let shared = DramaAPI()
    var movie: URL!
    var previewDetail: DramaDetail?
    var requests = [String]()
    var albumRequests = [String]()
    var cancelledID: String?
    var failures = [Error]()
    var trackDelay: Duration?
    func detail(drama: Drama) throws -> DramaDetail {
        guard let previewDetail, previewDetail.drama.id == drama.id else { throw HGError.message("Missing test drama") }
        return previewDetail
    }
    func track(episodeID: String, seriesID: String, quality: String, isAlbumEpisode: Bool) async throws -> VideoTrack {
        requests.append(episodeID)
        if isAlbumEpisode { albumRequests.append(episodeID) }
        if !failures.isEmpty { throw failures.removeFirst() }
        if let trackDelay { try await Task.sleep(for: trackDelay) }
        if episodeID == cancelledID { throw CancellationError() }
        return VideoTrack(url: movie, spadeA: "", encrypted: false, definition: quality)
    }
    var relatedWorks: [String: [RelatedWork]] = [:]
    func related(id: String) -> [RelatedWork] { relatedWorks[id] ?? [] }
    func upcomingRelease(id: String, title: String) -> String { "" }
}
@MainActor final class MediaPreparer {
    static let shared = MediaPreparer()
    var pins = 0
    var preparedEpisodeIDs: [String] = []
    var downloads: Int { preparedEpisodeIDs.count }
    var cachedEpisodeID: String?
    func cachedPlayback(track: VideoTrack, episodeID: String) -> URL? { cachedEpisodeID == episodeID ? track.url : nil }
    func pin(_ url: URL) { pins += 1 }
    func unpin(_ url: URL) { pins -= 1; precondition(pins >= 0) }
    func prepare(track: VideoTrack, episodeID: String, progress: (String, Double) -> Void) -> URL {
        preparedEpisodeIDs.append(episodeID)
        return track.url
    }
}
@MainActor final class ProgressivePlayback {
    let asset: AVURLAsset
    static var openStreams = 0
    static var initialProgress: Double = 1
    static var openedEpisodeIDs: [String] = []
    var source: Self { self }
    private var availableBytes: Int
    private init(url: URL) {
        asset = AVURLAsset(url: url)
        availableBytes = Int(Self.initialProgress * 100)
        Self.openStreams += 1
    }
    static func open(track: VideoTrack, episodeID: String, progress: (String, Double) -> Void = { _, _ in }) -> ProgressivePlayback {
        Self.openedEpisodeIDs.append(episodeID)
        progress("", Self.initialProgress)
        return ProgressivePlayback(url: track.url)
    }
    static var warmPositions: [Double] = []
    func warmRecommendation(at position: Double) async throws { Self.warmPositions.append(position) }
    var resident = true
    func hasCachedBlocks() -> Bool { resident }
    func trimForFeed() async -> Int { 512 }
    static var pausedStreams = 0
    private var paused = false
    func resume() {
        if paused { paused = false; Self.pausedStreams -= 1 }
    }
    func pause() {
        if !paused { paused = true; Self.pausedStreams += 1 }
    }
    static var holdFill = false
    static var fillPositions: [Double] = []
    func fillForPlayback(from position: Double) async throws {
        Self.fillPositions.append(position)
        while Self.holdFill { try await Task.sleep(for: .milliseconds(10)) }
        try Task.checkCancellation()
        availableBytes = 100
    }
    func metrics() -> (length: Int, availableBytes: Int) { (100, availableBytes) }
    func close() { resume(); Self.openStreams -= 1; precondition(Self.openStreams >= 0) }
}

@main @MainActor enum PlayerSessionSelfTest {
    private static func makeMovie(in root: URL) async throws -> URL {
        let video = root.appendingPathComponent("video.mp4")
        let audio = root.appendingPathComponent("silence.m4a")
        let movie = root.appendingPathComponent("local.mp4")
        try await ProgressiveFixture.make().plain.write(to: video)
        do {
            let file = try AVAudioFile(forWriting: audio, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1
            ])
            let second = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44_100)!
            second.frameLength = second.frameCapacity
            second.floatChannelData![0].update(repeating: 0, count: Int(second.frameLength))
            for _ in 0..<9 { try file.write(from: second) }
        }
        let composition = AVMutableComposition()
        for (type, url) in [(AVMediaType.video, video), (.audio, audio)] {
            let asset = AVURLAsset(url: url)
            let source = try await asset.loadTracks(withMediaType: type).first!
            let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)!
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 9, timescale: 1)),
                                      of: source, at: .zero)
        }
        let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
        export.outputURL = movie
        export.outputFileType = .mp4
        await export.export()
        guard export.status == .completed else { throw export.error ?? HGError.message("Movie export failed") }
        return movie
    }

    @discardableResult private static func audioTap(_ item: AVPlayerItem?) -> MTAudioProcessingTap {
        guard let tap = item?.audioMix?.inputParameters.first?.audioTapProcessor else {
            fatalError("Missing playback audio tap")
        }
        return tap
    }

    static func until(_ reason: String, check: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(9)
        while !check() {
            guard Date() < deadline else { throw HGError.message("Timeout: " + reason) }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    static func verifyAspectModes() {
        let suite = "hongguo.aspect.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(PlayerAspectModes.load(from: defaults) == PlayerAspectModes())
        defaults.set("zoom", forKey: "playerAspectMode")
        var modes = PlayerAspectModes.load(from: defaults)
        precondition(modes.portrait == .fit && modes.landscape == .zoom)
        for portrait in PlayerAspectMode.allCases {
            modes[landscape: false] = portrait
            for landscape in PlayerAspectMode.allCases {
                modes[landscape: true] = landscape
                modes.store(in: defaults)
                let restored = PlayerAspectModes.load(from: defaults)
                precondition(restored[landscape: false] == portrait && restored[landscape: true] == landscape)
                for mode in [restored.portrait, restored.landscape] {
                    precondition(mode.effective(commentsVisible: true, pictureInPicture: false) == .fit)
                    precondition(mode.effective(commentsVisible: false, pictureInPicture: true) == .fit)
                    precondition(mode.effective(commentsVisible: false, pictureInPicture: false) == mode)
                }
            }
        }
        defaults.set("unknown", forKey: "playerAspectMode")
        precondition(PlayerAspectModes.load(from: defaults) == PlayerAspectModes(portrait: .fill))
        defaults.set("unknown", forKey: "playerAspectModePortrait")
        precondition(PlayerAspectModes.load(from: defaults) == PlayerAspectModes())
        print("PASS independent portrait and landscape aspect modes, legacy preference, comments and PiP")
    }

    private static func verifyPlaybackSound() {
        let suite = "hongguo.sound.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let sound = PlaybackSound(defaults: defaults)
        let player = AVQueuePlayer()
        let binding = sound.bind(to: player)
        precondition(!sound.playAlongsideApps && AVAudioSession.lastOptions.isEmpty)
        sound.playAlongsideApps = true
        let reopened = PlaybackSound(defaults: defaults)
        let other = AVQueuePlayer()
        let otherBinding = reopened.bind(to: other)
        precondition(reopened.playAlongsideApps && AVAudioSession.lastOptions.contains(.mixWithOthers))
        precondition(!other.isMuted && !reopened.defaultMuted)
        otherBinding.cancel()
        sound.playAlongsideApps = false
        precondition(!PlaybackSound(defaults: defaults).playAlongsideApps)
        sound.toggleSound()
        precondition(!sound.defaultMuted && !sound.isMuted && !player.isMuted)
        sound.setDefaultMuted(true)
        precondition(player.isMuted)
        sound.volumeChanged(from: 0.5, to: 0.4, sameOutput: true, foreground: true)
        sound.volumeChanged(from: 0.5, to: 0.5, sameOutput: true, foreground: true)
        sound.volumeChanged(from: 0.5, to: 0.6, sameOutput: false, foreground: true, now: 1)
        sound.volumeChanged(from: 0.6, to: 0.8, sameOutput: true, foreground: true, now: 1.1)
        sound.volumeChanged(from: 0.5, to: 0.6, sameOutput: true, foreground: false, now: 2)
        precondition(player.isMuted)
        sound.volumeChanged(from: 0.5, to: 0.6, sameOutput: true, foreground: true, now: 3)
        precondition(!player.isMuted && sound.defaultMuted && PlaybackSound(defaults: defaults).isMuted)
        sound.toggleSound()
        sound.adjustedVolume(from: 0.7, to: 0.3, now: 4)
        sound.adjustedVolume(from: 0.7, to: 0.4, now: 4.1)
        sound.volumeChanged(from: 0.3, to: 0.4, sameOutput: true, foreground: true, now: 4.2)
        precondition(player.isMuted)
        sound.adjustedVolume(from: 0.7, to: 0.8, now: 4.3)
        precondition(!player.isMuted)
        sound.toggleSound()
        binding.cancel()
        sound.setDefaultMuted(false)
        precondition(player.isMuted && !sound.isMuted && !PlaybackSound(defaults: defaults).defaultMuted)
    }

    static func verifyBufferedPosition() {
        func range(_ start: Int64, _ length: Int64) -> NSValue {
            NSValue(timeRange: CMTimeRange(start: CMTime(value: start, timescale: 1),
                                           duration: CMTime(value: length, timescale: 1)))
        }
        let ranges = [range(0, 5), range(12, 7)]
        precondition(PlayerSession.bufferedPosition(at: 0, ranges: []) == 0)
        precondition(PlayerSession.bufferedPosition(at: 3, ranges: ranges) == 5)
        precondition(PlayerSession.bufferedPosition(at: 6, ranges: ranges) == 0)
        precondition(PlayerSession.bufferedPosition(at: 12, ranges: ranges) == 19)
        precondition(PlayerSession.bufferedPosition(at: 19, ranges: ranges) == 0)
    }

    static func main() async throws {
        verifyBufferedPosition()
        verifyAspectModes()
        verifyPlaybackSound()
        print("PASS startup mute, temporary sound, volume changes, output route and foreground checks")
        WatchTimeTrackerSelfTest.verify()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = try await makeMovie(in: root)
        DramaAPI.shared.movie = movie
        let detail = DramaDetail(
            drama: Drama(id: "demo", title: "test", coverURL: "", summary: "", episodeCount: 3),
            episodes: (1...3).map { Episode(id: String($0), index: $0, title: "") })
        let app = AppModel(root: root)
        var returnedProgress: [LibraryEntry] = []
        let request = PlaybackRequest(detail: detail, onClose: { returnedProgress.append($0) })
        let suite = "hongguo.queue.sound.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let sound = PlaybackSound(defaults: defaults)
        sound.setDefaultMuted(true)
        let session = PlayerSession(request: request, app: app, sound: sound)
        session.start()
        try await until("initial item") { session.player?.currentItem != nil }
        let player = session.player as! AVQueuePlayer
        precondition(player.isMuted)
        session.surfaceDisplayChanged(true)
        try await until("second item queued") { player.items().count == 2 }
        let first = player.currentItem!
        let second = player.items()[1]
        let nextTap = audioTap(second)
        precondition(audioTap(first) !== nextTap, "Episodes must not share gain history")
        try await until("player ready for custom rates") { session.rendered && session.isPlaying }
        let original = app.speed
        session.previewSpeed(1.374)
        precondition(player.rate == 1.37 && app.speed == original)
        session.cancelSpeedPreview()
        precondition(player.rate == original)
        let priorSaves = AccountService.shared.forcedSaves
        for interruption in [AVAudioSession.InterruptionType.began, .ended] {
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: interruption.rawValue])
        }
        try await until("audio interruption pauses once") { player.rate == 0 && AccountService.shared.forcedSaves > priorSaves }
        precondition(AccountService.shared.forcedSaves == priorSaves + 1)
        session.previewSpeed(2.41)
        precondition(player.rate == 0 && app.speed == original)
        session.setSpeed(2.41)
        session.cancelSpeedPreview()
        precondition(player.rate == 0 && app.speed == 2.41)
        session.toggle()
        try await until("resume at saved rate") { session.isPlaying && player.rate == 2.41 }
        session.beginHold()
        precondition(session.holding && player.rate == 2.41)
        precondition(session.toggleSpeedLock())
        precondition(session.lockedSpeed == 2.41 && !session.holding && player.rate == 2.41)
        session.previewSpeed(1.37)
        session.setSpeed(1.37)
        precondition(session.lockedSpeed == nil)
        session.cancelSpeedPreview()
        session.beginHold()
        precondition(session.holding && player.rate == 2)
        session.endHold()
        precondition(player.rate == 1.37 && app.speed == 1.37)
        precondition(AccountService.shared.forcedSaves == priorSaves + 1, "A speed change forced a progress write")
        session.previewSpeed(0.5)
        session.setSceneActive(false)
        precondition(player.rate == 1.37 && app.speed == 1.37 && player.currentItem === first)
        session.setSceneActive(true)
        print("PASS fine speed previews, cancel, paused commit, temporary hold and interruptions")

        precondition(!session.toggleSpeedLock())
        session.beginHold()
        precondition(session.toggleSpeedLock())
        precondition(!session.holding && session.lockedSpeed == 2 && player.rate == 2 && app.speed == 1.37)
        session.previewSpeed(0.75)
        precondition(player.rate == 0.75 && session.lockedSpeed == 2)
        session.cancelSpeedPreview()
        precondition(player.rate == 2)
        session.pause()
        session.beginHold()
        precondition(!session.toggleSpeedLock() && player.rate == 0 && session.lockedSpeed == 2)
        session.toggle()
        try await until("resume at locked rate") { session.isPlaying && player.rate == 2 }

        // AVFoundation can deliver the end notification before it updates currentItem.
        // Keep the queued item intact until that update and ignore a duplicate late notification.
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
        try await Task.sleep(for: .milliseconds(80))
        precondition(player.items().contains(second), "end notification discarded a ready item")
        if player.currentItem === first { player.advanceToNextItem() }
        try await until("second episode playing") {
            session.index == 1 && session.rendered && !session.buffering && player.currentTime().seconds > 0.1
        }
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
        precondition(player.currentItem === second && player.rate == 2 && session.lockedSpeed == 2)
        session.beginHold()
        precondition(session.toggleSpeedLock())
        precondition(!session.holding && session.lockedSpeed == nil && player.rate == app.speed && app.speed == 1.37)
        precondition(player.isMuted)
        sound.toggleSound()
        precondition(!player.isMuted)
        precondition(audioTap(player.currentItem) === nextTap)
        try await until("third item queued") { player.items().count == 2 }
        await player.seek(to: CMTime(seconds: 8.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await until("natural queue advancement") {
            session.index == 2 && session.rendered && !session.buffering && player.currentTime().seconds > 0.1
        }
        precondition(DramaAPI.shared.requests == ["1", "2", "3"])
        precondition(!player.isMuted && sound.defaultMuted)
        precondition(app.library.progress(for: detail.drama.id)?.episodeID == "3")
        session.beginHold()
        precondition(session.toggleSpeedLock())
        session.stop()
        precondition(session.lockedSpeed == nil && session.effectiveSpeed == 1.37)
        print("PASS speed lock, faster rates, preview, pause, queued advance, unlock and exit")
        session.stop()
        precondition(returnedProgress.count == 1 && returnedProgress.first?.episodeID == "3")
        precondition((returnedProgress.first?.position ?? 0) > 0)
        try await until("cache releases") { MediaPreparer.shared.pins == 0 && ProgressivePlayback.openStreams == 0 }
        print("PASS queued autoplay, early/late end notifications, speed, history, close progress and cache ownership")

        app.preloadNext = false
        let downloads = MediaPreparer.shared.downloads
        let pip = PlayerSession(request: PlaybackRequest(detail: detail), app: app)
        pip.start()
        try await until("inline player") { pip.player?.currentItem != nil }
        let inline = pip.player as! AVQueuePlayer
        pip.surfaceDisplayChanged(true)
        try await until("initial playback") { pip.rendered && pip.isPlaying }
        precondition(inline.items().count == 1)
        precondition(inline.audiovisualBackgroundPlaybackPolicy == .automatic)
        app.backgroundPlayback = true
        pip.preferencesChanged()
        precondition(inline.audiovisualBackgroundPlaybackPolicy == .continuesIfPossible)
        pip.setPictureInPicture(true)
        pip.surfaceDisplayChanged(false)
        try await until("PiP next stream") { inline.items().count == 2 }
        precondition(audioTap(inline.currentItem) !== audioTap(inline.items()[1]))
        app.backgroundPlayback = false
        pip.preferencesChanged()
        let pipItem = inline.currentItem
        for event in [AVAudioSession.InterruptionType.began, .ended] {
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: event.rawValue])
        }
        try await until("interrupted PiP stopped") {
            inline.rate == 0 && !pip.isPlaying && ProgressivePlayback.pausedStreams == 1
        }
        try await Task.sleep(for: .milliseconds(100))
        precondition(inline.rate == 0 && inline.currentItem === pipItem, "Interruption end must not start playback")
        // The system PiP button plays the AVPlayer directly, bypassing PlayerSession.toggle().
        inline.play()
        try await until("system PiP resumed") { pip.isPlaying && inline.currentItem === pipItem }
        precondition(ProgressivePlayback.pausedStreams == 0 && inline.rate == app.speed)
        await inline.seek(to: CMTime(seconds: 8.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await until("interrupted PiP continued onto next episode without inline surface") {
            pip.index == 1 && pip.isPlaying && pip.rendered && inline.items().count == 2 && inline.currentTime().seconds > 0.1
        }
        precondition(inline.rate == app.speed)
        precondition(inline === pip.player && MediaPreparer.shared.downloads == downloads)
        app.autoNext = false
        pip.preferencesChanged()
        precondition(inline.items().count == 1 && inline.actionAtItemEnd == .pause)
        pip.pause()
        try await Task.sleep(for: .milliseconds(100))
        precondition(inline.rate == 0 && !pip.isPlaying)
        inline.play()
        try await until("PiP resumed with automatic advance disabled") { pip.isPlaying }
        await inline.seek(to: CMTime(seconds: 8.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await until("PiP respected disabled automatic advance") { pip.endMessage != nil && inline.rate == 0 }
        precondition(pip.index == 1)
        pip.setPictureInPicture(false)
        pip.stop()
        precondition(inline.audiovisualBackgroundPlaybackPolicy == .automatic)
        app.backgroundPlayback = false
        try await until("stream releases") { ProgressivePlayback.openStreams == 0 }
        print("PASS interrupted PiP, direct system resume, stream and speed recovery, next episode and disabled autoplay")

        app.autoNext = true
        app.preloadNext = true
        let background = PlayerSession(request: PlaybackRequest(detail: detail), app: app)
        background.start()
        try await until("player before suspend") { background.player?.currentItem != nil }
        let queue = background.player as! AVQueuePlayer
        background.surfaceDisplayChanged(true)
        try await until("ready before suspend") { queue.items().count == 2 }
        let pending = queue.items()[1]
        queue.advanceToNextItem()
        background.suspend()
        precondition(background.index == 1 && queue.currentItem === pending && queue.rate == 0)
        background.stop()
        try await until("background releases") { MediaPreparer.shared.pins == 0 && ProgressivePlayback.openStreams == 0 }
        print("PASS suspend during queue advancement")

        let stalled = PlayerSession(request: PlaybackRequest(detail: detail), app: app)
        stalled.start()
        try await until("player before stall") { stalled.player?.currentItem != nil }
        let stuck = stalled.player as! AVQueuePlayer
        stalled.surfaceDisplayChanged(true)
        try await until("item before stall") { stuck.items().count == 2 }
        stuck.advanceToNextItem()
        try await until("adopted before stall") { stalled.index == 1 }
        let stalledTap = audioTap(stuck.currentItem)
        // Model a stopped playback clock after AVQueuePlayer advances. There is
        // still autoplay intent, unlike a user pause through PlayerSession.
        stuck.pause()
        await stuck.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        let ticket = stalled.playID
        let lookups = DramaAPI.shared.requests.filter { $0 == "2" }.count
        try await until("resume pinned movie after stalled advancement") {
            stalled.playID != ticket && stalled.isPlaying && stuck.currentTime().seconds > 0.1
        }
        precondition(stalled.index == 1 && DramaAPI.shared.requests.filter { $0 == "2" }.count == lookups)
        precondition(audioTap(stuck.currentItem) !== stalledTap, "Rebuilt item needs a fresh tap")
        stalled.stop()
        try await until("recovered pin released") { MediaPreparer.shared.pins == 0 && ProgressivePlayback.openStreams == 0 }
        print("PASS bounded recovery of stalled next episode without another lookup")

        // No currentItem transition at all: the fallback must also reuse the pin.
        let fallback = PlayerSession(request: PlaybackRequest(detail: detail), app: app)
        fallback.start()
        try await until("fallback player") { fallback.player?.currentItem != nil }
        let delayed = fallback.player as! AVQueuePlayer
        fallback.surfaceDisplayChanged(true)
        try await until("ready before missing advancement") { delayed.items().count == 2 }
        let count = DramaAPI.shared.requests.filter { $0 == "2" }.count
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: delayed.currentItem)
        try await until("ordinary load after missing advancement") {
            fallback.index == 1 && fallback.isPlaying && fallback.rendered
        }
        precondition(DramaAPI.shared.requests.filter { $0 == "2" }.count == count)
        app.preloadNext = false
        fallback.preferencesChanged()
        DramaAPI.shared.cancelledID = "3"
        fallback.load(index: 2)
        try await until("cancelled response leaves loading state") { fallback.error != nil && !fallback.preparing }
        fallback.stop()
        try await until("all media released") { MediaPreparer.shared.pins == 0 && ProgressivePlayback.openStreams == 0 }
        print("PASS missing queue advancement, disabling preloading and cancelled source request")

        DramaAPI.shared.cancelledID = nil
        try await verifyPlaybackRetryAndTimer(detail: detail, root: root.appendingPathComponent("retry-timer"))
        print("PASS timed retry, denial and cancellation, persistent timer and sleep priority over a queued next item")
        try await verifyWatchTime(detail: detail, root: root.appendingPathComponent("watch-time"))
        print("PASS timed preview at 2x, full player handoff, scrubbing, background audio and PiP")
        try await verifyPortraitScrub(detail: detail, root: root.appendingPathComponent("portrait-scrub"))
        print("PASS portrait slider frame preview, release, cancellation, pause and episode changes")
        try await verifyFeedPlaybackHandoff(detail: detail, root: root.appendingPathComponent("feed"), movie: movie)
        print("PASS immersive feed reuses the same item and stream and returns the saved episode position")
        try await verifyFeedPlaybackMismatches(detail: detail, root: root.appendingPathComponent("fallback"), movie: movie)
        print("PASS immersive feed rejects mismatched episodes and quality and releases the unused media")
        try await verifyFeedAutoAdvance(detail: detail, root: root.appendingPathComponent("feed-auto"))
        print("PASS feed episode 2 advances once to episode 3 and stops on the finale after returning")

        try await verifyEpisodeWindow(root: root.appendingPathComponent("episode-window"))
        print("PASS current item priority, two/four/five complete episodes, manual jumps, queue advancement and pin cleanup")
        try await verifyRecommendationPreload(detail: detail, root: root.appendingPathComponent("recommendation"))
        print("PASS preloading, duplicate/in-flight handoff, quality, account and episode isolation")
        try await verifyRecentPreviews(detail: detail, root: root.appendingPathComponent("recent"))
        print("PASS backscroll, late history, changed position, eviction, pinned files and session reset")
        try await verifyPreviewNavigation(detail: detail, root: root.appendingPathComponent("navigation"))
        print("PASS feed navigation, media release, history removal and non-recommendation resume")

        try await verifySeasonAdvance(root: root.appendingPathComponent("seasons"))
        print("PASS sequential seasons, progress isolation, timer/PiP continuity, disabled autoplay and stale results")

        verifyLandscapeGestureRules()
        print("PASS landscape gesture rules, settings persistence and system status helpers")
        verifyPortraitEpisodeDirection()
        verifyPortraitHold()
        print("PASS portrait episode swipe distance, direction and flick thresholds")
    }

    private static func verifySeasonAdvance(root: URL) async throws {
        let app = AppModel(root: root)
        app.preloadNext = false
        let current = DramaDetail(drama: Drama(id: "82", title: "测试第二季", coverURL: "", summary: "", episodeCount: 2),
                                  episodes: [Episode(id: "821", index: 1, title: ""), Episode(id: "822", index: 2, title: "")])
        let next = DramaDetail(drama: Drama(id: "83", title: "测试第三季", coverURL: "", summary: "", episodeCount: 1),
                               episodes: [Episode(id: "831", index: 1, title: "")])
        let api = DramaAPI.shared
        defer { api.relatedWorks = [:]; api.previewDetail = nil }
        api.previewDetail = next
        api.relatedWorks["82"] = [RelatedWork(drama: next.drama, season: "第三季", upcoming: false, seasonNumber: 3)]
        app.library.record(drama: next.drama, episode: next.episodes[0], position: 2)
        var returns: [LibraryEntry] = []
        let request = PlaybackRequest(detail: current, index: 1, onClose: { returns.append($0) })
        func startFinale() async throws -> PlayerSession {
            let session = PlayerSession(request: request, app: app)
            session.start()
            try await until("season finale item") { session.player?.currentItem != nil }
            session.surfaceDisplayChanged(true)
            try await until("season finale playing") { session.rendered && session.isPlaying }
            return session
        }
        let session = try await startFinale()
        let player = session.player!
        session.beginHold()
        precondition(session.toggleSpeedLock())
        session.sleepTimer.setPresetMinutes(15)
        let deadline = session.sleepTimer.mode
        session.setPictureInPicture(true)
        session.surfaceDisplayChanged(false)
        await player.seek(to: CMTime(seconds: 8.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await until("third season starting") { session.detail.drama.id == "83" && session.isPlaying && session.rendered }
        precondition(session.lockedSpeed == nil && player.rate == app.speed)
        precondition(session.player === player && session.episode.id == "831" && player.currentTime().seconds >= 1.9)
        precondition(session.sleepTimer.mode == deadline && app.progress(for: "82")?.completed == true)
        precondition(app.progress(for: "83")?.episodeID == "831")
        session.stop()
        precondition(returns.count == 1 && returns.first?.id == "82" && returns.first?.completed == true)

        app.autoNext = false
        let disabled = try await startFinale()
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: disabled.player!.currentItem)
        try await until("disabled autoplay") { disabled.endMessage?.contains("详情页") == true }
        precondition(disabled.detail.drama.id == "82")
        disabled.stop()
        app.autoNext = true
        let timer = try await startFinale()
        timer.sleepTimer.setEndOfEpisode()
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: timer.player!.currentItem)
        try await until("sleep timer wins") { timer.endMessage?.contains("定时") == true }
        precondition(timer.detail.drama.id == "82" && !timer.sleepTimer.isActive)
        timer.stop()

        app.seasonDelay = .milliseconds(350)
        let stale = try await startFinale()
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: stale.player!.currentItem)
        try await until("pending season detail") { app.loadingSeason }
        stale.go(to: 0)
        try await until("manual selection overrides autoplay") { !app.loadingSeason && stale.rendered }
        precondition(stale.episode.id == "821")
        stale.stop()
        let expired = try await startFinale()
        expired.sleepTimer.setPresetMinutes(15)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: expired.player!.currentItem)
        try await until("timer expires during season lookup") { app.loadingSeason }
        expired.sleepTimer.refresh(now: Date().addingTimeInterval(901))
        try await until("season lookup finishes after expiry") { !app.loadingSeason }
        precondition(expired.detail.drama.id == "82" && expired.endMessage?.contains("定时") == true)
        expired.stop()

        let preview = FeedPreview(library: app.library)
        var advanced = [String]()
        let subscription = preview.seasonEnded.sink { finale in
            api.previewDetail = next
            preview.prepareNextSeason(after: finale, app: app) { advanced.append($0.drama.id) }
        }
        defer { subscription.cancel(); preview.stop() }
        let resume = LibraryEntry(drama: current.drama, episodeID: "822", episodeIndex: 2, position: 7, updatedAt: Date())
        for swipeAway in [true, false] {
            api.previewDetail = current
            preview.play(current.drama, resume: resume)
            try await until("preview on season finale") { preview.player?.currentItem?.status == .readyToPlay }
            preview.markRendered(for: preview.player!)
            try await until("preview requests third season") { app.loadingSeason }
            if swipeAway {
                preview.resetFeed()
                try await until("swipe cancels preview season switch") { !app.loadingSeason }
                precondition(advanced.isEmpty)
            } else {
                try await until("preview advances to next season") { !advanced.isEmpty }
                precondition(advanced == ["83"])
                preview.stop()
            }
        }
        api.relatedWorks["82"] = [RelatedWork(drama: next.drama, season: "第三季", upcoming: true, seasonNumber: 3)]
        let upcoming = try await startFinale()
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: upcoming.player!.currentItem)
        try await until("upcoming season") { upcoming.endMessage?.contains("待上线") == true }
        precondition(upcoming.detail.drama.id == "82")
        upcoming.stop()
        try await until("season media released") { MediaPreparer.shared.pins == 0 && ProgressivePlayback.openStreams == 0 }
    }

    private static func verifyPlaybackRetryAndTimer(detail: DramaDetail, root: URL) async throws {
        let api = DramaAPI.shared
        let app = AppModel(root: root)
        app.preloadNext = false
        let transient: [Error] = [MediaError.unavailable, MediaError.transport, MediaError.temporaryCDNFailure,
                                  URLError(.timedOut), URLError(.networkConnectionLost)]
        for failure in transient {
            precondition((0...3).map { PlaybackRetry.delay(for: failure, attempt: $0) } == [3, 6, 12, nil])
        }
        let terminal: [Error] = [MediaError.requestRefused, MediaError.invalidMedia, MediaError.unsupported,
                                 CancellationError(), URLError(.cancelled), DramaAPI.PlaybackRefusal(), PublicEpisodeSource.Failure()]
        for failure in terminal { precondition(PlaybackRetry.delay(for: failure, attempt: 0) == nil) }

        let session = PlayerSession(request: PlaybackRequest(detail: detail), app: app)
        defer { session.stop(); api.failures = [] }
        api.requests = []
        session.start()
        session.surfaceDisplayChanged(true)
        try await until("timer playback") { session.rendered && session.isPlaying }
        let player = session.player as! AVQueuePlayer
        player.isMuted = true
        let token = session.pauseTemporarily()
        precondition(token != nil)
        session.pause()
        session.resumeIfUnchanged(token)
        precondition(!session.playbackRequested && player.rate == 0, "Pause cancels a pending return")
        session.toggle()
        try await until("explicit resume before timer") { session.isPlaying }
        session.sleepTimer.setPresetMinutes(15)
        let deadline = session.sleepTimer.mode
        api.failures = [MediaError.unavailable]
        await player.seek(to: CMTime(seconds: 8.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await until("next source temporarily unavailable") { session.index == 1 && session.retrySeconds == 3 }
        precondition(session.error != nil && api.requests == ["1", "2"])
        try await until("automatic recovery") { session.isPlaying && session.rendered && session.error == nil }
        precondition(session.retrySeconds == nil && api.requests == ["1", "2", "2"])
        precondition(session.player === player && player.isMuted, "Recovery must preserve audio preferences")
        precondition(session.sleepTimer.mode == deadline && session.sleepTimer.remainingSeconds < 900)

        app.preloadNext = true
        session.preferencesChanged()
        try await until("prequeued finale") { player.items().count == 2 }
        session.sleepTimer.setEndOfEpisode()
        precondition(player.items().count == 1 && player.actionAtItemEnd == .pause)
        await player.seek(to: CMTime(seconds: 8.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await until("timer at boundary") { !session.sleepTimer.isActive && session.endMessage?.contains("定时") == true }
        precondition(session.index == 1 && player.rate == 0 && player.items().count == 1)

        app.preloadNext = false
        api.failures = [URLError(.timedOut), MediaError.requestRefused]
        session.load(index: 0, startAt: 1)
        try await until("retry pending before pause") { session.retrySeconds == 3 }
        session.pause()
        precondition(session.retrySeconds == nil && session.error != nil)
        session.retry()
        try await until("manual rejection") { session.error != nil && !session.preparing }
        precondition(session.retrySeconds == nil)
        api.failures = [MediaError.transport]
        session.retry()
        try await until("retry pending before switching") { session.retrySeconds == 3 }
        session.load(index: 1)
        try await until("new selection") { session.index == 1 && session.isPlaying && session.rendered }
        precondition(session.retrySeconds == nil)

        app.autoNext = false
        session.setPictureInPicture(true)
        session.surfaceDisplayChanged(false)
        func interrupt() {
            NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: player.currentItem,
                                            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: URLError(.timedOut)])
        }
        player.pause()
        // Dismiss PiP before the pause observation reaches PlayerSession.
        session.setPictureInPicture(false)
        precondition(!session.playbackRequested)
        interrupt()
        try await until("failure after leaving paused PiP") { session.error != nil }
        precondition(session.retrySeconds == nil && player.rate == 0)
        session.setPictureInPicture(true)
        session.retry()
        try await until("explicit recovery after leaving PiP") { session.isPlaying && session.rendered }
        player.pause()
        try await until("system PiP pause") { !session.isPlaying && !session.buffering }
        interrupt()
        try await until("failure while PiP is paused") { session.error != nil }
        precondition(session.retrySeconds == nil && player.rate == 0)
        session.retry()
        try await until("explicit PiP recovery") { session.isPlaying && session.rendered }
        session.sleepTimer.setPresetMinutes(15)
        interrupt()
        try await until("retry while PiP is playing") { session.retrySeconds == 3 }
        session.sleepTimer.refresh(now: Date().addingTimeInterval(901))
        precondition(!session.sleepTimer.isActive && session.retrySeconds == nil && player.rate == 0)
        precondition(session.endMessage?.contains("定时") == true)
        session.setPictureInPicture(false)
        let beforeStop = api.requests.count
        api.failures = [MediaError.transport]
        session.load(index: 0)
        try await until("retry pending before closing") { session.retrySeconds == 3 }
        session.stop()
        precondition(session.retrySeconds == nil && api.requests.count == beforeStop + 1)
        try await until("all retry resources released") { MediaPreparer.shared.pins == 0 && ProgressivePlayback.openStreams == 0 }
    }

    private static func verifyPortraitScrub(detail: DramaDetail, root: URL) async throws {
        let app = AppModel(root: root)
        app.preloadNext = false
        let session = PlayerSession(request: PlaybackRequest(detail: detail), app: app)
        defer { session.stop() }
        session.start()
        session.surfaceDisplayChanged(true)
        try await until("portrait slider ready") { session.rendered && session.isPlaying && session.duration > 8 }
        let player = session.player!
        session.pause()
        let saved = app.progress(for: detail.drama.id)?.position
        precondition(session.beginPortraitScrub())
        for time in [1, 3, 5, session.duration] { session.previewPortraitScrub(at: time) }
        try await until("latest preview near end") { player.currentTime().seconds > session.duration - 0.25 }
        precondition(session.index == 0 && session.scrubbing && player.rate == 0)
        precondition(app.progress(for: detail.drama.id)?.position == saved)
        session.previewPosition = 3.25
        session.setSeeking(false)
        try await until("paused slider release") {
            abs(player.currentTime().seconds - 3.25) < 0.01 && ProgressivePlayback.pausedStreams == 1
        }
        precondition(!session.scrubbing && player.rate == 0 && app.progress(for: detail.drama.id)?.position == 3.25)

        precondition(session.beginPortraitScrub())
        session.previewPortraitScrub(at: 6)
        try await until("paused slider preview") { player.currentTime().seconds > 5.7 }
        session.endDragSeek(from: session.position, commit: false)
        try await until("cancelled slider restores playback position") {
            abs(player.currentTime().seconds - 3.25) < 0.01 && ProgressivePlayback.pausedStreams == 1
        }
        session.toggle()
        try await until("playing before slider drag") { session.isPlaying }
        precondition(session.beginPortraitScrub())
        session.previewPortraitScrub(at: 7)
        session.previewPosition = 1
        session.setSeeking(false)
        try await until("playing release supersedes in-flight preview") {
            player.rate == app.speed && (1.05...2.5).contains(player.currentTime().seconds)
        }
        precondition(session.beginPortraitScrub())
        session.previewPortraitScrub(at: 5)
        session.pause()
        session.setSeeking(false)
        try await until("pause during slider drag takes priority") {
            abs(player.currentTime().seconds - 5) < 0.01 && ProgressivePlayback.pausedStreams == 1
        }
        precondition(player.rate == 0)
        precondition(session.beginPortraitScrub())
        session.previewPortraitScrub(at: 6)
        session.load(index: 1, startAt: 0, autoPlay: false)
        try await until("new episode ignores old preview") { session.rendered && session.index == 1 }
        precondition(!session.scrubbing && player.currentTime().seconds < 0.1 && player.rate == 0)
    }

    private static func verifyWatchTime(detail: DramaDetail, root: URL) async throws {
        let app = AppModel(root: root)
        let preview = FeedPreview(library: app.library)
        DramaAPI.shared.previewDetail = detail
        defer { preview.stop(); DramaAPI.shared.previewDetail = nil }
        app.playbackQuality = PlaybackQuality.normalize(UserDefaults.standard.string(forKey: "playbackQuality"))
        app.autoNext = false
        app.preloadNext = false
        app.backgroundPlayback = true
        preview.play(detail.drama)
        try await until("timed preview") { preview.player?.timeControlStatus == .playing }
        let player = preview.player!
        let previewTap = audioTap(player.currentItem)
        preview.markRendered(for: player)
        preview.beginHold()
        precondition(player.rate == 2)
        let store = WatchStatsStore.shared
        WatchTimeTracker.shared.clear()
        let start = DispatchTime.now().uptimeNanoseconds
        try await Task.sleep(for: .milliseconds(350))
        let handoff = preview.makeHandoff(for: detail, episodeID: "1", quality: app.playbackQuality)
        let elapsed = Int64((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        precondition(abs(store.total - elapsed) < 100, "2x preview must use elapsed time")
        let session = PlayerSession(request: PlaybackRequest(detail: detail, position: player.currentTime().seconds,
                                                            feedHandoff: handoff), app: app)
        defer { session.stop() }
        session.start()
        session.surfaceDisplayChanged(true)
        try await until("timed full player") { session.rendered && session.isPlaying && session.duration > 0 }
        precondition(session.player === player)
        precondition(audioTap(session.player?.currentItem) === previewTap, "Handoff replaced the preview tap")
        try await Task.sleep(for: .milliseconds(200))
        precondition(session.beginDragSeek())
        let beforeDrag = store.total
        precondition(beforeDrag >= elapsed + 100)
        try await Task.sleep(for: .milliseconds(200))
        session.endDragSeek(from: session.position, commit: false)
        session.setSceneActive(false)
        let beforeBackground = store.total
        precondition(beforeBackground - beforeDrag < 50)
        try await Task.sleep(for: .milliseconds(200))
        session.setPictureInPicture(true)
        precondition(store.total == beforeBackground && player.timeControlStatus == .playing)
        try await Task.sleep(for: .milliseconds(200))
        session.setPictureInPicture(false)
        precondition(store.total >= beforeBackground + 150)
        session.setSceneActive(true)
        session.pause()
        let paused = store.total
        try await Task.sleep(for: .milliseconds(150))
        session.stop()
        precondition(store.total == paused)
    }

    private static func verifyEpisodeWindow(root: URL) async throws {
        let api = DramaAPI.shared
        let media = MediaPreparer.shared
        let app = AppModel(root: root)
        app.speed = 0.75
        let ids = (1...11).map { String($0) }
        let album = DramaDetail(
            drama: Drama(id: "creator", title: "test", coverURL: "", summary: "", episodeCount: ids.count),
            episodes: ids.enumerated().map { Episode(id: $0.element, index: $0.offset + 1, title: "", isAlbumEpisode: true) })
        var downloadsBefore = media.downloads
        func checkThrough(_ number: Int) {
            let expected = Array(ids.prefix(number))
            precondition(api.requests == expected && api.albumRequests == expected,
                         "Each episode should have one creator-catalogue lookup")
            precondition(Array(media.preparedEpisodeIDs.dropFirst(downloadsBefore)) == Array(expected.dropFirst()),
                         "Only future episodes require a complete file download, once per episode")
            precondition(ProgressivePlayback.openedEpisodeIDs == ["1"], "Never reopen an already prepared episode")
        }

        // With auto-next off, complete the playing stream before fetching four
        // files. Do not attach a second decoder just because the files exist.
        app.autoNext = false
        api.requests = []
        api.albumRequests = []
        ProgressivePlayback.initialProgress = 0.2
        ProgressivePlayback.holdFill = true
        ProgressivePlayback.fillPositions = []
        ProgressivePlayback.openedEpisodeIDs = []
        let manual = PlayerSession(request: PlaybackRequest(detail: album), app: app)
        defer {
            manual.stop()
            ProgressivePlayback.holdFill = false
            ProgressivePlayback.initialProgress = 1
            ProgressivePlayback.fillPositions = []
            ProgressivePlayback.openedEpisodeIDs = []
        }
        manual.start()
        manual.surfaceDisplayChanged(true)
        try await until("current episode filling first") {
            manual.rendered && manual.isPlaying && !ProgressivePlayback.fillPositions.isEmpty
        }
        let manualQueue = manual.player as! AVQueuePlayer
        precondition(manualQueue.currentItem?.preferredForwardBufferDuration == PlaybackBufferPolicy.bufferSeconds)
        for _ in 0..<3 { manual.preferencesChanged() }
        precondition(ProgressivePlayback.fillPositions.count == 1 && ProgressivePlayback.fillPositions[0] >= 0)
        precondition(manual.progress < 1 && manual.bufferedEpisodes == 0 && media.pins == 0)
        checkThrough(1)
        ProgressivePlayback.holdFill = false
        try await until("four future files ready") { manual.bufferedEpisodes == 4 && media.pins == 4 }
        precondition(manual.progress == 1 && manualQueue.items().count == 1)
        checkThrough(5)

        // Extend an already full four-file window without downloading it again.
        app.preloadDepth = 5
        for _ in 0..<3 { manual.preferencesChanged() }
        try await until("five future files ready") { manual.bufferedEpisodes == 5 && media.pins == 5 }
        checkThrough(6)
        // Jump to 5 from the first window, then advance to 6. The sixth pin
        // belongs to the playing file and never counts as future content.
        for episode in 5...6 {
            manual.load(index: episode - 1)
            try await until("jump and refill five files") {
                manual.index == episode - 1 && manual.rendered && manual.isPlaying && manual.bufferedEpisodes == 5
                    && media.pins == 6 && ProgressivePlayback.openStreams == 0
            }
            precondition(manualQueue.items().count == 1 && manual.progress == 1)
            checkThrough(episode + 5)
        }
        app.preloadDepth = 2
        manual.preferencesChanged()
        try await until("shorter window") { manual.bufferedEpisodes == 2 && media.pins == 3 }
        app.preloadNext = false
        manual.preferencesChanged()
        try await until("disable without evicting current item") { manual.bufferedEpisodes == 0 && media.pins == 1 }
        precondition(manual.isPlaying && manualQueue.currentItem != nil)
        checkThrough(11)
        manual.stop()
        try await until("manual session released") { media.pins == 0 && ProgressivePlayback.openStreams == 0 }

        // Enable auto-next with a two-file window. Only the immediate successor
        // is queued. Both natural and manual advancement must reuse the files.
        api.requests = []
        api.albumRequests = []
        downloadsBefore = media.downloads
        ProgressivePlayback.initialProgress = 1
        ProgressivePlayback.openedEpisodeIDs = []
        app.preloadNext = true
        app.autoNext = true
        let auto = PlayerSession(request: PlaybackRequest(detail: album), app: app)
        defer { auto.stop() }
        auto.start()
        auto.surfaceDisplayChanged(true)
        try await until("two ready but only next queued") {
            auto.isPlaying && auto.rendered && auto.bufferedEpisodes == 2 && (auto.player as? AVQueuePlayer)?.items().count == 2
        }
        let queue = auto.player as! AVQueuePlayer
        let next = queue.items()[1]
        precondition(queue.automaticallyWaitsToMinimizeStalling && media.pins == 2)
        precondition(audioTap(queue.currentItem) !== audioTap(next))
        checkThrough(3)
        await queue.seek(to: CMTime(seconds: 8.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await until("natural advance and rolling refill") {
            auto.index == 1 && auto.isPlaying && auto.rendered && queue.currentItem === next
                && auto.bufferedEpisodes == 2 && queue.items().count == 2 && media.pins == 3
        }
        checkThrough(4)
        auto.load(index: 2)
        try await until("manual selection of queue head") {
            auto.index == 2 && auto.isPlaying && auto.rendered && auto.bufferedEpisodes == 2
                && queue.items().count == 2 && media.pins == 3
        }
        checkThrough(5)
        precondition(queue.automaticallyWaitsToMinimizeStalling && ProgressivePlayback.openStreams == 0)
        auto.stop()
        try await until("automatic session released") { media.pins == 0 && ProgressivePlayback.openStreams == 0 }
    }

    private static func verifyRecommendationPreload(detail: DramaDetail, root: URL) async throws {
        let api = DramaAPI.shared
        let app = AppModel(root: root)
        app.autoNext = false
        app.preloadNext = false
        let quality = PlaybackQuality.normalize(UserDefaults.standard.string(forKey: "playbackQuality"))
        app.playbackQuality = quality
        let preloads = app.recommendationPreloads
        let resume = LibraryEntry(drama: detail.drama, episodeID: "2", episodeIndex: 2, position: 3, updatedAt: Date())
        api.previewDetail = detail
        api.requests = []
        ProgressivePlayback.warmPositions = []
        defer { preloads.clear(); api.previewDetail = nil; api.trackDelay = nil }
        await preloads.request(detail.drama, owner: nil, quality: quality, resume: resume)
        await preloads.request(detail.drama, owner: nil, quality: quality, resume: resume)
        try await until("warm resume position") { ProgressivePlayback.warmPositions == [3] }
        precondition(api.requests == ["2"] && preloads.cachedDetail(for: "demo", owner: nil) != nil)
        precondition(preloads.cachedDetail(for: "demo", owner: "different") == nil)
        let session = PlayerSession(request: PlaybackRequest(detail: detail, index: 1, position: 3), app: app)
        session.start()
        try await until("full player takes recommendation") { session.player?.currentItem?.status == .readyToPlay }
        session.surfaceDisplayChanged(true)
        try await until("preloaded item plays") { session.isPlaying && session.position >= 3 }
        audioTap(session.player?.currentItem)
        precondition(api.requests == ["2"] && preloads.cachedDetail(for: "demo", owner: nil) == nil)
        session.stop()
        try await until("full recommendation released") { ProgressivePlayback.openStreams == 0 }

        var completed = resume
        completed.completed = true
        api.trackDelay = .milliseconds(120)
        await preloads.request(detail.drama, owner: nil, quality: quality, resume: completed)
        try await until("preload in flight") { api.requests == ["2", "3"] }
        let preview = FeedPreview(library: app.library)
        preview.play(detail.drama, resume: completed, recommendations: preloads)
        try await until("in-flight preview") { preview.player?.currentItem?.status == .readyToPlay }
        audioTap(preview.player?.currentItem)
        precondition(api.requests == ["2", "3"] && preview.episodeID == "3" && preview.position < 1)
        preview.resetFeed()
        try await until("in-flight released") { ProgressivePlayback.openStreams == 0 }
        api.trackDelay = nil
        for n in 0...2 {
            await preloads.request(detail.drama, owner: "a", quality: "720p", resume: resume)
            try await until("slot ready") { ProgressivePlayback.openStreams == 1 }
            let wrong = await preloads.take(detail.drama, owner: n == 0 ? "b" : "a", quality: n == 1 ? "1080p" : "720p",
                                            resume: n == 2 ? completed : resume)
            precondition(wrong == nil)
            try await until("discard mismatch") { ProgressivePlayback.openStreams == 0 }
        }
        for id in ["a", "b", "c"] {
            let card = Drama(id: id, title: id, coverURL: "", summary: "", episodeCount: 1)
            api.previewDetail = DramaDetail(drama: card, episodes: [Episode(id: id, index: 1, title: "")])
            await preloads.request(card, owner: nil, quality: quality, resume: nil)
            try await until("next preloaded") { api.requests.last == id }
        }
        try await until("at most two recommendations") { ProgressivePlayback.openStreams == 2 }
        precondition(preloads.cachedDetail(for: "a", owner: nil) == nil)
        preloads.clear(keeping: "b")
        try await until("only selected recommendation") { ProgressivePlayback.openStreams == 1 }
        preloads.clear()
        try await until("preloading disabled") { ProgressivePlayback.openStreams == 0 }
    }

    private static func verifyRecentPreviews(detail: DramaDetail, root: URL) async throws {
        let api = DramaAPI.shared
        let preloads = RecommendationPreloads()
        let library = LibraryStore(directory: root)
        let preview = FeedPreview(library: library)
        let other = Drama(id: "other", title: "test", coverURL: "", summary: "", episodeCount: 1, firstEpisodeVID: "other-1")
        let second = DramaDetail(drama: other, episodes: [Episode(id: "other-1", index: 1, title: "")])
        let quality = PlaybackQuality.normalize(UserDefaults.standard.string(forKey: "playbackQuality"))
        var saved = LibraryEntry(drama: detail.drama, episodeID: "2", episodeIndex: 2, position: 1, updatedAt: Date())
        defer { preview.resetFeed(); preloads.clear(); api.previewDetail = nil; MediaPreparer.shared.cachedEpisodeID = nil }
        func show(_ series: DramaDetail, resume: LibraryEntry? = nil) async throws {
            api.previewDetail = series
            preview.play(series.drama, resume: resume, recommendations: preloads)
            try await until("card ready") { preview.player?.currentItem?.status == .readyToPlay }
            audioTap(preview.player?.currentItem)
            preview.markRendered(for: preview.player!)
            try await until("card displayed") { preview.rendered && preview.position > 0 }
            if !preview.paused { preview.toggle() }
        }
        api.requests = []
        MediaPreparer.shared.cachedEpisodeID = "other-1"
        api.previewDetail = detail
        preview.play(detail.drama, recommendations: preloads)
        try await show(detail, resume: saved)
        precondition(preview.episodeID == "2" && preview.position >= 1)
        await preview.player!.seek(to: CMTime(seconds: 4, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await show(second)
        precondition(MediaPreparer.shared.pins == 1)
        let before = api.requests
        api.previewDetail = detail
        await preloads.request(detail.drama, owner: nil, quality: quality, resume: saved, recent: preview.recent)
        precondition(preloads.cachedDetail(for: detail.drama.id, owner: nil) == nil)
        saved.updatedAt = Date()
        try await show(detail, resume: saved)
        precondition(abs(preview.position - 4) < 0.5 && api.requests == before && MediaPreparer.shared.pins == 0)
        try await show(second)
        saved.position = 2
        try await show(detail, resume: saved)
        precondition(abs(preview.position - 2) < 0.5 && api.requests == before)
        let stale = preview.player!
        await stale.seek(to: CMTime(seconds: 5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: stale.currentItem)
        try await until("expired source reloaded") {
            preview.player !== stale && preview.player?.currentItem?.status == .readyToPlay
        }
        preview.markRendered(for: preview.player!)
        try await until("recovered preview shows latest position") { preview.rendered && preview.position >= 4.95 }
        preview.toggle()
        precondition(api.requests.count == before.count + 1)
        try await show(second)
        preview.recent.clearMedia()
        try await show(detail, resume: saved)
        precondition(abs(preview.position - 5) < 0.5 && api.requests.count == before.count + 2)
        preview.resetFeed()
        try await until("parked files released") { MediaPreparer.shared.pins == 0 && ProgressivePlayback.openStreams == 0 }
        precondition(preview.recent.position(detail.drama.id, episodeID: "2", owner: nil, quality: quality, resume: saved) == nil)

        let recent = RecentFeedPreviews()
        let track = VideoTrack(url: api.movie, spadeA: "", encrypted: false, definition: quality)
        let stream = ProgressivePlayback.open(track: track, episodeID: "2")
        recent.remember(detail.drama, owner: nil, quality: quality, resume: saved,
                        source: FeedSource(detail: detail, episodeID: "2", stream: stream, file: nil), position: 4, ended: false)
        stream.resident = false
        let missing = await recent.take(detail.drama, owner: nil, quality: quality, resume: saved)
        precondition(missing == nil)
        var legacy = saved
        legacy.episodeID = ""
        precondition(recent.position(detail.drama.id, episodeID: "2", owner: nil, quality: quality, resume: legacy) == 4)
        precondition(recent.position(detail.drama.id, episodeID: "2", owner: "other", quality: quality, resume: saved) == nil)
        try await until("evicted stream released") { ProgressivePlayback.openStreams == 0 }
    }

    private static func verifyPreviewNavigation(detail: DramaDetail, root: URL) async throws {
        let app = AppModel(root: root)
        let library = app.library
        let preview = FeedPreview(library: library)
        let preloads = RecommendationPreloads()
        let quality = PlaybackQuality.normalize(UserDefaults.standard.string(forKey: "playbackQuality"))
        app.playbackQuality = quality
        app.preloadNext = false
        let drama = detail.drama
        DramaAPI.shared.previewDetail = detail
        defer { preview.resetFeed(); DramaAPI.shared.previewDetail = nil; MediaPreparer.shared.cachedEpisodeID = nil }
        func show(_ entry: LibraryEntry?, recommendations: RecommendationPreloads? = nil) async throws {
            preview.play(drama, resume: entry, recommendations: recommendations)
            try await until("return player ready") { preview.player?.currentItem?.status == .readyToPlay }
            preview.markRendered(for: preview.player!)
            try await until("return seek complete") { preview.rendered && preview.position > 0 }
            preview.toggle()
        }
        func leave(at seconds: Double) async throws {
            let player = preview.player!
            await player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            preview.leavePage()
            preview.leavePage() // Both tab selection and disappearance can trigger cleanup.
            precondition(preview.player == nil && player.items().isEmpty)
            try await until("navigation released media") { MediaPreparer.shared.pins == 0 && ProgressivePlayback.openStreams == 0 }
        }

        try await show(nil, recommendations: preloads)
        try await leave(at: 4)
        precondition(library.history.isEmpty)
        preview.play(drama, recommendations: preloads)
        let pending = preview.resumeEntry(in: detail, saved: nil)
        precondition(preview.player == nil && pending?.episodeID == "1" && abs((pending?.position ?? 0) - 4) < 0.5)
        preview.leavePage() // A second navigation before the first frame must not replace the offset with zero.
        try await show(nil, recommendations: preloads)
        precondition(preview.episodeID == "1" && abs(preview.position - 4) < 0.5)

        // Dismiss the full player before it records a first frame, then navigate away from the feed again.
        let original = preview.player!
        let position = preview.resumeEntry(in: detail, saved: nil)!.position
        let handoff = preview.makeHandoff(for: detail, episodeID: "1", quality: quality)
        let session = PlayerSession(request: PlaybackRequest(detail: detail, position: position, feedHandoff: handoff), app: app)
        session.start()
        precondition(!session.rendered && session.player === original)
        session.stop()
        try await show(nil, recommendations: preloads)
        precondition(preview.player === original && library.history.isEmpty)
        try await leave(at: 5)
        library.clearVisibleHistory([], owner: "another-account")
        let latest = preview.recent.position(drama.id, episodeID: "1", owner: nil, quality: quality, resume: nil)
        precondition(abs((latest ?? 0) - 5) < 0.5)
        library.clearVisibleHistory([], owner: nil)
        try await show(nil, recommendations: preloads)
        precondition(preview.position < 1)

        preview.resetFeed()
        MediaPreparer.shared.cachedEpisodeID = "2"
        library.record(drama: drama, episode: detail.episodes[1], position: 1)
        library.toggleFavorite(drama)
        let saved = library.history[0]
        try await show(saved)
        try await leave(at: 4)
        precondition(library.history == [saved])
        precondition(preview.recent.position(drama.id, episodeID: "1", owner: nil, quality: quality, resume: saved) == nil)
        precondition(preview.recent.position(drama.id, episodeID: "2", owner: nil, quality: "different", resume: saved) == nil)
        try await show(saved)
        precondition(preview.episodeID == "2" && abs(preview.position - 4) < 0.5)
        try await leave(at: 5)
        library.updatePosition(dramaID: drama.id, episodeID: "2", position: 2)
        preview.play(drama, resume: library.history[0])
        precondition(preview.resumeEntry(in: detail, saved: library.history[0]) == library.history[0])
        try await show(library.history[0])
        precondition(abs(preview.position - 2) < 0.5)
        try await leave(at: 6)
        library.removeFromVisibleHistory(library.history[0], owner: nil)
        try await show(library.progress(for: drama.id)) // The favorite still carries the same full-player progress.
        precondition(abs(preview.position - 2) < 0.5)
    }

    private static func verifyFeedAutoAdvance(detail: DramaDetail, root: URL) async throws {
        DramaAPI.shared.previewDetail = detail
        let app = AppModel(root: root)
        let suite = "hongguo.feed.sound.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let sound = PlaybackSound(defaults: defaults)
        sound.setDefaultMuted(true)
        let preview = FeedPreview(library: app.library, sound: sound)
        var advances: [(detail: DramaDetail, completed: LibraryEntry)] = []
        let subscription = preview.autoAdvance.sink { advances.append($0) }
        defer { subscription.cancel(); preview.stop(); DramaAPI.shared.previewDetail = nil }

        let resume = LibraryEntry(drama: detail.drama, episodeID: "2", episodeIndex: 2, position: 8, updatedAt: Date())
        preview.play(detail.drama, resume: resume)
        try await until("feed preview ready") { preview.player?.currentItem?.status == .readyToPlay }
        precondition(preview.player!.isMuted)
        sound.toggleSound()
        precondition(!preview.player!.isMuted)
        let second = preview.player!.currentItem!
        preview.markRendered(for: preview.player!)
        try await until("natural preview completion") { !advances.isEmpty }
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: second)
        try await Task.sleep(for: .milliseconds(80))
        let (series, completed) = advances[0]
        precondition(advances.count == 1 && completed.episodeID == "2" && completed.completed && completed.position == 0)
        let next = completed.resumeIndex(in: series.episodes)!
        precondition(series.drama.id == detail.drama.id && series.episodes[next].id == "3")

        app.playbackQuality = PlaybackQuality.normalize(UserDefaults.standard.string(forKey: "playbackQuality"))
        let handoff = preview.makeHandoff(for: series, episodeID: series.episodes[next].id, quality: app.playbackQuality)
        let request = PlaybackRequest(detail: series, index: next, feedHandoff: handoff)
        let session = PlayerSession(request: request, app: app, sound: sound)
        session.start()
        try await until("next episode loaded") { session.player?.currentItem?.status == .readyToPlay }
        session.surfaceDisplayChanged(true)
        try await until("next episode playing") { session.rendered && session.isPlaying }
        let third = session.player!
        precondition(!third.isMuted)
        sound.toggleSound()
        precondition(third.isMuted)
        session.stop()
        preview.play(detail.drama, resume: app.library.progress(for: detail.drama.id))
        precondition(preview.player === third && preview.episodeID == "3" && third.isMuted)
        sound.toggleSound()
        precondition(!third.isMuted)
        preview.markRendered(for: third)
        await third.seek(to: CMTime(seconds: 8.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await until("finale ends on feed") { preview.ended }
        precondition(advances.count == 1 && preview.paused)
        preview.leavePage()
        preview.play(detail.drama, resume: app.library.progress(for: detail.drama.id))
        try await until("finale returns paused") { preview.player?.currentItem?.status == .readyToPlay }
        precondition(advances.count == 1 && preview.ended && preview.paused)
    }

    private static func makeFeedMedia(episodeID: String, quality: String, movie: URL) -> FeedPlaybackMedia {
        let track = VideoTrack(url: movie, spadeA: "", encrypted: false, definition: quality)
        let stream = ProgressivePlayback.open(track: track, episodeID: episodeID)
        let item = AVPlayerItem(asset: stream.asset)
        let player = AVQueuePlayer(items: [item])
        player.actionAtItemEnd = .pause
        return FeedPlaybackMedia(player: player, item: item, episodeID: episodeID, quality: quality,
                                 stream: stream, pinnedURL: nil)
    }

    private static func verifyFeedPlaybackHandoff(detail: DramaDetail, root: URL, movie: URL) async throws {
        let app = AppModel(root: root)
        app.preloadNext = false
        app.autoNext = false
        let requests = DramaAPI.shared.requests
        let media = makeFeedMedia(episodeID: "2", quality: app.playbackQuality, movie: movie)
        try await until("feed item ready") { media.item.status == .readyToPlay }
        let start = CMTime(seconds: 2.5, preferredTimescale: 600)
        let positioned = await media.player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
        precondition(positioned)

        var returned: [(FeedPlaybackMedia, LibraryEntry)] = []
        let handoff = FeedPlaybackHandoff(media: media) { media, progress in
            returned.append((media, progress))
            return true
        }
        let request = PlaybackRequest(detail: detail, index: 1, position: start.seconds, feedHandoff: handoff)
        let session = PlayerSession(request: request, app: app)
        session.start()
        session.surfaceDisplayChanged(true)
        try await until("full player continues the feed item") {
            session.isPlaying && session.rendered && media.player.currentTime().seconds > start.seconds + 0.1
        }
        precondition(session.player === media.player && session.player?.currentItem === media.item)
        precondition(DramaAPI.shared.requests == requests && ProgressivePlayback.openStreams == 1)

        session.stop()
        session.stop()
        precondition(returned.count == 1)
        let (returnedMedia, progress) = returned[0]
        precondition(returnedMedia.player === media.player && returnedMedia.item === media.item && returnedMedia.stream === media.stream)
        precondition(media.player.currentItem === media.item && media.player.rate == 0)
        precondition(progress.episodeID == "2" && progress.position > start.seconds)
        let saved = app.library.progress(for: detail.drama.id)
        precondition(saved?.episodeID == progress.episodeID && abs((saved?.position ?? 0) - progress.position) < 0.1)
        precondition(ProgressivePlayback.openStreams == 1)

        let quickHandoff = FeedPlaybackHandoff(media: returnedMedia) { media, closingProgress in
            precondition(media.player === returnedMedia.player && media.item === returnedMedia.item)
            returned.append((media, closingProgress))
            return true
        }
        let quickRequest = PlaybackRequest(detail: detail, index: 1, position: progress.position, feedHandoff: quickHandoff)
        let quickSession = PlayerSession(request: quickRequest, app: app)
        quickSession.start()
        precondition(!quickSession.rendered)
        quickSession.stop()
        precondition(returned.count == 2 && app.library.progress(for: detail.drama.id) == saved)

        // A newer resume position must be applied before the already-ready layer can record a frame.
        let nextHandoff = FeedPlaybackHandoff(media: returned[1].0) { _, _ in false }
        let updatedPosition = 5.0
        let nextRequest = PlaybackRequest(detail: detail, index: 1, position: updatedPosition, feedHandoff: nextHandoff)
        let reopened = PlayerSession(request: nextRequest, app: app)
        reopened.start()
        reopened.surfaceDisplayChanged(true)
        precondition(!reopened.rendered && app.library.progress(for: detail.drama.id) == saved)
        try await until("newer resume position applied before rendering") {
            reopened.rendered && media.player.currentTime().seconds >= updatedPosition
        }
        precondition(reopened.player === media.player && DramaAPI.shared.requests == requests)
        precondition((app.library.progress(for: detail.drama.id)?.position ?? 0) >= updatedPosition)
        reopened.stop()
        try await until("returned stream released") { ProgressivePlayback.openStreams == 0 }
    }

    private static func verifyFeedPlaybackMismatches(detail: DramaDetail, root: URL, movie: URL) async throws {
        let app = AppModel(root: root)
        app.preloadNext = false
        app.autoNext = false
        for (episodeID, quality) in [("1", app.playbackQuality), ("2", "720p")] {
            let media = makeFeedMedia(episodeID: episodeID, quality: quality, movie: movie)
            try await until("mismatched feed item ready") { media.item.status == .readyToPlay }
            let handoff = FeedPlaybackHandoff(media: media) { _, _ in false }
            let requests = DramaAPI.shared.requests
            let request = PlaybackRequest(detail: detail, index: 1, feedHandoff: handoff)
            let session = PlayerSession(request: request, app: app)
            session.start()
            try await until("replacement for mismatched feed item") { session.player?.currentItem != nil }
            precondition(session.player !== media.player && session.player?.currentItem !== media.item)
            precondition(DramaAPI.shared.requests == requests + ["2"])
            try await until("mismatched item released") { media.player.currentItem == nil && ProgressivePlayback.openStreams == 1 }
            session.stop()
            try await until("uncached replacement released") { ProgressivePlayback.openStreams == 0 }
        }
    }

    private static func verifyPortraitHold() {
        var hold = PlayerGestureRules.PortraitHold()
        func move(_ x: Double, _ y: Double, canSeek: Bool = true) -> PlayerGestureRules.PortraitHold.Action? {
            hold.move(dx: x, dy: y, width: 400, canSeek: canSeek)
        }
        precondition(move(15, 1) == nil)
        precondition(move(116, 58) == .seek(0.25))
        precondition(move(10, 90) == .seek(0))
        precondition(move(-216, 160) == .seek(-0.5))
        precondition(hold.seekFraction == -0.5)
        precondition(PlayerSession.dragSeekTarget(start: 120, duration: 600, fraction: -0.5) == 30)
        precondition(PlayerSession.dragSeekTarget(start: 100, duration: 120, fraction: 0.25) == 119)
        precondition(PlayerSession.dragSeekTarget(start: 10, duration: 120, fraction: -0.25) == 0)
        hold = .init()
        precondition(move(10, 20) == nil && move(140, 50) == nil)
        precondition(move(20, 56) == .toggleSpeedLock)
        precondition(move(20, 100) == nil && move(120, 0) == nil && hold.seekFraction == nil)
        for (dx, dy) in [(0.0, -20.0), (28.0, 18.0), (80.0, 0.0)] {
            hold = .init()
            precondition(move(dx, dy, canSeek: dx != 80) == nil)
            precondition(move(120, 0) == nil && move(0, 100) == nil)
        }
        print("PASS portrait hold axis, seek offset, edge exclusion and one speed lock per gesture")
    }

    private static func verifyPortraitEpisodeDirection() {
        // Slow swipes of 15–20% of the portrait page height should switch episodes.
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 0, dy: -120, velocity: 0, height: 800) == 1)
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 20, dy: -160, velocity: -35, height: 800) == 1)
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 20, dy: 120, velocity: 0, height: 800) == -1)

        // Fast release can finish a real flick but cannot turn a tiny movement into a swipe.
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 3, dy: -23, velocity: -1_500, height: 800) == 0)
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 3, dy: -24, velocity: -500, height: 800) == 1)
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 3, dy: 34, velocity: 500, height: 800) == -1)

        // An opposite release velocity cannot undo or reverse the direction of the drag.
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 12, dy: -120, velocity: 1_500, height: 800) == 1)
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 12, dy: -52, velocity: 1_700, height: 800) == 0)
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 165, dy: -120, velocity: -900, height: 800) == 0)

        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 0, dy: -47, velocity: 0, height: 320) == 0)
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 0, dy: -48, velocity: 0, height: 320) == 1)
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 0, dy: 119, velocity: 0, height: 1_200) == 0)
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 0, dy: 120, velocity: 0, height: 1_200) == -1)
        precondition(PlayerGestureRules.portraitEpisodeDirection(dx: 0, dy: -120, velocity: 0, height: 0) == 0)
    }

    private static func verifyLandscapeGestureRules() {
        let suite = "com.hongguo.test.gestures.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Unable to create test UserDefaults") }
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = PlayerGestureSettings.load(from: defaults)
        precondition(initial.leftVertical == .brightness)
        precondition(initial.middleVertical == .switchEpisode)
        precondition(initial.rightVertical == .volume)
        precondition(initial.horizontal == .seek)
        precondition(initial.hasAnyEnabled)

        let swapped = PlayerGestureSettings(leftVertical: .volume, middleVertical: .none, rightVertical: .brightness, horizontal: .none)
        swapped.store(in: defaults)
        precondition(PlayerGestureSettings.load(from: defaults) == swapped)

        // Two-region preferences keep both custom actions and the horizontal assignment.
        defaults.removeObject(forKey: PlayerGestureSettings.middleVerticalKey)
        precondition(PlayerGestureSettings.load(from: defaults) == PlayerGestureSettings(
            leftVertical: .volume, middleVertical: .switchEpisode, rightVertical: .brightness, horizontal: .none))

        defaults.set(LandscapeVerticalGesture.none.rawValue, forKey: PlayerGestureSettings.leftVerticalKey)
        defaults.set(LandscapeVerticalGesture.none.rawValue, forKey: PlayerGestureSettings.rightVerticalKey)
        let disabled = PlayerGestureSettings.load(from: defaults)
        precondition(disabled.middleVertical == .none)
        precondition(!disabled.hasAnyEnabled)
        var middleOnly = disabled
        middleOnly.middleVertical = .switchEpisode
        middleOnly.store(in: defaults)
        precondition(PlayerGestureSettings.load(from: defaults) == middleOnly)
        precondition(middleOnly.hasAnyEnabled)

        defaults.set("invalid", forKey: PlayerGestureSettings.leftVerticalKey)
        defaults.set("invalid", forKey: PlayerGestureSettings.middleVerticalKey)
        defaults.set("invalid", forKey: PlayerGestureSettings.rightVerticalKey)
        defaults.set("invalid", forKey: PlayerGestureSettings.horizontalKey)
        precondition(PlayerGestureSettings.load(from: defaults) == PlayerGestureSettings())

        precondition(PlayerGestureRules.mayStartLandscapeDrag(downX: 500, downY: 200, width: 1000, height: 400, leftEdge: 40, rightEdge: 40, topEdge: 60, bottomEdge: 40))
        precondition(!PlayerGestureRules.mayStartLandscapeDrag(downX: 20, downY: 200, width: 1000, height: 400, leftEdge: 40, rightEdge: 40, topEdge: 60, bottomEdge: 40))
        precondition(!PlayerGestureRules.mayStartLandscapeDrag(downX: 980, downY: 200, width: 1000, height: 400, leftEdge: 40, rightEdge: 40, topEdge: 60, bottomEdge: 40))
        precondition(!PlayerGestureRules.mayStartLandscapeDrag(downX: 500, downY: 30, width: 1000, height: 400, leftEdge: 40, rightEdge: 40, topEdge: 60, bottomEdge: 40))
        precondition(!PlayerGestureRules.mayStartLandscapeDrag(downX: 500, downY: 380, width: 1000, height: 400, leftEdge: 40, rightEdge: 40, topEdge: 60, bottomEdge: 40))

        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 200, width: 1000, dx: 10, dy: -60, settings: initial) == .brightness)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 800, width: 1000, dx: 10, dy: -60, settings: initial) == .volume)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 200, width: 1000, dx: 80, dy: 12, settings: initial) == .horizontalSeek)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 299, width: 900, dx: 2, dy: -60, settings: initial) == .brightness)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 300, width: 900, dx: 2, dy: -60, settings: initial) == .switchEpisode)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 599, width: 900, dx: 2, dy: 60, settings: initial) == .switchEpisode)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 600, width: 900, dx: 2, dy: 60, settings: initial) == .volume)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 450, width: 900, dx: 60, dy: 2, settings: initial) == .horizontalSeek)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 800, width: 900, dx: -60, dy: 2, settings: initial) == .horizontalSeek)

        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 250, width: 1000, dx: 0, dy: 50, settings: swapped) == .volume)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 500, width: 1000, dx: 0, dy: 50, settings: swapped) == nil)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 750, width: 1000, dx: 0, dy: -50, settings: swapped) == .brightness)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 500, width: 1000, dx: 90, dy: 10, settings: swapped) == nil)

        let leftDisabled = PlayerGestureSettings(leftVertical: .none, rightVertical: .volume, horizontal: .seek)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 200, width: 1000, dx: 4, dy: -50, settings: leftDisabled) == nil)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 800, width: 1000, dx: 4, dy: -50, settings: leftDisabled) == .volume)

        let switchLeft = PlayerGestureSettings(leftVertical: .switchEpisode, rightVertical: .volume, horizontal: .seek)
        let switchRight = PlayerGestureSettings(leftVertical: .none, rightVertical: .switchEpisode, horizontal: .none)
        for settings in [switchLeft, switchRight] {
            settings.store(in: defaults)
            precondition(PlayerGestureSettings.load(from: defaults) == settings)
            precondition(settings.hasAnyEnabled)
        }
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 200, width: 1000, dx: 5, dy: -50, settings: switchLeft) == .switchEpisode)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 800, width: 1000, dx: 5, dy: -50, settings: switchLeft) == .volume)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 200, width: 1000, dx: 80, dy: -15, settings: switchLeft) == .horizontalSeek)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 200, width: 1000, dx: 5, dy: 50, settings: switchRight) == nil)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 800, width: 1000, dx: 5, dy: 50, settings: switchRight) == .switchEpisode)
        precondition(PlayerGestureRules.resolveLandscapeGestureKind(downX: 800, width: 1000, dx: -80, dy: 15, settings: switchRight) == nil)

        // At 400 points tall, the projected drag must reach 120 points in either direction.
        precondition(PlayerGestureRules.episodeDirection(translation: -120, velocity: 0, height: 400) == 1)
        precondition(PlayerGestureRules.episodeDirection(translation: 120, velocity: 0, height: 400) == -1)
        precondition(PlayerGestureRules.episodeDirection(translation: -119, velocity: 0, height: 400) == 0)
        precondition(PlayerGestureRules.episodeDirection(translation: 119, velocity: 0, height: 400) == 0)
        precondition(PlayerGestureRules.episodeDirection(translation: -120, velocity: 0, height: 800) == 0)
        precondition(PlayerGestureRules.episodeDirection(translation: -30, velocity: -500, height: 400) == 1)
        precondition(PlayerGestureRules.episodeDirection(translation: 30, velocity: 500, height: 400) == -1)
        precondition(PlayerGestureRules.episodeDirection(translation: 150, velocity: -500, height: 400) == 0)

        precondition(abs(PlayerGestureRules.adjustedVerticalLevel(startLevel: 0.5, totalDy: -65, containerHeight: 400, maxSpan: 360) - 0.75) < 0.001)
        precondition(abs(PlayerGestureRules.adjustedVerticalLevel(startLevel: 0.5, totalDy: 65, containerHeight: 400, maxSpan: 360) - 0.25) < 0.001)
        precondition(PlayerGestureRules.adjustedVerticalLevel(startLevel: 0.8, totalDy: -500, containerHeight: 400, maxSpan: 360) == 1)
        precondition(PlayerGestureRules.adjustedVerticalLevel(startLevel: 0.2, totalDy: 500, containerHeight: 400, maxSpan: 360) == 0)
        precondition(PlayerGestureRules.adjustedVerticalLevel(startLevel: 0.5, totalDy: -180, containerHeight: 1200, maxSpan: 360) == 1)

        precondition(PlayerGestureRules.batteryPercent(from: 0.854) == 85)
        precondition(PlayerGestureRules.batteryPercent(from: 1.0) == 100)
        precondition(PlayerGestureRules.batteryPercent(from: -1.0) == nil)
        let utc = TimeZone(secondsFromGMT: 0)!
        let date = Date(timeIntervalSince1970: 9 * 3600 + 5 * 60)
        precondition(PlayerGestureRules.formatClock(date, locale: Locale(identifier: "en_US_POSIX"), timeZone: utc) == "09:05")

        // Sleep timer rules: duration clamping, clock rollover, countdown formatting, and finish-episode policy.
        let dur = SleepTimerRules.durationDeadline(from: date, hours: 1, minutes: 20)
        precondition(dur.totalMinutes == 80 && dur.label == "1小时20分")
        precondition(SleepTimerRules.clampCustomDuration(hours: 0, minutes: 0).totalMinutes == 1)
        precondition(SleepTimerRules.clampCustomDuration(hours: 9, minutes: 0).totalMinutes == 300)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = utc
        let sameDay = SleepTimerRules.clockDeadline(from: date, hour: 10, minute: 0, calendar: utcCal)
        precondition(!sameDay.isTomorrow && sameDay.label == "10:00" && SleepTimerRules.remainingSeconds(until: sameDay.deadline, from: date) == 55 * 60)
        let nextDay = SleepTimerRules.clockDeadline(from: date, hour: 9, minute: 0, calendar: utcCal)
        precondition(nextDay.isTomorrow && nextDay.label == "次日 09:00")
        precondition(SleepTimerRules.formatCountdown(75) == "01:15")
        precondition(SleepTimerRules.formatCountdown(3665) == "1:01:05")
        precondition(SleepTimerRules.expiryAction(finishCurrentEpisode: true, isActivelyPlaying: true) == .waitForEpisodeEnd)
        precondition(SleepTimerRules.expiryAction(finishCurrentEpisode: true, isActivelyPlaying: false) == .pauseImmediately)
        precondition(SleepTimerRules.expiryAction(finishCurrentEpisode: false, isActivelyPlaying: true) == .pauseImmediately)

        let timer = SleepTimerController()
        timer.setEndOfEpisode()
        precondition(timer.blocksAutoAdvance && timer.badgeText == "播完本集")
        precondition(timer.consumeEpisodeEnded() == true && !timer.isActive && !timer.blocksAutoAdvance)
        timer.stop()
    }
}
