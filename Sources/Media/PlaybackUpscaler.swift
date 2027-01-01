// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import VideoToolbox

/// Only video composition is changed. Transport controls, audio and playback rate
/// remain with the player. Start asynchronously after the first native frame.
enum PlaybackUpscaler {
    typealias Diagnostics = (label: String, input: String, output: String,
                             enhanced: Int, original: Int, failed: Bool)

    // Automatic fallback detaches the composition. Keep only the counters and
    // reason for the lifetime of the item, never the renderer or its buffers.
    @MainActor fileprivate static let reports = NSMapTable<AVPlayerItem, FrameProgress>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)

    /// Counts frames returned by our compositor, not frames displayed by the
    /// system player before setup or after switching back to native playback.
    @MainActor static func diagnostics(on item: AVPlayerItem?) -> Diagnostics? {
        guard let item else { return nil }
        return reports.object(forKey: item)?.snapshot
    }

    @MainActor static func failureReason(on item: AVPlayerItem?) -> String? {
        guard let item else { return nil }
        return reports.object(forKey: item)?.failureReason
    }

    @MainActor @discardableResult
    static func install(on item: AVPlayerItem, mode: EnhancementMode,
                        realtime: Bool = true, thermal: EnhancementThermalGuard = EnhancementThermalGuard()) async -> Bool {
        guard !Task.isCancelled else { return false }
        if mode == .original { remove(from: item); return false }
        guard item.videoComposition == nil else { return false }
        let progress = FrameProgress()
        reports.setObject(progress, forKey: item)
        // Interpolation requires a separate look-ahead track. Never guess the
        // next frame from the order of playback or seek callbacks.
        guard mode != .smooth else {
            progress.fail("插帧需要提前处理")
            return false
        }
        guard let source = try? await VideoSource.read(item.asset, thermal: thermal, progress: progress) else {
            if !Task.isCancelled { progress.fail(thermal.blocked ? "系统热保护" : "无法读取视频轨道") }
            return false
        }
        guard !Task.isCancelled, reports.object(forKey: item) === progress else { return false }
        let renderer = await Task.detached(priority: realtime ? .userInitiated : .utility) {
            () -> (any FrameRenderer)? in
            guard !source.thermal.blocked else { return nil }
            #if compiler(>=6.2) && (os(iOS) || os(tvOS) || os(macOS)) && !targetEnvironment(macCatalyst)
            if #available(iOS 26, tvOS 26, macOS 26, *), mode == .ai {
                if let native = NativeScaler(source) { return native }
                if !realtime, let tiled = TiledRenderer(source) { return tiled }
            }
            #endif
            // A cached file advertised as AI must never contain a filter-only render.
            guard !source.thermal.blocked, mode == .clear || (mode == .ai && realtime) else { return nil }
            if let filter = MetalClarityFilter() {
                return CompressionRenderer(source, filter: filter)
            }
            return ClarityRenderer(source)
        }.value
        guard !Task.isCancelled, reports.object(forKey: item) === progress else { return false }
        guard let renderer else {
            progress.fail(thermal.blocked ? "系统热保护" : "增强处理器不可用")
            return false
        }
        return UpscaleInstruction.attach(to: item, source: source, renderer: renderer, realtime: realtime,
                                         progress: progress)
    }

    /// Keep the returned item alive and export item.asset using its videoComposition.
    /// Check installedMode and isActive again after export before accepting a file.
    @MainActor static func makeExportItem(for asset: AVAsset, mode: EnhancementMode,
                                          thermal: EnhancementThermalGuard = EnhancementThermalGuard()) async throws -> AVPlayerItem? {
        guard !Task.isCancelled, !thermal.blocked, (asset as? AVURLAsset)?.url.isFileURL == true else { return nil }
        if mode == .smooth {
            #if compiler(>=6.2) && (os(iOS) || os(tvOS) || os(macOS)) && !targetEnvironment(macCatalyst)
            if #available(iOS 26, tvOS 26, macOS 26, *), let source = try await VideoSource.read(asset, thermal: thermal) {
                return try await Interpolator.prepare(asset, source: source)
            }
            #endif
            return nil
        }
        let item = AVPlayerItem(asset: asset)
        guard await install(on: item, mode: mode, realtime: false, thermal: thermal) else { return nil }
        return item
    }

    @MainActor private static func instruction(_ item: AVPlayerItem?) -> UpscaleInstruction? {
        item?.videoComposition?.instructions.first as? UpscaleInstruction
    }
    @MainActor static func remove(from item: AVPlayerItem) {
        reports.removeObject(forKey: item)
        guard let current = instruction(item) else { return }
        current.cancel()
        item.videoComposition = nil
    }
    @MainActor static func installedMode(on item: AVPlayerItem?) -> EnhancementMode? {
        guard let current = instruction(item), current.state != .failed else { return nil }
        return current.renderer.mode
    }
    @MainActor static func activeLabel(on item: AVPlayerItem?) -> String? {
        guard let current = instruction(item), current.state == .active else { return nil }
        return current.label
    }
    @MainActor static func isActive(on item: AVPlayerItem?) -> Bool { activeLabel(on: item) != nil }
}

