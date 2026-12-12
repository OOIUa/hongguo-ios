import AVFoundation
import Combine
import Foundation

// Host-only doubles for the iOS shell and transport. FeedPreview, PlayerSession and AVQueuePlayer
// are the production ones, playing a locally generated, nine-second H.264 movie.
struct PlaybackRequest {
    let detail: DramaDetail
    var index = 0
    var position = 0.0
    var recordsLocalHistory = true
    var onClose: (@MainActor (LibraryEntry) -> Void)? = nil
}
@MainActor final class AppModel {
    var preloadNext = true, autoNext = true, backgroundPlayback = false
    var speed: Float = 1.5
    var playbackQuality = "auto"
    let library: LibraryStore
    init(root: URL) { library = LibraryStore(directory: root) }
    func play(_ drama: Drama) {}
}
struct AVAudioSession {
    enum Category { case playback }
    enum Mode { case moviePlayback }
    enum Options { case notifyOthersOnDeactivation }
    static let interruptionNotification = Notification.Name("test-interruption")
    static func sharedInstance() -> Self { Self() }
    func setCategory(_ category: Category, mode: Mode) {}
    func setActive(_ active: Bool, options: Options? = nil) {}
}
@MainActor final class AccountService {
    static let shared = AccountService()
    let playbackToken = UUID()
    var historyOwner: String? { nil }
    func observePlayback(drama: Drama, episode: Episode, position: Double, duration: Double, token: UUID, force: Bool) {}
}
enum Haptics { static func holdSpeedBegan() {} }
func friendlyError(_ error: Error) -> String { error.localizedDescription }
struct RelatedWork { let id: String, drama: Drama, season: String, upcoming: Bool }
enum RelatedWorks { static func nextSeason(_ works: [RelatedWork]) -> RelatedWork? { nil } }
enum PublicEpisodeSource { struct Failure: Error {} }
@MainActor final class DramaAPI {
    struct PlaybackRefusal: Error {}
    static let shared = DramaAPI()
    var movie: URL!
    var previewDetail: DramaDetail?
    var requests = [String]()
    var cancelledID: String?
    func detail(drama: Drama) throws -> DramaDetail {
        guard let previewDetail, previewDetail.drama.id == drama.id else { throw HGError.message("Missing test drama") }
        return previewDetail
    }
    func track(episodeID: String, seriesID: String, quality: String) async throws -> VideoTrack {
        requests.append(episodeID)
        if episodeID == cancelledID { throw CancellationError() }
        return VideoTrack(url: movie, spadeA: "", encrypted: false, definition: quality)
    }
    func related(id: String) -> [RelatedWork] { [] }
    func upcomingRelease(id: String, title: String) -> String { "" }
}
@MainActor final class MediaPreparer {
    static let shared = MediaPreparer()
    var pins = 0
    var downloads = 0
    func cachedPlayback(track: VideoTrack, episodeID: String) -> URL? { nil }
    func pin(_ url: URL) { pins += 1 }
    func unpin(_ url: URL) { pins -= 1; precondition(pins >= 0) }
    func prepare(track: VideoTrack, episodeID: String, progress: (String, Double) -> Void) -> URL {
        downloads += 1
        return track.url
    }
}
@MainActor final class ProgressivePlayback {
    let asset: AVURLAsset
    static var openStreams = 0
    private init(url: URL) { asset = AVURLAsset(url: url); Self.openStreams += 1 }
    static func open(track: VideoTrack, episodeID: String, progress: (String, Double) -> Void = { _, _ in }) -> ProgressivePlayback {
        progress("", 1)
        return ProgressivePlayback(url: track.url)
    }
    func resume() {}
    func pause() {}
    func close() { Self.openStreams -= 1; precondition(Self.openStreams >= 0) }
}

