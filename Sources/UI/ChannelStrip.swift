// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// The underline is positioned from the live label frames, including mixed Latin and Chinese titles.
struct ChannelStrip<Item: Hashable>: View {
    let items: [Item]
    @Binding var selection: Item
    let prefix: String
    var badge: Item?
    var page: CGFloat?
    var fixedTitleSlots = false
    let title: (Item) -> String
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let index = CGFloat(items.firstIndex(of: selection) ?? 0)
        let position = reduceMotion ? index : page ?? index
        ViewThatFits(in: .horizontal) {
            labels(position, spacing: 20)
            labels(position, spacing: 14)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    labels(position, spacing: 14)
                }
                .onAppear { proxy.scrollTo(selection, anchor: .center) }
                .onChange(of: selection) { value in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo(value, anchor: .center) }
                }
            }
        }
        .frame(height: 48)
        .animation(reduceMotion || page != nil ? nil : selectionAnimation, value: index)
    }

    private var selectionAnimation: Animation {
        fixedTitleSlots ? .easeInOut(duration: 0.22) : .interactiveSpring(response: 0.32, dampingFraction: 0.86)
    }

    @ViewBuilder private func label(_ text: String, fraction: CGFloat) -> some View {
        if fixedTitleSlots {
            // Keep mixed-script glyphs measured at their final weights. A direct tap animates
            // the two endpoint labels independently, without enlarging the intervening title.
            let size = 16 + 8 * fraction
            ZStack(alignment: .bottom) {
                Text(text)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(model.appearance.muted)
                    .scaleEffect(size / 16, anchor: .bottom)
                    .opacity(1 - fraction)
                Text(text)
                    .font(.system(size: 24, weight: .black))
                    .foregroundStyle(model.appearance.ink)
                    .scaleEffect(size / 24, anchor: .bottom)
                    .opacity(fraction)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
        } else {
            Text(text)
                .font(.system(size: 16 + 8 * fraction, weight: fraction >= 0.5 ? .black : .medium))
                .foregroundStyle(fraction >= 0.5 ? model.appearance.ink : model.appearance.muted)
        }
    }

    private func labels(_ position: CGFloat, spacing: CGFloat) -> some View {
        HStack(alignment: .bottom, spacing: spacing) {
            ForEach(Array(items.enumerated()), id: \.element) { index, item in
                let selected = selection == item
                let fraction = max(0, 1 - abs(position - CGFloat(index)))
                Button { selection = item } label: {
                    label(title(item), fraction: fraction)
                        .lineLimit(1).fixedSize()
                        .overlay(alignment: .topTrailing) {
                            if badge == item && !selected {
                                Circle().fill(model.appearance.accent).frame(width: 6, height: 6).offset(x: 6, y: -1)
                            }
                        }
                        .padding(.bottom, 9)
                        .frame(height: 46, alignment: .bottom)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("\(prefix).\(item)")
                .accessibilityAddTraits(selected ? [.isSelected] : [])
                .accessibilityValue(badge == item && !selected ? "有更新" : "")
                .id(item)
                .anchorPreference(key: ChannelBounds.self, value: .bounds) { [index: $0] }
            }
        }
        .fixedSize()
        .overlayPreferenceValue(ChannelBounds.self) { anchors in
            GeometryReader { geo in
                let left = Int(position.rounded(.down))
                let right = Int(position.rounded(.up))
                if let a = anchors[left], let b = anchors[right] {
                    let fraction = position - CGFloat(left)
                    let x = geo[a].midX + (geo[b].midX - geo[a].midX) * fraction
                    Capsule().fill(Color(hex: model.isDark ? 0xFF6038 : 0xED4029))
                        .frame(width: 20 + 14 * sin(.pi * fraction), height: 3)
                        .position(x: x, y: geo.size.height - 1.5)
                }
            }.allowsHitTesting(false)
        }
    }
}

private struct ChannelBounds: PreferenceKey {
    static let defaultValue: [Int: Anchor<CGRect>] = [:]
    static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }
}
