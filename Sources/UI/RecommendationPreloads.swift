// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Foundation

/// Owns a stream or a local file reference, never a player or decoder. Idle files stay evictable.
@MainActor
final class FeedSource {
    let detail: DramaDetail?
    let episodeID: String
    private(set) var stream: ProgressivePlayback?
    private var file: URL?
    private var pinned = false

    init(detail: DramaDetail?, episodeID: String, stream: ProgressivePlayback?, file: URL?) {
        self.detail = detail
        self.episodeID = episodeID
        self.stream = stream
        self.file = file
    }

    func isAvailable() async -> Bool {
        if let stream { return await stream.source.hasCachedBlocks() }
        return file.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    func prepareForPlayback() async -> Bool {
        guard let file else { return stream != nil }
        guard !pinned else { return true }
        await MediaPreparer.shared.pin(file)
        pinned = true
        return !Task.isCancelled && FileManager.default.fileExists(atPath: file.path)
    }

    func take() -> (item: AVPlayerItem, stream: ProgressivePlayback?, file: URL?)? {
        if let stream {
            self.stream = nil
            let item = AVPlayerItem(asset: stream.asset)
            item.preferredForwardBufferDuration = PlaybackBufferPolicy.bufferSeconds
            return (item, stream, nil)
        }
        if let file, pinned {
            self.file = nil
            return (AVPlayerItem(url: file), nil, file)
        }
        return nil
    }

    deinit {
        let stream = stream, file = pinned ? file : nil
        Task { @MainActor in
            stream?.close()
            if let file { await MediaPreparer.shared.unpin(file) }
        }
    }
}

/// Keeps at most the last two recommendations. Claim an in-flight lookup before awaiting it so only
/// one screen can consume the result. Warm-up runs separately and never blocks foreground playback.
@MainActor
final class RecommendationPreloads {
    @MainActor private final class Slot {
        let drama: Drama
        let owner: String?
        let quality: String
        let resume: LibraryEntry?
        var detail: DramaDetail?
        var resolving: Task<FeedSource?, Never>?
        var warming: Task<Void, Never>?

        init(drama: Drama, owner: String?, quality: String, resume: LibraryEntry?) {
            self.drama = drama
            self.owner = owner
            self.quality = quality
            self.resume = resume
        }

        func matches(_ card: Drama, owner: String?, quality: String, resume: LibraryEntry?) -> Bool {
            guard drama.id == card.id, self.owner == owner, self.quality == quality else { return false }
            if let detail { return detail.feedSelection(self.resume)?.episode.id == detail.feedSelection(resume)?.episode.id }
            return self.resume?.episodeID == resume?.episodeID && self.resume?.episodeIndex == resume?.episodeIndex
                && self.resume?.completed == resume?.completed
        }

        deinit { resolving?.cancel(); warming?.cancel() }
    }

    private var slots: [Slot] = []

    func request(_ card: Drama, owner: String?, quality: String, resume: LibraryEntry?, recent: RecentFeedPreviews? = nil) async {
        if let recent, await recent.contains(card, owner: owner, quality: quality, resume: resume) { return }
        guard !Task.isCancelled else { return }
        if let index = slots.firstIndex(where: { $0.drama.id == card.id }) {
            let slot = slots.remove(at: index)
            if slot.matches(card, owner: owner, quality: quality, resume: resume) {
                slots.append(slot)
                return
            }
        }
        if slots.count == 2 { slots.removeFirst() }
        let slot = Slot(drama: card, owner: owner, quality: quality, resume: resume)
        slots.append(slot)
        slot.resolving = Task(priority: .utility) { [weak slot, weak self, weak recent] in
            do {
                let detail = try await DramaAPI.shared.detail(drama: card)
                try Task.checkCancellation()
                guard detail.drama.id == card.id, let selected = detail.feedSelection(resume) else {
                    throw HGError.message("暂无可预加载的剧集")
                }
                slot?.detail = detail
                let id = selected.episode.id
                let track = try await DramaAPI.shared.track(episodeID: id, seriesID: card.id, quality: quality,
                                                            isAlbumEpisode: selected.episode.isAlbumEpisode)
                try Task.checkCancellation()
                if let file = try await MediaPreparer.shared.cachedPlayback(track: track, episodeID: id) {
                    try Task.checkCancellation()
                    return FeedSource(detail: detail, episodeID: id, stream: nil, file: file)
                }
                let stream = try await ProgressivePlayback.open(track: track, episodeID: id)
                let source = FeedSource(detail: detail, episodeID: id, stream: stream, file: nil)
                try Task.checkCancellation()
                let position = recent?.position(card.id, episodeID: id, owner: owner, quality: quality, resume: resume)
                    ?? selected.position
                slot?.warming = Task(priority: .utility) { [weak self, weak slot] in
                    do { try await stream.warmRecommendation(at: position) }
                    catch { if !Task.isCancelled { self?.slots.removeAll { $0 === slot } } }
                }
                return source
            } catch {
                self?.slots.removeAll { $0 === slot }
                return nil
            }
        }
    }

    func cachedDetail(for id: String, owner: String?) -> DramaDetail? {
        slots.first { $0.drama.id == id && $0.owner == owner }?.detail
    }

