// SPDX-License-Identifier: GPL-3.0-only
// Run with TV/scripts/test-metal-clarity.sh. Read back the actual Metal output,
// independently of AVPlayer, video encoders, display scaling and playback rate.
import CoreVideo
import Darwin
import Foundation
import Metal

private enum Component: Int, CaseIterable {
    case y, cb, cr
    var center: Int { [110, 100, 148][rawValue] }
    var scale: Int { self == .y ? 1 : 2 }
}
private typealias Pattern = (Component, Int, Int) -> Int

private func require(_ condition: Bool, _ reason: String) {
    if !condition {
        print("FAIL  " + reason)
        exit(1)
    }
}

private struct Surface {
    let width: Int
    let height: Int
    let buffer: CVPixelBuffer

    init(_ width: Int, _ height: Int, padding: UInt8, fullRange: Bool = false, pattern: Pattern) {
        let options: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
            kCVPixelBufferBytesPerRowAlignmentKey as String: 256
        ]
        var result: CVPixelBuffer?
        let format = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                               : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let status = CVPixelBufferCreate(nil, width, height, format, options as CFDictionary, &result)
        require(status == kCVReturnSuccess && result != nil, "Cannot create NV12 IOSurface")
        self.buffer = result!
        self.width = width
        self.height = height
        require(CVPixelBufferGetPlaneCount(buffer) == 2, "Expected two NV12 planes")
        require(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess, "Write lock failed")
        for plane in 0...1 {
            let pitch = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            require(pitch > width && CVPixelBufferGetHeightOfPlane(buffer, plane) == height / (plane + 1),
                    "Test requires padded NV12 rows")
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<(height / (plane + 1)) {
                let row = base.advanced(by: y * pitch)
                for x in 0..<width {
                    if plane == 0 { row[x] = UInt8(pattern(.y, x, y)) }
                    else { row[x] = UInt8(pattern(x % 2 == 0 ? .cb : .cr, x / 2, y)) }
                }
                for x in width..<pitch { row[x] = padding }
            }
        }
        require(CVPixelBufferUnlockBaseAddress(buffer, []) == kCVReturnSuccess, "Write unlock failed")
    }

    func read(_ component: Component) -> [Int] {
        require(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess, "Read lock failed")
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let plane = component == .y ? 0 : 1
        let pitch = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!.assumingMemoryBound(to: UInt8.self)
        let offset = component == .cr ? 1 : 0
        var samples: [Int] = []
        for y in 0..<(height / component.scale) {
            for x in 0..<(width / component.scale) {
                samples.append(Int(base[y * pitch + x * component.scale + offset]))
            }
        }
        return samples
    }
}

private struct Probe {
    let filter: MetalClarityFilter
    let width: Int
    let height: Int

    func apply(_ input: Surface, _ output: Surface) async -> Bool {
        // A missing callback trips the watchdog. Checked continuation rejects
        // duplicate callbacks, including a late second failure after success.
        await withCheckedContinuation { continuation in
            filter.apply(source: input.buffer, destination: output.buffer) { success in
                continuation.resume(returning: success)
            }
        }
    }

    @discardableResult
    func render(_ name: String, pad: UInt8 = 17, pattern: Pattern,
                check: (Component, [Int], [Int]) -> Void) async -> [[Int]] {
        let input = Surface(width, height, padding: pad, pattern: pattern)
        let output = Surface(width, height, padding: ~pad) { _, _, _ in 0 }
        let before = Component.allCases.map { input.read($0) }
        require(await apply(input, output), "\(name) returned failure")
        let after = Component.allCases.map { output.read($0) }
        for c in Component.allCases {
            let original = before[c.rawValue]
            require(input.read(c) == original, "\(name) changed the input \(c)")
            check(c, original, after[c.rawValue])
        }
        return after
    }

    func checkPreserved(_ name: String, pattern: Pattern) async {
        await render(name, pattern: pattern) { c, source, output in
            let error = zip(source, output).map { abs($0 - $1) }.max()!
            require(error <= 1, "\(name) altered \(c) by \(error) codes")
            require(output.min()! >= source.min()! && output.max()! <= source.max()!, "\(name) overshoot in \(c)")
        }
    }

