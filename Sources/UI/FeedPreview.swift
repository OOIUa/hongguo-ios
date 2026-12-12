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

/// Plays episode 1 of the drama on the current 沉浸暗场 feed page, like a short-video feed. One player at a time:
/// switching pages, leaving the home tab, opening the full player or going to background releases it. A preview
/// never writes local history or account progress; 立即播放 hands its position to the full player.
@MainActor
final class FeedPreview: ObservableObject {
    @Published private(set) var dramaID: String?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var rendered = false
    @Published private(set) var paused = false
    @Published private(set) var ended = false
    @Published private(set) var failed = false
    @Published private(set) var holding = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var detail: DramaDetail?
    // Only a new playback completion can open the full player.
    let autoAdvance = PassthroughSubject<(detail: DramaDetail, completed: LibraryEntry), Never>()
    private var task: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var ticket = UUID()
    private var stream: ProgressivePlayback?
    private var pinnedURL: URL?
    private var observations: [NSKeyValueObservation] = []
    private var endObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private weak var observedPlayer: AVPlayer?

    var position: Double { player.map { max(0, $0.currentTime().seconds.isFinite ? $0.currentTime().seconds : 0) } ?? 0 }

    func play(_ drama: Drama, retry: Bool = true) {
        guard dramaID != drama.id || failed else { if paused, !ended { toggle() }; return }
        stop()
        dramaID = drama.id
        let ticket = UUID(); self.ticket = ticket
        let fastVID = retry ? drama.firstEpisodeVID : ""
        if !fastVID.isEmpty {
            // Fetch full details concurrently for heat badge, comments drawer, and episode-2 handoff without delaying video start.
            detailTask = Task { [weak self] in
                guard let loaded = try? await DramaAPI.shared.detail(drama: drama) else { return }
                guard let self, self.ticket == ticket, !Task.isCancelled else { return }
                self.detail = loaded
            }
        }
        task = Task { [weak self] in
            do {
                let episodeID: String
                let seriesID: String
                var loadedDetail: DramaDetail?
                if !fastVID.isEmpty {
                    episodeID = fastVID
                    seriesID = drama.id
                } else {
                    let detail = try await DramaAPI.shared.detail(drama: drama)
                    guard let first = detail.episodes.first else { throw HGError.message("这部剧暂时没有可播放剧集") }
                    episodeID = first.id
                    seriesID = detail.drama.id
                    loadedDetail = detail
                }
                let quality = PlaybackQuality.normalize(UserDefaults.standard.string(forKey: "playbackQuality"))
                let track = try await DramaAPI.shared.track(episodeID: episodeID, seriesID: seriesID, quality: quality)
                try Task.checkCancellation()
                let item: AVPlayerItem
                if let url = try await MediaPreparer.shared.cachedPlayback(track: track, episodeID: episodeID) {
                    await MediaPreparer.shared.pin(url)
                    guard let self, self.ticket == ticket, !Task.isCancelled else { await MediaPreparer.shared.unpin(url); return }
                    self.pinnedURL = url
                    item = AVPlayerItem(url: url)
                } else {
                    let stream = try await ProgressivePlayback.open(track: track, episodeID: episodeID) { _, _ in }
                    guard let self, self.ticket == ticket, !Task.isCancelled else { stream.close(); return }
                    self.stream = stream
                    item = AVPlayerItem(asset: stream.asset)
                    item.preferredForwardBufferDuration = 3
                }
                guard let self, self.ticket == ticket else { return }
                if let loadedDetail { self.detail = loadedDetail }
                self.install(item, episodeID: episodeID, ticket: ticket)
            } catch is CancellationError {
            } catch {
                guard let self, self.ticket == ticket else { return }
                if retry, !(error is DramaAPI.PlaybackRefusal), !(error is PublicEpisodeSource.Failure) {
                    if fastVID.isEmpty {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard self.ticket == ticket, !Task.isCancelled else { return }
                    }
                    self.dramaID = nil; self.play(drama, retry: false); return
                }
                self.failed = true
            }
        }
    }

    private func install(_ item: AVPlayerItem, episodeID: String, ticket: UUID) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = stream == nil
        observations.append(item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in guard let self, self.ticket == ticket, item.status == .failed else { return }; self.failed = true }
        })
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.ticket == ticket, !self.ended else { return }
                let played = self.rendered && !self.paused
                self.paused = true; self.ended = true; self.progress = 1
                self.endHold()
                guard played else { return }
                if self.detail == nil { await self.detailTask?.value }
                guard self.ticket == ticket, !self.failed, let detail = self.detail, detail.drama.id == self.dramaID,
                      let index = detail.episodes.firstIndex(where: { $0.id == episodeID }),
                      detail.episodes.indices.contains(index + 1) else { return }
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
                guard let self, self.ticket == ticket, !self.ended,
                      let duration = self.player?.currentItem?.duration.seconds,
                      current.isFinite, duration.isFinite, duration > 0 else { return }
                self.progress = min(max(current / duration, 0), 1)
            }
        }
        self.player = player
        player.play()
    }

    func markRendered() { rendered = true }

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
        guard let player, !ended else { return }
        if paused { stream?.resume(); player.play() } else { player.pause(); stream?.pause() }
        paused.toggle()
    }

    func stop() {
        task?.cancel(); task = nil
        detailTask?.cancel(); detailTask = nil
        ticket = UUID()
        observations.removeAll()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }; endObserver = nil
        if let timeObserver { observedPlayer?.removeTimeObserver(timeObserver) }; timeObserver = nil; observedPlayer = nil
        player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
        stream?.close(); stream = nil
        if let url = pinnedURL { Task { await MediaPreparer.shared.unpin(url) } }; pinnedURL = nil
        holding = false; dramaID = nil; detail = nil; rendered = false; paused = false; ended = false; failed = false; progress = 0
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
