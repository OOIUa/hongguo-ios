// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Per-stream PCM gain and linked peak limiter, matching Android's PlaybackLoudnessProcessor.
/// The render callback owns the state. Buffer boundaries never reset the envelope.
struct PlaybackLoudness {
    private let blockSize: Int
    private let smoothing: Double
    private let recovery: Double
    private var framesInBlock = 0
    private var energy = 0.0
    private var meanSquare = 0.0
    private var target = 1.0
    private var gain = 1.0
    private var peakGain = 1.0

    init(sampleRate: Double) {
        guard sampleRate >= 1, sampleRate < Double(Int.max) else {
            blockSize = 0
            smoothing = 0
            recovery = 0
            return
        }
        blockSize = max(1, Int(sampleRate / 100))
        smoothing = 1 - exp(-1 / (sampleRate * 0.080))
        recovery = 1 - exp(-1 / (sampleRate * 0.005))
    }

    mutating func reset() {
        framesInBlock = 0
        energy = 0
        meanSquare = 0
        target = 1
        gain = 1
        peakGain = 1
    }

    /// For planar stereo, pass the second channel in `right`. Otherwise PCM is interleaved.
    mutating func process(_ samples: UnsafeMutablePointer<Float>, frames: Int, channels: Int,
                          right: UnsafeMutablePointer<Float>? = nil) {
        processPCM(samples, frames: frames, channels: channels, right: right,
                   read: { $0.isFinite ? Double($0) : 0 }, write: { Float($0) })
    }

    mutating func process(_ samples: UnsafeMutablePointer<Int16>, frames: Int, channels: Int,
                          right: UnsafeMutablePointer<Int16>? = nil) {
        // Match Kotlin roundToInt, including ties toward positive infinity.
        processPCM(samples, frames: frames, channels: channels, right: right,
                   read: { Double($0) / 32_768 }, write: { Int16(floor($0 * 32_768 + 0.5)) })
    }

    @inline(__always)
    private mutating func processPCM<Sample>(_ samples: UnsafeMutablePointer<Sample>, frames: Int,
                                             channels: Int, right: UnsafeMutablePointer<Sample>?,
                                             read: (Sample) -> Double, write: (Double) -> Sample) {
        guard blockSize > 0, frames > 0, channels == 2 || (channels == 1 && right == nil) else { return }
        let stride = right == nil ? channels : 1
        let other = right ?? samples.advanced(by: channels - 1)
        let ceiling = 31_650.0 / 32_768.0
        for frame in 0..<frames {
            let index = frame * stride
            let left = read(samples[index])
            let right = channels == 2 ? read(other[index]) : left
            energy += (left * left + right * right) * 0.5
            framesInBlock += 1
            if framesInBlock == blockSize { updateTarget() }
            gain += (target - gain) * smoothing

            // Attack on the current frame and recover gradually. Both channels share one gain.
            peakGain += (gain - peakGain) * recovery
            let peak = max(abs(left), abs(right))
            if peak * peakGain > ceiling { peakGain = ceiling / peak }
            samples[index] = write(left * peakGain)
            if channels == 2 { other[index] = write(right * peakGain) }
        }
    }

    private mutating func updateTarget() {
        // 10 ms windows with about 250 ms of history. Ease off at the noise floor and
        // on dense soundtracks. Maximum lift before limiting is 1.65x (+4.35 dB).
        meanSquare += (energy / Double(blockSize) - meanSquare) * 0.04
        let rms = sqrt(meanSquare)
        let active = min(1, max(0, (rms - 0.002) / 0.008))
        let headroom = min(1, max(0, (0.36 - rms) / 0.14))
        target = 1 + (1.65 - 1) * active * headroom
        framesInBlock = 0
        energy = 0
    }
}