@main @MainActor enum PlayerSessionSelfTest {
    static func until(_ reason: String, check: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(9)
        while !check() {
            guard Date() < deadline else { throw HGError.message("Timeout: " + reason) }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appendingPathComponent("local.mp4")
        try await ProgressiveFixture.make().plain.write(to: movie)
        DramaAPI.shared.movie = movie
        let detail = DramaDetail(
            drama: Drama(id: "demo", title: "test", coverURL: "", summary: "", episodeCount: 3),
            episodes: (1...3).map { Episode(id: String($0), index: $0, title: "") })
        let app = AppModel(root: root)
        var returnedProgress: [LibraryEntry] = []
        let request = PlaybackRequest(detail: detail, onClose: { returnedProgress.append($0) })
        let session = PlayerSession(request: request, app: app)
        session.start()
        try await until("initial item") { session.player?.currentItem != nil }
        let player = session.player as! AVQueuePlayer
        session.surfaceDisplayChanged(true)
        try await until("second item queued") { player.items().count == 2 }
        let first = player.currentItem!
        let second = player.items()[1]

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
        precondition(player.currentItem === second && player.rate == app.speed)
        try await until("third item queued") { player.items().count == 2 }
        await player.seek(to: CMTime(seconds: 8.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await until("natural queue advancement") {
            session.index == 2 && session.rendered && !session.buffering && player.currentTime().seconds > 0.1
        }
        precondition(DramaAPI.shared.requests == ["1", "2", "3"])
        precondition(app.library.progress(for: detail.drama.id)?.episodeID == "3")
        session.stop()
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
        pip.setPictureInPicture(true)
        pip.surfaceDisplayChanged(false)
        try await until("PiP next stream") { inline.items().count == 2 }
        await inline.seek(to: CMTime(seconds: 8.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await until("PiP continued without inline surface") {
            pip.index == 1 && pip.isPlaying && pip.rendered && inline.items().count == 2
        }
        precondition(inline === pip.player && MediaPreparer.shared.downloads == downloads)
        app.autoNext = false
        pip.preferencesChanged()
        precondition(inline.items().count == 1 && inline.actionAtItemEnd == .pause)
        pip.setPictureInPicture(false)
        pip.stop()
        try await until("stream releases") { ProgressivePlayback.openStreams == 0 }
        print("PASS PiP queue with inline surface detached, no full-file preload, autoplay disabled")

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
        try await verifyFeedAutoAdvance(detail: detail, root: root.appendingPathComponent("feed-auto"))
        print("PASS feed episode 2 advances once to episode 3 and stops on the finale")

        verifyLandscapeGestureRules()
        print("PASS landscape gesture rules, settings persistence and system status helpers")
        verifyPortraitEpisodeDirection()
        print("PASS portrait episode swipe distance, direction and flick thresholds")
    }

    private static func verifyFeedAutoAdvance(detail: DramaDetail, root: URL) async throws {
        DramaAPI.shared.previewDetail = detail
        let preview = FeedPreview()
        var advances: [(detail: DramaDetail, completed: LibraryEntry)] = []
        let subscription = preview.autoAdvance.sink { advances.append($0) }
        defer { subscription.cancel(); preview.stop(); DramaAPI.shared.previewDetail = nil }

        // A feed card can identify its video before the episode list arrives.
        func playEnding(of episodeID: String) async throws {
            var card = detail.drama
            card.firstEpisodeVID = episodeID
            preview.play(card)
            try await until("feed preview ready") { preview.player?.currentItem?.status == .readyToPlay }
            precondition(DramaAPI.shared.requests.last == episodeID)
            preview.markRendered()
            await preview.player!.seek(to: CMTime(seconds: 8.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            try await until("natural preview completion") { preview.ended }
        }

        try await playEnding(of: "2")
        try await until("preview auto advance") { !advances.isEmpty }
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: preview.player!.currentItem)
        try await Task.sleep(for: .milliseconds(80))
        let (series, completed) = advances[0]
        precondition(advances.count == 1 && completed.episodeID == "2" && completed.completed && completed.position == 0)
        let next = completed.resumeIndex(in: series.episodes)!
        precondition(series.drama.id == detail.drama.id && series.episodes[next].id == "3")
        preview.stop()

        let app = AppModel(root: root)
        let request = PlaybackRequest(detail: series, index: next)
        let session = PlayerSession(request: request, app: app)
        session.start()
        try await until("next episode loaded") { session.player?.currentItem?.status == .readyToPlay }
        session.surfaceDisplayChanged(true)
        try await until("next episode playing") { session.rendered && session.isPlaying }
        precondition(session.episode.id == "3")
        session.stop()
        try await playEnding(of: "3")
        precondition(advances.count == 1 && preview.paused)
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
        // Portrait sideways-seek release arbitration: sideways commits, clear vertical turn cancels seek and switches episodes, ambiguous cancels.
        precondition(PlayerGestureRules.portraitSeekOutcome(dx: 120, dy: 20, height: 800) == .commitSeek)
        precondition(PlayerGestureRules.portraitSeekOutcome(dx: -120, dy: -30, height: 800) == .commitSeek)
        precondition(PlayerGestureRules.portraitSeekOutcome(dx: 40, dy: -160, height: 800) == .switchEpisode(1))
        precondition(PlayerGestureRules.portraitSeekOutcome(dx: -30, dy: 140, height: 800) == .switchEpisode(-1))
        precondition(PlayerGestureRules.portraitSeekOutcome(dx: 70, dy: -70, height: 800) == .cancelSeek)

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
