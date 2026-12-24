// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Combine
import CoreImage
import ImageIO
#if os(iOS)
import UIKit
#endif

/// The still frame and the live preview share this setting, independently of the full player.
enum FeedPicture: String, CaseIterable, Sendable {
    case automatic, fit, zoom

    var label: String {
        switch self {
        case .automatic: return "自动适配"
        case .fit: return "完整显示"
        case .zoom: return "等比铺满"
        }
    }

    static func load(from defaults: UserDefaults) -> Self {
        defaults.string(forKey: "feedAspectMode").flatMap(Self.init(rawValue:)) ?? .automatic
    }

    func store(in defaults: UserDefaults) {
        defaults.set(rawValue, forKey: "feedAspectMode")
    }

    func aspectMode(video: CGSize, viewport: CGSize, commentsOpen: Bool) -> PlayerAspectMode {
        if self == .fit { return .fit }
        if self == .zoom { return .zoom }
        // Automatic mode allows up to 12% cropping in a portrait feed.
        guard !commentsOpen, video.width > 0, video.height > video.width, video.height.isFinite,
              viewport.width > 0, viewport.height > viewport.width, viewport.height.isFinite else { return .fit }
        let byHeight = video.width * viewport.height
        let byWidth = viewport.width * video.height
        return min(byHeight, byWidth) * 100 >= max(byHeight, byWidth) * 88 ? .zoom : .fit
    }
}

enum PortraitPicture {
    static func bandHeight(video: CGSize, page: CGSize) -> CGFloat {
        guard page.height > page.width, page.width > 0, page.height.isFinite, video.width > 0,
              video.height > video.width, video.height.isFinite else { return 0 }
        // Leave the edge pixel alone when AVPlayerLayer rounds its display rect.
        return max(0, floor((page.height - page.width * video.height / video.width) / 2))
    }
}

/// A still of the last decoded picture for each visited card, scoped to this feed session.
@MainActor
final class RecentFeedFrames: ObservableObject {
    struct Frame {
        let image: CGImage
        let presentationSize: CGSize
    }

    /// Keep only the selection information. Retaining every catalogue would defeat the image budgets.
    private struct Target {
        let episodeID: String
        let firstID: String
        let history: FeedWatchPoint?
        let owner: String?
        let quality: String
    }

    private struct Entry {
        let target: Target
        let presentationSize: CGSize
        let thumbnail: CGImage
        let file: URL
        let fileBytes: Int
    }

    private let root: URL
    private var directory: URL
    private let hotLimit: Int
    private let thumbnailLimit: Int
    private let fileLimit: Int
    private var entries = [String: Entry]()
    private var order = [String]()
    private var hot = [String: CGImage]()
    private var hotOrder = [String]()
    private var pending = [String: URL]()
    private var inFlight = 0
    private var thumbnailBytes = 0, hotBytes = 0, fileBytes = 0
    private weak var attachedItem: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var memoryWarning: AnyCancellable?

