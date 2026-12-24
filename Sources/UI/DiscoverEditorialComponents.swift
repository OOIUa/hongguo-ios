// SPDX-License-Identifier: GPL-3.0-only
// Ported from hongguo-android 0.9.2, DiscoverEditorialComponents.kt & TabMotion.kt —
// unified Scheme-A cinema editorial primitives shared by Discover, Search, Rank, and New Drama Calendar.
import SwiftUI

/// Warm cinema hero gradient tokens tuned for light and dark appearance modes.
enum EditorialPalette {
    static func heroSelection(_ theme: ThemeColors) -> Color {
        theme.dark ? theme.accent.opacity(0.16) : .white
    }

    static func heroSelectionInk(_ theme: ThemeColors) -> Color {
        theme.dark ? theme.accent : Color(hex: 0xA8321B)
    }

    static func heroControl(_ theme: ThemeColors) -> Color {
        Color.white.opacity(theme.dark ? 0.08 : 0.16)
    }

    static func cardBorder(dark: Bool) -> Color {
        dark ? Color.white.opacity(0.09) : Color.black.opacity(0.07)
    }

    static func accentBorder(_ theme: ThemeColors) -> Color {
        theme.accent.opacity(theme.dark ? 0.42 : 0.34)
    }

    static func rankMedalColor(_ rank: Int, dark: Bool) -> Color {
        switch rank {
        case 1: return dark ? Color(hex: 0xF0A838) : Color(hex: 0xC78316)
        case 2: return dark ? Color(hex: 0xB0B6C0) : Color(hex: 0x78808C)
        case 3: return dark ? Color(hex: 0xD48B56) : Color(hex: 0xB56432)
        default: return dark ? Color.white.opacity(0.55) : Color(hex: 0x786E67)
        }
    }
}

/// Spring sliding-pill segmented tab bar (mirrors Android TabMotion.kt `slidingPill`).
struct EditorialSlidingPillBar<Item: Hashable>: View {
    let items: [Item]
    @Binding var selection: Item
    let title: (Item) -> String
    var style: PillStyle = .surface
    var equalWidth: Bool = false

    enum PillStyle {
        case surface
        case hero
    }

    @EnvironmentObject private var model: AppModel
    @Namespace private var namespace