private struct VideoSource: Sendable {
    let width: Int
    let height: Int
    let duration: CMTime
    let frame: CMTime
    let trackID: CMPersistentTrackID
    // Preserve the same stop decision across detached work and all render passes.
    let thermal: EnhancementThermalGuard
    var original: UpscalePlan { UpscalePlan(scale: 1, width: width, height: height) }

    static func read(_ asset: AVAsset, thermal: EnhancementThermalGuard,
                     progress: FrameProgress? = nil) async throws -> Self? {
        func reject(_ reason: String) -> Self? {
            progress?.fail(reason)
            return nil
        }
        // File-based media only. The progressive loader also exposes a single
        // MP4 via AVURLAsset. HLS, HDR, rotation and anamorphic video stay native.
        guard !thermal.blocked, !Task.isCancelled else { return nil }
        guard let url = (asset as? AVURLAsset)?.url,
              ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) else {
            return reject("片源不是支持的文件格式")
        }
        let (composable, protected, duration) = try await asset.load(.isComposable, .hasProtectedContent, .duration)
        guard composable, !protected, duration.seconds.isFinite, duration.seconds > 0 else {
            return reject("片源不支持视频合成")
        }
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first, track.trackID != kCMPersistentTrackID_Invalid else {
            return reject("需要单条有效视频轨道")
        }
        let (formats, size, transform, fps) = try await track.load(
            .formatDescriptions, .naturalSize, .preferredTransform, .nominalFrameRate)
        let characteristics = try await track.load(.mediaCharacteristics)
        guard formats.count == 1, let format = formats.first else { return reject("视频轨道格式不固定") }
        guard transform.isIdentity else { return reject("视频轨道带旋转或变换") }
        guard !characteristics.contains(.containsHDRVideo),
              !characteristics.contains(.usesWideGamutColorSpace),
              !characteristics.contains(.containsAlphaChannel) else { return reject("HDR、广色域或透明视频") }
        if #available(iOS 17, tvOS 17, macOS 14, *), characteristics.contains(.containsStereoMultiviewVideo) {
            return reject("多视角视频不支持增强")
        }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let width = Int(dimensions.width), height = Int(dimensions.height)
        guard width > 0, height > 0, max(width, height) <= 3840, min(width, height) <= 2160,
              size == CGSize(width: width, height: height),
              size == CMVideoFormatDescriptionGetPresentationDimensions(format,
                    usePixelAspectRatio: true, useCleanAperture: true) else {
            return reject("视频尺寸、裁切或像素比例不支持")
        }
        guard !thermal.blocked, !Task.isCancelled else { return nil }
        let rate = fps.isFinite && fps > 0 && fps <= 240 ? Double(fps) : 30
        return Self(width: width, height: height, duration: duration,
                    frame: CMTime(seconds: 1 / rate, preferredTimescale: 60_000), trackID: track.trackID,
                    thermal: thermal)
    }
}

private enum FrameResult { case enhanced, original, failed }