    init(cacheDirectory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0],
         hotLimit: Int = 8 * 1024 * 1024, thumbnailLimit: Int = 4 * 1024 * 1024,
         fileLimit: Int = 32 * 1024 * 1024) {
        self.hotLimit = hotLimit
        self.thumbnailLimit = thumbnailLimit
        self.fileLimit = fileLimit
        root = cacheDirectory.appendingPathComponent("feed-return-frames", isDirectory: true)
        directory = FrameStore.newSession(in: root)
        FrameStore.removeOrphans(in: root)
        #if os(iOS)
        memoryWarning = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.removeImages() } }
        #endif
    }

    deinit {
        FrameStore.remove(directory)
    }

    func attach(to item: AVPlayerItem) {
        guard item !== attachedItem else { return }
        detach()
        // Accept the decoder's native format. No second asset reader, player or network request.
        let output = AVPlayerItemVideoOutput(outputSettings: nil)
        item.add(output)
        attachedItem = item
        self.output = output
    }

    func detach() {
        if let output { attachedItem?.remove(output) }
        attachedItem = nil
        output = nil
    }

    func capture(player: AVPlayer, drama: Drama, episodeID: String, detail: DramaDetail?,
                 history: LibraryEntry?, owner: String?, quality: String) {
        guard let item = player.currentItem, attachedItem === item, let output, item.status == .readyToPlay,
              !episodeID.isEmpty, history == nil || history?.id == drama.id else { return }
        if let detail {
            guard detail.drama.id == drama.id, detail.feedSelection(history)?.episode.id == episodeID else { return }
        } else if let history {
            guard !history.completed, history.episodeID == episodeID else { return }
        } else if !drama.firstEpisodeVID.isEmpty && drama.firstEpisodeVID != episodeID { return }
        let target = Target(episodeID: episodeID, firstID: drama.firstEpisodeVID,
                            history: history.map(FeedWatchPoint.init), owner: owner, quality: quality)
        let time = item.currentTime()
        // Bound decoded buffers even while the IO queue catches up with a burst of swipes.
        guard time.isNumeric, pending[drama.id] == nil, inFlight < 2 else { return }
        guard let source = Self.decodedImage(of: item, output: output, at: time) else { return }
        // An 80px thumbnail's rounded dimensions can cross the crop threshold on rotation.
        let display = item.presentationSize
        let size = display.width > 0 && display.height > 0 && display.width.isFinite && display.height.isFinite
            ? display : source.extent.size
        store(source, id: drama.id, target: target, presentationSize: size)
    }

    /// Reading the existing decoder preserves rotation and never creates another player.
    static func decodedImage(of item: AVPlayerItem, output: AVPlayerItemVideoOutput, at time: CMTime) -> CIImage? {
        guard time.isNumeric else { return nil }
        // An ended item may already be one tick past the final displayable sample.
        let previous = CMTimeMaximum(.zero, time - CMTime(value: 1, timescale: 30))
        guard var source = image(output, at: time) ?? image(output, at: previous) else { return nil }
        if let track = item.tracks.compactMap(\.assetTrack).first(where: { $0.mediaType == .video }),
           case let .loaded(transform) = track.status(of: .preferredTransform), !transform.isIdentity {
            // The asset's display transform uses a downward Y axis, while Core Image's Y points up.
            let flip = CGAffineTransform(scaleX: 1, y: -1)
            source = source.transformed(by: flip.concatenating(transform).concatenating(flip))
        }
        return source
    }

    private static func image(_ output: AVPlayerItemVideoOutput, at time: CMTime) -> CIImage? {
        if #available(iOS 27, macOS 27, *) {
            return output.pixelBufferAndDisplayTime(forItemTime: time).pixelBuffer?.withUnsafeBuffer {
                CIImage(cvPixelBuffer: $0)
            }
        } else {
            guard let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return nil }
            return CIImage(cvPixelBuffer: buffer)
        }
    }

    func find(_ drama: Drama, history: LibraryEntry?, playingEpisodeID: String?,
              owner: String?, quality: String) -> Frame? {
        guard let entry = entries[drama.id], entry.target.owner == owner, entry.target.quality == quality,
              entry.target.firstID == drama.firstEpisodeVID, history == nil || history?.id == drama.id,
              FeedWatchPoint.unchanged(entry.target.history, history),
              playingEpisodeID == nil || playingEpisodeID == entry.target.episodeID else { return nil }
        return Frame(image: hot[drama.id] ?? entry.thumbnail, presentationSize: entry.presentationSize)
    }

    /// The thumbnail can be displayed immediately while nearby cards regain a sharper picture.
    func warm(_ ids: [String]) async {
        for id in ids {
            if Task.isCancelled { return }
            guard let entry = entries[id], entry.fileBytes > 0, hot[id] == nil else { continue }
            let image = await FrameStore.read(entry.file)
            guard !Task.isCancelled, entries[id]?.file == entry.file, let image else { continue }
            objectWillChange.send()
            keepHot(image, id: id)
        }
    }

    func forget(_ dramaID: String) {
        pending[dramaID] = nil
        if entries[dramaID] != nil {
            objectWillChange.send()
            evict(dramaID)
        }
    }

    func clear() {
        detach()
        removeImages()
    }

    private func removeImages() {
        if !entries.isEmpty { objectWillChange.send() }
        pending.removeAll()
        entries.removeAll()
        order.removeAll()
        hot.removeAll()
        hotOrder.removeAll()
        thumbnailBytes = 0
        hotBytes = 0
        fileBytes = 0
        FrameStore.remove(directory)
        directory = FrameStore.newSession(in: root)
    }

    private func store(_ source: CIImage, id: String, target: Target, presentationSize: CGSize) {
        let file = directory.appendingPathComponent(UUID().uuidString + ".jpg")
        pending[id] = file
        inFlight += 1
        FrameStore.queue.async { [weak self] in
            let result = autoreleasepool { FrameStore.render(source, to: file) }
            DispatchQueue.main.async { [weak self] in
                self?.inFlight -= 1
                guard let self, self.pending[id] == file else { FrameStore.remove(file); return }
                self.pending[id] = nil
                guard let result else { return }
                self.objectWillChange.send()
                self.evict(id)
                self.entries[id] = Entry(target: target, presentationSize: presentationSize,
                                         thumbnail: result.thumbnail, file: file, fileBytes: result.fileBytes)
                self.order.append(id)
                self.thumbnailBytes += result.thumbnail.bytesPerRow * result.thumbnail.height
                self.fileBytes += result.fileBytes
                self.keepHot(result.image, id: id)
                while self.thumbnailBytes > self.thumbnailLimit || self.fileBytes > self.fileLimit {
                    guard let first = self.order.first else { break }
                    self.evict(first)
                }
            }
        }
    }

    private func evict(_ id: String) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        evictHot(id)
        thumbnailBytes -= entry.thumbnail.bytesPerRow * entry.thumbnail.height
        fileBytes -= entry.fileBytes
        FrameStore.remove(entry.file)
    }

    private func evictHot(_ id: String) {
        guard let image = hot.removeValue(forKey: id) else { return }
        hotOrder.removeAll { $0 == id }
        hotBytes -= image.bytesPerRow * image.height
    }

    private func keepHot(_ image: CGImage, id: String) {
        evictHot(id)
        hot[id] = image
        hotOrder.append(id)
        hotBytes += image.bytesPerRow * image.height
        while hotBytes > hotLimit, let first = hotOrder.first { evictHot(first) }
    }
}