    func checkStep(_ block: Int, luma: Bool) async {
        let name = luma ? "Y \(block)×\(block)" : "CbCr \(block)×\(block)"
        await render(name, pattern: { c, x, y in
            guard (c == .y) == luma else { return c.center }
            let sign = (x / block + y / block).isMultiple(of: 2) ? 1 : -1
            return c.center + sign * (c == .cr ? -4 : 4)
        }) { c, source, output in
            guard (c == .y) == luma else {
                require(output.allSatisfy { abs($0 - c.center) <= 1 }, "\(name) leaked into \(c)")
                return
            }
            let w = width / c.scale, h = height / c.scale
            for y in stride(from: block / 2, to: h - 1, by: block) {
                for x in stride(from: block / 2, to: w - 1, by: block) {
                    let i = y * w + x
                    require(source[i] == output[i], "\(name) blurred the block interior")
                }
            }
            func step(_ data: [Int], vertical: Bool) -> Double {
                var sum = 0, edges = 0
                for y in 1..<h {
                    for x in 1..<w where (vertical ? x : y).isMultiple(of: block) {
                        let i = y * w + x
                        sum += abs(data[i] - data[i - (vertical ? 1 : w)])
                        edges += 1
                    }
                }
                return Double(sum) / Double(edges)
            }
            for vertical in [true, false] {
                let old = step(source, vertical: vertical)
                let new = step(output, vertical: vertical)
                require(old == 8 && new < old, "\(name) \(c) did not reduce \(vertical ? "vertical" : "horizontal") steps")
                print(String(format: "  %@ %@ %@  %.2f -> %.2f", name, String(describing: c), vertical ? "x" : "y", old, new))
            }
            require(abs(output.reduce(0, +) - source.reduce(0, +)) <= output.count, "\(name) shifted \(c) mean")
        }
    }

    func run() async {
        await checkPreserved("Solid color") { c, _, _ in c.center }
        await checkPreserved("Strong luma edge") { c, x, _ in c == .y ? (x < 16 ? 40 : 210) : c.center }
        await checkPreserved("Strong chroma edge") { c, _, y in
            if c == .y { return c.center }
            return (y < 16) == (c == .cb) ? 62 : 190
        }
        await checkStep(8, luma: true)
        await checkStep(4, luma: false)
        await checkStep(8, luma: false)

        // Different padding and sentinel bytes must not affect active pixels.
        // The odd chroma dimensions also exercise partial thread groups.
        let pattern: Pattern = { c, x, y in
            let noise = (17 * x + 31 * y + 7 * x * y + c.rawValue) % 5 - 2
            return c.center + noise
        }
        let first = await render("Noise", pattern: pattern) { c, source, output in
            func energy(_ samples: [Int]) -> Int {
                samples.reduce(0) { $0 + ($1 - c.center) * ($1 - c.center) }
            }
            require(energy(output) < energy(source), "Noise energy did not decrease in \(c)")
        }
        let second = await render("Stride", pad: 239, pattern: pattern) { _, _, _ in }
        require(first == second, "Active pixels depend on padding or previous output")
        print("PASS  \(width)×\(height) uniform, strong edges, weak blocks, noise and row padding")
    }
}

@main
struct MetalClaritySmoke {
    static func main() async {
        guard MTLCreateSystemDefaultDevice() != nil else {
            print("INCONCLUSIVE  No Metal device")
            exit(2)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            require(false, "Metal callback timed out")
        }
        let setup = Task.detached { MetalClarityFilter() }
        guard let filter = await setup.value else {
            print("FAIL  Cannot initialize the Metal filter on this device")
            exit(1)
        }
        let wide = Probe(filter: filter, width: 194, height: 130)
        let input = Surface(194, 130, padding: 0) { c, _, _ in c.center }
        let invalid = Surface(192, 130, padding: 0) { _, _, _ in 0 }
        require(!(await wide.apply(input, invalid)), "Accepted mismatched surface dimensions")
        require(!(await wide.apply(input, input)), "Accepted an in-place write")
        let full = Surface(194, 130, padding: 0, fullRange: true) { c, _, _ in c.center }
        require(!(await wide.apply(full, input)), "Accepted full-range input")
        require(!(await wide.apply(input, full)), "Accepted full-range output")
        print("PASS  Rejected mismatched dimensions, aliased surfaces and unsupported pixel formats")
        await wide.run()
        await Probe(filter: filter, width: 130, height: 194).run()
    }
}