/// The compositor writes from a background queue, while playback and export
/// read on the main actor. Never hold this lock across an AVFoundation call.
fileprivate final class FrameProgress: @unchecked Sendable {
    enum State { case pending, active, failed }
    private let lock = NSLock()
    private var values: PlaybackUpscaler.Diagnostics?
    private var reason: String?

    var state: State {
        lock.withLock {
            if reason != nil { return .failed }
            return (values?.enhanced ?? 0) > 0 ? .active : .pending
        }
    }
    var snapshot: PlaybackUpscaler.Diagnostics? { lock.withLock { values } }
    var failureReason: String? { lock.withLock { reason } }

    func configure(label: String, input: String, output: String) {
        lock.withLock {
            values = (label, input, output, 0, 0, false)
        }
    }

    func returned(_ result: FrameResult) {
        lock.withLock {
            switch result {
            case .enhanced: values?.enhanced += 1
            case .original: values?.original += 1
            case .failed: break
            }
        }
    }

    @discardableResult func fail(_ message: String) -> Bool {
        lock.withLock {
            guard reason == nil else { return false }
            reason = message
            values?.failed = true
            return true
        }
    }
}

private typealias Completion = @Sendable (FrameResult) -> Void
private protocol FrameRenderer: AnyObject, Sendable {
    var mode: EnhancementMode { get }
    var plan: UpscalePlan { get }
    var tiled: Bool { get }
    var compositor: UpscaleCompositor.Type { get }
    func render(_ frame: RenderFrame, completion: @escaping Completion)
    func cancel()
}
private extension FrameRenderer {
    var tiled: Bool { false }
    func cancel() {}
}

/// Keep both buffers and the AVFoundation request alive until processing finishes.
private struct RenderFrame: @unchecked Sendable {
    let request: AVAsynchronousVideoCompositionRequest
    let source: CVPixelBuffer
    let output: CVPixelBuffer
    var time: CMTime { request.compositionTime }
}

/// Keep the source dimensions and use the same per-frame filter for playback and
/// pre-render. The compositor supplies independent 420v input/output planes.
private final class CompressionRenderer: FrameRenderer {
    let mode = EnhancementMode.clear
    let plan: UpscalePlan
    let compositor: UpscaleCompositor.Type = UpscaleCompositor.self
    private let filter: MetalClarityFilter
    private let thermal: EnhancementThermalGuard

    init(_ source: VideoSource, filter: MetalClarityFilter) {
        self.filter = filter
        plan = source.original
        thermal = source.thermal
    }

    func render(_ frame: RenderFrame, completion: @escaping Completion) {
        guard !thermal.blocked else { completion(.failed); return }
        filter.apply(source: frame.source, destination: frame.output) { [thermal] success in
            completion(success && !thermal.blocked ? .enhanced : .failed)
        }
    }
}

// Compatibility path for devices without a usable Metal pipeline.
private final class ClarityRenderer: FrameRenderer, @unchecked Sendable {
    let mode = EnhancementMode.clear
    let plan: UpscalePlan
    let compositor: UpscaleCompositor.Type = BGRACompositor.self
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let thermal: EnhancementThermalGuard
    init(_ source: VideoSource) {
        plan = source.original
        thermal = source.thermal
    }

    func render(_ frame: RenderFrame, completion: @escaping Completion) {
        let image = CIImage(cvPixelBuffer: frame.source)
        let denoise = CIFilter.noiseReduction()
        denoise.inputImage = image.clampedToExtent()
        denoise.noiseLevel = 0.008
        denoise.sharpness = 0.15
        let sharpen = CIFilter.sharpenLuminance()
        sharpen.inputImage = denoise.outputImage
        sharpen.sharpness = 0.24
        guard !thermal.blocked, let result = sharpen.outputImage?.cropped(to: image.extent) else { completion(.failed); return }
        do {
            let task = try context.startTask(toRender: result, to: CIRenderDestination(pixelBuffer: frame.output))
            // This is a dedicated background render queue. Verify GPU success
            // before handing the output to AVFoundation, especially on export.
            _ = try task.waitUntilCompleted()
            completion(thermal.blocked ? .failed : .enhanced)
        } catch { completion(.failed) }
    }
}

