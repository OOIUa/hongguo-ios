// SPDX-License-Identifier: GPL-3.0-only
// Offline tap integration. Decode a generated tone without starting an audio device.
import AVFoundation
import Foundation

@main struct PlaybackAudioMixSelfTest {
    private static let rate = 48_000

    private static func writeFixture(_ url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2)!
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        if url.pathExtension == "m4a" {
            settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
                        AVEncoderBitRateKey: 128_000]
        }
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(2 * rate))!
        buffer.frameLength = buffer.frameCapacity
        let data = buffer.floatChannelData!
        for i in 0..<(2 * rate) {
            let tone = 0.1 * sin(2 * Double.pi * 440 * Double(i) / Double(rate))
            data[0][i] = i < rate / 4 ? 0 : Float(tone)
            data[1][i] = -0.5 * data[0][i]
        }
        // A brief transient after the processor has reached its steady gain.
        data[0][rate] = -1
        data[1][rate] = 0.5
        try file.write(from: buffer)
    }

    private static func decode(_ asset: AVAsset, tracks: [AVAssetTrack], mix: AVAudioMix?) throws -> [Float] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
        ])
        output.audioMix = mix
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        var samples = [Float]()
        while let sample = output.copyNextSampleBuffer() {
            let block = sample.dataBuffer!
            var chunk = [Float](repeating: 0, count: sample.numSamples * 2)
            let status = chunk.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
            }
            precondition(status == noErr)
            samples.append(contentsOf: chunk)
        }
        guard reader.status == .completed else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        return samples
    }

    @MainActor private static func check(_ url: URL) async throws {
        try writeFixture(url)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        precondition(tracks.count == 1)
        let original = try decode(asset, tracks: tracks, mix: nil)
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        let position = item.currentTime()
        await PlaybackAudioMix.install(on: item)
        guard let tap = item.audioMix?.inputParameters.first?.audioTapProcessor else {
            fatalError("No audio tap installed")
        }
        await PlaybackAudioMix.install(on: item)
        precondition(item.audioMix?.inputParameters.first?.audioTapProcessor === tap, "Reinstalled a live tap")
        precondition(item.status != .failed && item.currentTime() == position && item.audioTimePitchAlgorithm == .spectral)
        let processed = try decode(asset, tracks: tracks, mix: item.audioMix)
        precondition(original.count >= 4 * rate && processed.count == original.count)
        // Use the lossless fixture for sample-exact checks. AAC can smear isolated peaks.
        if url.pathExtension == "caf" {
            precondition(processed.prefix(rate / 2).allSatisfy { $0 == 0 }, "Silence changed")
            let peak = 2 * rate
            precondition(original[peak] < -0.99 && (-0.98 ... -0.94).contains(processed[peak]), "Peak not limited")
            precondition(abs(processed[peak] + 2 * processed[peak + 1]) < 0.001, "Unlinked stereo limiter")
        }
        func energy(_ samples: [Float]) -> Double {
            samples[(3 * rate)..<(4 * rate)].reduce(0.0) { $0 + Double($1) * Double($1) }
        }
        let boost = 10 * log10(energy(processed) / energy(original))
        precondition((4.0 ... 4.7).contains(boost), "Unexpected gain \(boost) dB")
        print(String(format: "PASS AVFoundation tap on %@, %.2f dB gain, unchanged duration", url.lastPathComponent, boost))
    }

    @MainActor static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        try await check(directory.appendingPathComponent("tone.caf"))
        try await check(directory.appendingPathComponent("tone.m4a"))

        let empty = AVPlayerItem(asset: AVMutableComposition())
        await PlaybackAudioMix.install(on: empty)
        precondition(empty.audioMix == nil, "No audio track should be a no-op")
        print("PASS bypass when the asset has no audio track")
    }
}
