// SPDX-License-Identifier: GPL-3.0-only
// Explicit public-media smoke test. Never prints playback URLs, identities, cookies or keys.
import Foundation
import AVFoundation
import CoreVideo

@main struct LiveProgressiveSmoke {
    // Only the batch video_tab route is eligible. A failure must never turn into a successful fallback.
    private static func checkBatchTab(_ episodes: [String], api: DramaAPI, cache: ProgressiveCache) async throws {
        guard !episodes.isEmpty, Set(episodes).count == episodes.count,
              episodes.allSatisfy({ ProtocolJSON.identifier($0) != nil }) else { throw MediaError.unavailable }
        let identity = try await DramaAPI.withPlaybackBudget(DramaAPI.playbackBudget) {
            try await api.freshPlaybackIdentity()
        }
        var empty = false
        for (index, episode) in episodes.enumerated() {
            let track: VideoTrack
            do {
                track = try await DramaAPI.withPlaybackBudget(DramaAPI.playbackBudget) {
                    try await api.playbackTrack(routes: [], identity: { identity },
                        tabV5: { try await api.readBatchTabV5(episodeID: episode, identity: $0) },
                        read: { _, _ in fatalError("Unexpected compatibility reader") },
                        use: { try await api.modelTrack($0) })
                }
            } catch {
                let trace = await api.lastPlaybackTrace
                print("FAIL batch video_tab sample=\(index + 1) trace=\(trace)")
                guard trace == "T=0B" else { throw error }
                empty = true
                continue
            }
            guard await api.lastPlaybackTrace == "T=ok" else { throw MediaError.invalidMedia }
            let source = try await ProgressiveSource.open(track: track, episodeID: episode, cache: cache)
            let playback = await ProgressivePlayback.make(source: source)
            defer { playback.close() }
            let result = try await verifySeek(playback.asset, source: source)
            await source.close()
            print("PASS batch video_tab sample=\(index + 1) trace=T=ok \(result)")
        }
        if empty { throw MediaError.unavailable }
    }