private final class UpscaleInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    var containsTweening: Bool { lookAheadID != nil }
    let enablePostProcessing = false
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    var requiredSourceTrackIDs: [NSValue]? {
        var tracks: [NSValue] = [NSNumber(value: source.trackID)]
        if let lookAheadID { tracks.append(NSNumber(value: lookAheadID)) }
        return tracks
    }

    let renderer: any FrameRenderer
    let label: String
    private let source: VideoSource
    private let lookAheadID: CMPersistentTrackID?
    private let realtime: Bool
    private let queue = DispatchQueue(label: "playback.enhance", qos: .userInitiated)
    private var slowFrames = 0
    private var requests: [AVAsynchronousVideoCompositionRequest] = []
    private let progress: FrameProgress
    var state: FrameProgress.State { progress.state }
    @MainActor private weak var item: AVPlayerItem?

    private init(source: VideoSource, renderer: any FrameRenderer, realtime: Bool, progress: FrameProgress,
                 lookAheadID: CMPersistentTrackID?, frameDuration: CMTime) {
        self.source = source
        self.renderer = renderer
        self.lookAheadID = lookAheadID
        self.realtime = realtime
        self.progress = progress
        self.timeRange = CMTimeRange(start: .zero, duration: source.duration)
        let title: String
        switch renderer.mode {
        case .clear: title = renderer is CompressionRenderer ? "清晰增强 · Metal" : "基础增强 · Core Image"
        case .ai: title = renderer.tiled ? "分块 AI 超分" : "原生 AI 超分"
        case .smooth: title = renderer.plan.scale > 1 ? "插帧 + 超分" : "插帧"
        case .original: title = "原画"
        }
        let fps = lookAheadID == nil ? "" : String(format: " · %.2f fps", 1 / frameDuration.seconds)
        let output = "\(renderer.plan.width)×\(renderer.plan.height)"
        self.label = "\(title) · \(output)\(fps)"
        progress.configure(label: title, input: "\(source.width)×\(source.height)", output: output)
        super.init()
    }

    @MainActor static func attach(to item: AVPlayerItem, source: VideoSource,
                                  renderer: any FrameRenderer, realtime: Bool,
                                  progress: FrameProgress = FrameProgress(),
                                  lookAheadID: CMPersistentTrackID? = nil, halfStep: CMTime? = nil) -> Bool {
        guard item.status != .failed, item.videoComposition == nil, !source.thermal.blocked, !Task.isCancelled else {
            if !Task.isCancelled { progress.fail(source.thermal.blocked ? "系统热保护" : "当前视频无法安装增强") }
            return false
        }
        let instruction = UpscaleInstruction(source: source, renderer: renderer, realtime: realtime,
                                             progress: progress, lookAheadID: lookAheadID,
                                             frameDuration: halfStep ?? source.frame)
        instruction.item = item
        let composition = AVMutableVideoComposition()
        composition.customVideoCompositorClass = renderer.compositor
        composition.instructions = [instruction]
        composition.sourceTrackIDForFrameTiming = lookAheadID == nil ? source.trackID : kCMPersistentTrackID_Invalid
        composition.frameDuration = halfStep ?? source.frame
        composition.renderScale = 1
        composition.renderSize = CGSize(width: renderer.plan.width, height: renderer.plan.height)
        PlaybackUpscaler.reports.setObject(progress, forKey: item)
        item.videoComposition = composition
        return true
    }

    func cancel() {
        if progress.fail("已取消") { renderer.cancel() }
    }

    func enqueue(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async { [self] in
            requests.append(request)
            if requests.count == 1 { process(request) }
        }
    }

    // AVFoundation can enqueue a burst of frames. Submit only one at a time
    // to the model, without holding a semaphore or blocking a decoder thread.
    private func advance() {
        requests.removeFirst()
        if let next = requests.first { queue.async { [self] in process(next) } }
    }

    private func process(_ request: AVAsynchronousVideoCompositionRequest) {
        let start = ProcessInfo.processInfo.systemUptime
        guard let input = request.sourceFrame(byTrackID: source.trackID),
              let output = request.renderContext.newPixelBuffer() else {
            fail(request, reason: "无法获取视频帧或输出缓冲区")
            advance()
            return
        }
        let frame = RenderFrame(request: request, source: input, output: output)
        let issue: String?
        if let reason = progress.failureReason {
            issue = reason
        } else if source.thermal.blocked {
            issue = "系统热保护"
        } else if !request.renderContext.renderTransform.isIdentity {
            issue = "合成画面带旋转或变换"
        } else if CVPixelBufferGetWidth(input) != source.width || CVPixelBufferGetHeight(input) != source.height
                    || CVPixelBufferGetWidth(output) != renderer.plan.width
                    || CVPixelBufferGetHeight(output) != renderer.plan.height {
            issue = "视频帧尺寸不匹配"
        } else if CVPixelBufferGetPixelFormatType(input) != renderer.compositor.format
                    || CVPixelBufferGetPixelFormatType(output) != renderer.compositor.format {
            issue = "视频帧像素格式不匹配"
        } else {
            issue = nil
        }
        if let issue {
            fail(request, frame, reason: issue)
            advance()
            return
        }
        renderer.render(frame) { [self] result in
            queue.async { [self] in
                defer { advance() }
                guard result != .failed, self.state != .failed, !source.thermal.blocked else {
                    fail(request, frame, reason: source.thermal.blocked ? "系统热保护" : "视频帧处理失败")
                    return
                }
                // Copy colorimetry only, never the smaller source aperture.
                for key in [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
                            kCVImageBufferYCbCrMatrixKey] {
                    if let value = CVBufferCopyAttachment(input, key, nil) {
                        CVBufferSetAttachment(output, key, value, .shouldPropagate)
                    }
                }
                request.finish(withComposedVideoFrame: output)
                progress.returned(result)
                guard realtime else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                slowFrames = elapsed > source.frame.seconds ? slowFrames + 1 : max(0, slowFrames - 1)
                if slowFrames >= 8 { disable("处理速度持续跟不上视频帧率") }
            }
        }
    }

    private func fail(_ request: AVAsynchronousVideoCompositionRequest, _ frame: RenderFrame? = nil,
                      reason: String) {
        disable(reason)
        guard realtime else {
            // Exports fail closed, including failed intermediate frames.
            request.finish(with: NSError(domain: "PlaybackEnhancement", code: 1))
            return
        }
        if let frame, transfer(frame.source, frame.output) {
            request.finish(withComposedVideoFrame: frame.output)
            progress.returned(.original)
        } else {
            request.finishCancelledRequest()
        }
    }

    private func disable(_ reason: String) {
        guard progress.fail(reason) else { return }
        renderer.cancel()
        guard realtime else { return }
        Task { @MainActor in
            guard let item = self.item,
                  (item.videoComposition?.instructions.first as? UpscaleInstruction) === self else { return }
            item.videoComposition = nil
        }
    }
}

