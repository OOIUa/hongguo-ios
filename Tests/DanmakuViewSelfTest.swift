// SPDX-License-Identifier: GPL-3.0-only
import UIKit

@main @MainActor
struct DanmakuViewSelfTest {
    static func main() async {
        let signer = ProtocolSigner(resourceDirectory: URL(fileURLWithPath: CommandLine.arguments[1]))
        let repository = DanmakuRepository(signer: signer, transport: { _ in
            Data(#"{"code":0,"data":{"data_list":[{"comment":{"comment_id":"1","common":{"content":{"text":"上一集"}},"expand":{"offset_time":25000}}}]}}"#.utf8)
        })
        let first = DanmakuLoader(repository: repository, seriesID: "123", vid: "101", durationMs: 30_000)
        let next = DanmakuLoader(repository: repository, seriesID: "123", vid: "102", durationMs: 30_000)
        await first.loadUpTo(29_000)
        precondition(first.bufferedCount == 1)

        let pack = DanmakuEmojiPack(fetcher: { _ in throw URLError(.notConnectedToInternet) })
        let view = DanmakuView(emojiPack: pack)
        defer { view.unbind() }
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 120)
        view.bind(loader: first, positionMs: { 29_000 }, needMore: { _ in })
        // Toggling grouping rebuilds a paused frame synchronously.
        view.configure(settings: DanmakuSettings(mergeDuplicates: false), bandHeight: 100)
        view.layoutIfNeeded()
        precondition(hasVisiblePixels(view), "Expected a comment at the end of episode 1")

        view.bind(loader: next, positionMs: { 0 }, needMore: { _ in })
        precondition(!view.isHidden && !hasVisiblePixels(view), "Episode 2 retained the previous frame before its first comment")
        print("PASS danmaku clears immediately when switching to an empty episode")
    }

    // Preserve the actual layer cache. Calling draw(_:) directly would mask missing invalidations.
    static func hasVisiblePixels(_ view: DanmakuView) -> Bool {
        view.layer.displayIfNeeded()
        let width = Int(view.bounds.width), height = Int(view.bounds.height)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.clear(view.bounds)
        view.layer.render(in: context)
        return UnsafeRawBufferPointer(start: context.data, count: context.bytesPerRow * height).contains { $0 != 0 }
    }
}
