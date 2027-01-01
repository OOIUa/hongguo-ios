// SPDX-License-Identifier: GPL-3.0-only
#if compiler(>=6.2) && (os(iOS) || os(tvOS) || os(macOS)) && !targetEnvironment(macCatalyst)
import Foundation
import CoreMedia
import CoreVideo
@preconcurrency import VideoToolbox

/// Export only. Reuse one processor and one pair of scratch surfaces for the
/// entire movie. AVFoundation may supply more than one frame concurrently.
@available(iOS 26, tvOS 26, macOS 26, *)
final class TiledUpscaler: @unchecked Sendable {
    private typealias Scaler = VTLowLatencySuperResolutionScalerConfiguration
    private static let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    private let plan: TilePlan
    private let thermal: EnhancementThermalGuard
    private let input: CVPixelBuffer
    private let output: CVPixelBuffer
    private let processor: VTFrameProcessor
    private let queue = DispatchQueue(label: "playback.export.tiles", qos: .utility)
    private let capacity = DispatchSemaphore(value: 6)

    private struct Frame: @unchecked Sendable {
        let source: CVPixelBuffer
        let destination: CVPixelBuffer
        let time: CMTime
        let completion: @Sendable (Bool) -> Void
    }
    // Access only on queue. The first frame owns both scratch buffers until
    // its last crop is copied, even while VideoToolbox runs asynchronously.
    private var frames: [Frame] = []
    private var stopped = false

    private static func plans(width: Int, height: Int, thermal: EnhancementThermalGuard) -> [TilePlan] {
        guard !thermal.blocked, Scaler.isSupported else { return [] }
        let sizes = width >= height ? [(960, 540), (540, 960)] : [(540, 960), (960, 540)]
        return sizes.compactMap { w, h in
            guard let plan = TilePlan(width: width, height: height, tileWidth: w, tileHeight: h),
                  Scaler.supportedScaleFactors(frameWidth: w, frameHeight: h).contains(2) else { return nil }
            return plan
        }
    }

    static func supports(width: Int, height: Int, thermal: EnhancementThermalGuard = EnhancementThermalGuard()) -> Bool {
        !plans(width: width, height: height, thermal: thermal).isEmpty
    }

    /// May load a model. Construct on a worker thread before starting export.
    init?(width: Int, height: Int, thermal: EnhancementThermalGuard = EnhancementThermalGuard()) {
        for plan in Self.plans(width: width, height: height, thermal: thermal) {
            let w = plan.tileWidth, h = plan.tileHeight
            let config = Scaler(frameWidth: w, frameHeight: h, scaleFactor: 2)
            guard config.supportedPixelFormats.contains(Self.format),
                  let input = Self.surface(w, h, requirements: config.sourcePixelBufferAttributes),
                  let output = Self.surface(w * 2, h * 2, requirements: config.destinationPixelBufferAttributes),
                  !thermal.blocked, !Task.isCancelled else { continue }
            let processor = VTFrameProcessor()
            do { try processor.startSession(configuration: config) } catch { continue }
            guard !thermal.blocked, !Task.isCancelled else {
                processor.endSession()
                return nil
            }
            self.plan = plan
            self.thermal = thermal
            self.input = input
            self.output = output
            self.processor = processor
            return
        }
        return nil
    }

    deinit {
        let session = processor
        queue.async { session.endSession() }
    }

    private static func surface(_ width: Int, _ height: Int, requirements: Any) -> CVPixelBuffer? {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var resolved: CFDictionary?
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreateResolvedAttributesDictionary(nil, [requirements, attributes] as CFArray,
                                                              &resolved) == kCVReturnSuccess,
              let resolved,
              CVPixelBufferCreate(nil, width, height, format, resolved, &buffer) == kCVReturnSuccess,
              let buffer, valid(buffer, width, height) else { return nil }
        return buffer
    }

