// SPDX-License-Identifier: GPL-3.0-only
// A Mac tests the same encoders and compositor code on its own hardware.
// Apple TV performance must be measured with the in-app playback test.
import AVFoundation
import CoreVideo
import Darwin
import Foundation

@main @MainActor
struct ExportSmoke {
    struct Measurement: Sendable {
        let order: Int
        let movie: EnhancedMovie
        let finished: Double
    }

    nonisolated static func decode(_ movie: EnhancedMovie, thermal: EnhancementThermalGuard) async throws -> Int {
        let asset = AVURLAsset(url: movie.url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EnhancementFailure.invalid }
        let reader = try AVAssetReader(asset: asset)
        let decoded = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        decoded.alwaysCopiesSampleData = false
        guard reader.canAdd(decoded) else { throw EnhancementFailure.invalid }
        reader.add(decoded)
        guard reader.startReading() else { throw EnhancementFailure.invalid }
        var frames = 0
        while let next = decoded.copyNextSampleBuffer() {
            guard !thermal.blocked else { throw EnhancementFailure.tooHot }
            guard CMSampleBufferGetImageBuffer(next) != nil else { throw EnhancementFailure.invalid }
            frames += 1
        }
        guard reader.status == .completed, frames == (movie.mode == .smooth ? 288 : 144) else {
            throw EnhancementFailure.invalid
        }
        return frames
    }

    static func measure(_ input: URL, mode: EnhancementMode, count: Int, thermal: EnhancementThermalGuard) async throws {
        let start = ProcessInfo.processInfo.systemUptime
        let outputs = try await withThrowingTaskGroup(of: Measurement.self) { group in
            for order in 0..<count {
                group.addTask {
                    let movie = try await EnhancementExport.make(input, mode: mode, thermal: thermal)
                    return Measurement(order: order, movie: movie, finished: ProcessInfo.processInfo.systemUptime - start)
                }
            }
            var values = [Measurement]()
            for try await output in group { values.append(output) }
            return values
        }
        guard let one = outputs.first(where: { $0.order == 0 }), outputs.count == count,
              let speed = EnhancementSpeed(clip: one.movie.seconds, jobs: count,
                  elapsed: ProcessInfo.processInfo.systemUptime - start, first: one.finished, fps: one.movie.fps) else {
            throw EnhancementFailure.invalid
        }
        // Exclude the full decode check from the timed export.
        for output in outputs {
            guard !thermal.blocked else { throw EnhancementFailure.tooHot }
            _ = try await decode(output.movie, thermal: thermal)
        }
        print("PASS", input.lastPathComponent, one.movie.label, count, "job(s)",
              String(format: "%.2fx, first %.2fs, batch %.2fs", speed.factor, speed.first, speed.elapsed))
    }

    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count >= 4, let mode = EnhancementMode(rawValue: args[1]), mode != .original,
              let jobs = Int(args[2]), (1...2).contains(jobs) else { exit(64) }
        let thermal = EnhancementThermalGuard(.benchmark)
        let initial = thermal.sample()
        print("Mac 开始热状态", initial.initial.name)
        if let reason = initial.stopMessage { print(reason); exit(2) }
        let observer = Task { @MainActor in
            var last = initial.current
            while !Task.isCancelled {
                let value = thermal.sample()
                if value.current != last {
                    print("Mac 热状态变化", value.history)
                    last = value.current
                }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { break }
            }
        }
        defer { observer.cancel() }
        var failures = 0
        for path in args.dropFirst(3) {
            let input = URL(fileURLWithPath: path)
            if let reason = thermal.sample().stopMessage { print(reason); exit(2) }
            let cancelled = Task { @MainActor in try await EnhancementExport.make(input, mode: mode, thermal: thermal) }
            cancelled.cancel()
            do { _ = try await cancelled.value; fatalError("Cancelled job produced a movie") }
            catch is CancellationError {}
            do { try await measure(input, mode: mode, count: jobs, thermal: thermal) }
            catch EnhancementFailure.tooHot {
                print(thermal.sample().stopMessage ?? "已停止测速")
                exit(2)
            }
            catch EnhancementFailure.unsupported { print("SKIP", input.lastPathComponent, "unsupported"); failures += 1 }
            catch { print("FAIL", input.lastPathComponent, error.localizedDescription); exit(1) }
        }
        let report = thermal.sample()
        print("Mac 结束热状态", report.current.name, "峰值", report.highest.name, "变化", report.history)
        if let reason = report.stopMessage { print(reason); exit(2) }
        if failures > 0 { exit(2) }
    }
}
