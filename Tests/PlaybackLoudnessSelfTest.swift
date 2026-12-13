// SPDX-License-Identifier: GPL-3.0-only
import Foundation

@main
struct PlaybackLoudnessSelfTest {
    static func main() {
        checkAndroidReference()
        checkLevels()
        checkLayouts()
        checkResetAndBypass()
        print("PASS playback loudness, Android parity, PCM layouts, limiting, continuity and reset")
    }

    private static func checkAndroidReference() {
        // Captured from the Android processor fed this same PCM16 signal in one buffer.
        var samples = [Int16](repeating: 4_000, count: 48_000)
        samples[24_000] = .min
        var processor = PlaybackLoudness(sampleRate: 48_000)
        samples.withUnsafeMutableBufferPointer { buffer in
            for start in stride(from: 0, to: buffer.count, by: 337) {
                processor.process(buffer.baseAddress! + start, frames: min(337, buffer.count - start), channels: 1)
            }
        }
        let indices = [0, 478, 479, 500, 1_000, 4_000, 16_000, 23_999, 24_000, 24_001, 24_010, 24_100, 24_500, 25_000, 47_999]
        let reference: [Int16] = [4_000, 4_000, 4_000, 4_001, 4_199, 5_492, 6_551, 6_594, -31_650, 3_875, 3_975, 4_794, 6_255, 6_553, 6_600]
        precondition(indices.map { samples[$0] } == reference)
    }

    private static func checkLevels() {
        for rate in [16_000, 44_100, 48_000] {
            var processor = PlaybackLoudness(sampleRate: Double(rate))
            func tone(_ amplitude: Double) -> [Float] {
                (0..<(2 * rate)).map { Float(amplitude * sin(2 * .pi * 440 * Double($0) / Double(rate))) }
            }
            func power(_ samples: [Float]) -> Double {
                samples.suffix(rate).reduce(0.0) { $0 + Double($1) * Double($1) }
            }
            var noise = tone(0.001)
            let original = noise
            processor.process(&noise, frames: 2 * rate, channels: 1)
            precondition(noise == original)
            var quiet = tone(0.08)
            let before = power(quiet)
            processor.process(&quiet, frames: 2 * rate, channels: 1)
            precondition(abs(sqrt(power(quiet) / before) - 1.65) < 0.001)
            var silence = [Float](repeating: 0, count: 4_096)
            processor.process(&silence, frames: 4_096, channels: 1)
            precondition(silence.allSatisfy { $0 == 0 })
            var dense = tone(0.8)
            let loud = power(dense)
            processor.process(&dense, frames: 2 * rate, channels: 1)
            precondition(abs(sqrt(power(dense) / loud) - 1) < 0.001)
            precondition(dense.allSatisfy { abs($0) <= 31_650.0 / 32_768.0 })
        }
    }

    private static func checkLayouts() {
        let count = 44_100
        var left = [Int16](repeating: 4_000, count: count)
        var right = [Int16](repeating: -2_000, count: count)
        left[22_000] = .min
        right[22_000] = 16_384
        left[22_001] = 16_383
        right[22_001] = .max
        var stereo = zip(left, right).flatMap { [$0, $1] }
        var floats = stereo.map { Float($0) / 32_768 }
        var l = left.map { Float($0) / 32_768 }, r = right.map { Float($0) / 32_768 }
        var processor = PlaybackLoudness(sampleRate: 44_100)
        processor.process(&stereo, frames: count, channels: 2)
        processor.reset()
        processor.process(&left, frames: count, channels: 2, right: &right)
        precondition(abs(Int(left[22_000]) + 2 * Int(right[22_000])) <= 1)
        precondition(abs(Int(right[22_001]) - 2 * Int(left[22_001])) <= 2)
        precondition(left[22_000] == -31_650 && right[22_001] == 31_650)
        processor.reset()
        processor.process(&floats, frames: count, channels: 2)
        processor.reset()
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                for start in stride(from: 0, to: count, by: 379) {
                    processor.process(lp.baseAddress! + start, frames: min(379, count - start),
                                      channels: 2, right: rp.baseAddress! + start)
                }
            }
        }
        for i in 0..<count {
            precondition(stereo[2 * i] == left[i] && stereo[2 * i + 1] == right[i])
            precondition(floats[2 * i] == l[i] && floats[2 * i + 1] == r[i])
            precondition(abs(l[i] * 32_768 - Float(left[i])) <= 0.51)
            precondition(abs(r[i] * 32_768 - Float(right[i])) <= 0.51)
        }
    }

    private static func checkResetAndBypass() {
        var p = PlaybackLoudness(sampleRate: 48_000)
        var impulse: [Float] = [.infinity, .nan, 2, -1]
        p.process(&impulse, frames: 2, channels: 2)
        precondition(impulse == [0, 0, 31_650.0 / 32_768, -15_825.0 / 32_768])
        p.reset()
        var start: [Float] = [0.2, -0.1]
        p.process(&start, frames: 1, channels: 2)
        precondition(start == [0.2, -0.1])
        var unsupported = [Float](repeating: 1, count: 6)
        p.process(&unsupported, frames: 1, channels: 6)
        p.process(&unsupported, frames: 0, channels: 1)
        for invalid in [0.0, -.infinity, .nan, .infinity] {
            var bypass = PlaybackLoudness(sampleRate: invalid)
            bypass.process(&unsupported, frames: 3, channels: 2)
        }
        precondition(unsupported.allSatisfy { $0 == 1 })
    }
}