    @MainActor private static func verifySeek(_ asset: AVAsset, source: ProgressiveSource) async throws -> String {
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 1
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        func frame(after target: Double) async throws -> (size: String, time: Double) {
            let deadline = ContinuousClock.now + .seconds(25)
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                guard item.status != .failed else { throw MediaError.unavailable }
                var displayed = CMTime.invalid
                if let frame = output.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: &displayed),
                   displayed.seconds >= target - 0.15 {
                    return ("\(CVPixelBufferGetWidth(frame))x\(CVPixelBufferGetHeight(frame))", displayed.seconds)
                }
            }
            throw MediaError.unavailable
        }
        player.playImmediately(atRate: 1)
        let first = try await frame(after: 0)
        let metrics = await source.metrics()
        let duration = try await asset.load(.duration).seconds
        let target = duration * 0.7
        guard metrics.networkBytes < metrics.length, duration.isFinite, target > first.time + 1 else {
            throw MediaError.invalidMedia
        }
        guard await player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                                toleranceBefore: .zero, toleranceAfter: .zero) else { throw MediaError.unavailable }
        player.playImmediately(atRate: 1)
        let sought = try await frame(after: target)
        guard first.size == sought.size else { throw MediaError.invalidMedia }
        return "frame=\(first.size) first_bytes=\(metrics.networkBytes)/\(metrics.length) "
            + String(format: "seek=%.2fs rendered=%.2fs duration=%.2fs", target, sought.time, duration)
    }

    // Isolate the new reader so a successful single or web fallback cannot hide a preload failure.
    private static func preloadOnly(_ episodeID: String, api: DramaAPI) async throws -> VideoTrack {
        guard ProtocolJSON.identifier(episodeID) != nil else { throw MediaError.unavailable }
        return try await DramaAPI.withPlaybackBudget(DramaAPI.playbackBudget) {
            try await api.playbackTrack(routes: [],
                identity: { try await api.freshPlaybackIdentity() },
                preload: { try await api.readMobilePlayback(episodeID: episodeID, identity: $0, route: .preload) },
                read: { _, _ in fatalError("Unexpected compatibility reader in preload-only test") },
                use: { try await api.modelTrack($0) })
        }
    }

    static func main() async {
        var stage = "initializing"
        var playback: ProgressivePlayback?
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("hongguo-progressive-live-" + UUID().uuidString)
        defer { playback?.close(); try? FileManager.default.removeItem(at: cacheRoot) }
        do {
            guard CommandLine.arguments.contains("--live"), CommandLine.arguments.count >= 3 else { return }
            let resources = URL(fileURLWithPath: CommandLine.arguments.last!, isDirectory: true)
            let api = DramaAPI(resourceDirectory: resources)
            let album = CommandLine.arguments.first(where: { $0.hasPrefix("--album=") })?.dropFirst("--album=".count).description
            if let album, ProtocolJSON.identifier(album) == nil || CommandLine.arguments.contains("--preload-only") || CommandLine.arguments.contains("--tab-v5-only") {
                print("Use --album=<series-id> with an optional --episode=<child-id>")
                exit(2)
            }
            if CommandLine.arguments.contains("--tab-v5-only") {
                stage = "batch-video-tab"
                let episodes = CommandLine.arguments.filter { $0.hasPrefix("--episode=") }
                    .map { String($0.dropFirst("--episode=".count)) }
                guard !episodes.isEmpty, !CommandLine.arguments.contains("--preload-only") else {
                    print("Use --tab-v5-only with --episode=<id> and without --preload-only")
                    exit(2)
                }
                try await checkBatchTab(episodes, api: api, cache: ProgressiveCache(root: cacheRoot))
                return
            }
            stage = "track"
            let explicit = CommandLine.arguments.first(where: { $0.hasPrefix("--episode=") })?.dropFirst("--episode=".count).description
            let requested: String
            let track: VideoTrack
            let preload = CommandLine.arguments.contains("--preload-only")
            let seriesID: String?
            var isAlbumEpisode = false
            if let album {
                stage = "album"
                let card = Drama(id: album, title: "", coverURL: "", summary: "", episodeCount: 0)
                let detail = try await api.detail(drama: card)
                guard let child = detail.episodes.first(where: { explicit == nil || $0.id == explicit }),
                      child.isAlbumEpisode else { throw MediaError.unavailable }
                requested = child.id
                seriesID = detail.drama.id
                isAlbumEpisode = true
                print("album_episodes=\(detail.episodes.count) selected_index=\(child.index)")
                stage = "track"
            } else if preload {
                guard let explicit else { print("--preload-only requires --episode=<id>"); exit(2) }
                requested = explicit
                seriesID = nil
                stage = "preload"
            } else {
                let page = try await api.home(feed: "hot", offset: 0)
                guard let drama = page.dramas.first else { throw MediaError.unavailable }
                let detail = try await api.detail(drama: drama)
                guard let episode = detail.episodes.first else { throw MediaError.unavailable }
                requested = explicit ?? episode.id
                let selected = detail.episodes.first { $0.id == requested }
                seriesID = selected != nil ? detail.drama.id : nil
                isAlbumEpisode = selected?.isAlbumEpisode ?? false
            }
            do {
                track = try await preload ? preloadOnly(requested, api: api) : api.track(episodeID: requested, seriesID: seriesID, isAlbumEpisode: isAlbumEpisode)
            } catch {
                print("playback_trace=\(await api.lastPlaybackTrace)")
                throw error
            }
            print("playback_trace=\(await api.lastPlaybackTrace) quality=\(track.definition)")
            stage = "range-index"
            let source = try await ProgressiveSource.open(track: track, episodeID: requested, cache: ProgressiveCache(root: cacheRoot))
            playback = await ProgressivePlayback.make(source: source)
            guard let playback else { throw MediaError.unavailable }
            let initial = await source.metrics()
            print("encrypted=\(track.encrypted) total_bytes=\(initial.length) index_network_bytes=\(initial.networkBytes)")
            stage = "decode"
            let tracks = try await playback.asset.load(.tracks)
            let reader = try AVAssetReader(asset: playback.asset)
            reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 3, preferredTimescale: 600))
            var video: AVAssetReaderTrackOutput?, audio: AVAssetReaderTrackOutput?
            for item in tracks {
                if item.mediaType == .video && video == nil {
                    let output = AVAssetReaderTrackOutput(track: item, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
                    reader.add(output); video = output
                } else if item.mediaType == .audio && audio == nil && !isAlbumEpisode {
                    let output = AVAssetReaderTrackOutput(track: item, outputSettings: [AVFormatIDKey:kAudioFormatLinearPCM])
                    reader.add(output); audio = output
                }
            }
            guard let video, reader.startReading(), let first = video.copyNextSampleBuffer(), CMSampleBufferGetImageBuffer(first) != nil else { throw MediaError.unavailable }
            let firstFrame = await source.metrics()
            print("first_frame_network_bytes=\(firstFrame.networkBytes) fraction=\(Double(firstFrame.networkBytes) / Double(firstFrame.length))")
            guard firstFrame.networkBytes < firstFrame.length else { throw MediaError.invalidMedia }
            var frames = 1, buffers = 0, videoDone = false, audioDone = audio == nil
            while !videoDone || !audioDone {
                if !videoDone { if video.copyNextSampleBuffer() != nil { frames += 1 } else { videoDone = true } }
                if !audioDone { if audio?.copyNextSampleBuffer() != nil { buffers += 1 } else { audioDone = true } }
            }
            guard reader.status == .completed, frames > 1, audio == nil || buffers > 0 else { throw MediaError.unavailable }
            playback.close(); await source.close()
            print("PASS live progressive: first frame before complete download, video_frames=\(frames), audio_buffers=\(buffers)")
        } catch {
            print("FAIL progressive: stage=\(stage) kind=\(String(reflecting: type(of: error)))")
            exit(1)
        }
    }
}