/// Encoding, disk reads and deletion share a serial queue so a late write cannot resurrect a cleared session.
private enum FrameStore {
    static let queue = DispatchQueue(label: "hongguo.feed-frames", qos: .utility)
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let prefix = UUID().uuidString + "-"

    static func newSession(in root: URL) -> URL {
        root.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
    }

    static func removeOrphans(in root: URL) {
        queue.async {
            let previous = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for folder in previous where !folder.lastPathComponent.hasPrefix(prefix) {
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    static func remove(_ url: URL) {
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    static func read(_ file: URL) async -> CGImage? {
        await withCheckedContinuation { continuation in
            queue.async {
                let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                let source = CGImageSourceCreateWithURL(file as CFURL, nil)
                continuation.resume(returning: source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, options) })
            }
        }
    }

    static func render(_ source: CIImage, to file: URL) -> (image: CGImage, thumbnail: CGImage, fileBytes: Int)? {
        func scaled(_ length: CGFloat) -> CGImage? {
            let extent = source.extent
            let scale = min(1, length / max(extent.width, extent.height))
            let normalized = source.transformed(by: .init(translationX: -extent.minX, y: -extent.minY))
            let scaled = normalized.transformed(by: .init(scaleX: scale, y: scale))
            return context.createCGImage(scaled, from: scaled.extent.integral, format: .RGBA8,
                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        guard let image = scaled(640), let thumbnail = scaled(80) else { return nil }
        let data = NSMutableData()
        if let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
            if CGImageDestinationFinalize(destination) {
                do {
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try (data as Data).write(to: file, options: .atomic)
                    return (image, thumbnail, data.length)
                } catch { /* A failed disk write still leaves a usable image in memory. */ }
            }
        }
        return (image, thumbnail, 0)
    }
}
