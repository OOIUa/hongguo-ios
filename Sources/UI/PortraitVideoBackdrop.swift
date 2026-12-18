// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AVFoundation
import CoreImage

/// Only the two empty bands of a width-fitted portrait picture receive the backdrop.
struct PortraitVideoBackdrop: View {
    let player: AVPlayer
    let item: AVPlayerItem
    let videoSize: CGSize
    let pausedAt: Double?
    @State private var picture: CGImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let page = geometry.size
            let band = PortraitPicture.bandHeight(video: videoSize, page: page)
            if band > 0 {
                ZStack {
                    if let picture {
                        Image(decorative: picture, scale: 1)
                            .resizable()
                            .frame(width: page.width, height: page.height)
                            .overlay(Color.black.opacity(0.55))
                            .mask {
                                VStack(spacing: 0) {
                                    Rectangle().frame(height: band)
                                    Spacer(minLength: 0)
                                    Rectangle().frame(height: band)
                                }
                            }
                            .id(ObjectIdentifier(picture))
                            .transition(.opacity)
                    }
                }
                .frame(width: page.width, height: page.height)
                .task(id: pausedAt) { await sample() }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    @MainActor private func sample() async {
        if pausedAt != nil { try? await Task.sleep(for: .milliseconds(120)) }
        guard !Task.isCancelled, player.currentItem === item else { return }
        let output = AVPlayerItemVideoOutput(outputSettings: nil)
        item.add(output)
        defer { item.remove(output) }
        var attempts = 0
        while !Task.isCancelled, player.currentItem === item {
            guard let image = RecentFeedFrames.decodedImage(of: item, output: output, at: item.currentTime()),
                  let rendered = await BackdropRenderer.shared.render(image) else {
                attempts += 1
                if attempts >= 4 { return }
                try? await Task.sleep(for: .milliseconds(160))
                continue
            }
            guard !Task.isCancelled, player.currentItem === item else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) { picture = rendered }
            if pausedAt != nil { return }
            attempts = 0
            try? await Task.sleep(for: .milliseconds(900))
        }
    }
}

/// Downsample before blurring and never put these transient frames into the feed's disk cache.
private actor BackdropRenderer {
    static let shared = BackdropRenderer()
    private let context = CIContext(options: [.cacheIntermediates: false])

    func render(_ source: CIImage) -> CGImage? {
        let size = source.extent.size
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let scale = min(1, 48 / max(size.width, size.height))
        let small = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let blurred = small.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 3.8])
        return context.createCGImage(blurred, from: small.extent.integral)
    }
}
