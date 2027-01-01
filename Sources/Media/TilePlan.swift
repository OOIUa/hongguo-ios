// SPDX-License-Identifier: GPL-3.0-only

/// NV12 input coordinates. Neighbouring tiles overlap, but each output pixel
/// belongs to exactly one crop. All boundaries fall on chroma sample pairs.
struct TilePlan: Sendable {
    struct Axis: Sendable {
        let origin: Int
        let keep: Range<Int>
    }
    struct Tile: Sendable {
        let x: Axis
        let y: Axis
    }
    let width: Int
    let height: Int
    let tileWidth: Int
    let tileHeight: Int
    let tiles: [Tile]
    static let guardPixels = 24

    init?(width: Int, height: Int, tileWidth: Int, tileHeight: Int) {
        guard (1280...1920).contains(max(width, height)), (720...1080).contains(min(width, height)),
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              (tileWidth == 960 && tileHeight == 540) || (tileWidth == 540 && tileHeight == 960)
        else { return nil }
        let columns = Self.axis(width, tileWidth)
        let rows = Self.axis(height, tileHeight)
        guard columns.count * rows.count <= 9 else { return nil }
        self.width = width
        self.height = height
        self.tileWidth = tileWidth
        self.tileHeight = tileHeight
        tiles = rows.flatMap { row in columns.map { Tile(x: $0, y: row) } }
    }

    private static func axis(_ length: Int, _ size: Int) -> [Axis] {
        // An upright 720p image can be narrower than the only hardware tile.
        // Extend the outermost sample pair instead of shrinking the picture.
        guard length > size else {
            return [Axis(origin: -((size - length) / 4 * 2), keep: 0..<length)]
        }
        let step = size - guardPixels * 2
        let last = length - size
        let intervals = (last + step - 1) / step
        let start = (0...intervals).map { $0 * (last / 2) / intervals * 2 }
        // Divide each overlap at its midpoint, rounded to an even pixel.
        func seam(_ i: Int) -> Int { (start[i] + size + start[i + 1]) / 4 * 2 }
        return (0...intervals).map { i in
            let low = i == 0 ? 0 : seam(i - 1)
            let high = i == intervals ? length : seam(i)
            return Axis(origin: start[i], keep: low..<high)
        }
    }

    /// Both NV12 planes have the same active bytes per row. Chroma has half
    /// as many rows, and the two bytes of each CbCr sample move together.
    func copy(plane: Int, tile index: Int, toOutput: Bool,
              from source: UnsafeRawBufferPointer, stride sourceStride: Int,
              to destination: UnsafeMutableRawBufferPointer, stride destinationStride: Int) -> Bool {
        guard plane == 0 || plane == 1, tiles.indices.contains(index),
              let src = source.baseAddress, let dst = destination.baseAddress else { return false }
        let sample = plane + 1
        let srcWidth = toOutput ? tileWidth * 2 : width
        let srcRows = (toOutput ? tileHeight * 2 : height) / sample
        let dstWidth = toOutput ? width * 2 : tileWidth
        let dstRows = (toOutput ? height * 2 : tileHeight) / sample
        guard sourceStride >= srcWidth, destinationStride >= dstWidth,
              sourceStride <= source.count / srcRows, destinationStride <= destination.count / dstRows else { return false }
        let tile = tiles[index]
        if toOutput {
            let readX = (tile.x.keep.lowerBound - tile.x.origin) * 2
            let readY = (tile.y.keep.lowerBound - tile.y.origin) * 2 / sample
            let writeX = tile.x.keep.lowerBound * 2
            let writeY = tile.y.keep.lowerBound * 2 / sample
            let bytes = tile.x.keep.count * 2
            for row in 0..<(tile.y.keep.count * 2 / sample) {
                let input = src.advanced(by: (readY + row) * sourceStride + readX)
                let output = dst.advanced(by: (writeY + row) * destinationStride + writeX)
                output.copyMemory(from: input, byteCount: bytes)
            }
        } else {
            let left = max(0, -tile.x.origin)
            let right = min(tileWidth, width - tile.x.origin)
            let readX = max(0, tile.x.origin)
            for row in 0..<dstRows {
                let readY = min(srcRows - 1, max(0, tile.y.origin / sample + row))
                let input = src.advanced(by: readY * sourceStride + readX)
                let output = dst.advanced(by: row * destinationStride)
                output.advanced(by: left).copyMemory(from: input, byteCount: right - left)
                for x in stride(from: 0, to: left, by: sample) {
                    output.advanced(by: x).copyMemory(from: input, byteCount: sample)
                }
                for x in stride(from: right, to: tileWidth, by: sample) {
                    output.advanced(by: x).copyMemory(from: input.advanced(by: right - left - sample), byteCount: sample)
                }
            }
        }
        return true
    }
}
