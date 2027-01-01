// SPDX-License-Identifier: GPL-3.0-only

/// A single model pass, bounded by UHD in the source's orientation.
struct UpscalePlan: Equatable, Sendable {
    let scale: Float
    let width: Int
    let height: Int

    /// Use only factors reported for this source size on the current device.
    /// Both input and output planes must be suitable for 4:2:0 video.
    static func make(width: Int, height: Int, factors: [Float]) -> UpscalePlan? {
        let (maxWidth, maxHeight) = width >= height ? (3840, 2160) : (2160, 3840)
        guard width > 0, height > 0, width < maxWidth, height < maxHeight,
              width.isMultiple(of: 2), height.isMultiple(of: 2) else { return nil }

        func scaled(_ size: Int, by factor: Float, limit: Int) -> Int? {
            let pixels = Double(size) * Double(factor)
            let rounded = pixels.rounded()
            // Allow for Float scale factors such as 4/3, not fractional pixels.
            guard rounded > Double(size), rounded <= Double(limit),
                  abs(pixels - rounded) < 0.001, Int(rounded).isMultiple(of: 2) else { return nil }
            return Int(rounded)
        }

        var best: UpscalePlan?
        for factor in factors where factor.isFinite && factor > (best?.scale ?? 1) {
            guard let w = scaled(width, by: factor, limit: maxWidth),
                  let h = scaled(height, by: factor, limit: maxHeight) else { continue }
            best = UpscalePlan(scale: factor, width: w, height: h)
        }
        return best
    }
}