private func transfer(_ source: CVPixelBuffer, _ destination: CVPixelBuffer) -> Bool {
    var session: VTPixelTransferSession?
    guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr,
          let session else { return false }
    defer { VTPixelTransferSessionInvalidate(session) }
    return VTPixelTransferSessionTransferImage(session, from: source, to: destination) == noErr
}

// The compositor class fixes the exact input/output pixel format per item.
#if compiler(>=6.2)
private typealias PixelAttributes = [String: any Sendable]
#else
private typealias PixelAttributes = [String: Any]
#endif
private class UpscaleCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    class var format: OSType { kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
    class var attributes: PixelAttributes {
        [kCVPixelBufferPixelFormatTypeKey as String: [format],
         kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }
    var sourcePixelBufferAttributes: PixelAttributes? { Self.attributes }
    var requiredPixelBufferAttributesForRenderContext: PixelAttributes { Self.attributes }
    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}
    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? UpscaleInstruction else {
            request.finishCancelledRequest()
            return
        }
        instruction.enqueue(request)
    }
}
private final class FullRangeCompositor: UpscaleCompositor, @unchecked Sendable {
    override class var format: OSType { kCVPixelFormatType_420YpCbCr8BiPlanarFullRange }
}
private final class BGRACompositor: UpscaleCompositor, @unchecked Sendable {
    override class var format: OSType { kCVPixelFormatType_32BGRA }
}