    private static func valid(_ buffer: CVPixelBuffer, _ width: Int, _ height: Int) -> Bool {
        guard CVPixelBufferGetPixelFormatType(buffer) == format,
              CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
              CVPixelBufferGetPlaneCount(buffer) == 2 else { return false }
        return (0...1).allSatisfy { plane in
            CVPixelBufferGetWidthOfPlane(buffer, plane) == width / (plane + 1) &&
            CVPixelBufferGetHeightOfPlane(buffer, plane) == height / (plane + 1) &&
            CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) >= width
        }
    }

    func process(source: CVPixelBuffer, destination: CVPixelBuffer, time: CMTime,
                 completion: @escaping @Sendable (Bool) -> Void) {
        // Refuse excessive in-flight frames instead of holding an unbounded
        // number of UHD buffers or blocking AVFoundation's rendering thread.
        guard capacity.wait(timeout: .now()) == .success else {
            queue.async { [self] in abort(); completion(false) }
            return
        }
        let frame = Frame(source: source, destination: destination, time: time, completion: completion)
        queue.async { [self] in
            frames.append(frame)
            guard !stopped, !thermal.blocked, frame.time.isNumeric,
                  Self.valid(frame.source, plan.width, plan.height),
                  Self.valid(frame.destination, plan.width * 2, plan.height * 2) else {
                abort()
                return
            }
            if frames.count == 1 { submit(0) }
        }
    }

    func cancel() { queue.async { [self] in abort() } }

    private func abort() {
        stopped = true
        let discarded = frames
        frames.removeAll()
        for frame in discarded {
            capacity.signal()
            frame.completion(false)
        }
    }

    private func submit(_ index: Int) {
        guard !stopped, let frame = frames.first else { return }
        if index == 0 { Self.copyColor(from: frame.source, to: input) }
        guard !thermal.blocked, copy(frame.source, input, index, toOutput: false),
              let sourceFrame = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: frame.time),
              let destinationFrame = VTFrameProcessorFrame(buffer: output, presentationTimeStamp: frame.time) else {
            abort()
            return
        }
        let parameters = VTLowLatencySuperResolutionScalerParameters(
            sourceFrame: sourceFrame, destinationFrame: destinationFrame)
        processor.process(parameters: parameters) { [self] _, error in
            let success = error == nil
            queue.async { [self] in
                guard !stopped, let current = frames.first else { return }
                guard success, !thermal.blocked, copy(output, current.destination, index, toOutput: true) else {
                    abort()
                    return
                }
                if index + 1 < plan.tiles.count { submit(index + 1); return }
                Self.copyColor(from: current.source, to: current.destination)
                frames.removeFirst()
                capacity.signal()
                current.completion(true)
                if !frames.isEmpty { submit(0) }
            }
        }
    }

    private static func copyColor(from source: CVPixelBuffer, to destination: CVPixelBuffer) {
        // Aperture and dimensions change on output, colorimetry does not.
        for key in [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
                    kCVImageBufferYCbCrMatrixKey, kCVImageBufferChromaLocationTopFieldKey,
                    kCVImageBufferChromaLocationBottomFieldKey] {
            if let value = CVBufferCopyAttachment(source, key, nil) {
                CVBufferSetAttachment(destination, key, value, .shouldPropagate)
            } else {
                CVBufferRemoveAttachment(destination, key)
            }
        }
    }

    private func copy(_ source: CVPixelBuffer, _ destination: CVPixelBuffer, _ index: Int, toOutput: Bool) -> Bool {
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(destination, []) }
        for plane in 0...1 {
            let srcStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(destination, plane)
            let srcRows = CVPixelBufferGetHeightOfPlane(source, plane)
            let dstRows = CVPixelBufferGetHeightOfPlane(destination, plane)
            guard srcStride <= Int.max / srcRows, dstStride <= Int.max / dstRows,
                  let src = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                  let dst = CVPixelBufferGetBaseAddressOfPlane(destination, plane),
                  plan.copy(plane: plane, tile: index, toOutput: toOutput,
                            from: UnsafeRawBufferPointer(start: src, count: srcStride * srcRows), stride: srcStride,
                            to: UnsafeMutableRawBufferPointer(start: dst, count: dstStride * dstRows), stride: dstStride)
            else { return false }
        }
        return true
    }
}
#endif
