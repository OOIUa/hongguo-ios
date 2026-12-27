// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import AVFoundation
import Combine

/// Exercise actual decoder output on a local H.264 clip. No remote assets or app account.
@main @MainActor
enum RecentFeedFramesSelfTest {
    private static func until(_ reason: String, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !done() {
            guard Date() < deadline else { throw HGError.message("Timeout: " + reason) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func main() async throws {
        let portraitVideo = CGSize(width: 720, height: 1280)
        let portraitPage = CGSize(width: 390, height: 844)
        let landscapePage = CGSize(width: 844, height: 390)
        precondition(PortraitPicture.bandHeight(video: portraitVideo, page: portraitPage) == 75)
        precondition(PortraitPicture.bandHeight(video: portraitVideo, page: landscapePage) == 0)
        precondition(PortraitPicture.bandHeight(video: portraitVideo, page: portraitVideo) == 0)
        precondition(PortraitPicture.bandHeight(video: portraitPage, page: portraitVideo) == 0)
        precondition(PortraitPicture.bandHeight(video: landscapePage, page: portraitPage) == 0)
        precondition(PortraitPicture.bandHeight(video: .zero, page: portraitPage) == 0)
        print("PASS portrait backdrop geometry, unpainted display rect, rotated and unknown sizes")
        func mode(_ width: CGFloat, _ height: CGFloat, source: CGSize = portraitVideo,
                  comments: Bool = false) -> PlayerAspectMode {
            FeedPicture.automatic.aspectMode(video: source, viewport: CGSize(width: width, height: height), commentsOpen: comments)
        }
        precondition(mode(990, 2000) == .zoom && mode(989, 2000) == .fit)
        precondition(mode(900, 1408) == .zoom && mode(900, 1407) == .fit)
        precondition(mode(390, 844) == .fit && mode(390, 762) == .zoom)
        precondition(mode(390, 762, comments: true) == .fit && mode(762, 390) == .fit)
        precondition(mode(390, 762, source: .zero) == .fit && mode(0, 0) == .fit)
        precondition(mode(390, 400, source: CGSize(width: 720, height: 720)) == .fit)
        precondition(mode(762, 390, source: CGSize(width: 1280, height: 720)) == .fit)
        print("PASS visible feed viewport, both 12% crop boundaries, comments and landscape fit")

        let domain = "test.feed-picture." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let playerModes = PlayerAspectModes(portrait: .fill, landscape: .zoom)
        playerModes.store(in: defaults)
        precondition(FeedPicture.load(from: defaults) == .automatic)
        defaults.set("unknown", forKey: "feedAspectMode")
        precondition(FeedPicture.load(from: defaults) == .automatic)
        for mode in FeedPicture.allCases {
            mode.store(in: defaults)
            precondition(FeedPicture.load(from: defaults) == mode && PlayerAspectModes.load(from: defaults) == playerModes)
        }
        for comments in [true, false] {
            for page in [portraitPage, portraitVideo, landscapePage] {
                precondition(FeedPicture.fit.aspectMode(video: portraitVideo, viewport: page, commentsOpen: comments) == .fit)
                precondition(FeedPicture.zoom.aspectMode(video: portraitVideo, viewport: page, commentsOpen: comments) == .zoom)
            }
        }
        print("PASS feed aspect overrides, independent saved player preference and automatic fallback")

        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("feed-return-frames")
        let orphan = root.appendingPathComponent("previous-session/1.jpg")
        try FileManager.default.createDirectory(at: orphan.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try Data([1]).write(to: orphan)
        let movie = base.appendingPathComponent("example.mp4")
        try await ProgressiveFixture.make().plain.write(to: movie)
        let item = AVPlayerItem(url: movie)
        let player = AVPlayer(playerItem: item)
        let frames = RecentFeedFrames(cacheDirectory: base, hotLimit: 600_000)
        var changes = 0
        let subscription = frames.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel(); player.pause(); frames.clear() }

        func card(_ i: Int) -> Drama {
            Drama(id: "drama-\(i)", title: "local", coverURL: "", summary: "", episodeCount: 3, firstEpisodeVID: "episode-\(i)")
        }
        func lookup(_ card: Drama, cache: RecentFeedFrames = frames, owner: String? = nil,
                    quality: String = "", history: LibraryEntry? = nil, episode: String? = nil) -> CGImage? {
            cache.find(card, history: history, playingEpisodeID: episode, owner: owner, quality: quality)?.image
        }
        func capture(_ i: Int, cache: RecentFeedFrames = frames, history: LibraryEntry? = nil) {
            let drama = card(i)
            cache.capture(player: player, drama: drama, episodeID: drama.firstEpisodeVID, detail: nil,
                          history: history, owner: nil, quality: "")
        }
        frames.attach(to: item)
        player.play()
        try await until("local movie plays") { player.currentTime().seconds >= 0.1 }
        for i in 1...24 {
            try await until("frame \(i)") {
                if lookup(card(i)) != nil { return true }
                capture(i)
                return false
            }
        }
        precondition(changes >= 24 && !FileManager.default.fileExists(atPath: orphan.path))
        for i in 1...24 { precondition(lookup(card(i)) != nil) }
        precondition(lookup(card(1))?.width == 80 && lookup(card(24))?.width == 320)
        let thumbnailSize = frames.find(card(1), history: nil, playingEpisodeID: nil, owner: nil, quality: "")?.presentationSize
        precondition(thumbnailSize == CGSize(width: 320, height: 180))
        await frames.warm([card(1).id])
        precondition(lookup(card(1))?.width == 320 && lookup(card(1))?.height == 180)
        precondition(frames.find(card(1), history: nil, playingEpisodeID: nil, owner: nil, quality: "")?.presentationSize == thumbnailSize)
        print("PASS actual decoded frames, 24 retained thumbnails and recovery of the sharp frame")

        let history = LibraryEntry(drama: card(1), episodeID: "second", episodeIndex: 2, position: 2, updatedAt: Date())
        precondition(lookup(card(1), owner: "another") == nil && lookup(card(1), quality: "1080p") == nil)
        precondition(lookup(card(1), history: history) == nil && lookup(card(1), episode: "second") == nil)
        frames.forget(card(1).id)
        capture(1, history: history)
        try await Task.sleep(for: .milliseconds(100))
        precondition(lookup(card(1), history: history) == nil)
        frames.clear()
        precondition(item.outputs.isEmpty && lookup(card(2)) == nil)
        try await until("session removed") { (try? FileManager.default.contentsOfDirectory(atPath: root.path)) == [] }
        print("PASS account, episode, quality and history validation, output removal and session cleanup")

        let thumbnails = RecentFeedFrames(cacheDirectory: base, thumbnailLimit: 2 * 80 * 45 * 4)
        thumbnails.attach(to: item)
        for i in 1...3 {
            try await until("thumbnail \(i)") {
                if lookup(card(i), cache: thumbnails) != nil { return true }
                capture(i, cache: thumbnails)
                return false
            }
        }
        precondition(lookup(card(1), cache: thumbnails) == nil && lookup(card(3), cache: thumbnails) != nil)
        thumbnails.clear()
        let files = RecentFeedFrames(cacheDirectory: base, fileLimit: 1)
        files.attach(to: item)
        var evicted = false
        let evict = files.objectWillChange.sink { evicted = true }
        try await until("disk budget eviction") {
            if evicted { return true }
            capture(1, cache: files)
            return false
        }
        precondition(lookup(card(1), cache: files) == nil)
        evict.cancel()
        files.clear()
        print("PASS thumbnail and JPEG byte budgets")

        // A landscape-encoded clip can have a portrait display transform. The old player's frame must
        // not leak through when a new item is already attached to the same feed.
        let asset = AVURLAsset(url: movie)
        let source = try await asset.loadTracks(withMediaType: .video)[0]
        let composition = AVMutableComposition()
        let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try track.insertTimeRange(CMTimeRange(start: .zero, duration: try await asset.load(.duration)), of: source, at: .zero)
        track.preferredTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0)
        let portrait = AVPlayerItem(asset: composition)
        let next = AVPlayer(playerItem: portrait)
        frames.attach(to: portrait)
        capture(2)
        let drama = card(1)
        let detail = DramaDetail(drama: drama, episodes: [
            Episode(id: drama.firstEpisodeVID, index: 1, title: ""), Episode(id: "second", index: 2, title: "")
        ])
        next.play()
        try await until("rotated second episode") {
            if lookup(drama, history: history) != nil { return true }
            frames.capture(player: next, drama: drama, episodeID: "second", detail: detail,
                           history: history, owner: nil, quality: "")
            return false
        }
        next.pause()
        let still = lookup(drama, history: history)!
        precondition(still.width == 180 && still.height == 320 && lookup(card(2)) == nil)
        let size = frames.find(drama, history: history, playingEpisodeID: nil, owner: nil, quality: "")!.presentationSize
        precondition(size == CGSize(width: 180, height: 320) && mode(390, 762, source: size) == .zoom)
        var changed = history
        changed.position += 10
        precondition(lookup(drama, history: changed) == nil)
        print("PASS portrait transform, previous player isolation and changed resume point")
    }
}
