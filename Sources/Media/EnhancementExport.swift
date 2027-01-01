// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Foundation

/// A prepared movie lives as long as the window, queued item or active item
/// holds it. The source has an independent lifetime and remains the fallback.
final class EnhancedMovie: Sendable {
    let url: URL
    let label: String
    let mode: EnhancementMode
    let bytes: Int
    let seconds: Double
    let elapsed: Double
    let fps: Double

    init(url: URL, label: String, mode: EnhancementMode, bytes: Int, seconds: Double, fps: Double, elapsed: Double) {
        self.url = url
        self.label = label
        self.mode = mode
        self.bytes = bytes
        self.seconds = seconds
        self.elapsed = elapsed
        self.fps = fps
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

enum EnhancementFailure: Error, LocalizedError {
    case unsupported, tooHot, input, encoder, invalid, timeout
    var errorDescription: String? {
        switch self {
        case .unsupported: return "该设备、系统或片源不支持这个档位"
        case .tooHot: return "设备温度偏高，处理已停止"
        case .input: return "需要完整的本地短片"
        case .encoder: return "无法导出，可能受编码能力、并行数或可用空间限制"
        case .invalid: return "增强结果未通过尺寸、帧率、时长或音轨检查"
        case .timeout: return "处理超时"
        }
    }
}

@MainActor
enum EnhancementExport {
    static var cool: Bool { EnhancementThermalGuard.playbackPurpose.permits(.system) }

    private static let directory: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PlaybackEnhancement", isDirectory: true)
        // Clean leftovers from an interrupted process once, never during another job.
        try? FileManager.default.removeItem(at: folder)
        return folder
    }()
    static let byteLimit = 160 * 1024 * 1024

    static func make(_ source: URL, mode: EnhancementMode,
                     thermal: EnhancementThermalGuard = EnhancementThermalGuard(),
                     started: (@MainActor (AVPlayerItem) -> Void)? = nil) async throws -> EnhancedMovie {
        try Task.checkCancellation()
        do {
            return try await exportMovie(source, mode: mode, thermal: thermal, started: started)
        } catch {
            try Task.checkCancellation()
            if thermal.blocked { throw EnhancementFailure.tooHot }
            throw error
        }
    }

    private static func exportMovie(_ source: URL, mode: EnhancementMode,
                                    thermal: EnhancementThermalGuard,
                                    started: (@MainActor (AVPlayerItem) -> Void)?) async throws -> EnhancedMovie {
        guard #available(tvOS 18, iOS 18, macOS 15, *), mode != .original else { throw EnhancementFailure.unsupported }
        guard source.isFileURL, FileManager.default.isReadableFile(atPath: source.path) else { throw EnhancementFailure.input }
        guard !thermal.blocked else { throw EnhancementFailure.tooHot }
        try Task.checkCancellation()
        let start = ProcessInfo.processInfo.systemUptime
        let asset = AVURLAsset(url: source)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0, seconds <= 300,
              let video = try await asset.loadTracks(withMediaType: .video).first else { throw EnhancementFailure.input }
        let fps = Double(try await video.load(.nominalFrameRate))
        let audio = try await asset.loadTracks(withMediaType: .audio).count
        guard fps.isFinite, fps > 0, fps <= 60.1 else { throw EnhancementFailure.input }
        try Task.checkCancellation()
        guard let item = try await PlaybackUpscaler.makeExportItem(for: asset, mode: mode, thermal: thermal) else {
            throw EnhancementFailure.unsupported
        }
        defer { PlaybackUpscaler.remove(from: item) }
        try Task.checkCancellation()
        guard PlaybackUpscaler.installedMode(on: item) == mode,
              let composition = item.videoComposition else { throw EnhancementFailure.unsupported }
        let width = composition.renderSize.width, height = composition.renderSize.height
        guard width > 0, height > 0, max(width, height) <= 3840, min(width, height) <= 2160 else {
            throw EnhancementFailure.unsupported
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let presets = [AVAssetExportPresetHEVCHighestQuality, AVAssetExportPresetHighestQuality]
        var selected: AVAssetExportSession?
        for preset in presets {
            try Task.checkCancellation()
            if await AVAssetExportSession.compatibility(ofExportPreset: preset, with: item.asset, outputFileType: .mov),
               let candidate = AVAssetExportSession(asset: item.asset, presetName: preset),
               candidate.supportedFileTypes.contains(.mov) {
                selected = candidate
                break
            }
        }
        guard let encoder = selected else { throw EnhancementFailure.encoder }
        encoder.videoComposition = composition
        encoder.fileLengthLimit = Int64(byteLimit)
        encoder.metadata = []
        guard encoder.supportedFileTypes.contains(.mov) else { throw EnhancementFailure.encoder }
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        var delivered = false
        defer { if !delivered { try? FileManager.default.removeItem(at: url) } }

        // The task performing export owns cancellation. Check for thermal
        // pressure even while waiting for another hardware encode session.
        try Task.checkCancellation()
        guard !thermal.blocked else { throw EnhancementFailure.tooHot }
        started?(item)
        let operation = Task(priority: .utility) { @MainActor in
            try Task.checkCancellation()
            try await encoder.export(to: url, as: .mov)
        }
        let limit = max(30.0, min(300.0, seconds * 4))
        let watchdog = Task { @MainActor in
            let start = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                if thermal.blocked || start.duration(to: .now) > .seconds(limit) {
                    PlaybackUpscaler.remove(from: item)
                    operation.cancel()
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: { operation.cancel() }
        } catch {
            try Task.checkCancellation()
            if thermal.blocked { throw EnhancementFailure.tooHot }
            if operation.isCancelled { throw EnhancementFailure.timeout }
            throw EnhancementFailure.encoder
        }
        try Task.checkCancellation()
        guard !thermal.blocked else { throw EnhancementFailure.tooHot }
        let result = AVURLAsset(url: url)
        guard PlaybackUpscaler.isActive(on: item), PlaybackUpscaler.installedMode(on: item) == mode,
              let label = PlaybackUpscaler.activeLabel(on: item),
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, (1...byteLimit).contains(size),
              try await result.load(.isPlayable),
              abs(try await result.load(.duration).seconds - seconds) <= max(0.15, 2 / fps),
              try await result.loadTracks(withMediaType: .audio).count == audio,
              let output = try await result.loadTracks(withMediaType: .video).first else {
            throw EnhancementFailure.invalid
        }
        let dimensions = try await output.load(.naturalSize)
        let outFPS = Double(try await output.load(.nominalFrameRate))
        let targetFPS = mode == .smooth ? fps * 2 : fps
        guard dimensions == composition.renderSize, abs(outFPS - targetFPS) <= max(0.75, targetFPS * 0.03) else {
            throw EnhancementFailure.invalid
        }
        try Task.checkCancellation()
        guard !thermal.blocked else { throw EnhancementFailure.tooHot }
        delivered = true
        return EnhancedMovie(url: url, label: label, mode: mode, bytes: size, seconds: seconds, fps: fps,
                             elapsed: ProcessInfo.processInfo.systemUptime - start)
    }
}
