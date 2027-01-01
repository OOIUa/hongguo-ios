// SPDX-License-Identifier: GPL-3.0-only
// macOS 26+ only. Observe rendered buffers, not just composition metadata.
import AVFoundation
import CoreVideo
import Darwin
import Foundation
import VideoToolbox

@main @MainActor
struct UpscaleSmoke {
    static func fail(_ reason: String) -> Never {
        print("FAIL ", reason)
        exit(1)
    }

    static func test(_ path: String) async throws -> Bool {
        let url = URL(fileURLWithPath: path)
        let item = AVPlayerItem(url: url)
        let cancelled = Task { @MainActor in await PlaybackUpscaler.install(on: item, mode: .ai) }
        cancelled.cancel()
        guard await cancelled.value == false, item.videoComposition == nil else {
            fail("Cancelled setup changed the item")
        }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(output)
        let player = AVQueuePlayer(items: [item])
        player.actionAtItemEnd = .pause
        player.isMuted = true
        defer { player.pause(); item.remove(output) }
        player.play()

        func nextFrame() async throws -> CGSize? {
            try await Task.sleep(nanoseconds: 20_000_000)
            guard item.status != .failed, player.status != .failed,
                  player.currentItem === item else { fail("Player or item failed") }
            let time = player.currentTime()
            guard time.isNumeric, output.hasNewPixelBuffer(forItemTime: time),
                  let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else {
                return nil
            }
            return CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        }
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        var initial: CGSize?
        let start = now()
        while now() - start < 6 && initial == nil { initial = try await nextFrame() }
        guard let original = initial else { fail("No native frame before setup") }
        // Exercise the TV thermal policy without heating the test machine.
        let hot = EnhancementThermalGuard(.tvPlayback, read: { .critical })
        let blocked = await PlaybackUpscaler.install(on: item, mode: .ai, thermal: hot)
        guard !blocked, item.videoComposition == nil, player.currentItem === item,
              PlaybackUpscaler.failureReason(on: item) == "系统热保护" else {
            fail("Critical pressure should keep the original item")
        }
        let installed = await PlaybackUpscaler.install(on: item, mode: .ai)
        let begin = player.currentTime().seconds
        let target = item.videoComposition?.renderSize ?? original
        let mode = PlaybackUpscaler.installedMode(on: item)
        let enhanced = target.width > original.width && target.height > original.height
        guard (mode == .ai) == enhanced, installed == (mode != nil),
              original.width * target.height == original.height * target.width else {
            fail("Unexpected dimensions or aspect ratio")
        }
        let deadline = now() + 6
        var count = 0
        var reverted = false
        while now() < deadline {
            guard let size = try await nextFrame() else { continue }
            if installed && !reverted && item.videoComposition == nil {
                reverted = true
                count = 0
            }
            let expectEnhanced = installed && !reverted
            guard size == (reverted ? original : target),
                  PlaybackUpscaler.isActive(on: item) == expectEnhanced else { continue }
            count += 1
            if count >= 8 && player.currentTime().seconds > begin + 1 {
                let label = PlaybackUpscaler.activeLabel(on: item) ?? "Native fallback"
                print("PASS ", label, url.lastPathComponent, original, "->", size)
                // A successful same-size CI filter is not proof of neural upscaling.
                return expectEnhanced && enhanced && PlaybackUpscaler.installedMode(on: item) == .ai
            }
        }
        fail("No sustained output at the expected dimensions")
    }

    static func main() async throws {
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            print("FAIL  Playback check timed out")
            exit(1)
        }
        var enhanced = false
        for path in CommandLine.arguments.dropFirst() {
            if try await test(path) { enhanced = true }
        }
        guard enhanced else {
            print("INCONCLUSIVE  No ML upscaling confirmed on this hardware and these sample sizes")
            exit(2)
        }
    }
}
