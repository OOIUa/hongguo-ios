import Foundation
import AVFoundation
import Combine
#if os(iOS)
import MediaPlayer
import UIKit
#endif

extension Notification.Name {
    static let hongguoPlaybackSeekCompleted = Notification.Name("HongguoPlaybackSeekCompleted")
}

/// Refresh the source only for transient failures. Never repeat a refusal, a cancelled request,
/// a local file error or an unsupported format.
enum PlaybackRetry {
    static func delay(for error: Error?, attempt: Int) -> Int? {
        let delays = [3, 6, 12]
        guard delays.indices.contains(attempt), let error else { return nil }
        switch error {
        case MediaError.transport, MediaError.temporaryCDNFailure, MediaError.unavailable:
            return delays[attempt]
        case let url as URLError where [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                                      .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(url.code):
            return delays[attempt]
        case let av as AVError where [.airPlayReceiverTemporarilyUnavailable, .decoderTemporarilyUnavailable].contains(av.code):
            return delays[attempt]
        default:
            return nil
        }
    }

    @MainActor static func countdown(_ seconds: Int, tick: (Int) -> Void) async throws {
        for left in stride(from: seconds, through: 1, by: -1) {
            try Task.checkCancellation()
            tick(left)
            try await Task.sleep(for: .seconds(1))
        }
        try Task.checkCancellation()
    }
}

@MainActor
struct FeedPlaybackMedia {
    let player: AVQueuePlayer
    let item: AVPlayerItem
    let episodeID: String
    let quality: String
    let stream: ProgressivePlayback?
    let pinnedURL: URL?

    func release() {
        player.pause()
        player.removeAllItems()
        stream?.close()
        if let pinnedURL { Task { await MediaPreparer.shared.unpin(pinnedURL) } }
    }
}

/// Owns the preview media until the matching full-screen request starts.
@MainActor
final class FeedPlaybackHandoff {
    private var media: FeedPlaybackMedia?
    private let onReturn: @MainActor (FeedPlaybackMedia, LibraryEntry) -> Bool

    init(media: FeedPlaybackMedia?, onReturn: @escaping @MainActor (FeedPlaybackMedia, LibraryEntry) -> Bool) {
        self.media = media
        self.onReturn = onReturn
    }

    func take(episodeID: String, quality: String) -> FeedPlaybackMedia? {
        guard let media else { return nil }
        self.media = nil
        guard media.episodeID == episodeID, media.quality == quality,
              media.player.currentItem === media.item, media.item.status == .readyToPlay else {
            media.release()
            return nil
        }
        return media
    }

    func discard() {
        media?.release()
        media = nil
    }

    func returnMedia(_ media: FeedPlaybackMedia, progress: LibraryEntry) -> Bool {
        onReturn(media, progress)
    }