    var body: some View {
        let theme = model.appearance
        let trackFill: Color = {
            switch style {
            case .surface: return model.appearance.soft
            case .hero: return Color.black.opacity(0.22)
            }
        }()
        let pillFill: Color = {
            switch style {
            case .surface: return model.appearance.surface
            case .hero: return EditorialPalette.heroSelection(theme)
            }
        }()
        let activeInk: Color = {
            switch style {
            case .surface: return model.appearance.accent
            case .hero: return EditorialPalette.heroSelectionInk(theme)
            }
        }()
        let inactiveInk: Color = {
            switch style {
            case .surface: return model.appearance.muted
            case .hero: return theme.dark ? theme.ink.opacity(0.80) : .white.opacity(0.90)
            }
        }()

        HStack(spacing: 2) {
            ForEach(items, id: \.self) { item in
                let active = item == selection
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                        selection = item
                    }
                } label: {
                    Text(title(item))
                        .font(.system(size: 13.5, weight: active ? .bold : .medium))
                        .foregroundStyle(active ? activeInk : inactiveInk)
                        .lineLimit(1)
                        .frame(maxWidth: equalWidth ? .infinity : nil)
                        .padding(.horizontal, equalWidth ? 8 : 13)
                        .frame(minHeight: 34)
                        .background {
                            if active {
                                Capsule()
                                    .fill(pillFill)
                                    .overlay {
                                        if style == .hero && theme.dark {
                                            Capsule().strokeBorder(EditorialPalette.accentBorder(theme))
                                        }
                                    }
                                    .shadow(color: .black.opacity(style == .surface ? (model.appearance.dark ? 0.22 : 0.08) : 0.14), radius: 4, y: 1)
                                    .matchedGeometryEffect(id: "editorialSlidingPill", in: namespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(3)
        .background(trackFill, in: Capsule())
        .overlay(
            Capsule().stroke(
                style == .surface ? EditorialPalette.cardBorder(dark: model.appearance.dark) : Color.white.opacity(0.14),
                lineWidth: 0.8
            )
        )
    }
}

/// Visual quick-entry card used on the Discover page for 上新日历 & 热门榜单.
struct DiscoverQuickEntryCard: View {
    let symbol: String
    let title: String
    let subtitle: String
    let tint: Color
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 36, height: 36)
                .background(tint.opacity(model.appearance.dark ? 0.20 : 0.13), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(model.appearance.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(model.appearance.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(model.appearance.muted.opacity(0.75))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(
            LinearGradient(
                colors: [
                    tint.opacity(model.appearance.dark ? 0.12 : 0.07),
                    model.appearance.surface,
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(EditorialPalette.cardBorder(dark: model.appearance.dark), lineWidth: 1)
        )
    }
}

/// Compact rounded capsule chip used for inline Discover tags and actor sub-boards.
struct EditorialTagChip: View {
    let title: String
    let selected: Bool
    var leadingSymbol: String? = nil
    var badgeCount: Int = 0
    let action: () -> Void
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let leadingSymbol {
                    Image(systemName: leadingSymbol)
                        .font(.system(size: 12, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(model.appearance.accent, in: Capsule())
                }
            }
            .foregroundStyle(selected ? model.appearance.accent : model.appearance.muted)
            .padding(.horizontal, 13)
            .frame(minHeight: 34)
            .background(selected ? model.appearance.accent.opacity(model.appearance.dark ? 0.18 : 0.11) : model.appearance.surface, in: Capsule())
            .overlay(
                Capsule().stroke(
                    selected ? EditorialPalette.accentBorder(model.appearance) : EditorialPalette.cardBorder(dark: model.appearance.dark),
                    lineWidth: 1
                )
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Editorial 7:10 poster tile with soft bottom scrim, optional badge, episode caption, and crisp 2-line title.
struct EditorialPosterTile: View {
    let drama: Drama
    var badge: String? = nil
    var badgeColor: Color? = nil
    var caption: String? = nil
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let bottomText = caption ?? (drama.episodeCount > 0 ? "全 \(drama.episodeCount) 集" : nil)
        VStack(alignment: .leading, spacing: 7) {
            PosterView(drama: drama)
                .overlay(alignment: .bottom) {
                    if bottomText != nil {
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.72)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 13))
                        .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 10, weight: .black))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(badgeColor ?? model.appearance.accent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let bottomText, !bottomText.isEmpty {
                        Text(bottomText)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.bottom, 6)
                    }
                }

            Text(drama.title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(model.appearance.ink)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct EditorialHeroBackground: View {
    let theme: ThemeColors
    var glowRadius: CGFloat = 220

    var body: some View {
        let colors = theme.dark ? [theme.soft, theme.background] : [Color(hex: 0xB8321A), Color(hex: 0xE25B33)]
        let glow = theme.dark ? theme.accent.opacity(0.10) : Color(hex: 0xFFB078).opacity(0.32)
        ZStack {
            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [glow, .clear], center: .topTrailing, startRadius: 8, endRadius: glowRadius)
        }
        .ignoresSafeArea(edges: .top)
    }
}

struct EditorialHeroIcon: View {
    let symbol: String
    let size: CGFloat
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let theme = model.appearance
        Image(systemName: symbol)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(theme.dark ? theme.ink : .white)
            .frame(width: 36, height: 36)
            .background(EditorialPalette.heroControl(theme), in: Circle())
    }
}

/// Shared navigation and tab header for Rank and New Drama Calendar.
struct EditorialHeroHeader<Center: View, Trailing: View, Bottom: View>: View {
    let onBack: () -> Void
    private let center: () -> Center
    private let trailing: () -> Trailing
    private let bottom: () -> Bottom
    @EnvironmentObject private var model: AppModel

    init(
        onBack: @escaping () -> Void,
        @ViewBuilder center: @escaping () -> Center,
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder bottom: @escaping () -> Bottom
    ) {
        self.onBack = onBack
        self.center = center
        self.trailing = trailing
        self.bottom = bottom
    }

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                HStack {
                    Button(action: onBack) {
                        EditorialHeroIcon(symbol: "chevron.left", size: 16)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回")

                    Spacer()

                    trailing()
                }

                center()
                    .padding(.horizontal, 46)
            }
            .padding(.horizontal, 16)

            bottom()
        }
        .padding(.top, 8)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .background { EditorialHeroBackground(theme: model.appearance) }
    }
}

extension EditorialHeroHeader where Trailing == EmptyView {
    init(
        onBack: @escaping () -> Void,
        @ViewBuilder center: @escaping () -> Center,
        @ViewBuilder bottom: @escaping () -> Bottom
    ) {
        self.init(onBack: onBack, center: center, trailing: { EmptyView() }, bottom: bottom)
    }
}

/// Horizontal poster strip with big italic rank numerals (1/2/3 metallic colors), shared by Home Cards & Search Trending.
struct EditorialRankPosterStrip: View {
    let dramas: [Drama]
    var cardWidth: CGFloat = 102
    var showEpisodeBadge: Bool = true
    var identifierPrefix: String = "rank.strip"
    var homeViewport: CGRect?
    var onVisibility: ((String, CGPoint?) -> Void)?
    @EnvironmentObject private var model: AppModel

    private func numeralColor(at index: Int) -> Color {
        switch index {
        case 0: return Color(hex: 0xFF8B74)
        case 1: return Color(hex: 0xFBBF24)
        case 2: return Color(hex: 0xE2E8F0)
        default: return Color.white.opacity(0.90)
        }
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(Array(dramas.enumerated()), id: \.element.id) { index, drama in
                    NavigationLink { DetailView(drama: drama) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            PosterView(drama: drama)
                                .frame(width: cardWidth)
                                .overlay(alignment: .bottom) {
                                    LinearGradient(
                                        colors: [.clear, .black.opacity(0.78)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                    .frame(height: 54)
                                    .clipShape(RoundedRectangle(cornerRadius: 13))
                                    .allowsHitTesting(false)
                                }
                                .overlay(alignment: .topTrailing) {
                                    if showEpisodeBadge && drama.episodeCount > 0 {
                                        Text("\(drama.episodeCount)集")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 5.5)
                                            .padding(.vertical, 2)
                                            .background(Color.black.opacity(0.52), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                            .padding(6)
                                    }
                                }
                                .overlay(alignment: .bottomTrailing) { SeriesScoreBadge(drama: drama).padding(6) }
                                .overlay(alignment: .bottomLeading) {
                                    Text("\(index + 1)")
                                        .font(.system(size: 28, weight: .black).italic())
                                        .foregroundStyle(numeralColor(at: index))
                                        .shadow(color: .black.opacity(0.65), radius: 5, y: 2)
                                        .padding(.leading, 7)
                                        .padding(.bottom, 2)
                                }

                            Text(drama.title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(model.appearance.ink)
                                .lineLimit(1)
                        }
                        .frame(width: cardWidth, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("\(identifierPrefix).\(drama.id)")
                    .homeCardVisibility(drama.id, viewport: homeViewport, update: onVisibility)
                }
            }
        }
    }
}