#if compiler(>=6.2) && (os(iOS) || os(tvOS) || os(macOS)) && !targetEnvironment(macCatalyst)
@available(iOS 26, tvOS 26, macOS 26, *)
private final class ModelSession: @unchecked Sendable {
    let compositor: UpscaleCompositor.Type
    private let processor = VTFrameProcessor()
    private let thermal: EnhancementThermalGuard
    // Keep SDK calls serialized, including the second stage of interpolation.
    private let queue = DispatchQueue(label: "playback.model", qos: .userInitiated)
    init?(_ config: any VTFrameProcessorConfiguration, formats: [OSType],
          thermal: EnhancementThermalGuard, required: OSType? = nil) {
        let choices: [UpscaleCompositor.Type] = [UpscaleCompositor.self, FullRangeCompositor.self, BGRACompositor.self]
        guard let matched = choices.first(where: { type in
            guard formats.contains(type.format), required == nil || required == type.format else { return false }
            return [config.sourcePixelBufferAttributes, config.destinationPixelBufferAttributes].allSatisfy {
                var resolved: CFDictionary?
                return CVPixelBufferCreateResolvedAttributesDictionary(
                    nil, [$0, type.attributes] as CFArray, &resolved) == kCVReturnSuccess
            }
        }), !thermal.blocked else { return nil }
        self.compositor = matched
        self.thermal = thermal
        do { try processor.startSession(configuration: config) } catch { return nil }
    }
    func run(_ parameters: any VTFrameProcessorParameters, completion: @escaping Completion) {
        queue.async { [self] in
            guard !thermal.blocked else { completion(.failed); return }
            processor.process(parameters: parameters) { [self] _, error in
                withExtendedLifetime(self) { completion(error == nil && !self.thermal.blocked ? .enhanced : .failed) }
            }
        }
    }
    deinit {
        let session = processor
        queue.async { session.endSession() }
    }
}

@available(iOS 26, tvOS 26, macOS 26, *)
private final class NativeScaler: FrameRenderer {
    private typealias Scaler = VTLowLatencySuperResolutionScalerConfiguration
    let mode = EnhancementMode.ai
    let plan: UpscalePlan
    private let session: ModelSession
    var compositor: UpscaleCompositor.Type { session.compositor }

    init?(_ source: VideoSource, required: OSType? = nil) {
        guard !source.thermal.blocked, Scaler.isSupported else { return nil }
        let w = source.width, h = source.height
        let factors = Scaler.supportedScaleFactors(frameWidth: w, frameHeight: h)
        guard let plan = UpscalePlan.make(width: w, height: h, factors: factors) else { return nil }
        let config = Scaler(frameWidth: w, frameHeight: h, scaleFactor: plan.scale)
        guard let session = ModelSession(config, formats: config.supportedPixelFormats,
                                        thermal: source.thermal, required: required) else {
            return nil
        }
        self.plan = plan
        self.session = session
    }

    func render(_ frame: RenderFrame, completion: @escaping Completion) {
        guard let from = VTFrameProcessorFrame(buffer: frame.source, presentationTimeStamp: frame.time),
              let to = VTFrameProcessorFrame(buffer: frame.output, presentationTimeStamp: frame.time) else {
            completion(.failed)
            return
        }
        session.run(VTLowLatencySuperResolutionScalerParameters(sourceFrame: from, destinationFrame: to),
                    completion: completion)
    }
}