    func take(_ card: Drama, owner: String?, quality: String, resume: LibraryEntry?) async -> FeedSource? {
        guard let index = slots.firstIndex(where: { $0.drama.id == card.id }) else { return nil }
        let slot = slots.remove(at: index)
        guard slot.matches(card, owner: owner, quality: quality, resume: resume) else { return nil }
        return await consume(slot)
    }

    func take(_ detail: DramaDetail, episodeID: String, owner: String?, quality: String) async -> FeedSource? {
        guard let index = slots.firstIndex(where: { $0.drama.id == detail.drama.id }) else { return nil }
        let slot = slots.remove(at: index)
        guard slot.owner == owner, slot.quality == quality,
              detail.feedSelection(slot.resume)?.episode.id == episodeID else { return nil }
        let source = await consume(slot)
        return source?.episodeID == episodeID ? source : nil
    }

    private func consume(_ slot: Slot) async -> FeedSource? {
        guard let resolving = slot.resolving else { return nil }
        let source = await withTaskCancellationHandler(operation: { await resolving.value }, onCancel: { resolving.cancel() })
        slot.warming?.cancel()
        guard !Task.isCancelled, let source, await source.prepareForPlayback() else { return nil }
        return source
    }

    func clear(keeping id: String? = nil) { slots.removeAll { $0.drama.id != id } }
}

/// The per-card position survives eviction of the much larger media index until the feed is reset.
@MainActor
final class RecentFeedPreviews {
    private struct Checkpoint {
        let owner: String?
        let quality: String
        let episodeID: String
        let history: FeedWatchPoint?
        let position: Double
        let ended: Bool
    }

    private struct Parked {
        let id: String
        let source: FeedSource
        var bytes: Int
    }

    private var checkpoints: [String: Checkpoint] = [:]
    private var sources: [Parked] = []
    private let budget: Int

    init(budget: Int = 32 * 1024 * 1024) { self.budget = budget }

    func position(_ id: String, episodeID: String, owner: String?, quality: String, resume: LibraryEntry?) -> Double? {
        guard let point = checkpoints[id], point.owner == owner, point.quality == quality, point.episodeID == episodeID,
              FeedWatchPoint.unchanged(point.history, resume) else { return nil }
        return point.position
    }

    func finished(_ id: String) -> Bool { checkpoints[id]?.ended == true }

    func savePosition(_ id: String, episodeID: String, owner: String?, quality: String, resume: LibraryEntry?,
                      position: Double, ended: Bool) {
        checkpoints[id] = Checkpoint(owner: owner, quality: quality, episodeID: episodeID,
                                     history: resume.map(FeedWatchPoint.init), position: position, ended: ended)
    }

    func remember(_ card: Drama, owner: String?, quality: String, resume: LibraryEntry?, source: FeedSource,
                  position: Double, ended: Bool) {
        savePosition(card.id, episodeID: source.episodeID, owner: owner, quality: quality,
                     resume: resume, position: position, ended: ended)
        sources.removeAll { $0.id == card.id }
        let catalogueBytes = 1024 + (source.detail?.episodes.count ?? 0) * 160 + (source.detail?.cast.count ?? 0) * 256
        sources.append(Parked(id: card.id, source: source, bytes: catalogueBytes))
        trim()
        guard let stream = source.stream else { return }
        Task { [weak self, weak source] in
            guard let self, let source, self.sources.contains(where: { $0.source === source }) else { return }
            let bytes = await stream.trimForFeed()
            guard let index = self.sources.firstIndex(where: { $0.source === source }) else { return }
            self.sources[index].bytes += bytes
            self.trim()
        }
    }

    private func trim() {
        var total = sources.reduce(0) { $0 + $1.bytes }
        while total > budget && !sources.isEmpty { total -= sources.removeFirst().bytes }
    }

    private func matches(_ source: FeedSource, card: Drama, owner: String?, quality: String, resume: LibraryEntry?) -> Bool {
        guard let point = checkpoints[card.id], point.owner == owner, point.quality == quality else { return false }
        if let detail = source.detail { return detail.feedSelection(resume)?.episode.id == source.episodeID }
        guard let resume else { return card.firstEpisodeVID == source.episodeID }
        return !resume.completed && resume.episodeID == source.episodeID
    }

    func contains(_ card: Drama, owner: String?, quality: String, resume: LibraryEntry?) async -> Bool {
        guard let source = sources.first(where: { $0.id == card.id })?.source,
              matches(source, card: card, owner: owner, quality: quality, resume: resume) else { return false }
        if await source.isAvailable() { return true }
        sources.removeAll { $0.source === source }
        return false
    }

    func take(_ card: Drama, owner: String?, quality: String, resume: LibraryEntry?) async -> FeedSource? {
        guard let index = sources.firstIndex(where: { $0.id == card.id }) else { return nil }
        let source = sources.remove(at: index).source
        guard matches(source, card: card, owner: owner, quality: quality, resume: resume),
              await source.isAvailable(), !Task.isCancelled, await source.prepareForPlayback() else { return nil }
        return source
    }

    func forget(_ id: String) {
        checkpoints.removeValue(forKey: id)
        sources.removeAll { $0.id == id }
    }

    func clearMedia() { sources.removeAll() }
    func clear() { clearMedia(); checkpoints.removeAll() }
}
