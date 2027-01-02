import Foundation
import AVFoundation
import Combine
#if os(iOS)
import UIKit
import SwiftUI

/// A light tap felt when long-press 2× starts, in the feed and the full player.
@MainActor enum Haptics {
    static func holdSpeedBegan() { let generator = UIImpactFeedbackGenerator(style: .medium); generator.prepare(); generator.impactOccurred() }
}
#endif

/// Plays the current feed card and shares its buffered player with the full-screen session. Only the full player writes history.
@MainActor
final class FeedPreview: ObservableObject {
    private struct Handoff {
        let id = UUID()
        let detail: DramaDetail
        var returned: (media: FeedPlaybackMedia, progress: LibraryEntry)?
        var resumeOnReturn: LibraryEntry?
    }

    @Published private(set) var dramaID: String?
    @Published private(set) var episodeID: String?
    @Published private(set) var player: AVQueuePlayer?
    @Published private(set) var videoSize = CGSize.zero
    @Published private(set) var rendered = false
    @Published private(set) var paused = false
    @Published private(set) var ended = false
    @Published private(set) var failed = false
    @Published private(set) var holding = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var detail: DramaDetail?
    // Only a new playback completion can open the full player. Restoring a finished item must not reopen it.
    let autoAdvance = PassthroughSubject<(detail: DramaDetail, completed: LibraryEntry), Never>()
    let seasonEnded = PassthroughSubject<DramaDetail, Never>()
    let frames = RecentFeedFrames()
    let recent = RecentFeedPreviews()
    private weak var recommendations: RecommendationPreloads?
    private var activeDrama: Drama?
    private var activeOwner: String?
    private var historyAtStart: LibraryEntry?
    private var retryReusedSource = false
    private var task: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var ticket = UUID()
    private var stream: ProgressivePlayback?
    private var pinnedURL: URL?
    private var currentQuality = ""
    private var pendingSeek: Double?
    private var layerReady = false
    private var handoff: Handoff?
    private var observations: [NSKeyValueObservation] = []
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private weak var observedPlayer: AVPlayer?
    private var watchToken: UUID?
    private var historyRemoval: AnyCancellable?
    private let sound: PlaybackSound
    private var soundBinding: AnyCancellable?

    init(library: LibraryStore, sound: PlaybackSound? = nil) {
        self.sound = sound ?? .shared
        // The feed view is off screen while the library is being edited.
        historyRemoval = library.historyRemoved.sink { [weak self] change in
            guard let self, change.owner == AccountService.shared.historyOwner else { return }
            if let id = change.dramaID {
                self.recent.forget(id)
                self.frames.forget(id)
            } else {
                self.recent.clear()
                self.frames.clear()
            }
        }
    }

    deinit {
        task?.cancel()
        detailTask?.cancel()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        if let timeObserver { observedPlayer?.removeTimeObserver(timeObserver) }
        let stream = stream, file = pinnedURL, media = handoff?.returned?.media, watchToken = watchToken
        Task { @MainActor in
            WatchTimeTracker.shared.close(watchToken)
            stream?.close()
            if let file { await MediaPreparer.shared.unpin(file) }
            media?.release()
        }
    }