@available(iOS 26, tvOS 26, macOS 26, *)
private final class TiledRenderer: FrameRenderer {
    let mode = EnhancementMode.ai
    let tiled = true
    let plan: UpscalePlan
    let compositor: UpscaleCompositor.Type = UpscaleCompositor.self
    private let engine: TiledUpscaler
    init?(_ source: VideoSource) {
        guard let plan = UpscalePlan.make(width: source.width, height: source.height, factors: [2]),
              let engine = TiledUpscaler(width: source.width, height: source.height,
                                         thermal: source.thermal) else { return nil }
        self.plan = plan
        self.engine = engine
    }
    func render(_ frame: RenderFrame, completion: @escaping Completion) {
        engine.process(source: frame.source, destination: frame.output, time: frame.time) {
            completion($0 ? .enhanced : .failed)
        }
    }
    func cancel() { engine.cancel() }
}

/// Use a second video track advanced by one sample. The original track and
/// audio retain their timestamps. A compositor request at t + 1/2 frame has
/// both real neighbors even if requests are delivered out of order.
@available(iOS 26, tvOS 26, macOS 26, *)
private final class Interpolator: FrameRenderer, @unchecked Sendable {
    private typealias Interpolation = VTLowLatencyFrameInterpolationConfiguration
    let mode = EnhancementMode.smooth
    let plan: UpscalePlan
    var compositor: UpscaleCompositor.Type { session.compositor }
    private let session: ModelSession
    private let scaler: NativeScaler?
    private let source: VideoSource
    private let lookAheadID: CMPersistentTrackID
    private let sampleCount: Int
    private let pool: CVPixelBufferPool?

