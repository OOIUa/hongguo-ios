// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Keep the platform Button and NavigationLink focus/activation behavior. A
/// selected filter stays orange when focus moves away. Focus itself is white.
struct TVButtonStyle: ButtonStyle {
    var selected = false
    var row = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, selected: selected, row: row)
    }

    // Read focus inside each button, so siblings in a styled stack don't share
    // focus state. Use solid pairs to keep even a bright poster out of the fill.
    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        let row: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var colors: (foreground: Color, background: Color) {
            if !enabled { return (Palette.inactiveText, Palette.inactiveSurface) }
            if configuration.isPressed { return (Palette.ink, Palette.peach) }
            if focused { return (Palette.ink, .white) }
            if configuration.role == .destructive { return (.white, Palette.destructiveSurface) }
            if selected { return (Palette.ink, Palette.orange) }
            return (.white, Palette.controlSurface)
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 17, style: .continuous)
            let scale: CGFloat = configuration.isPressed ? 0.98 : (focused ? 1.035 : 1)
            configuration.label
                .font(.system(size: 28, weight: .semibold))
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(colors.foreground)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .frame(maxWidth: row ? .infinity : nil, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
                .frame(minWidth: 76, minHeight: 68)
                .background(colors.background, in: shape)
                .overlay {
                    shape.strokeBorder(focused ? Palette.orange : Color.white.opacity(enabled ? 0.28 : 0.12),
                                       lineWidth: focused ? 5 : 2)
                }
                .contentShape(shape)
                .scaleEffect(reduceMotion ? 1 : scale)
        }
    }
}

/// Use the same focus appearance for switch rows. Keep the value readable
/// without needing to distinguish the switch's tint from its background.
struct TVSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 14) {
                configuration.label
                Spacer()
                Text(configuration.isOn ? "开" : "关")
                Image(systemName: configuration.isOn ? "checkmark.circle.fill" : "circle")
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(TVButtonStyle(row: true))
    }
}
