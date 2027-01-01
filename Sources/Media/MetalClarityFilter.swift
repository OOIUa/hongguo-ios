// SPDX-License-Identifier: GPL-3.0-only
import CoreVideo
import Foundation
import Metal

/// Zero-copy NV12 filtering. Construct off the main thread, once per renderer.
final class MetalClarityFilter: @unchecked Sendable {
    private struct Kernel {
        let pipeline: any MTLComputePipelineState
        let group: MTLSize

        init?(_ name: String, library: any MTLLibrary, device: any MTLDevice) {
            guard let function = library.makeFunction(name: name),
                  let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
            let width = pipeline.threadExecutionWidth
            guard width > 0, pipeline.maxTotalThreadsPerThreadgroup >= width else { return nil }
            let height = min(8, pipeline.maxTotalThreadsPerThreadgroup / width)
            self.pipeline = pipeline
            self.group = MTLSize(width: width, height: height, depth: 1)
        }

        func encode(_ encoder: any MTLComputeCommandEncoder, input: Plane, output: Plane) {
            let grid = MTLSize(width: (input.texture.width + group.width - 1) / group.width,
                               height: (input.texture.height + group.height - 1) / group.height, depth: 1)
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(input.texture, index: 0)
            encoder.setTexture(output.texture, index: 1)
            encoder.dispatchThreadgroups(grid, threadsPerThreadgroup: group)
        }
    }

    // These references cross queues solely for lifetime management. Clients
    // must leave the buffers untouched until their completion is delivered.
    private struct Frame: @unchecked Sendable {
        let source: CVPixelBuffer
        let destination: CVPixelBuffer
    }
    private struct Plane: @unchecked Sendable {
        let owner: CVMetalTexture
        let texture: any MTLTexture
    }

    // Lazy static initialization serializes first use across benchmark lanes.
    // Share only the device and immutable pipelines, never submission state.
    private struct Pipelines: @unchecked Sendable {
        let device: any MTLDevice
        let luma: Kernel
        let chroma: Kernel

        init?() {
            guard let device = MTLCreateSystemDefaultDevice(),
                  let library = try? device.makeLibrary(source: ClarityKernels.source, options: nil),
                  let luma = Kernel("clarityLuma", library: library, device: device),
                  let chroma = Kernel("clarityChroma", library: library, device: device) else { return nil }
            self.device = device
            self.luma = luma
            self.chroma = chroma
        }
    }
    private static let compiled = Pipelines()
    private let setup = DispatchQueue(label: "playback.clarity", qos: .userInitiated)
    private let slots = DispatchSemaphore(value: 2)
    private let queue: any MTLCommandQueue
    private let cache: CVMetalTextureCache
    private let luma: Kernel
    private let chroma: Kernel

    init?() {
        var cache: CVMetalTextureCache?
        guard let compiled = Self.compiled,
              let queue = compiled.device.makeCommandQueue(maxCommandBufferCount: 3),
              CVMetalTextureCacheCreate(nil, nil, compiled.device, nil, &cache) == kCVReturnSuccess,
              let cache else { return nil }
        self.queue = queue
        self.cache = cache
        self.luma = compiled.luma
        self.chroma = compiled.chroma
    }

    func apply(source: CVPixelBuffer, destination: CVPixelBuffer,
               completion: @escaping @Sendable (Bool) -> Void) {
        guard slots.wait(timeout: .now()) == .success else {
            setup.async { completion(false) }
            return
        }
        let frame = Frame(source: source, destination: destination)
        setup.async { [self] in
            guard let input = CVPixelBufferGetIOSurface(frame.source),
                  let output = CVPixelBufferGetIOSurface(frame.destination),
                  input.toOpaque() != output.toOpaque(),
                  CVPixelBufferGetWidth(frame.source) == CVPixelBufferGetWidth(frame.destination),
                  CVPixelBufferGetHeight(frame.source) == CVPixelBufferGetHeight(frame.destination),
                  let y = plane(frame.source, 0, .shaderRead),
                  let uv = plane(frame.source, 1, .shaderRead),
                  let filteredY = plane(frame.destination, 0, .shaderWrite),
                  let filteredUV = plane(frame.destination, 1, .shaderWrite),
                  let command = queue.makeCommandBuffer(),
                  let encoder = command.makeComputeCommandEncoder() else {
                slots.signal()
                completion(false)
                return
            }
            luma.encode(encoder, input: y, output: filteredY)
            chroma.encode(encoder, input: uv, output: filteredUV)
            encoder.endEncoding()
            command.addCompletedHandler { [self] result in
                // Metal retains MTLTexture objects but not their CVMetalTexture owners.
                withExtendedLifetime((frame, y, uv, filteredY, filteredUV)) {
                    slots.signal()
                    completion(result.status == .completed && result.error == nil)
                }
            }
            command.commit()
        }
    }

    private func plane(_ buffer: CVPixelBuffer, _ index: Int, _ usage: MTLTextureUsage) -> Plane? {
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(buffer) == 2, w > 0, h > 0, w.isMultiple(of: 2), h.isMultiple(of: 2),
              CVPixelBufferGetBytesPerRowOfPlane(buffer, index) >= w else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, index)
        let height = CVPixelBufferGetHeightOfPlane(buffer, index)
        guard width == w >> index, height == h >> index else { return nil }
        let format: MTLPixelFormat = index == 0 ? .r8Unorm : .rg8Unorm
        let options = [kCVMetalTextureUsage as String: NSNumber(value: usage.rawValue)] as CFDictionary
        var owner: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, options, format,
                                                       width, height, index, &owner) == kCVReturnSuccess,
              let owner, let texture = CVMetalTextureGetTexture(owner),
              texture.pixelFormat == format, texture.width == width, texture.height == height else { return nil }
        return Plane(owner: owner, texture: texture)
    }
}
