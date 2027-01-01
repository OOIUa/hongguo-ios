// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UIKit

enum Palette {
    static let ink = Color(red: 0.043, green: 0.039, blue: 0.058)
    static let orange = Color(red: 1, green: 0.383, blue: 0.19)
    static let peach = Color(red: 1, green: 0.68, blue: 0.49)
    static let secondary = Color(red: 0.86, green: 0.87, blue: 0.90)
    static let panel = Color(red: 0.115, green: 0.115, blue: 0.145)
    static let controlSurface = Color(red: 0.19, green: 0.19, blue: 0.23)
    static let destructiveSurface = Color(red: 0.48, green: 0.12, blue: 0.17)
    static let inactiveSurface = Color(red: 0.12, green: 0.12, blue: 0.14)
    static let inactiveText = Color(red: 0.72, green: 0.73, blue: 0.78)
}

struct CoverArt: View {
    let card: Drama
    @Environment(\.allowCoverLookup) private var allowLookup
    @State private var loaded: (key: String, image: UIImage)?
    private var key: String { card.id + "|" + card.coverURL + (allowLookup ? "|lookup" : "") }

    var body: some View {
        GeometryReader { bounds in
            ZStack {
                LinearGradient(colors: [Color(red: 0.33, green: 0.13, blue: 0.14), Palette.ink],
                               startPoint: .topTrailing, endPoint: .bottomLeading)
                if card.id == TestReel.id {
                    Image(systemName: "film.stack").font(.system(size: 66)).foregroundStyle(Palette.peach)
                } else if let loaded, loaded.key == key {
                    Image(uiImage: loaded.image).resizable().scaledToFill()
                } else {
                    Text(card.title)
                        .font(.system(size: max(20, min(bounds.size.width / 8, 46)), weight: .bold))
                        .foregroundStyle(.white).lineLimit(4).multilineTextAlignment(.center)
                        .padding(18).frame(width: bounds.size.width)
                }
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
            .clipped()
        }
        .task(id: key) {
            guard card.id != TestReel.id, loaded?.key != key else { return }
            loaded = nil
            do {
                let image = try await TVCoverLoader.shared.image(for: card, allowLookup: allowLookup)
                try Task.checkCancellation()
                loaded = (key, image)
            } catch {
                if !Task.isCancelled { TVDiagnostics.log("cover", "final=\(TVDiagnostics.code(error))") }
            }
        }
        .accessibilityHidden(true)
    }
}

struct Backdrop: View {
    var drama: Drama? = nil

    var body: some View {
        ZStack {
            Palette.ink
            if let drama {
                CoverArt(card: drama)
                    .blur(radius: 80, opaque: true)
                    .opacity(0.26)
                    .id(drama.id)
                    .transition(.opacity)
            }
            LinearGradient(colors: [Palette.ink.opacity(0.97), Palette.ink.opacity(0.50), .clear],
                           startPoint: .leading, endPoint: .trailing)
            LinearGradient(colors: [Palette.ink.opacity(0.5), .clear, Palette.ink.opacity(0.99)],
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

struct Wordmark: View {
    // Brand.png is a standalone Copy Bundle Resources item, outside the app-icon catalog.
    private static let logo = Bundle.main.url(forResource: "Brand", withExtension: "png")
        .flatMap { UIImage(contentsOfFile: $0.path) }

    var body: some View {
        HStack(spacing: 14) {
            if let logo = Self.logo {
                Image(uiImage: logo).resizable().frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            Text("有个果").font(.system(size: 32, weight: .heavy))
        }
        .accessibilityElement(children: .combine)
    }
}

struct MetaLine: View {
    let drama: Drama
    var heat: String = ""
    var open: Int? = nil

    var body: some View {
        HStack(spacing: 26) {
            if let score = drama.score {
                Label(String(format: "%.1f", score), systemImage: "star.fill").foregroundStyle(Palette.peach)
            }
            if drama.episodeCount > 0 { Text("共 \(drama.episodeCount) 集") }
            if let open, open >= 0 && open < drama.episodeCount {
                Text(open == 0 ? "暂无分集" : "目录已收录 \(open) 集")
            }
            if !heat.isEmpty { Text(heat) }
        }
        .foregroundStyle(Palette.secondary)
        .font(.system(size: 25, weight: .medium)).lineLimit(1)
        .minimumScaleFactor(0.78)
    }
}

struct Poster: View {
    let drama: Drama
    var rank = 0
    var badge: String? = nil
    var width: CGFloat = 238
    var onFocus: (() -> Void)? = nil
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            NavigationLink(value: drama) {
                ZStack(alignment: .bottomLeading) {
                    CoverArt(card: drama)
                    LinearGradient(colors: [.clear, .black.opacity(0.86), .black.opacity(0.94)],
                                   startPoint: .center, endPoint: .bottom)
                    HStack(alignment: .bottom, spacing: 8) {
                        if rank > 0 {
                            Text(String(format: "%02d", rank)).italic()
                                .font(.system(size: 51, weight: .black, design: .rounded))
                        }
                        Spacer(minLength: 0)
                        if let badge {
                            Text(badge).font(.system(size: 21, weight: .semibold))
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(.black.opacity(0.55), in: Capsule())
                        } else if let rating = drama.score {
                            Text(String(format: "%.1f", rating)).foregroundStyle(Palette.peach)
                                .font(.system(size: 26, weight: .bold, design: .rounded))
                        }
                    }
                    .foregroundStyle(.white).padding(15)
                }
                .frame(width: width, height: width * 1.35)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.card)
            .focused($focused)
            .onChange(of: focused) { _, active in if active { onFocus?() } }
            .accessibilityLabel(drama.title)
            Text(drama.title).font(.system(size: 26, weight: .medium)).foregroundStyle(.white).lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
    }
}

struct CardGrid: View {
    let cards: [Drama]
    var history: [LibraryEntry] = []
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 247), spacing: 18)], spacing: 40) {
            ForEach(cards) { drama in
                Poster(drama: drama, badge: badge(for: drama))
            }
        }.padding(.vertical, 26)
    }
    private func badge(for card: Drama) -> String? {
        guard let row = history.first(where: { $0.id == card.id }) else { return nil }
        return "第 \(row.episodeIndex) 集 · " + (row.completed ? "看完" : Browse.clock(row.position))
    }
}

struct MessagePanel: View {
    let title: String
    let message: String
    var retry: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 25) {
            Image(systemName: "film.stack").font(.system(size: 55)).foregroundStyle(Palette.peach)
            Text(title).font(.title2.bold())
            Text(message).font(.system(size: 28)).foregroundStyle(Palette.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 990)
            if let retry {
                Button("重试", action: retry)
                    .buttonStyle(TVButtonStyle()).padding(.top, 20)
            }
        }
        .frame(maxWidth: .infinity).padding(.vertical, 70)
    }
}