    @MainActor static func prepare(_ asset: AVAsset, source: VideoSource) async throws -> AVPlayerItem? {
        guard !source.thermal.blocked, Interpolation.isSupported,
              let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let (step, range) = try await track.load(.minFrameDuration, .timeRange)
        guard step.isNumeric, step.timescale > 0, step.timescale <= Int32.max / 2,
              step.seconds >= 1.0 / 30.01, step.seconds <= 1.0 / 12,
              range.start == .zero, range.duration.isNumeric, range.duration.seconds.isFinite,
              abs(source.frame.seconds - step.seconds) < 0.0001,
              abs(range.duration.seconds - source.duration.seconds) < step.seconds * 0.49 else { return nil }
        let count = (range.duration.seconds / step.seconds).rounded()
        guard count >= 2, count < Double(Int32.max),
              abs(count * step.seconds - range.duration.seconds) < 0.0001 else { return nil }
        let half = CMTime(value: step.value, timescale: step.timescale * 2)
        let check = Task.detached(priority: .utility) {
            try verifySamples(asset: asset, track: track, step: step, count: Int(count), thermal: source.thermal)
        }
        let valid = try await withTaskCancellationHandler(operation: { try await check.value },
                                                           onCancel: { check.cancel() })
        guard valid, !source.thermal.blocked, !Task.isCancelled else { return nil }

        let timeline = AVMutableComposition()
        try await timeline.insertTimeRange(CMTimeRange(start: .zero, duration: source.duration), of: asset, at: .zero)
        guard let primary = try await timeline.loadTracks(withMediaType: .video).first,
              let future = timeline.addMutableTrack(withMediaType: .video,
                                                     preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
        let last = CMTimeSubtract(range.duration, step)
        try future.insertTimeRange(CMTimeRange(start: step, duration: last), of: track, at: .zero)
        // Only the final endpoint has no later sample. Hold it, never invent
        // a future timestamp or count that hold as an interpolated frame.
        let tail = CMTimeMinimum(step, CMTimeSubtract(source.duration, last))
        try future.insertTimeRange(CMTimeRange(start: last, duration: tail), of: track, at: last)
        let outputDuration = try await timeline.load(.duration)
        guard abs(outputDuration.seconds - source.duration.seconds) < 0.001,
              !source.thermal.blocked, !Task.isCancelled else { return nil }
        let input = VideoSource(width: source.width, height: source.height, duration: outputDuration,
                                frame: step, trackID: primary.trackID, thermal: source.thermal)
        let id = future.trackID
        let engine = await Task.detached(priority: .utility) {
            Interpolator(source: input, lookAheadID: id, sampleCount: Int(count))
        }.value
        guard let engine, !source.thermal.blocked, !Task.isCancelled else { return nil }
        let item = AVPlayerItem(asset: timeline)
        guard UpscaleInstruction.attach(to: item, source: input, renderer: engine,
                                       realtime: false, lookAheadID: id, halfStep: half) else { return nil }
        return item
    }

    // Read the compressed sample timestamps only. B-frames arrive in decode
    // order, so verify the full presentation grid without relying on order.
    private static func verifySamples(asset: AVAsset, track: AVAssetTrack, step: CMTime, count: Int,
                                      thermal: EnhancementThermalGuard) throws -> Bool {
        guard !Task.isCancelled, !thermal.blocked else { return false }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var seen = Set<Int>()
        while let sample = output.copyNextSampleBuffer() {
            guard !Task.isCancelled, !thermal.blocked, CMSampleBufferGetNumSamples(sample) == 1 else { return false }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let index = (pts / step.seconds).rounded()
            guard index >= 0, index < Double(count), abs(pts - index * step.seconds) < 0.0001,
                  seen.insert(Int(index)).inserted else { return false }
        }
        return reader.status == .completed && seen.count == count
    }

    private init?(source: VideoSource, lookAheadID: CMPersistentTrackID, sampleCount: Int) {
        guard !source.thermal.blocked,
              let config = Interpolation(frameWidth: source.width, frameHeight: source.height,
                                         numberOfInterpolatedFrames: 1),
              let session = ModelSession(config, formats: config.supportedPixelFormats, thermal: source.thermal) else { return nil }
        self.session = session
        self.source = source
        self.lookAheadID = lookAheadID
        self.sampleCount = sampleCount
        // Apply the same optional ML scaling pass to original and generated
        // frames, keeping spatial quality and dimensions consistent.
        let format = session.compositor.format
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: source.width, kCVPixelBufferHeightKey as String: source.height,
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let usable = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess
        let scaler = usable && pool != nil ? NativeScaler(source, required: format) : nil
        self.pool = scaler == nil ? nil : pool
        self.scaler = scaler
        self.plan = scaler?.plan ?? source.original
    }

    func render(_ frame: RenderFrame, completion: @escaping Completion) {
        let slot = (frame.time.seconds * 2 / source.frame.seconds).rounded()
        guard !source.thermal.blocked, slot >= 0, slot < 2 * Double(sampleCount),
              abs(slot * source.frame.seconds / 2 - frame.time.seconds) < 0.0001 else {
            completion(.failed)
            return
        }
        let index = Int(slot) / 2
        if Int(slot).isMultiple(of: 2) || index == sampleCount - 1 {
            if let scaler {
                scaler.render(frame) { completion($0 == .enhanced ? .original : .failed) }
            } else {
                completion(transfer(frame.source, frame.output) ? .original : .failed)
            }
            return
        }
        let pts = CMTimeMultiply(source.frame, multiplier: Int32(index))
        var intermediate: CVPixelBuffer?
        if let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &intermediate) != kCVReturnSuccess {
            completion(.failed)
            return
        }
        guard let next = frame.request.sourceFrame(byTrackID: lookAheadID),
              CVPixelBufferGetWidth(next) == source.width, CVPixelBufferGetHeight(next) == source.height,
              CVPixelBufferGetPixelFormatType(next) == compositor.format,
              let previous = VTFrameProcessorFrame(buffer: frame.source, presentationTimeStamp: pts),
              let current = VTFrameProcessorFrame(buffer: next, presentationTimeStamp: CMTimeAdd(pts, source.frame)),
              let target = VTFrameProcessorFrame(buffer: intermediate ?? frame.output, presentationTimeStamp: frame.time),
              let parameters = VTLowLatencyFrameInterpolationParameters(
                sourceFrame: current, previousFrame: previous, interpolationPhase: [0.5], destinationFrames: [target])
        else { completion(.failed); return }
        session.run(parameters) { [self] result in
            guard result == .enhanced, !source.thermal.blocked else { completion(.failed); return }
            guard let scaler else { completion(.enhanced); return }
            let second = RenderFrame(request: frame.request, source: target.buffer, output: frame.output)
            scaler.render(second, completion: completion)
        }
    }
}
#endif