    deinit {
        if let media { Task { @MainActor in media.release() } }
    }
}

@MainActor
final class PlayerSession: ObservableObject {
    @Published private(set) var detail: DramaDetail
    #if os(tvOS)
    private(set) var needsCatalogueRefresh: Bool
    #endif
    let app: AppModel
    let offlineOnly: Bool
    private(set) var recordsLocalHistory: Bool
    let sleepTimer = SleepTimerController()
    @Published private(set) var index: Int
    @Published private(set) var playID = UUID()
    private(set) var switchedEpisode = false
    @Published private(set) var player: AVPlayer?
    @Published private(set) var preparing = false
    @Published private(set) var stage = ""
    @Published private(set) var progress: Double = 0
    @Published private(set) var error: String?
    @Published private(set) var retrySeconds: Int?
    private var retryAttempt = 0
    private var retryTask: Task<Void, Never>?
    @Published private(set) var isPlaying = false
    @Published private(set) var buffering = false
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var rendered = false
    /// True during seamless auto-next or quality switch while keeping the previous frame visible.
    @Published private(set) var seamlessTransition = false
    @Published private(set) var holding = false
    /// Session-only override shared by episodes of this drama. The saved preference stays intact.
    @Published private(set) var lockedSpeed: Float?
    @Published private(set) var endMessage: String?
    /// Transient notice shown once when a manually selected quality fell back to the closest available track.
    @Published private(set) var qualityNotice: String?
    /// Kept separate from the online preference. An empty definition is still a downloaded item.
    @Published private(set) var downloadedDefinition: String?
    var downloadedQuality: String? {
        guard let downloadedDefinition else { return nil }
        let pixels = PlaybackQuality.pixels(of: downloadedDefinition)
        return pixels > 0 ? "\(pixels)p" : downloadedDefinition.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var qualityLabel: String {
        guard let quality = downloadedQuality else {
            return offlineOnly ? "已下载" : PlaybackQuality.label(app.playbackQuality)
        }
        return quality.isEmpty ? "已下载" : "已下载 \(quality)"
    }
    /// The picture's display size; zero until the first video format is known.
    @Published private(set) var videoSize: CGSize = .zero
    private var finished = false
    private var completedSeasons = Set<String>()
    @Published var scrubbing = false
    @Published var previewPosition: Double = 0
    private var queuePlayer: AVQueuePlayer?
    private let sound: PlaybackSound
    private var soundBinding: AnyCancellable?
    private var activeItem: AVPlayerItem?
    private var surfaceDisplayed = false
    private var desiredAutoPlay = true
    private var temporaryPause: UUID?
    private var requestTask: Task<Void, Never>?
    private var qualityNoticeTask: Task<Void, Never>?
    private var warmSource: Task<VideoTrack, Error>?
    private var warmTask: Task<Void, Never>?
    private let episodeBuffer = EpisodeBuffer { file in
        if !file.downloaded { Task { await MediaPreparer.shared.unpin(file.url) } }
    }
    @Published private(set) var bufferedEpisodes = 0
    @Published private(set) var enhancementLabel = "原画"
    @Published private(set) var enhancementProgress = "等待完整缓存"
    #if os(tvOS)
    @Published private(set) var enhancementHUD: [String] = []
    // Only a foreground user pause on this item can keep the preload window alive.
    private var pausedPreloadID: UUID?
    private var frameActivity = TVEnhancementStatus.Activity()
    private var exportingItems: [UUID: (episode: Int, item: AVPlayerItem)] = [:]
    private var lastExportFailure: String?
    #endif
    private let enhancements = EnhancementQueue<EnhancedMovie>()
    private var warmEnhanced: EnhancedMovie?
    private var activeEnhanced: EnhancedMovie?
    private var warmSwap: Task<Void, Never>?
    private var queuedEnhancementMode: EnhancementMode?
    var episodeRenderTime: String? {
        guard let movie = activeEnhanced, movie.elapsed > 0 else { return nil }
        return String(format: "本集 %.1f 秒 · 处理 %.1f 秒 · 单集 %.2f×", movie.seconds, movie.elapsed, movie.seconds / movie.elapsed)
    }
    private var upscaleTask: Task<Void, Never>?
    private var fillTask: Task<Void, Never>?
    private var fillFailed = false
    private var uninterruptedSince: Double?
    private var warmQueueTask: Task<Void, Never>?
    private var warmURL: URL?
    private var warmDownload: URL?
    private var warmDefinition = ""
    private var warmEpisodeID: String?
    private var warmQuality = ""
    private var warmItem: AVPlayerItem?
    private var queuedItem: AVPlayerItem?
    private var warmStream: ProgressivePlayback?
    private var warmStreamTicket: UUID?
    private var pictureInPicture = false
    private var sceneActive = true
    private var watchToken: UUID?
    private var queueRecovery: Task<Void, Never>?
    private var initialSeekPending = false
    private var latestSeekTicket: UUID?
    private struct PortraitScrub {
        let id = UUID()
        let origin: Double
        let resume: Bool
        var seeking = false
    }
    private var portraitScrub: PortraitScrub?
    private var currentURL: URL?
    private var currentStream: ProgressivePlayback?
    private var currentQuality = ""
    private var reusedFeedMedia = false
    private var periodic: Any?
    private var playerObservations: [NSKeyValueObservation] = []
    private var itemObservations: [NSKeyValueObservation] = []
    private var itemNotifications: [NSObjectProtocol] = []
    private var interruptionObserver: NSObjectProtocol?
    #if os(iOS)
    private var remoteCommandTokens: [(MPRemoteCommand, Any)] = []
    #endif
    private var prefetchStarted = false
    private var stopped = false
    private var lastSave = Date.distantPast
    private var resumeAfterGesture = false
    /// Set by the player screen: manual episode changes slide like a page instead of cutting. Cleared on stop to break the cycle.
    var onSlide: (@MainActor (Int) -> Void)?
    private let initialPosition: Double
    private var onClose: (@MainActor (LibraryEntry) -> Void)?
    private var feedHandoff: FeedPlaybackHandoff?
    private let accountToken: UUID
    private let historyOwner: String?
    private var historyStore: LibraryStore? {
        guard historyOwner == AccountService.shared.historyOwner,
              historyOwner == nil || accountToken == AccountService.shared.playbackToken,
              recordsLocalHistory || historyOwner != nil else { return nil }
        return app.library.historyStore(for: historyOwner)
    }
    var episode: Episode { detail.episodes[index] }
    // Dragging changes the decoder only. A single commit at release updates the saved preference.
    private var speedPreview: Float?
    var effectiveSpeed: Float { lockedSpeed ?? app.speed }
    private var playbackRate: Float { speedPreview ?? effectiveSpeed }
    var holdSpeed: Float { PlaybackSpeed.holdRate(for: playbackRate) }

    init(request: PlaybackRequest, app: AppModel, sound: PlaybackSound? = nil) {
        self.sound = sound ?? .shared
        detail = request.detail; index = request.index; initialPosition = request.position
        #if os(tvOS)
        needsCatalogueRefresh = request.needsCatalogueRefresh
        #endif
        recordsLocalHistory = request.recordsLocalHistory; self.app = app
        #if os(iOS) || os(tvOS)
        offlineOnly = request.offlineOnly
        #else
        offlineOnly = false
        #endif
        onClose = request.onClose
        feedHandoff = request.feedHandoff
        accountToken = AccountService.shared.playbackToken
        historyOwner = AccountService.shared.historyOwner
        sleepTimer.isActivelyPlaying = { [weak self] in
            // A late AVPlayer rate observation must not make an expired timer
            // wait for another episode boundary while the next season loads.
            guard let self, !self.finished, !self.stopped else { return false }
            return self.isPlaying || (self.player?.rate ?? 0) > 0
        }
        sleepTimer.onPauseRequested = { [weak self] in
            self?.pauseForSleepTimer("定时关闭已到时，已自动暂停")
        }
        sleepTimer.onAutoAdvancePolicyChanged = { [weak self] in
            self?.preferencesChanged()
        }
        sleepTimer.onNotice = { [weak self] text in
            self?.showNotice(text)
        }
    }

    deinit {
        if let watchToken { Task { @MainActor in WatchTimeTracker.shared.close(watchToken) } }
    }

    func start() {
        stopped = false
        watchToken = WatchTimeTracker.shared.bind()
        setupRemoteCommands()
        if let media = feedHandoff?.take(episodeID: episode.id, quality: app.playbackQuality) {
            position = initialPosition
            previewPosition = initialPosition
            progress = media.stream == nil ? 1 : 0
            install(item: media.item, startAt: initialPosition, autoPlay: true, ticket: playID,
                    newStream: media.stream, newURL: media.pinnedURL, quality: media.quality, reusedPlayer: media.player)
        } else {
            load(index: index, startAt: initialPosition)
        }
    }

    func surfaceDisplayChanged(_ ready: Bool) {
        surfaceDisplayed = ready
        if ready, activeItem != nil {
            firstFrame(ticket: playID)
        }
    }

    func load(index target: Int, startAt: Double? = nil, autoPlay: Bool = true, seamless: Bool = false,
              checkQualityFallback: String? = nil, retryAttempt: Int = 0) {
        guard detail.episodes.indices.contains(target), !stopped else { return }
        cancelAutomaticRetry()
        temporaryPause = nil
        self.retryAttempt = retryAttempt
        WatchTimeTracker.shared.update(watchToken, playing: false)
        saveProgress(flush: true)
        requestTask?.cancel()
        let nextEpisode = detail.episodes[target]
        let seriesID = detail.drama.id
        let requestedQuality = app.playbackQuality

        // Transfer a matching preloaded item/stream/source (either already queued or still warming) when quality matches.
        let requestedKey = bufferKey(nextEpisode)
        let candidateURL = warmEpisodeID == nextEpisode.id ? (warmDownload ?? warmURL) : episodeBuffer.file(for: requestedKey)?.url
        let readyMovie = preparedMovie(key: requestedKey, url: candidateURL)
        var preparedURL: URL?
        var preparedStream: ProgressivePlayback?
        var preparedStreamTicket: UUID?
        var preparedDefinition = ""
        var source: Task<VideoTrack, Error>?
        if matchingAccount, warmEpisodeID == nextEpisode.id, warmQuality == requestedQuality {
            preparedURL = warmURL
            preparedStream = warmStream
            preparedStreamTicket = warmStreamTicket
            preparedDefinition = warmDefinition
            source = warmSource
            warmURL = nil; warmStream = nil; warmStreamTicket = nil; warmDefinition = ""; warmSource = nil
        } else if matchingAccount, app.preloadNext, !offlineOnly,
                  let file = episodeBuffer.take(bufferKey(nextEpisode)), !file.downloaded {
            preparedURL = file.url
            preparedDefinition = file.definition
        }
        cancelWarm(keepBuffer: true)
        retainWindow(after: target)
        if preparedURL == nil {
            episodeBuffer.suspend()
            enhancements.suspend()
        }

        let keepVisibleFrame = seamless && queuePlayer != nil && (surfaceDisplayed || pictureInPicture)
        detachActiveItemObservers()
        if keepVisibleFrame {
            queuePlayer?.pause()
            currentStream?.pause()
            isPlaying = false
        } else {
            releaseActiveMedia(clearPlayerItem: true)
        }

        let sameEpisode = target == index
        switchedEpisode = !sameEpisode
        seamlessTransition = keepVisibleFrame
        desiredAutoPlay = autoPlay
        index = target; playID = preparedStreamTicket ?? UUID(); resumeAfterGesture = false
        let ticket = playID
        let saved = startAt ?? historyStore?.progress(for: seriesID).flatMap { !$0.completed && $0.episodeID == nextEpisode.id ? $0.position : nil } ?? 0
        position = saved; previewPosition = saved
        if !(keepVisibleFrame && sameEpisode) { duration = 0 }
        preparing = true; stage = "正在获取播放地址"; progress = 0; error = nil
        rendered = false; endMessage = nil; holding = false; scrubbing = false; prefetchStarted = false; finished = false
        if !keepVisibleFrame { videoSize = .zero }

        var downloaded: String?
        #if os(iOS) || os(tvOS)
        if (offlineOnly || checkQualityFallback == nil),
           let local = DownloadLibrary.shared.local(detail.drama, nextEpisode) {
            if let cached = preparedURL { Task { await MediaPreparer.shared.unpin(cached) } }
            preparedStream?.close(); preparedStream = nil; preparedStreamTicket = nil
            source?.cancel()
            preparedURL = local.0
            preparedDefinition = local.1
            downloaded = local.1
            stage = "正在读取下载"
        } else if offlineOnly {
            if let cached = preparedURL { Task { await MediaPreparer.shared.unpin(cached) } }
            preparedStream?.close(); preparedStream = nil; preparedStreamTicket = nil
            source?.cancel()
            preparing = false
            error = "已下载的剧集无法读取，请在下载管理中删除后重新下载。"
            return
        }
        #endif
        let prepared = preparedURL
        let enhanced = prepared != nil && prepared == candidateURL ? readyMovie : nil
        let transferredStream = preparedStream
        let recommendations = app.recommendationPreloads
        let owner = historyOwner, series = detail
        requestTask = Task { [weak self] in
            do {
                let item: AVPlayerItem
                var newURL: URL?
                var newStream: ProgressivePlayback?
                let actualDefinition: String
                var usedRecommendation = false
                if let prepared {
                    guard let self, self.playID == ticket, !self.stopped, !Task.isCancelled else {
                        if downloaded == nil { await MediaPreparer.shared.unpin(prepared) }
                        transferredStream?.close()
                        return
                    }
                    transferredStream?.close()
                    newURL = prepared
                    actualDefinition = preparedDefinition
                    self.progress = 1
                    item = AVPlayerItem(url: enhanced?.url ?? prepared)
                } else if let transferredStream {
                    guard let self, self.playID == ticket, !self.stopped, !Task.isCancelled else {
                        transferredStream.close()
                        return
                    }
                    transferredStream.resume()
                    let metrics = await transferredStream.source.metrics()
                    guard self.playID == ticket, !self.stopped, !Task.isCancelled else {
                        transferredStream.close()
                        return
                    }
                    newStream = transferredStream
                    actualDefinition = preparedDefinition
                    self.progress = min(1, Double(metrics.availableBytes) / Double(max(1, metrics.length)))
                    item = AVPlayerItem(asset: transferredStream.asset)
                    item.preferredForwardBufferDuration = PlaybackBufferPolicy.bufferSeconds
                } else if source == nil, checkQualityFallback == nil, owner == AccountService.shared.historyOwner,
                          let candidate = await recommendations.take(series, episodeID: nextEpisode.id, owner: owner, quality: requestedQuality),
                          owner == AccountService.shared.historyOwner, let media = candidate.take() {
                    item = media.item
                    newStream = media.stream
                    newURL = media.file
                    actualDefinition = requestedQuality
                    usedRecommendation = true
                } else {
                    let track: VideoTrack
                    if let source, let preloaded = await withTaskCancellationHandler(operation: {
                        try? await source.value
                    }, onCancel: { source.cancel() }) {
                        track = preloaded
                    } else {
                        try Task.checkCancellation()
                        track = try await DramaAPI.shared.track(episodeID: nextEpisode.id, seriesID: seriesID, quality: requestedQuality,
                                                               isAlbumEpisode: nextEpisode.isAlbumEpisode)
                    }
                    try Task.checkCancellation()
                    actualDefinition = track.definition
                    if let url = try await MediaPreparer.shared.cachedPlayback(track: track, episodeID: nextEpisode.id) {
                        await MediaPreparer.shared.pin(url)
                        guard let self, self.playID == ticket, !self.stopped, !Task.isCancelled else { await MediaPreparer.shared.unpin(url); return }
                        newURL = url
                        self.progress = 1
                        item = AVPlayerItem(url: url)
                    } else {
                        let stream = try await ProgressivePlayback.open(track: track, episodeID: nextEpisode.id) { [weak self] name, fraction in
                            Task { @MainActor in guard let self, self.playID == ticket, !self.stopped else { return }; self.stage = name; self.progress = fraction.isFinite ? min(max(fraction, 0), 1) : 0 }
                        }
                        guard let self, self.playID == ticket, !self.stopped, !Task.isCancelled else { stream.close(); return }
                        newStream = stream
                        item = AVPlayerItem(asset: stream.asset)
                        item.preferredForwardBufferDuration = PlaybackBufferPolicy.bufferSeconds
                    }
                }
                await PlaybackAudioMix.install(on: item)
                guard let self, self.playID == ticket, !self.stopped, !Task.isCancelled else {
                    newStream?.close()
                    if let newURL, downloaded == nil { await MediaPreparer.shared.unpin(newURL) }
                    return
                }
                if let requested = checkQualityFallback,
                   let notice = PlaybackQuality.fallbackNotice(requested: requested, actualDefinition: actualDefinition) {
                    self.showQualityNotice(notice)
                }
                self.install(item: item, startAt: saved, autoPlay: self.desiredAutoPlay, ticket: ticket,
                             newStream: newStream, newURL: newURL, quality: requestedQuality, downloaded: downloaded, enhanced: enhanced)
                if usedRecommendation {
                    if newStream == nil { self.progress = 1 }
                    else { self.reusedFeedMedia = true }
                }
                if prepared != nil, saved == 0 { self.watchQueuedStart(ticket: ticket) }
            } catch {
                guard let self, self.playID == ticket, !self.stopped, !Task.isCancelled else { return }
                self.seamlessTransition = false; self.buffering = false
                self.preparing = false; self.stage = "准备失败"
                self.error = error is CancellationError ? "播放准备已中断，请重试。" : friendlyError(error)
                self.scheduleRetry(for: error)
            }
        }
    }

    private func ensureQueuePlayer(reusing existing: AVQueuePlayer? = nil) -> AVQueuePlayer {
        if let queuePlayer { return queuePlayer }
        let next = existing ?? AVQueuePlayer()
        soundBinding = sound.bind(to: next)
        next.audiovisualBackgroundPlaybackPolicy = app.backgroundPlayback ? .continuesIfPossible : .automatic
        next.actionAtItemEnd = .pause
        queuePlayer = next
        player = next
        playerObservations = [
            next.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshPlaybackState() }
            },
            next.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in
                    self?.refreshWatchTime()
                    guard let self, let qp = self.queuePlayer, let queued = self.queuedItem,
                          qp.currentItem === queued, self.activeItem !== queued else { return }
                    self.adoptQueuedNext()
                }
            },
        ]
        periodic = next.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, let item = self.activeItem, item === self.queuePlayer?.currentItem,
                      !self.preparing, !self.initialSeekPending, self.portraitScrub == nil,
                      !self.finished, self.error == nil else { return }
                let now = item.currentTime().seconds
                if now.isFinite, self.latestSeekTicket == nil { self.position = max(0, now) }
                let total = self.queuePlayer?.currentItem?.duration.seconds ?? 0
                if total.isFinite && total > 0 { self.duration = total }
                self.refreshPlaybackState()
                if Date().timeIntervalSince(self.lastSave) > 5 { self.saveProgress() }
                if self.reusedFeedMedia, self.progress < 0.999, let stream = self.currentStream {
                    // The stream's original progress callback belongs to its previous owner.
                    let ticket = self.playID
                    let metrics = await stream.source.metrics()
                    guard self.playID == ticket, !self.stopped else { return }
                    let fraction = min(1, Double(metrics.availableBytes) / Double(max(1, metrics.length)))
                    if fraction > self.progress { self.progress = fraction }
                }
                self.prefetchIfReady()
            }
        }
        interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notice in
            if let type = notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
               type == AVAudioSession.InterruptionType.ended.rawValue { return }
            Task { @MainActor in self?.pausePlayback(allowPreload: false) }
        }
        return next
    }

    private var usesSystemControls: Bool {
        #if os(tvOS)
        return true
        #else
        return pictureInPicture
        #endif
    }

    // Includes an outstanding request that is waiting for more media.
    var playbackRequested: Bool {
        PlaybackBufferPolicy.requested(player, pending: preparing || initialSeekPending, desired: desiredAutoPlay)
    }

    #if os(tvOS)
    var episodeFinished: Bool { finished }
    #endif

    /// A later Pause, Play or episode change invalidates this one return.
    func pauseTemporarily() -> UUID? {
        let resume = playbackRequested && !finished && error == nil && endMessage == nil
        pausePlayback(allowPreload: false)
        if resume { temporaryPause = UUID() }
        return temporaryPause
    }

    func resumeIfUnchanged(_ token: UUID?) {
        guard let token, temporaryPause == token else { return }
        temporaryPause = nil
        guard !stopped, !finished, error == nil, endMessage == nil, sceneActive, !playbackRequested else { return }
        toggle()
    }

    // Read current state on the main actor. A KVO event from the previous item may
    // arrive after .playing and otherwise leave the new episode showing a spinner.
    private func refreshPlaybackState() {
        refreshWatchTime()
        guard portraitScrub == nil, let qp = queuePlayer, let item = activeItem, qp.currentItem === item,
              !preparing, error == nil, !finished else { return }
        let playing = qp.rate > 0 && qp.timeControlStatus == .playing
        let waiting = qp.rate > 0 && qp.timeControlStatus == .waitingToPlayAtSpecifiedRate
        // Remember native pauses before a failure zeroes the rate or PiP exits.
        // Do not confuse an ordinary end-of-item pause with a user action.
        #if os(tvOS)
        let nativePause = qp.rate == 0 && qp.timeControlStatus == .paused
        #else
        let nativePause = usesSystemControls && qp.rate == 0
        #endif
        if nativePause, desiredAutoPlay,
           item.status == .readyToPlay, !initialSeekPending, !scrubbing, !resumeAfterGesture,
           item.currentTime().seconds < item.duration.seconds - 0.05 {
            desiredAutoPlay = false
            #if os(tvOS)
            // The Siri Remote usually pauses AVPlayer directly, bypassing pause().
            pausedPreloadID = sceneActive ? playID : nil
            #endif
        }
        // PiP's Play button can start AVPlayer directly after an audio interruption.
        // Restore the stream and the intent used by both queued and ordinary handoffs.
        // Read the live rate: a delayed status callback must never undo a pause.
        if usesSystemControls, !desiredAutoPlay, qp.rate > 0, playing || waiting,
           !initialSeekPending, !scrubbing, !resumeAfterGesture {
            resumePlaybackIntent()
            applyPlaybackRate()
        }
        if playing != isPlaying {
            isPlaying = playing
            uninterruptedSince = playing ? ProcessInfo.processInfo.systemUptime : nil
        }
        if waiting != buffering { buffering = waiting }
        if canPreloadWhilePaused {
            prefetchIfReady()
        } else if !playing, !finished, !preparing, !keepsPausedPreload,
           waiting || !desiredAutoPlay || item.currentTime().seconds < item.duration.seconds - 0.05 {
            pausePreloading()
        }
        let label = activeEnhanced.map { "提前处理 · " + $0.label } ?? PlaybackUpscaler.activeLabel(on: item) ?? "原画"
        if enhancementLabel != label { enhancementLabel = label }
        #if os(tvOS)
        refreshEnhancementHUD()
        #endif
        if !playing { endHold() }
        if (surfaceDisplayed || pictureInPicture || app.backgroundPlayback), item.status == .readyToPlay, playing || !desiredAutoPlay {
            firstFrame(ticket: playID)
        }
        updateNowPlayingInfo()
    }

    func setSceneActive(_ active: Bool) {
        sceneActive = active
        if active { sleepTimer.refresh() }
        else {
            cancelSpeedPreview()
            #if os(tvOS)
            pausedPreloadID = nil
            pausePreloading()
            #else
            enhancements.suspend()
            showEnhancementProgress()
            #endif
        }
        refreshWatchTime()
    }

    private func refreshWatchTime() {
        guard let watchToken else { return }
        let playing = !stopped && !preparing && !finished && error == nil && !resumeAfterGesture
            && activeItem?.status == .readyToPlay && queuePlayer?.currentItem === activeItem
            && queuePlayer?.timeControlStatus == .playing
        WatchTimeTracker.shared.update(watchToken, playing: playing,
                                       seeking: scrubbing || initialSeekPending || latestSeekTicket != nil,
                                       visible: sceneActive, pictureInPicture: pictureInPicture)
    }

    private func install(item: AVPlayerItem, startAt: Double, autoPlay: Bool, ticket: UUID,
                         newStream: ProgressivePlayback?, newURL: URL?, quality: String, downloaded: String? = nil,
                         reusedPlayer: AVQueuePlayer? = nil, enhanced: EnhancedMovie? = nil) {
        item.audioTimePitchAlgorithm = .spectral
        let qp = ensureQueuePlayer(reusing: reusedPlayer)
        releaseActiveMedia(clearPlayerItem: false)
        currentStream = newStream
        currentURL = newURL
        activeEnhanced = enhanced
        currentQuality = quality
        downloadedDefinition = downloaded
        reusedFeedMedia = reusedPlayer != nil
        activeItem = item
        desiredAutoPlay = autoPlay
        qp.automaticallyWaitsToMinimizeStalling = PlaybackBufferPolicy.waitsForBuffer
        qp.actionAtItemEnd = .pause
        preparing = false; buffering = autoPlay
        let currentTime = item.currentTime().seconds
        // Keep the decoded frame and buffered media when both screens resume the same position.
        initialSeekPending = reusedPlayer == nil ? startAt > 0.01 : !currentTime.isFinite || abs(startAt - currentTime) > 0.25
        attachObservers(to: item, ticket: ticket)
        // Clear any leftover items in the queue before replacing current item.
        for existing in qp.items() where existing !== qp.currentItem { qp.remove(existing) }
        if qp.currentItem !== item { qp.replaceCurrentItem(with: item) }
        if reusedPlayer != nil { newStream?.resume() }
        if initialSeekPending {
            let target = CMTime(seconds: startAt, preferredTimescale: 600)
            qp.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] completed in
                Task { @MainActor in
                    guard let self, let item, self.playID == ticket, !self.stopped,
                          self.queuePlayer?.currentItem === item else { return }
                    self.initialSeekPending = false
                    defer { self.refreshWatchTime() }
                    guard completed else {
                        self.buffering = false
                        self.error = "暂时无法恢复播放进度，请重试。"
                        return
                    }
                    NotificationCenter.default.post(name: .hongguoPlaybackSeekCompleted, object: item)
                    if self.desiredAutoPlay, let player = self.queuePlayer {
                        PlaybackBufferPolicy.start(player, rate: self.playbackRate)
                    } else {
                        self.queuePlayer?.pause()
                        self.buffering = false
                        if self.surfaceDisplayed, item.status == .readyToPlay { self.firstFrame(ticket: ticket) }
                    }
                }
            }
        } else if autoPlay {
            PlaybackBufferPolicy.start(qp, rate: playbackRate)
        } else {
            qp.pause()
            buffering = false
        }
        refreshWatchTime()
    }

    private func attachObservers(to item: AVPlayerItem, ticket: UUID) {
        detachActiveItemObservers()
        itemObservations = [
            item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                let status = item.status
                let length = item.duration.seconds
                Task { @MainActor in
                    guard let self, self.playID == ticket else { return }
                    defer { self.refreshWatchTime() }
                    if status == .failed {
                        self.itemFailed("视频播放失败，请重试或选择其他集。", failure: item.error)
                        return
                    }
                    if length.isFinite && length > 0 { self.duration = length }
                    if status == .readyToPlay, (self.surfaceDisplayed || self.pictureInPicture || self.app.backgroundPlayback), (self.isPlaying || !self.desiredAutoPlay) {
                        self.firstFrame(ticket: ticket)
                    }
                }
            },
            item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
                let size = item.presentationSize
                Task { @MainActor in
                    guard let self, self.playID == ticket, size.width > 0, size.height > 0 else { return }
                    self.videoSize = size
                }
            },
        ]
        itemNotifications = [
            NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.playID == ticket else { return }
                    self.ended()
                }
            },
            NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
                let failure = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                Task { @MainActor in
                    guard let self, self.playID == ticket else { return }
                    self.itemFailed("视频播放中断，请重试或选择其他集。", failure: failure ?? self.activeItem?.error)
                }
            },
        ]
    }

    func firstFrame(ticket: UUID) {
        guard ticket == playID, !rendered, !preparing, !initialSeekPending, error == nil, let player, !stopped,
              let item = activeItem, player.currentItem === item, item.status == .readyToPlay else { return }
        rendered = true; seamlessTransition = false; buffering = false
        recordHistoryStart(using: player)
        updateUpscaling()
        if canPreloadWhilePaused { prefetchIfReady() }
    }

    func enhancementChanged() {
        if let queuedItem, queuePlayer?.currentItem === queuedItem { adoptQueuedNext() }
        warmSwap?.cancel()
        warmSwap = nil
        if !app.enhancement.preparesFiles || queuedEnhancementMode != app.enhancement.mode {
            enhancements.clear()
        }
        refreshWarmMovie()
        showEnhancementProgress()
        if activeEnhanced != nil { showNotice("本集已提前处理，设置从下一集生效") }
        updateUpscaling()
        preferencesChanged()
    }

    func updateUpscaling() {
        #if os(tvOS)
        frameActivity = .init()
        defer { refreshEnhancementHUD() }
        #endif
        upscaleTask?.cancel()
        upscaleTask = nil
        guard let item = activeItem, activeEnhanced == nil else { return }
        PlaybackUpscaler.remove(from: item)
        enhancementLabel = "原画"
        let settings = app.enhancement
        guard settings.mode != .original, settings.timing == .realtime,
              rendered, !stopped, !preparing, error == nil, player?.currentItem === item else { return }
        upscaleTask = Task { [weak self, weak item] in
            guard let item, !Task.isCancelled, self?.activeItem === item else { return }
            await PlaybackUpscaler.install(on: item, mode: settings.mode)
            #if os(tvOS)
            guard !Task.isCancelled, let self, self.activeItem === item else { return }
            self.upscaleTask = nil
            self.refreshEnhancementHUD()
            #endif
        }
    }

    #if os(tvOS)
    func enhancementThermalChanged() {
        // Cancel only background encoders. Keep buffered sources, completed
        // outputs and transport intent. The realtime compositor checks each frame.
        if !EnhancementExport.cool, enhancements.runningCount > 0 {
            enhancements.suspend()
            showEnhancementProgress()
        } else {
            if EnhancementExport.cool, canPreloadWhilePaused { prefetchIfReady() }
            refreshEnhancementHUD()
        }
    }

    var needsPausedProgressUpdates: Bool {
        canPreloadWhilePaused && app.enhancement.preparesFiles && enhancements.runningCount > 0
    }

    func refreshEnhancementHUD() {
        guard let item = activeItem, player?.currentItem === item, !stopped, !finished,
              !preparing, error == nil, activeEnhanced != nil || app.enhancement.mode != .original else {
            if !enhancementHUD.isEmpty { enhancementHUD = [] }
            return
        }
        var status = TVEnhancementStatus()
        status.selected = app.enhancement.mode
        status.playing = isPlaying
        status.waiting = buffering
        status.heat = .system
        status.prepared = activeEnhanced?.label
        if app.enhancement.preparesFiles {
            status.ahead = aheadStatus()
        } else if activeEnhanced == nil {
            status.installing = upscaleTask != nil
            status.frames = PlaybackUpscaler.diagnostics(on: item)
            status.fallback = PlaybackUpscaler.failureReason(on: item)
            if rendered, status.frames == nil, !status.installing, status.fallback == nil {
                status.fallback = "当前片源或设备无法启用增强"
            }
        }
        status.stalled = frameActivity.stalled(status.frames?.enhanced,
            playing: isPlaying && !buffering && !scrubbing && latestSeekTicket == nil,
            now: ProcessInfo.processInfo.systemUptime)
        let lines = status.lines
        if lines != enhancementHUD { enhancementHUD = lines }
    }

    private func aheadStatus() -> String {
        guard app.preloadNext else { return "需开启提前缓存" }
        guard !offlineOnly else { return "离线播放未安排新任务" }
        guard index + 1 < detail.episodes.count else { return "没有下一集" }
        guard EnhancementExport.cool else { return "热保护 · 暂停提前处理" }
        guard sceneActive, !pictureInPicture, (isPlaying && !buffering) || keepsPausedPreload else { return "等待继续播放" }
        if enhancements.runningCount > 0 {
            let work = exportingItems.values.map {
                (episode: $0.episode, frames: PlaybackUpscaler.diagnostics(on: $0.item)?.enhanced ?? 0)
            }
            return TVEnhancementStatus.exportProgress(work, jobs: enhancements.runningCount, ready: enhancements.readyCount)
        }
        if enhancements.failedCount > 0 {
            return "完成 \(enhancements.readyCount) · 跳过 \(enhancements.failedCount) · " + (lastExportFailure ?? "处理失败")
        }
        if enhancements.readyCount > 0 { return "已完成 \(enhancements.readyCount) 集" }
        if currentStream != nil && progress < 1 { return "优先缓冲本集" }
        return "等待后续集完整缓存"
    }
    #endif

    private func recordHistoryStart(using player: AVPlayer) {
        if let historyStore {
            let value = player.currentTime().seconds
            historyStore.record(drama: detail.drama, episode: episode, position: value.isFinite ? max(0, value) : position)
            historyStore.flush()
        }
    }

    // Keep the same tasks through AVKit's transient waiting status on resume.
    // While waiting we retain work but do not schedule new files.
    private var keepsPausedPreload: Bool {
        #if os(tvOS)
        return pausedPreloadID == playID && sceneActive && !pictureInPicture &&
            app.preloadNext && !offlineOnly && matchingAccount && !stopped && !finished &&
            !preparing && error == nil && endMessage == nil && !initialSeekPending &&
            !scrubbing && latestSeekTicket == nil && !resumeAfterGesture &&
            activeItem?.status == .readyToPlay && player?.currentItem === activeItem
        #else
        return false
        #endif
    }

    private var canPreloadWhilePaused: Bool {
        keepsPausedPreload && !desiredAutoPlay && player?.rate == 0
    }

    private func resumePlaybackIntent() {
        temporaryPause = nil
        endMessage = nil
        desiredAutoPlay = true
        currentStream?.resume()
    }

    func toggle() {
        if error != nil { retry() }
        else if finished { load(index: index, startAt: 0, autoPlay: true, seamless: true) }
        else if playbackRequested { pause() }
        else {
            endHold()
            resumePlaybackIntent()
            if !preparing, !initialSeekPending, let player {
                PlaybackBufferPolicy.start(player, rate: playbackRate)
            }
        }
    }
    func pause() {
        pausePlayback(allowPreload: true)
    }

    private func pausePlayback(allowPreload: Bool) {
        temporaryPause = nil
        cancelAutomaticRetry()
        resumeAfterGesture = false
        endHold()
        desiredAutoPlay = false
        #if os(tvOS)
        pausedPreloadID = allowPreload && sceneActive ? playID : nil
        #endif
        player?.pause()
        isPlaying = false
        buffering = false
        if canPreloadWhilePaused {
            // Leave range reads enabled. Never advance the playback clock here.
            prefetchIfReady()
        } else {
            currentStream?.pause()
            pausePreloading()
        }
        WatchTimeTracker.shared.update(watchToken, playing: false)
        saveProgress(flush: true); updateNowPlayingInfo()
    }

    private func pauseForSleepTimer(_ message: String) {
        pausePlayback(allowPreload: false)
        endMessage = message
        showNotice(message)
    }
    /// A seek can leave disjoint ranges. Do not paint across an unloaded gap.
    var bufferedPosition: Double {
        guard let item = player?.currentItem else { return 0 }
        return Self.bufferedPosition(at: position, ranges: item.loadedTimeRanges)
    }

    nonisolated static func bufferedPosition(at position: Double, ranges: [NSValue]) -> Double {
        for value in ranges {
            let range = value.timeRangeValue
            let end = range.end.seconds
            if range.start.seconds <= position, position < end, end.isFinite { return end }
        }
        return 0
    }

    /// A drag across the full width moves through the whole episode, or through this much of a longer one.
    nonisolated static let dragSeekSpan: Double = 180
    /// Where a sideways drag of `fraction` of the width (negative to the left) lands from `start`, held a second short of the end.
    nonisolated static func dragSeekTarget(start: Double, duration: Double, fraction: Double) -> Double {
        guard duration > 0 else { return start }
        return min(max(0, start + min(duration, dragSeekSpan) * fraction), max(0, duration - 1))
    }
    /// A sideways drag on the picture only previews the time until release.
    func beginDragSeek() -> Bool {
        guard player != nil, rendered, !scrubbing, duration > 0, error == nil else { return false }
        setSeeking(true); return true
    }
    /// Pause the decoder for silent frame previews without changing the user's playback intent.
    func beginPortraitScrub() -> Bool {
        guard let player, let item = activeItem, player.currentItem === item, beginDragSeek() else { return false }
        portraitScrub = PortraitScrub(origin: currentPlaybackPosition, resume: !finished && player.rate > 0)
        latestSeekTicket = nil
        player.pause()
        // A paused stream may need to load a frame outside the buffered range.
        if !desiredAutoPlay { currentStream?.resume() }
        return true
    }

    /// Keep at most one preview seek in flight and skip superseded targets on slow streams.
    func previewPortraitScrub(at seconds: Double) {
        guard let scrub = portraitScrub, let player, let item = activeItem,
              player.currentItem === item, error == nil else { return }
        previewPosition = min(max(seconds, 0), duration)
        guard !scrub.seeking else { return }
        portraitScrub?.seeking = true
        let requested = previewPosition
        // Only the exact seek on release may reach the episode boundary.
        let target = CMTime(seconds: min(requested, max(0, duration - 1.0 / 600)), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: CMTime(value: 1, timescale: 5), toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.portraitScrub?.id == scrub.id else { return }
                self.portraitScrub?.seeking = false
                if self.previewPosition != requested { self.previewPortraitScrub(at: self.previewPosition) }
            }
        }
    }

    func endDragSeek(from start: Double, commit: Bool) {
        guard scrubbing else { return }
        if commit, abs(previewPosition - start) > 0.2 { setSeeking(false) }
        else {
            scrubbing = false
            if let scrub = portraitScrub {
                previewPosition = scrub.origin
                if !finished { position = scrub.origin }
                seekPlayer(to: scrub.origin)
            }
            refreshWatchTime()
        }
    }
    func previewSpeed(_ speed: Float) {
        guard !stopped else { return }
        let normalized = PlaybackSpeed.normalize(speed)
        guard speedPreview != normalized else { return }
        speedPreview = normalized
        applyPlaybackRate()
    }

    func cancelSpeedPreview() {
        guard speedPreview != nil else { return }
        speedPreview = nil
        applyPlaybackRate()
    }

    func setSpeed(_ speed: Float) {
        let normalized = PlaybackSpeed.normalize(speed)
        speedPreview = nil
        lockedSpeed = nil
        if app.speed != normalized { app.speed = normalized }
        applyPlaybackRate()
        updateNowPlayingInfo()
    }

    private func applyPlaybackRate() {
        if holding { holding = false }
        // A stale timeControlStatus after pausing must never resume playback.
        guard desiredAutoPlay, let player, player.rate > 0, player.rate != playbackRate else { return }
        player.rate = playbackRate
    }
    func setQuality(_ quality: String) {
        if offlineOnly { showNotice("离线播放使用已下载的清晰度"); return }
        let normalized = PlaybackQuality.normalize(quality)
        if let queuedItem, queuePlayer?.currentItem === queuedItem { adoptQueuedNext() }
        guard downloadedDefinition != nil || app.playbackQuality != normalized else { return }
        let currentPos: Double
        if finished {
            currentPos = 0
        } else if !preparing, let seconds = activeItem?.currentTime().seconds, seconds.isFinite {
            currentPos = max(0, seconds)
        } else {
            currentPos = position
        }
        let shouldAutoPlay = finished || playbackRequested
        app.playbackQuality = normalized
        cancelWarm()
        prefetchStarted = false
        load(index: index, startAt: currentPos, autoPlay: shouldAutoPlay, seamless: true, checkQualityFallback: normalized)
    }
    func beginHold() {
        guard isPlaying, rendered, !scrubbing, !holding else { return }
        holding = true
        player?.rate = holdSpeed
        #if !os(tvOS)
        Haptics.holdSpeedBegan()
        #endif
    }
    func endHold() { guard holding else { return }; holding = false; if (player?.rate ?? 0) > 0 { player?.rate = playbackRate } }

    func toggleSpeedLock() -> Bool {
        guard holding, sceneActive, !stopped, !pictureInPicture, !scrubbing, desiredAutoPlay, isPlaying,
              let player, player.timeControlStatus == .playing, let activeItem, player.currentItem === activeItem else { return false }
        lockedSpeed = lockedSpeed == nil ? holdSpeed : nil
        endHold()
        updateNowPlayingInfo()
        let message = lockedSpeed.map { "已锁定 \(PlaybackSpeed.label($0))" } ?? "已取消倍速锁定"
        showQualityNotice(message, duration: .milliseconds(1600))
        return true
    }

    func setSeeking(_ editing: Bool) {
        defer { refreshWatchTime() }
        endHold()
        if editing {
            queueRecovery?.cancel()
            previewPosition = position
            scrubbing = true
            return
        }
        scrubbing = false
        finished = false
        endMessage = nil
        seekPlayer(to: previewPosition)
        position = previewPosition
        saveProgress()
    }

    private func seekPlayer(to seconds: Double) {
        let scrub = portraitScrub
        portraitScrub = nil
        guard let player, let item = player.currentItem else { return }
        if scrub != nil {
            guard item === activeItem, !stopped, error == nil else { return }
            // An interruption can pause the stream between preview and release.
            if !desiredAutoPlay { currentStream?.resume() }
        }
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        let ticket = UUID()
        latestSeekTicket = ticket
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] completed in
            Task { @MainActor in
                guard let self, let item, !self.stopped, self.latestSeekTicket == ticket,
                      self.player?.currentItem === item else { return }
                self.latestSeekTicket = nil
                if self.canPreloadWhilePaused { self.prefetchIfReady() }
                else if scrub != nil, !self.desiredAutoPlay { self.currentStream?.pause() }
                self.refreshWatchTime()
                guard completed else { return }
                NotificationCenter.default.post(name: .hongguoPlaybackSeekCompleted, object: item)
            }
        }
        if scrub?.resume == true, desiredAutoPlay { PlaybackBufferPolicy.start(player, rate: playbackRate) }
    }
    func next() { guard index + 1 < detail.episodes.count else { endMessage = "已到最后一集"; return }; go(to: index + 1) }
    func previous() { guard index > 0 else { endMessage = "已经是第一集"; return }; go(to: index - 1) }
    /// Manual buttons, swipe and the episode sheet switch through here, sliding like a user swipe when a screen is attached.
    func go(to target: Int) {
        guard detail.episodes.indices.contains(target), target != index, !stopped else { return }
        cancelAutomaticRetry()
        if let onSlide { onSlide(target) } else { load(index: target, startAt: 0) }
    }
    /// A page drag or slide pauses the picture without changing the user's pause intent; coming back to the same episode resumes it.
    func holdForGesture() {
        if finished { requestTask?.cancel() }
        cancelAutomaticRetry()
        endHold()
        if !resumeAfterGesture { resumeAfterGesture = playbackRequested }
        player?.pause()
        WatchTimeTracker.shared.update(watchToken, playing: false)
    }
    func releaseGesture() {
        let resume = resumeAfterGesture; resumeAfterGesture = false
        guard resume, desiredAutoPlay, !preparing, !initialSeekPending, !stopped, !finished, error == nil, let player else { return }
        endMessage = nil; PlaybackBufferPolicy.start(player, rate: playbackRate)
        refreshWatchTime()
    }
    private func itemFailed(_ message: String, failure: Error?) {
        guard !stopped, !finished, retryTask == nil else { return }
        #if os(tvOS)
        pausedPreloadID = nil
        pausePreloading()
        #endif
        // PiP and the Siri Remote can pause AVPlayer without calling pause() here.
        let mayRetry = PlaybackBufferPolicy.allowsRecovery(player, desired: desiredAutoPlay,
                                                       systemControls: usesSystemControls, itemFailed: activeItem?.status == .failed)
        if activeEnhanced != nil, let url = currentURL, matchingAccount, !preparing {
            // Retry the pinned original only once. A failed derivative never
            // causes another download, and the playback intent is preserved.
            let replacement = AVPlayerItem(url: url)
            let at = currentPlaybackPosition
            currentURL = nil
            cancelWarm(keepBuffer: true)
            playID = UUID()
            rendered = false
            prefetchStarted = false
            install(item: replacement, startAt: at, autoPlay: mayRetry, ticket: playID,
                    newStream: nil, newURL: url, quality: currentQuality, downloaded: downloadedDefinition)
            Task { await PlaybackAudioMix.install(on: replacement) }
            return
        }
        seamlessTransition = false
        error = message
        buffering = false
        if currentStream != nil, mayRetry { scheduleRetry(for: failure) }
        if retryTask == nil { pausePlayback(allowPreload: false) }
    }

    private func cancelAutomaticRetry() {
        retryTask?.cancel()
        retryTask = nil
        if retrySeconds != nil { retrySeconds = nil }
    }

    private func scheduleRetry(for failure: Error?) {
        guard desiredAutoPlay, !stopped, !finished, !offlineOnly, retryTask == nil,
              let delay = PlaybackRetry.delay(for: failure, attempt: retryAttempt) else { return }
        let ticket = playID
        player?.pause()
        isPlaying = false
        refreshWatchTime()
        updateNowPlayingInfo()
        retryTask = Task { [weak self] in
            do {
                try await PlaybackRetry.countdown(delay) { self?.retrySeconds = $0 }
            } catch { return }
            guard let self, self.playID == ticket else { return }
            self.retryTask = nil
            self.retrySeconds = nil
            self.sleepTimer.refresh()
            guard self.desiredAutoPlay, !self.stopped, !self.finished, self.error != nil,
                  self.accountToken == AccountService.shared.playbackToken,
                  self.historyOwner == AccountService.shared.historyOwner else { return }
            self.load(index: self.index, startAt: self.position, seamless: self.pictureInPicture,
                      retryAttempt: self.retryAttempt + 1)
        }
    }

    func retry() { load(index: index, startAt: finished ? 0 : position, autoPlay: true, seamless: false) }
    func suspend() {
        // AVQueuePlayer may advance before the observation arrives on the main actor.
        // Take ownership before discarding any pending preload.
        desiredAutoPlay = false
        player?.pause()
        if let queuedItem, queuePlayer?.currentItem === queuedItem { adoptQueuedNext() }
        queueRecovery?.cancel()
        resumeAfterGesture = false; pausePlayback(allowPreload: false); cancelWarm(); prefetchStarted = false
        if preparing { requestTask?.cancel(); playID = UUID(); preparing = false; seamlessTransition = false; error = "播放准备已暂停，回到前台后可重试。" }
    }
    func setPictureInPicture(_ active: Bool) {
        // AVKit can leave PiP before its last transport observation is delivered.
        if pictureInPicture && !active { refreshPlaybackState() }
        pictureInPicture = active
        refreshWatchTime()
        preferencesChanged()
    }

    func preferencesChanged() {
        queuePlayer?.audiovisualBackgroundPlaybackPolicy = app.backgroundPlayback ? .continuesIfPossible : .automatic
        guard !finished, !stopped else { return }
        if let queuedItem, queuePlayer?.currentItem === queuedItem { adoptQueuedNext() }
        if !app.preloadNext { pausePreloading() }
        retainWindow(after: index)
        let allowAutoNext = app.autoNext && !sleepTimer.blocksAutoAdvance
        let nearEnd = duration > 0 && duration - position <= 15 * Double(playbackRate)
        let continuousContinuation = (pictureInPicture || app.backgroundPlayback) && allowAutoNext && nearEnd
        if !app.preloadNext && (!continuousContinuation || (warmStreamTicket == nil && warmDownload == nil && warmURL == nil)) {
            cancelWarm()
            prefetchStarted = false
        }
        syncQueuedNextItem()
        prefetchIfReady()
    }

    func showNotice(_ text: String) {
        showQualityNotice(text)
    }

    private func showQualityNotice(_ text: String, duration: Duration = .seconds(2.6)) {
        qualityNoticeTask?.cancel()
        qualityNotice = text
        qualityNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.qualityNotice = nil
        }
    }

    private func recordEpisodeCompletion() {
        if rendered {
            AccountService.shared.observePlayback(drama: detail.drama, episode: episode, position: duration, duration: duration, token: accountToken, force: true)
            if let historyStore {
                historyStore.updatePosition(dramaID: detail.drama.id, episodeID: episode.id, position: 0, completed: true)
                historyStore.flush()
            }
        }
    }

    private func adoptQueuedNext() {
        guard !stopped, let qp = queuePlayer, let nextItem = queuedItem, qp.currentItem === nextItem,
              index + 1 < detail.episodes.count,
              warmEpisodeID == detail.episodes[index + 1].id else { return }
        cancelAutomaticRetry()
        retryAttempt = 0
        recordEpisodeCompletion()
        endHold()
        let nextURL = warmDownload ?? warmURL, stream = warmStream, ticket = warmStreamTicket ?? UUID(), quality = warmQuality
        let downloaded = warmDownload != nil ? warmDefinition : nil
        let promoted = warmEnhanced
        queuedItem = nil; warmURL = nil; warmStream = nil; warmStreamTicket = nil
        cancelWarm(keepBuffer: true)
        releaseActiveMedia(clearPlayerItem: false)

        currentURL = nextURL
        activeEnhanced = promoted
        currentStream = stream
        currentQuality = quality
        downloadedDefinition = downloaded
        progress = stream == nil ? 1 : 0
        activeItem = nextItem
        switchedEpisode = true
        seamlessTransition = true
        index += 1
        retainWindow(after: index)
        playID = ticket
        position = 0
        let length = nextItem.duration.seconds
        duration = (length.isFinite && length > 0) ? length : 0
        previewPosition = 0
        preparing = false; buffering = false; error = nil
        rendered = false; endMessage = nil; holding = false; scrubbing = false; prefetchStarted = false; finished = false
        desiredAutoPlay = app.autoNext && !sleepTimer.blocksAutoAdvance
            && PlaybackBufferPolicy.allowsRecovery(qp, desired: desiredAutoPlay, systemControls: usesSystemControls)
        let size = nextItem.presentationSize
        if size.width > 0, size.height > 0 { videoSize = size }
        attachObservers(to: nextItem, ticket: ticket)
        if desiredAutoPlay { PlaybackBufferPolicy.start(qp, rate: playbackRate) }
        else { qp.pause() }
        refreshPlaybackState()
        if nextURL != nil { watchQueuedStart(ticket: ticket) }
    }

    private func stalledMovieURL(for ticket: UUID) -> URL? {
        guard !Task.isCancelled, playID == ticket, !scrubbing, !resumeAfterGesture,
              !finished, error == nil, let qp = queuePlayer, qp.currentItem === activeItem,
              !(qp.currentTime().seconds >= 0.05),
              PlaybackBufferPolicy.allowsRecovery(qp, desired: desiredAutoPlay, systemControls: usesSystemControls)
        else { return nil }
        return currentURL
    }

    // Retry a stalled handoff once from the same pinned movie, without another
    // network request. Never override a user pause, gesture, seek or item change.
    private func watchQueuedStart(ticket: UUID, retried: Bool = false) {
        queueRecovery = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, let url = self.stalledMovieURL(for: ticket) else { return }
            if retried {
                self.pausePlayback(allowPreload: false)
                self.buffering = false
                self.seamlessTransition = false
                self.error = "下一集未能开始播放，请重试。"
                return
            }
            let replacement = AVPlayerItem(url: url)
            await PlaybackAudioMix.install(on: replacement)
            guard self.stalledMovieURL(for: ticket) == url else { return }
            self.cancelWarm(keepBuffer: true)
            self.currentURL = nil // transfer the pin to the replacement
            self.playID = UUID()
            self.rendered = false
            self.prefetchStarted = false
            self.install(item: replacement, startAt: 0, autoPlay: true, ticket: self.playID,
                         newStream: nil, newURL: url, quality: self.currentQuality, downloaded: self.downloadedDefinition)
            self.watchQueuedStart(ticket: self.playID, retried: true)
        }
    }

    private func ended() {
        guard portraitScrub == nil else { return }
        if let qp = queuePlayer, let queued = queuedItem {
            if qp.currentItem === queued { adoptQueuedNext(); return }
            // The end notification and currentItem KVO have no guaranteed order.
            // Give .advance a chance before falling back to an ordinary load.
            let ticket = playID
            queueRecovery?.cancel()
            queueRecovery = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, self.playID == ticket, !self.stopped else { return }
                if qp.currentItem === queued { self.adoptQueuedNext() }
                else { self.finishEpisode() }
            }
            return
        }
        finishEpisode()
    }

    private func finishEpisode() {
        guard !finished else { return }
        WatchTimeTracker.shared.update(watchToken, playing: false)
        recordEpisodeCompletion()
        endHold(); isPlaying = false; position = 0; finished = true
        pausePreloading()
        if sleepTimer.consumeEpisodeEnded() {
            desiredAutoPlay = false
            endMessage = "本集已播完，定时关闭已暂停"
            showNotice("本集已播完，定时关闭已暂停")
            updateNowPlayingInfo()
            return
        }
        if index + 1 < detail.episodes.count {
            if app.autoNext {
                // Seamless auto-next: reuse the player and hold the last frame instead of sliding to a placeholder.
                load(index: index + 1, startAt: 0, autoPlay: desiredAutoPlay, seamless: true)
            } else {
                endMessage = "本集已播完，上滑观看下一集"
            }
        } else {
            #if os(tvOS)
            // Exhausting a partial catalogue is not evidence that the season ended.
            if needsCatalogueRefresh {
                endMessage = "已播完当前目录的分集"
                updateNowPlayingInfo()
                return
            }
            #endif
            endMessage = "已播完最后一集"
            if !offlineOnly, detail.serializing != true {
                let ticket = playID
                requestTask = Task { [weak self] in await self?.advanceSeason(ticket: ticket) }
            }
        }
        updateNowPlayingInfo()
    }

    private var isAppBackgrounded: Bool {
        #if os(tvOS)
        return !sceneActive
        #elseif os(iOS)
        return UIApplication.shared.applicationState == .background
        #else
        return false
        #endif
    }

    /// Keep the existing player, PiP surface and sleep timer. The old detail screen
    /// and feed handoff must only ever receive progress belonging to their season.
    private func advanceSeason(ticket: UUID) async {
        func current() -> Bool {
            !Task.isCancelled && !stopped && finished && playID == ticket && !scrubbing
                && accountToken == AccountService.shared.playbackToken && historyOwner == AccountService.shared.historyOwner
        }
        func canStart() -> Bool {
            current() && app.autoNext && desiredAutoPlay && !sleepTimer.blocksAutoAdvance
                && (!isAppBackgrounded || app.backgroundPlayback || pictureInPicture)
        }
        let drama = detail.drama
        guard current(), let works = try? await DramaAPI.shared.related(id: drama.id), current(),
              let next = RelatedWorks.nextSeason(works, currentID: drama.id, title: drama.title),
              !completedSeasons.contains(next.id) else { return }
        if next.upcoming {
            let release = (try? await DramaAPI.shared.upcomingRelease(id: next.id, title: next.drama.title)) ?? ""
            guard current() else { return }
            endMessage = "已播完最后一集，\(next.season)\(release.isEmpty ? "待上线" : release)，可在详情页预约"
            return
        }
        guard canStart() else {
            if !app.autoNext { endMessage = "已播完最后一集，\(next.season)可在详情页观看" }
            return
        }
        let loading = "正在加载\(next.season)…"
        endMessage = loading
        #if os(tvOS)
        // Keep the new season's listing provenance for its own end-of-catalogue decision.
        let nextShow = try? await TVShowLoader.load(next.drama)
        let loaded = nextShow?.detail
        #else
        let loaded = try? await app.libraryDetail(next.drama)
        #endif
        if playID == ticket, finished, endMessage == loading { endMessage = "已播完最后一集" }
        guard current() else { return }
        sleepTimer.refresh()
        guard canStart(), let loaded, loaded.drama.id == next.id, !loaded.episodes.isEmpty else {
            if desiredAutoPlay { endMessage = "已播完最后一集，\(next.season)可在详情页观看" }
            return
        }
        completedSeasons.insert(drama.id)
        onClose?(LibraryEntry(drama: drama, episodeID: episode.id, episodeIndex: episode.index,
                              position: 0, updatedAt: Date(), completed: true))
        onClose = nil
        feedHandoff?.discard()
        feedHandoff = nil
        app.updateFollowingDetail(loaded)
        let entry = app.progress(for: next.id)
        let target = entry?.resumeIndex(in: loaded.episodes) ?? 0
        let resume = entry.flatMap { !$0.completed && ($0.episodeID == loaded.episodes[target].id ||
            $0.episodeIndex == loaded.episodes[target].index) ? $0.position : nil } ?? 0
        recordsLocalHistory = true
        index = 0
        duration = 0
        lockedSpeed = nil
        #if os(tvOS)
        needsCatalogueRefresh = nextShow?.needsCatalogueRefresh ?? true
        #endif
        detail = loaded
        #if os(iOS)
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled = loaded.episodes.count > 1
        MPRemoteCommandCenter.shared().previousTrackCommand.isEnabled = loaded.episodes.count > 1
        #endif
        load(index: target, startAt: resume, seamless: true)
        showNotice("正在续播\(next.season)")
    }

    private func shouldStreamNext() -> Bool {
        let allowAutoNext = app.autoNext && !sleepTimer.blocksAutoAdvance
        let nearEnd = duration > 0 && duration - position <= 15 * Double(playbackRate)
        return (pictureInPicture || app.backgroundPlayback) && allowAutoNext && nearEnd
    }

    private func shouldEnqueueWarmStream() -> Bool {
        let allowAutoNext = app.autoNext && !sleepTimer.blocksAutoAdvance
        let nearEnd = duration > 0 && duration - position <= 15 * Double(playbackRate)
        return allowAutoNext && nearEnd
    }

    private func enqueueWarmStreamIfReady() {
        guard !stopped, warmItem == nil, warmQueueTask == nil,
              let stream = warmStream, let episodeID = warmEpisodeID,
              index + 1 < detail.episodes.count,
              detail.episodes[index + 1].id == episodeID,
              warmQuality == app.playbackQuality else { return }
        let ticket = playID, quality = warmQuality
        warmQueueTask = Task { [weak self] in
            let item = AVPlayerItem(asset: stream.asset)
            item.preferredForwardBufferDuration = PlaybackBufferPolicy.bufferSeconds
            await PlaybackAudioMix.install(on: item)
            guard let self, !Task.isCancelled, self.playID == ticket, !self.stopped,
                  self.warmStream === stream, self.app.playbackQuality == quality else { return }
            self.warmQueueTask = nil
            self.warmItem = item
            self.syncQueuedNextItem()
        }
    }

    private var matchingAccount: Bool {
        accountToken == AccountService.shared.playbackToken && historyOwner == AccountService.shared.historyOwner
    }

    private func bufferKey(_ episode: Episode) -> EpisodeBuffer.Key {
        EpisodeBuffer.Key(series: detail.drama.id, episode: episode.id,
                          quality: app.playbackQuality, album: episode.isAlbumEpisode)
    }

    /// N+1 alone can be attached to AVQueuePlayer. Other ready files are pinned
    /// in the disposable cache, without allocating AVPlayerItems or decoders.
    private func retainWindow(after current: Int) {
        guard app.preloadNext, !offlineOnly, matchingAccount else {
            enhancements.clear()
            episodeBuffer.clear()
            bufferedEpisodes = 0
            return
        }
        let targets = detail.episodes.dropFirst(current + 1).prefix(EpisodePreloadDepth.clamp(app.preloadDepth))
        enhancements.retain(targets.map { bufferKey($0) })
        episodeBuffer.retain(targets.filter { $0.id != warmEpisodeID }.map { bufferKey($0) })
        let ready = episodeBuffer.count + (warmURL != nil || warmDownload != nil ? 1 : 0)
        if bufferedEpisodes != ready { bufferedEpisodes = ready }
    }

    private func preparedMovie(key: EpisodeBuffer.Key, url: URL?) -> EnhancedMovie? {
        guard app.enhancement.preparesFiles, app.preloadNext, !offlineOnly, matchingAccount, let url,
              let result = enhancements.value(for: .init(key: key, url: url, mode: app.enhancement.mode)),
              FileManager.default.isReadableFile(atPath: result.url.path) else { return nil }
        return result
    }

    private func showEnhancementProgress() {
        let text = "提前处理 · 已完成 \(enhancements.readyCount) · 进行中 \(enhancements.runningCount)"
            + (enhancements.failedCount > 0 ? " · 跳过 \(enhancements.failedCount)" : "")
        if enhancementProgress != text { enhancementProgress = text }
        #if os(tvOS)
        if enhancements.failedCount == 0 { lastExportFailure = nil }
        refreshEnhancementHUD()
        #endif
    }

    private func processNextFiles() {
        guard app.enhancement.preparesFiles, sceneActive, !pictureInPicture, EnhancementExport.cool else {
            enhancements.suspend()
            showEnhancementProgress()
            return
        }
        let targets = detail.episodes.dropFirst(index + 1).prefix(EpisodePreloadDepth.clamp(app.preloadDepth))
        let requests: [EnhancementRequest] = targets.compactMap { next in
            let key = bufferKey(next)
            let source = next.id == warmEpisodeID ? (warmDownload ?? warmURL) : episodeBuffer.file(for: key)?.url
            guard let source, source.isFileURL else { return nil }
            return EnhancementRequest(key: key, url: source, mode: app.enhancement.mode)
        }
        queuedEnhancementMode = app.enhancement.mode
        enhancements.update(requests, limit: app.enhancement.jobs, run: { [weak self] request in
            // An eviction can race cleanup of a cancelled export. Keep its
            // input pinned independently until the encoder has actually exited.
            await MediaPreparer.shared.pin(request.url)
            defer { Task { await MediaPreparer.shared.unpin(request.url) } }
            try Task.checkCancellation()
            #if os(tvOS)
            let id = UUID()
            defer { self?.exportingItems[id] = nil }
            do {
                return try await EnhancementExport.make(request.url, mode: request.mode, started: { [weak self] item in
                    guard !Task.isCancelled, let self,
                          let episode = self.detail.episodes.first(where: { $0.id == request.key.episode }) else { return }
                    self.exportingItems[id] = (episode.index, item)
                })
            } catch {
                if !Task.isCancelled {
                    let reason: String
                    switch error as? EnhancementFailure {
                    case .unsupported: reason = "档位不支持"
                    case .input: reason = "片源不适用"
                    case .tooHot: reason = "系统热保护"
                    case .timeout: reason = "处理超时"
                    case .encoder: reason = "编码失败"
                    case .invalid: reason = "输出未通过检查"
                    default: reason = "处理失败"
                    }
                    self?.lastExportFailure = reason
                }
                throw error
            }
            #else
            return try await EnhancementExport.make(request.url, mode: request.mode)
            #endif
        }, changed: { [weak self] in
            self?.showEnhancementProgress()
            self?.prefetchIfReady()
        })
        showEnhancementProgress()
        refreshWarmMovie()
    }

    /// Swap a queued file only, with enough time to initialize its decoder.
    /// No play(), seek, or replacement of the current item on export completion.
    private func refreshWarmMovie() {
        guard warmSwap == nil, let original = warmDownload ?? warmURL, let prior = warmItem,
              index + 1 < detail.episodes.count, let current = activeItem,
              let qp = queuePlayer, qp.currentItem === current,
              warmEpisodeID == detail.episodes[index + 1].id, matchingAccount else { return }
        let key = bufferKey(detail.episodes[index + 1])
        let result = preparedMovie(key: key, url: original)
        guard result !== warmEnhanced else { return }
        let ticket = playID
        if result != nil && (duration <= 0 || duration - position <= 2 * Double(playbackRate)) { return }
        warmSwap = Task { [weak self, weak current, weak prior] in
            let nextItem = AVPlayerItem(url: result?.url ?? original)
            await PlaybackAudioMix.install(on: nextItem)
            guard let self, !Task.isCancelled, self.playID == ticket else { return }
            self.warmSwap = nil
            guard !self.stopped, !self.finished, self.matchingAccount,
                  let current, let prior, self.activeItem === current, qp.currentItem === current,
                  self.warmItem === prior, self.warmEpisodeID == key.episode,
                  self.warmQuality == key.quality, self.app.playbackQuality == key.quality,
                  self.preparedMovie(key: key, url: original) === result else { return }
            if result != nil && ((!self.isPlaying && !self.canPreloadWhilePaused) || self.scrubbing ||
                self.duration - self.position <= 2 * Double(self.playbackRate)) { return }
            if let queued = self.queuedItem {
                guard queued === prior, qp.currentItem === current else { return }
                qp.remove(queued)
                self.queuedItem = nil
                qp.actionAtItemEnd = .pause
            }
            self.warmItem = nextItem
            self.warmEnhanced = result
            self.syncQueuedNextItem()
        }
    }

    private func useNextFile(_ file: EpisodeBuffer.File, for next: Episode) {
        let ticket = playID
        warmEpisodeID = next.id
        warmQuality = app.playbackQuality
        warmDefinition = file.definition
        if file.downloaded { warmDownload = file.url } else { warmURL = file.url }
        let key = bufferKey(next)
        warmTask = Task { [weak self] in
            let enhanced = self?.preparedMovie(key: key, url: file.url)
            let item = AVPlayerItem(url: enhanced?.url ?? file.url)
            await PlaybackAudioMix.install(on: item)
            guard let self, !Task.isCancelled, self.playID == ticket, !self.stopped,
                  self.matchingAccount, self.warmEpisodeID == next.id,
                  self.warmQuality == self.app.playbackQuality else { return }
            self.warmItem = item
            self.warmEnhanced = enhanced
            self.syncQueuedNextItem()
            self.refreshWarmMovie()
        }
    }

    private func preloadFiles() {
        retainWindow(after: index)
        guard index + 1 < detail.episodes.count else { return }
        let next = detail.episodes[index + 1]
        let key = bufferKey(next)
        if warmEpisodeID == nil, episodeBuffer.hasFile(key), let ready = episodeBuffer.take(key) {
            useNextFile(ready, for: next)
        }
        // Re-evaluate on each completion. A still-relevant download survives a
        // natural episode boundary, while an explicit jump takes priority.
        let series = detail.drama
        episodeBuffer.startNext(fetch: { [weak self] key in
            guard self?.matchingAccount == true, self?.app.preloadNext == true,
                  self?.app.playbackQuality == key.quality else { throw CancellationError() }
            #if os(iOS) || os(tvOS)
            if let episode = self?.detail.episodes.first(where: { $0.id == key.episode }),
               let (url, definition) = DownloadLibrary.shared.local(series, episode) {
                return EpisodeBuffer.File(url: url, definition: definition, downloaded: true)
            }
            #endif
            let track = try await DramaAPI.shared.track(episodeID: key.episode, seriesID: key.series,
                                                        quality: key.quality, isAlbumEpisode: key.album)
            try Task.checkCancellation()
            guard self?.matchingAccount == true else { throw CancellationError() }
            let url = try await MediaPreparer.shared.prepare(track: track, episodeID: key.episode) { _, _ in }
            try Task.checkCancellation()
            guard self?.matchingAccount == true else { throw CancellationError() }
            await MediaPreparer.shared.pin(url)
            return EpisodeBuffer.File(url: url, definition: track.definition, downloaded: false)
        }, changed: { [weak self] in
            guard let self else { return }
            self.retainWindow(after: self.index)
            self.prefetchIfReady()
        })
    }

    /// Keep using the active stream's verified range cache. Fetching a second
    /// copy of this movie would compete with the player on slow connections.
    private func fillCurrent(_ stream: ProgressivePlayback) {
        guard fillTask == nil, !fillFailed else { return }
        if canPreloadWhilePaused { stream.resume() } // Resume the data source only.
        let ticket = playID, start = currentPlaybackPosition
        fillTask = Task(priority: .utility) { [weak self] in
            do {
                try await stream.source.fillForPlayback(from: start)
                let metrics = await stream.source.metrics()
                guard !Task.isCancelled, let self, self.playID == ticket, self.currentStream === stream else { return }
                self.fillTask = nil
                if metrics.length > 0, metrics.availableBytes == metrics.length {
                    self.progress = 1
                    self.prefetchIfReady()
                } else {
                    self.fillFailed = true
                }
            } catch {
                guard !Task.isCancelled, let self, self.playID == ticket, self.currentStream === stream else { return }
                self.fillTask = nil
                self.fillFailed = true  // Playback can still rely on ordinary demand reads.
            }
        }
    }

    private func pausePreloading() {
        fillTask?.cancel()
        fillTask = nil
        episodeBuffer.suspend()
        enhancements.suspend()
        showEnhancementProgress()
    }

    private func prefetchIfReady() {
        guard !stopped, !finished, !preparing, error == nil, !initialSeekPending,
              rendered, !scrubbing, player?.currentItem === activeItem else { return }
        let paused = canPreloadWhilePaused
        guard isPlaying || paused else { return }
        guard matchingAccount else { cancelWarm(); return }
        guard paused || (player?.timeControlStatus == .playing && playbackRequested) else { return }
        let nearEnd = shouldEnqueueWarmStream()
        if app.preloadNext && !offlineOnly {
            let steady = uninterruptedSince.map { ProcessInfo.processInfo.systemUptime - $0 >= 3 } ?? false
            #if os(tvOS)
            if !paused && steady { pausedPreloadID = nil }
            #endif
            if let currentStream, progress < 1 {
                // Only read beyond the player once it has some runway. A seek
                // or a stall yields priority back to foreground range requests.
                let end = bufferedPosition
                // Some resource-loader items don't advertise time ranges. The
                // source also yields to every pending foreground block read.
                let safe = currentStream.asset.url.isFileURL ||
                    end - position >= min(5, 2 * Double(playbackRate)) ||
                    (duration > 0 && end >= duration - 0.1) || (end == 0 && steady)
                guard paused || safe else {
                    if !keepsPausedPreload { pausePreloading() }
                    return
                }
                if !fillFailed { fillCurrent(currentStream); return }
            } else {
                preloadFiles()
                processNextFiles()
                if !episodeBuffer.blocked || warmEpisodeID != nil { return }
            }
        }
        // On a cache miss/failure near the end, use the original lightweight
        // handoff. Preloading off still allows the existing PiP continuation.
        guard !paused, index + 1 < detail.episodes.count,
              shouldStreamNext() || (app.preloadNext && (nearEnd || offlineOnly)) else { return }
        if prefetchStarted {
            if nearEnd { enqueueWarmStreamIfReady() }
            return
        }
        guard warmEpisodeID == nil else { return }
        prefetchStarted = true
        let next = detail.episodes[index + 1], ticket = playID, quality = app.playbackQuality
        #if os(iOS) || os(tvOS)
        if let (url, definition) = DownloadLibrary.shared.local(detail.drama, next) {
            useNextFile(.init(url: url, definition: definition, downloaded: true), for: next)
            return
        }
        if offlineOnly { return }
        #endif
        warmEpisodeID = next.id
        warmQuality = quality
        let source = Task { [seriesID = detail.drama.id] in
            try await DramaAPI.shared.track(episodeID: next.id, seriesID: seriesID, quality: quality,
                                            isAlbumEpisode: next.isAlbumEpisode)
        }
        let streamTicket = UUID()
        warmStreamTicket = streamTicket
        warmSource = source
        warmTask = Task { [weak self] in
            do {
                let track = try await source.value
                try Task.checkCancellation()
                if let cached = try await MediaPreparer.shared.cachedPlayback(track: track, episodeID: next.id) {
                    await MediaPreparer.shared.pin(cached)
                    guard let self, !Task.isCancelled, self.playID == ticket, !self.stopped, self.matchingAccount,
                          self.app.playbackQuality == quality, self.app.preloadNext || self.shouldStreamNext() else {
                        await MediaPreparer.shared.unpin(cached); return
                    }
                    self.warmSource = nil
                    self.warmStreamTicket = nil
                    self.useNextFile(.init(url: cached, definition: track.definition, downloaded: false), for: next)
                    return
                }
                let stream = try await ProgressivePlayback.open(track: track, episodeID: next.id) { [weak self] _, fraction in
                    Task { @MainActor in
                        guard let self, self.playID == streamTicket, !self.stopped, fraction.isFinite else { return }
                        self.progress = min(max(fraction, 0), 1)
                    }
                }
                guard let self, !Task.isCancelled, self.playID == ticket, !self.stopped, self.matchingAccount,
                      self.app.playbackQuality == quality, self.app.preloadNext || self.shouldStreamNext() else {
                    stream.close(); return
                }
                self.warmSource = nil
                self.warmStream = stream
                self.warmDefinition = track.definition
                if self.shouldEnqueueWarmStream() { self.enqueueWarmStreamIfReady() }
            } catch { }
        }
    }

    /// Enqueues the prepared next episode directly into AVQueuePlayer when autoNext is on, or removes it when turned off.
    private func syncQueuedNextItem() {
        guard let qp = queuePlayer else { return }
        if finished || !app.autoNext || sleepTimer.blocksAutoAdvance {
            if let queuedItem { qp.remove(queuedItem) }
            queuedItem = nil
            qp.actionAtItemEnd = .pause
            return
        }
        guard queuedItem == nil, index + 1 < detail.episodes.count,
              let current = activeItem, qp.currentItem === current,
              warmEpisodeID == detail.episodes[index + 1].id,
              warmQuality == app.playbackQuality, let nextItem = warmItem else { return }
        nextItem.audioTimePitchAlgorithm = .spectral
        guard qp.canInsert(nextItem, after: current) else { return }
        queuedItem = nextItem
        qp.insert(nextItem, after: current)
        qp.actionAtItemEnd = .advance
    }

    private func cancelWarm(keepBuffer: Bool = false) {
        fillTask?.cancel()
        fillTask = nil
        fillFailed = false
        warmSwap?.cancel()
        warmSwap = nil
        if !keepBuffer {
            enhancements.clear()
            episodeBuffer.clear()
            bufferedEpisodes = 0
        }
        warmSource?.cancel(); warmSource = nil
        warmTask?.cancel(); warmTask = nil
        warmQueueTask?.cancel(); warmQueueTask = nil
        queuePlayer?.actionAtItemEnd = .pause
        if let queued = queuedItem { queuePlayer?.remove(queued) }
        queuedItem = nil
        warmItem = nil
        warmEnhanced = nil
        warmStream?.close(); warmStream = nil; warmStreamTicket = nil
        if let url = warmURL { Task { await MediaPreparer.shared.unpin(url) } }
        warmURL = nil; warmDownload = nil; warmDefinition = ""; warmEpisodeID = nil; warmQuality = ""
    }

    var currentPlaybackPosition: Double {
        if let scrub = portraitScrub { return scrub.origin }
        let value = rendered && latestSeekTicket == nil ? (activeItem?.currentTime().seconds ?? position) : position
        return value.isFinite ? max(0, value) : position
    }

    /// Only use the last position reported by the receiver, in the same account scope as local playback.
    func saveTVProgress(index: Int, seconds: Double, length: Double) {
        guard !stopped, detail.episodes.indices.contains(index), seconds.isFinite, seconds > 0 else { return }
        let episode = detail.episodes[index]
        if let historyStore {
            historyStore.record(drama: detail.drama, episode: episode, position: seconds)
            historyStore.flush()
        }
        if length > 0 {
            AccountService.shared.observePlayback(drama: detail.drama, episode: episode, position: seconds,
                                                   duration: length, token: accountToken, force: false)
        }
    }

    private func saveProgress(flush: Bool = false) {
        guard rendered, !finished else { return }
        let current = currentPlaybackPosition
        if let historyStore {
            historyStore.updatePosition(dramaID: detail.drama.id, episodeID: episode.id, position: current)
            if flush { historyStore.flush() }
        }
        AccountService.shared.observePlayback(drama: detail.drama, episode: episode, position: current, duration: duration, token: accountToken, force: flush)
        lastSave = Date()
    }

    private func detachActiveItemObservers() {
        portraitScrub = nil
        queueRecovery?.cancel(); queueRecovery = nil
        itemObservations.removeAll()
        itemNotifications.forEach { NotificationCenter.default.removeObserver($0) }
        itemNotifications.removeAll()
    }

    private func releaseActiveMedia(clearPlayerItem: Bool) {
        #if os(tvOS)
        enhancementHUD = []
        frameActivity = .init()
        #endif
        upscaleTask?.cancel()
        upscaleTask = nil
        enhancementLabel = "原画"
        activeEnhanced = nil
        if let activeItem { PlaybackUpscaler.remove(from: activeItem) }
        WatchTimeTracker.shared.update(watchToken, playing: false)
        endHold()
        detachActiveItemObservers()
        activeItem = nil
        initialSeekPending = false
        latestSeekTicket = nil
        if clearPlayerItem {
            queuePlayer?.pause()
            queuePlayer?.removeAllItems()
            isPlaying = false; buffering = false
        }
        currentStream?.close(); currentStream = nil
        if let url = currentURL, downloadedDefinition == nil { Task { await MediaPreparer.shared.unpin(url) } }
        currentURL = nil
        downloadedDefinition = nil
        currentQuality = ""
        reusedFeedMedia = false
    }

    private func detachPlayer() {
        soundBinding = nil
        queuePlayer?.audiovisualBackgroundPlaybackPolicy = .automatic
        if let periodic, let queuePlayer { queuePlayer.removeTimeObserver(periodic) }; periodic = nil
        playerObservations.removeAll()
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }; interruptionObserver = nil
        queuePlayer = nil
        player = nil
        surfaceDisplayed = false
    }

    private func takeMediaForFeed() -> FeedPlaybackMedia? {
        // The feed's ready item can go straight back even if the cover never rendered its own frame.
        guard rendered || reusedFeedMedia, !initialSeekPending, !preparing,
              !pictureInPicture, !isAppBackgrounded, !scrubbing, latestSeekTicket == nil,
              error == nil, activeEnhanced == nil, downloadedDefinition == nil, currentQuality == app.playbackQuality, let queuePlayer, let activeItem,
              queuePlayer.currentItem === activeItem, activeItem.status == .readyToPlay else { return nil }
        let media = FeedPlaybackMedia(player: queuePlayer, item: activeItem, episodeID: episode.id, quality: currentQuality,
                                      stream: currentStream, pinnedURL: currentURL)
        currentURL = nil
        currentStream = nil
        releaseActiveMedia(clearPlayerItem: false)
        detachPlayer()
        return media
    }

    func stop() {
        guard !stopped else { return }
        cancelAutomaticRetry()
        WatchTimeTracker.shared.close(watchToken)
        watchToken = nil
        endHold()
        lockedSpeed = nil
        queuePlayer?.pause()
        // The queue can advance before its observation reaches the main actor.
        if let queuedItem, queuePlayer?.currentItem === queuedItem {
            adoptQueuedNext()
            queuePlayer?.pause()
        }
        isPlaying = false
        buffering = false
        saveProgress(flush: true)
        let closingProgress = LibraryEntry(drama: detail.drama, episodeID: episode.id, episodeIndex: episode.index,
                                           position: finished ? 0 : currentPlaybackPosition, updatedAt: Date(), completed: finished)
        stopped = true; onSlide = nil; resumeAfterGesture = false
        sleepTimer.stop()
        teardownRemoteCommands()
        requestTask?.cancel(); requestTask = nil
        qualityNoticeTask?.cancel(); qualityNoticeTask = nil; qualityNotice = nil
        cancelWarm()
        playID = UUID()
        feedHandoff?.discard()
        let sameAccount = historyOwner == AccountService.shared.historyOwner && accountToken == AccountService.shared.playbackToken
        var returnedToFeed = false
        if sameAccount, let feedHandoff, let media = takeMediaForFeed() {
            returnedToFeed = feedHandoff.returnMedia(media, progress: closingProgress)
            if !returnedToFeed { media.release() }
        } else {
            releaseActiveMedia(clearPlayerItem: true)
            detachPlayer()
        }
        if !returnedToFeed { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        if sameAccount { onClose?(closingProgress) }
    }

    private func setupRemoteCommands() {
        #if os(iOS)
        guard remoteCommandTokens.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        let playToken = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.playbackRequested else { return }
                self.toggle()
            }
            return .success
        }
        let pauseToken = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        let toggleToken = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggle() }
            return .success
        }
        let nextToken = center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        let prevToken = center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        let seekToken = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = posEvent.positionTime
            Task { @MainActor in
                guard let self, self.duration > 0 else { return }
                self.previewPosition = min(max(0, target), self.duration)
                self.setSeeking(false)
                self.updateNowPlayingInfo()
            }
            return .success
        }
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = detail.episodes.count > 1
        center.previousTrackCommand.isEnabled = detail.episodes.count > 1
        center.changePlaybackPositionCommand.isEnabled = true
        remoteCommandTokens = [
            (center.playCommand, playToken),
            (center.pauseCommand, pauseToken),
            (center.togglePlayPauseCommand, toggleToken),
            (center.nextTrackCommand, nextToken),
            (center.previousTrackCommand, prevToken),
            (center.changePlaybackPositionCommand, seekToken),
        ]
        updateNowPlayingInfo()
        #endif
    }

    private func teardownRemoteCommands() {
        #if os(iOS)
        for (command, token) in remoteCommandTokens {
            command.removeTarget(token)
        }
        remoteCommandTokens.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #endif
    }

    private func updateNowPlayingInfo() {
        #if os(iOS)
        guard !stopped else { return }
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = index + 1 < detail.episodes.count
        center.previousTrackCommand.isEnabled = index > 0
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: detail.drama.title,
            MPMediaItemPropertyArtist: "第 \(episode.index) 集 / 共 \(detail.episodes.count) 集",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, position),
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(holding ? holdSpeed : playbackRate) : 0.0,
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #endif
    }
}
