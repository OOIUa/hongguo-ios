// SPDX-License-Identifier: GPL-3.0-only
extension TVCoreTests {
    static func tilePlanTests() {
        for (w, h) in [(1280, 720), (1282, 722), (1598, 902), (1776, 962), (1920, 1080)] {
            for (width, height) in [(w, h), (h, w)] {
                for (tw, th) in [(960, 540), (540, 960)] {
                    guard let plan = TilePlan(width: width, height: height, tileWidth: tw, tileHeight: th)
                    else { fatalError("Supported tile plan rejected") }
                    expect((1...9).contains(plan.tiles.count), "tile count bound")
                    var area = 0
                    for (index, tile) in plan.tiles.enumerated() {
                        for (axis, length, size) in [(tile.x, width, tw), (tile.y, height, th)] {
                            let lo = axis.keep.lowerBound, hi = axis.keep.upperBound
                            expect(0 <= lo && lo < hi && hi <= length, "nonempty crop inside frame")
                            expect([lo, hi, axis.origin].allSatisfy { $0.isMultiple(of: 2) }, "NV12 alignment")
                            expect(lo - axis.origin >= (lo == 0 ? 0 : TilePlan.guardPixels), "left/top edge context")
                            expect(axis.origin + size - hi >= (hi == length ? 0 : TilePlan.guardPixels), "right/bottom edge context")
                        }
                        for other in plan.tiles.prefix(index) {
                            expect(!tile.x.keep.overlaps(other.x.keep) || !tile.y.keep.overlaps(other.y.keep),
                                   "two crops would write the same pixels")
                        }
                        area += tile.x.keep.count * tile.y.keep.count
                    }
                    expect(area == width * height, "complete frame coverage")
                }
            }
        }
        for (w, h) in [(0, 0), (1280, 719), (1281, 720), (1080, 1922), (1920, 1082), (Int.max, Int.min)] {
            expect(TilePlan(width: w, height: h, tileWidth: 960, tileHeight: 540) == nil, "invalid frame")
        }
        expect(TilePlan(width: 1280, height: 720, tileWidth: 640, tileHeight: 360) == nil, "unknown hardware tile")
        for (w, h, tw, th) in [(1920, 1080, 960, 540), (722, 1282, 960, 540), (720, 1280, 540, 960)] {
            let plan = TilePlan(width: w, height: h, tileWidth: tw, tileHeight: th)!
            for plane in 0...1 { verifyPlane(plan, plane: plane) }
        }
        print("PASS  Overlapping UHD tiles, NV12 crop coverage, padding, chroma and strides (synthetic frames)")
    }

    /// The synthetic scaler repeats samples. Comparing with the same operation
    /// on the full image isolates seams and copy errors from any ML processing.
    private static func verifyPlane(_ plan: TilePlan, plane: Int) {
        let unit = plane + 1
        let rows = plan.height / unit, tw = plan.tileWidth, th = plan.tileHeight / unit
        let srcStride = plan.width + 12, dstStride = 2 * plan.width + 28
        let inStride = tw + 6, outStride = tw * 2 + 14
        var source = [UInt8](repeating: 255, count: rows * srcStride)
        var output = [UInt8](repeating: 253, count: rows * 2 * dstStride)
        var inputTile = [UInt8](repeating: 254, count: th * inStride)
        var outputTile = [UInt8](repeating: 252, count: th * 2 * outStride)
        for y in 0..<rows {
            for x in 0..<plan.width {
                source[y * srcStride + x] = UInt8((x * 31 + y * 17) % 251)
            }
        }
        for index in plan.tiles.indices {
            let copied = source.withUnsafeBytes { src in
                inputTile.withUnsafeMutableBytes { tile in
                    plan.copy(plane: plane, tile: index, toOutput: false,
                              from: src, stride: srcStride, to: tile, stride: inStride)
                }
            }
            expect(copied, "tile extraction")
            let origin = plan.tiles[index].x.origin
            for y in 0..<th {
                let inRow = y * inStride
                expect(inputTile[inRow + tw] == 254, "tile row padding")
                if origin < 0 {
                    for x in 0..<unit {
                        expect(inputTile[inRow + x] == inputTile[inRow - origin + x], "left edge padding")
                        expect(inputTile[inRow + tw - unit + x] == inputTile[inRow - origin + plan.width - unit + x],
                               "right edge padding")
                    }
                }
                for x in 0..<tw {
                    let sample = inputTile[inRow + x]
                    let start = 2 * y * outStride + 2 * x - x % unit
                    outputTile[start] = sample
                    outputTile[start + unit] = sample
                    outputTile[start + outStride] = sample
                    outputTile[start + outStride + unit] = sample
                }
            }
            let assembled = outputTile.withUnsafeBytes { tile in
                output.withUnsafeMutableBytes { dst in
                    plan.copy(plane: plane, tile: index, toOutput: true,
                              from: tile, stride: outStride, to: dst, stride: dstStride)
                }
            }
            expect(assembled, "tile assembly")
        }
        for y in 0..<(rows * 2) {
            let row = y * dstStride
            for x in 0..<(plan.width * 2) {
                let reference = (y / 2) * srcStride + (x / (2 * unit)) * unit + x % unit
                if output[row + x] != source[reference] { fatalError("Mismatched plane \(plane) at \(x),\(y)") }
            }
            expect(output[(row + plan.width * 2)..<(row + dstStride)].allSatisfy { $0 == 253 }, "frame padding")
        }
        source.withUnsafeBytes { src in
            inputTile.withUnsafeMutableBytes { dst in
                for stride in [-1, 0, plan.width - 1, Int.max] {
                    expect(!plan.copy(plane: plane, tile: 0, toOutput: false,
                                      from: src, stride: stride, to: dst, stride: inStride), "reject bad stride")
                }
                let short = UnsafeMutableRawBufferPointer(rebasing: dst.dropLast())
                expect(!plan.copy(plane: plane, tile: 0, toOutput: false,
                                  from: src, stride: srcStride, to: short, stride: inStride), "reject short buffer")
            }
        }
    }
}