    var position: Double {
        if let pendingSeek { return pendingSeek }
        let seconds = player?.currentTime().seconds ?? 0
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private var duration: Double {
        let seconds = player?.currentItem?.duration.seconds ?? 0
        return seconds.isFinite ? max(0, seconds) : 0
    }

    func play(_ drama: Drama, resume: LibraryEntry? = nil, recommendations: RecommendationPreloads? = nil,
              retry: Bool = true) {
        if handoff?.detail.drama.id != drama.id { discardHandoff() }
        let resume = resume.flatMap { $0.id == drama.id ? $0 : nil }
        handoff?.resumeOnReturn = resume
        let quality = PlaybackQuality.normalize(UserDefaults.standard.string(forKey: "playbackQuality"))
        let owner = AccountService.shared.historyOwner
        if let handoff, let returned = handoff.returned {
            self.handoff = nil
            if returned.media.quality == quality, returned.media.item.status == .readyToPlay,
               canRestore(returned.progress, resume: resume) {
                self.recommendations = recommendations
                restore(returned.media, progress: returned.progress, detail: handoff.detail, resume: resume)
                return
            }
            returned.media.release()
        }
        // Cloud history can arrive while the cached first card is resolving. Do not interrupt a playing preview.
        let newHistory = !rendered && !FeedWatchPoint.unchanged(historyAtStart.map(FeedWatchPoint.init), resume)
        guard dramaID != drama.id || currentQuality != quality || activeOwner != owner || failed || newHistory else { return }
        if dramaID != drama.id, recommendations != nil, activeOwner == owner, currentQuality == quality {
            rememberCurrentCard()
        }
        clearPlayback()
        self.recommendations = recommendations
        activeDrama = drama
        activeOwner = owner
        historyAtStart = resume
        dramaID = drama.id
        currentQuality = quality
        let ticket = self.ticket
        let canUseFirstEpisode = resume.map { !$0.completed && $0.episodeID == drama.firstEpisodeVID } ?? true
        let fastVID = retry && canUseFirstEpisode ? drama.firstEpisodeVID : ""
        task = Task { [weak self] in
            do {
                if retry, let recommendations {
                    var cached = await self?.recent.take(drama, owner: owner, quality: quality, resume: resume)
                    if cached == nil, !Task.isCancelled {
                        cached = await recommendations.take(drama, owner: owner, quality: quality, resume: resume)
                    }
                    guard self?.ticket == ticket, !Task.isCancelled, AccountService.shared.historyOwner == owner else { return }
                    if let cached, let self, let media = cached.take() {
                        self.episodeID = cached.episodeID
                        self.detail = cached.detail
                        if cached.detail == nil { self.loadDetail(drama, ticket: ticket) }
                        self.stream = media.stream
                        self.pinnedURL = media.file
                        self.retryReusedSource = true
                        let saved = cached.detail?.feedSelection(resume)?.position ?? resume?.position ?? 0
                        // A parked stream may have been paused before its track metadata was loaded.
                        media.stream?.resume()
                        await self.startPreview(media.item, episodeID: cached.episodeID, saved: saved)
                        return
                    }
                }
                let episodeID: String
                let seriesID: String
                let isAlbumEpisode: Bool
                let startPosition: Double
                if !fastVID.isEmpty {
                    // Only ordinary cards supply a direct video ID. Albums resolve their child series from detail.
                    episodeID = fastVID
                    seriesID = drama.id
                    isAlbumEpisode = false
                    startPosition = resume?.position ?? 0
                    self?.episodeID = episodeID
                    self?.loadDetail(drama, ticket: ticket)
                } else {
                    let detail = try await DramaAPI.shared.detail(drama: drama)
                    try Task.checkCancellation()
                    guard let selected = detail.feedSelection(resume) else { throw HGError.message("这部剧暂时没有可播放剧集") }
                    episodeID = selected.episode.id
                    seriesID = detail.drama.id
                    isAlbumEpisode = selected.episode.isAlbumEpisode
                    startPosition = selected.position
                    guard self?.ticket == ticket else { return }
                    self?.episodeID = episodeID
                    self?.detail = detail
                }
                let track = try await DramaAPI.shared.track(episodeID: episodeID, seriesID: seriesID, quality: quality,
                                                            isAlbumEpisode: isAlbumEpisode)
                try Task.checkCancellation()
                let item: AVPlayerItem
                if let url = try await MediaPreparer.shared.cachedPlayback(track: track, episodeID: episodeID) {
                    await MediaPreparer.shared.pin(url)
                    guard let self, self.ticket == ticket, !Task.isCancelled else { await MediaPreparer.shared.unpin(url); return }
                    self.pinnedURL = url
                    item = AVPlayerItem(url: url)
                } else {
                    let stream = try await ProgressivePlayback.open(track: track, episodeID: episodeID)
                    guard let self, self.ticket == ticket, !Task.isCancelled else { stream.close(); return }
                    self.stream = stream
                    item = AVPlayerItem(asset: stream.asset)
                    item.preferredForwardBufferDuration = PlaybackBufferPolicy.bufferSeconds
                }
                guard let self, self.ticket == ticket else { return }
                await self.startPreview(item, episodeID: episodeID, saved: startPosition)
            } catch is CancellationError {
            } catch {
                guard let self, self.ticket == ticket else { return }
                if retry, !(error is DramaAPI.PlaybackRefusal), !(error is PublicEpisodeSource.Failure) {
                    if fastVID.isEmpty {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard self.ticket == ticket, !Task.isCancelled else { return }
                    }
                    self.dramaID = nil
                    self.play(drama, resume: resume, recommendations: recommendations, retry: false)
                    return
                }
                self.playbackFailed()
            }
        }
    }

    private func loadDetail(_ drama: Drama, ticket: UUID) {
        // A known video ID can start without waiting for badges, comments or the episode list.
        detailTask = Task { [weak self] in
            guard let loaded = try? await DramaAPI.shared.detail(drama: drama),
                  let self, self.ticket == ticket, !Task.isCancelled else { return }
            self.detail = loaded
        }
    }

    private func startPreview(_ item: AVPlayerItem, episodeID: String, saved: Double) async {
        let ticket = self.ticket
        await PlaybackAudioMix.install(on: item)
        guard let dramaID, ticket == self.ticket, !Task.isCancelled else { return }
        let offset = recent.position(dramaID, episodeID: episodeID, owner: activeOwner,
                                     quality: currentQuality, resume: historyAtStart)
        let finished = offset != nil && recent.finished(dramaID)
        install(AVQueuePlayer(items: [item]), item: item, startAt: offset ?? saved, finished: finished)
    }

    private func rememberCurrentCard() {
        guard recommendations != nil, rendered, !failed, let player, let drama = activeDrama, let episodeID else { return }
        frames.capture(player: player, drama: drama, episodeID: episodeID, detail: detail,
                       history: historyAtStart, owner: activeOwner, quality: currentQuality)
        let source = FeedSource(detail: detail, episodeID: episodeID, stream: stream, file: pinnedURL)
        stream = nil
        if let pinnedURL { Task { await MediaPreparer.shared.unpin(pinnedURL) } }
        pinnedURL = nil
        recent.remember(drama, owner: activeOwner, quality: currentQuality, resume: historyAtStart,
                        source: source, position: position, ended: ended)
    }

    private func playbackFailed() {
        failed = true
        refreshWatchTime()
        if let dramaID { frames.forget(dramaID) }
        guard !paused, retryReusedSource, let drama = activeDrama else { return }
        // A parked URL can expire after playback resumed. Prefer the last displayed time to the old checkpoint.
        if rendered, let episodeID, position > 0 {
            recent.savePosition(drama.id, episodeID: episodeID, owner: activeOwner, quality: currentQuality,
                                resume: historyAtStart, position: position, ended: false)
        }
        play(drama, resume: historyAtStart, recommendations: recommendations, retry: false)
    }

    func resumeEntry(in detail: DramaDetail, saved: LibraryEntry?) -> LibraryEntry? {
        guard dramaID == detail.drama.id, !failed, activeOwner == AccountService.shared.historyOwner,
              let selected = detail.feedSelection(saved) else { return saved }
        let episode: Episode
        let offset: Double
        let completed: Bool
        if player?.currentItem?.status == .readyToPlay, let current = detail.episodes.first(where: { $0.id == episodeID }) {
            episode = current
            offset = position
            completed = ended
        } else {
            // The user can tap Play before the preview has rebuilt its player after returning.
            episode = selected.episode
            guard let point = recent.position(detail.drama.id, episodeID: episode.id, owner: activeOwner,
                                              quality: currentQuality, resume: saved) else { return saved }
            offset = point
            completed = recent.finished(detail.drama.id)
        }
        if let saved {
            let replayingCompleted = saved.completed && (saved.episodeID == episode.id || saved.episodeIndex == episode.index)
            guard selected.episode.id == episode.id, !replayingCompleted else { return saved }
        }
        return LibraryEntry(drama: detail.drama, episodeID: episode.id, episodeIndex: episode.index,
                            position: completed ? 0 : max(offset, selected.position),
                            updatedAt: Date(), completed: completed)
    }

    func makeHandoff(for detail: DramaDetail, episodeID: String, quality: String) -> FeedPlaybackHandoff {
        discardHandoff()
        let context = Handoff(detail: detail)
        handoff = context
        var media: FeedPlaybackMedia?
        if dramaID == detail.drama.id, self.episodeID == episodeID, currentQuality == quality, !failed,
           pendingSeek == nil, let player, let item = player.currentItem, item.status == .readyToPlay {
            player.pause()
            media = FeedPlaybackMedia(player: player, item: item, episodeID: episodeID, quality: currentQuality,
                                      stream: stream, pinnedURL: pinnedURL)
            self.player = nil
            stream = nil
            pinnedURL = nil
        }
        clearPlayback()
        return FeedPlaybackHandoff(media: media) { [weak self] media, progress in
            guard let self, let handoff = self.handoff, handoff.id == context.id, progress.id == context.detail.drama.id else { return false }
            guard self.canRestore(progress, resume: handoff.resumeOnReturn) else {
                self.discardHandoff()
                return false
            }
            if self.dramaID == progress.id {
                guard self.currentQuality == media.quality, media.item.status == .readyToPlay else {
                    self.discardHandoff()
                    return false
                }
                self.handoff = nil
                self.restore(media, progress: progress, detail: context.detail, resume: handoff.resumeOnReturn)
            } else {
                self.handoff?.returned = (media, progress)
            }
            return true
        }
    }

    private func canRestore(_ returned: LibraryEntry, resume: LibraryEntry?) -> Bool {
        guard let resume, resume.updatedAt > returned.updatedAt else { return true }
        return resume.episodeID == returned.episodeID && resume.completed == returned.completed && abs(resume.position - returned.position) <= 0.01
    }

    private func restore(_ media: FeedPlaybackMedia, progress: LibraryEntry, detail: DramaDetail, resume: LibraryEntry?) {
        clearPlayback()
        activeDrama = detail.drama
        activeOwner = AccountService.shared.historyOwner
        // Closing before the first frame returns media without writing the closing position to history.
        historyAtStart = resume
        dramaID = progress.id
        episodeID = media.episodeID
        currentQuality = media.quality
        self.detail = detail
        stream = media.stream
        pinnedURL = media.pinnedURL
        install(media.player, item: media.item, finished: progress.completed)
    }

    private func install(_ player: AVQueuePlayer, item: AVPlayerItem, startAt: Double = 0, finished: Bool = false) {
        let ticket = self.ticket
        watchToken = WatchTimeTracker.shared.bind()
        soundBinding = sound.bind(to: player)
        player.automaticallyWaitsToMinimizeStalling = PlaybackBufferPolicy.waitsForBuffer
        player.actionAtItemEnd = .pause
        if recommendations != nil { frames.attach(to: item) }
        videoSize = item.presentationSize
        observations.append(item.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.ticket == ticket, self.player?.currentItem === item,
                      self.videoSize != item.presentationSize else { return }
                self.videoSize = item.presentationSize
            }
        })
        observations.append(player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.ticket == ticket else { return }
                self.refreshWatchTime()
            }
        })
        observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.ticket == ticket else { return }
                if item.status == .failed { self.playbackFailed() }
                else { self.refreshWatchTime() }
            }
        })
        failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime,
                                                                  object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.ticket == ticket, !self.ended else { return }
                self.playbackFailed()
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.ticket == ticket, !self.ended else { return }
                let played = self.rendered && !self.paused && self.pendingSeek == nil
                self.paused = true; self.ended = true; self.progress = 1
                self.refreshWatchTime()
                self.endHold()
                guard played else { return }
                if self.detail == nil { await self.detailTask?.value }
                guard self.ticket == ticket, !self.failed, let detail = self.detail, detail.drama.id == self.dramaID,
                      let index = detail.episodes.firstIndex(where: { $0.id == self.episodeID }) else { return }
                guard detail.episodes.indices.contains(index + 1) else {
                    if detail.serializing != true { self.seasonEnded.send(detail) }
                    return
                }
                let episode = detail.episodes[index]
                let completed = LibraryEntry(drama: detail.drama, episodeID: episode.id, episodeIndex: episode.index,
                                             position: 0, updatedAt: Date(), completed: true)
                self.autoAdvance.send((detail, completed))
            }
        }
        observedPlayer = player
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            let current = time.seconds
            Task { @MainActor in
                guard let self, self.ticket == ticket, !self.ended, self.pendingSeek == nil else { return }
                self.updateProgress(current)
            }
        }
        let startAt = startAt.isFinite ? max(0, startAt) : 0
        pendingSeek = startAt > 0.01 ? startAt : nil
        self.player = player
        ended = finished
        paused = finished
        if finished { progress = 1 }
        else { updateProgress(pendingSeek ?? position) }
        if !finished || pendingSeek != nil { stream?.resume() }
        if let pendingSeek {
            let target = CMTime(seconds: pendingSeek, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
                Task { @MainActor in
                    guard let self, self.ticket == ticket else { return }
                    self.pendingSeek = nil
                    guard completed else { self.playbackFailed(); return }
                    self.rendered = self.layerReady
                    if !self.ended { self.updateProgress(self.position) }
                    if !self.paused { self.player?.play() }
                    self.refreshWatchTime()
                }
            }
        } else if !finished { player.play() }
        refreshWatchTime()
    }

    private func refreshWatchTime() {
        let playing = !paused && !ended && !failed && player?.timeControlStatus == .playing
            && player?.currentItem?.status == .readyToPlay
        WatchTimeTracker.shared.update(watchToken, playing: playing, seeking: pendingSeek != nil)
    }

    private func updateProgress(_ seconds: Double) {
        let duration = self.duration
        guard seconds.isFinite, duration > 0 else { return }
        progress = min(max(seconds / duration, 0), 1)
    }

    func markRendered(for player: AVPlayer) {
        guard self.player === player else { return }
        if let item = player.currentItem, videoSize != item.presentationSize { videoSize = item.presentationSize }
        layerReady = true
        if pendingSeek == nil { rendered = true }
    }

    /// Long-press anywhere on the picture: 2× while held, back to normal on release. Paused or ended previews ignore it.
    func beginHold() {
        guard let player, rendered, !paused, !ended, !holding else { return }
        holding = true; player.rate = 2
        Haptics.holdSpeedBegan()
    }

    func endHold() {
        guard holding else { return }
        holding = false
        if !paused, let player { player.rate = 1 }
    }

    func toggle() {
        endHold()
        guard let player, !ended, pendingSeek == nil else { return }
        if paused { stream?.resume(); player.play() } else { player.pause(); stream?.pause() }
        paused.toggle()
        refreshWatchTime()
    }

    /// Only a newly finished preview can advance. Swiping away or opening
    /// another player cancels this lookup along with the preview's media task.
    func prepareNextSeason(after finale: DramaDetail, app: AppModel,
                           play: @escaping @MainActor (DramaDetail) -> Void) {
        guard ended, app.autoNext, finale.drama.id == dramaID, !failed else { return }
        let ticket = ticket
        let owner = AccountService.shared.playbackToken
        let drama = finale.drama
        task = Task { [weak self] in
            guard let works = try? await DramaAPI.shared.related(id: drama.id), !Task.isCancelled,
                  let next = RelatedWorks.nextSeason(works, currentID: drama.id, title: drama.title), !next.upcoming,
                  app.autoNext, owner == AccountService.shared.playbackToken,
                  let loaded = try? await app.libraryDetail(next.drama), loaded.drama.id == next.id,
                  !loaded.episodes.isEmpty, !Task.isCancelled, app.autoNext, owner == AccountService.shared.playbackToken,
                  let self, self.ticket == ticket, self.ended, !self.failed else { return }
            play(loaded)
        }
    }

    func resetFeed() {
        stop()
        recent.clear()
        frames.clear()
    }

    /// A channel without a first page yet has no next card for play() to switch to.
    /// Keep the outgoing source under the same memory limit as a vertical swipe.
    func waitForChannel() {
        guard activeDrama != nil else { return }
        if activeOwner == AccountService.shared.historyOwner { rememberCurrentCard() }
        discardHandoff()
        clearPlayback()
    }

    /// Leaving the home page keeps just the displayed position.
    func leavePage() {
        if rendered, !failed, pendingSeek == nil, player?.currentItem?.status == .readyToPlay,
           let dramaID, let episodeID, activeOwner == AccountService.shared.historyOwner {
            recent.savePosition(dramaID, episodeID: episodeID, owner: activeOwner, quality: currentQuality,
                                resume: historyAtStart, position: position, ended: ended)
        }
        stop()
    }

    func stop() {
        discardHandoff()
        clearPlayback()
        recent.clearMedia()
    }

    func suspendForFullPlayer() { clearPlayback() }

    private func discardHandoff() {
        handoff?.returned?.media.release()
        handoff = nil
    }

    private func clearPlayback() {
        soundBinding = nil
        WatchTimeTracker.shared.close(watchToken)
        watchToken = nil
        frames.detach()
        activeDrama = nil
        historyAtStart = nil
        retryReusedSource = false
        task?.cancel(); task = nil
        detailTask?.cancel(); detailTask = nil
        ticket = UUID()
        observations.removeAll()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }; endObserver = nil
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }; failureObserver = nil
        if let timeObserver { observedPlayer?.removeTimeObserver(timeObserver) }; timeObserver = nil; observedPlayer = nil
        player?.pause(); player?.removeAllItems(); player = nil
        stream?.close(); stream = nil
        if let url = pinnedURL { Task { await MediaPreparer.shared.unpin(url) } }; pinnedURL = nil
        currentQuality = ""; pendingSeek = nil; layerReady = false; videoSize = .zero
        holding = false; dramaID = nil; episodeID = nil; detail = nil; rendered = false; paused = false; ended = false; failed = false; progress = 0
    }
}

#if os(iOS)
/// Tap and long-press for a feed page. No pan recognizer: vertical paging stays with the scroll view, and a
/// finger that moves before the hold fires lets the scroll view take over.
struct FeedGestureView: UIViewRepresentable {
    let tap: () -> Void
    let holdBegan: () -> Void
    let holdEnded: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .clear
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.35; hold.allowableMovement = 18
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)); tap.require(toFail: hold)
        view.addGestureRecognizer(hold); view.addGestureRecognizer(tap)
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) { context.coordinator.parent = self }
    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) { coordinator.parent.holdEnded() }
    @MainActor final class Coordinator: NSObject {
        var parent: FeedGestureView
        init(_ parent: FeedGestureView) { self.parent = parent }
        @objc func tapped() { parent.tap() }
        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { parent.holdBegan() }
            if [.ended, .cancelled, .failed].contains(gesture.state) { parent.holdEnded() }
        }
    }
}
#endif
