// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

enum SpeedPopupStyle: String, CaseIterable {
    case glass, ruler, side

    var title: String {
        switch self {
        case .glass: return "悬浮玻璃卡"
        case .ruler: return "滚动刻度尺"
        case .side: return "单手竖滑"
        }
    }

    var symbol: String {
        switch self {
        case .glass: return "slider.horizontal.3"
        case .ruler: return "ruler"
        case .side: return "arrow.up.and.down"
        }
    }

    var hint: String {
        switch self {
        case .glass: return "在悬浮卡片上左右拖动滑块"
        case .ruler: return "左右滚动刻度，精细调整倍速"
        case .side: return "在屏幕右侧上滑加速、下滑减速"
        }
    }
}

/// A material overlay keeps the video playing on the same AVPlayerLayer in both orientations.
struct PlaybackSpeedPopup: View {
    @Binding var isPresented: Bool
    let style: SpeedPopupStyle
    let speed: Float
    let preview: (Float) -> Void
    let cancelPreview: () -> Void
    let commit: (Float) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var transition: AnyTransition {
        if reduceMotion { return .opacity }
        if style == .ruler { return .move(edge: .bottom).combined(with: .opacity) }
        return .scale(scale: 0.84, anchor: .bottomTrailing)
            .combined(with: .offset(y: 12)).combined(with: .opacity)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if isPresented {
                    backdrop(in: geometry.size).transition(.opacity)
                    panel(in: geometry.size)
                        .transition(transition)
                        .zIndex(1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? .linear(duration: 0.12) :
                (isPresented ? .spring(response: 0.31, dampingFraction: 0.88) : .easeOut(duration: 0.16)),
                value: isPresented)
        }
        .allowsHitTesting(isPresented)
        .accessibilityHidden(!isPresented)
    }

    private func backdrop(in size: CGSize) -> some View {
        Button(action: dismiss) {
            if size.width > size.height || size.width >= 640 {
                // Leave the picture sharp outside the floating speed controls.
                Color.black.opacity(0.12).contentShape(Rectangle())
            } else {
                Rectangle().fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.23))
                    .mask {
                        if style == .side {
                            LinearGradient(colors: [.clear, .black, .black], startPoint: .leading, endPoint: .trailing)
                        } else {
                            Color.black
                        }
                    }
                    .contentShape(Rectangle())
            }
        }
        .ignoresSafeArea()
        .buttonStyle(.plain)
        .accessibilityLabel("关闭倍速弹窗")
        .accessibilityIdentifier("player.speed.dismiss")
    }

    private func panel(in size: CGSize) -> some View {
        let ruler = style == .ruler
        let side = style == .side
        let centerSide = side && size.height < 390
        // Preserve the five presets and their tap targets while leaving more of the video visible.
        let glassWidth: CGFloat = size.width > size.height ? min(372, max(306, size.width * 0.42)) : 372
        let width: CGFloat = ruler ? 460 : (side ? 168 : glassWidth)
        let alignment: Alignment = ruler ? .bottom : (centerSide ? .trailing : .bottomTrailing)
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        let colors: [Color]
        switch style {
        case .glass: colors = [Color(hex: 0x543830).opacity(0.88), Color(hex: 0x211A20).opacity(0.94)]
        case .ruler: colors = [Color(hex: 0xFFF8EE), Color(hex: 0xFFFDFB)]
        case .side: colors = [Color(hex: 0x2D2A33).opacity(0.94), Color(hex: 0x161619).opacity(0.96)]
        }
        return PlaybackSpeedControls(
            speed: speed, accent: Color(hex: ruler ? 0xC13B22 : 0xFF966D), identifier: "player.speed",
            style: style, availableHeight: size.height, preview: preview, cancelPreview: cancelPreview,
            commit: commit, dismiss: dismiss
        )
        .frame(width: min(max(size.width - 24, 0), width))
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(ruler ? Color(hex: 0x271F1D) : Color.white)
        .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
        .overlay(shape.strokeBorder(.white.opacity(ruler ? 0.7 : 0.15), lineWidth: 1).allowsHitTesting(false))
        .shadow(color: .black.opacity(0.25), radius: 20, y: 9)
        .contentShape(shape)
        .accessibilityAction(.escape, dismiss)
        .padding(.horizontal, 12)
        .padding(.bottom, ruler || centerSide ? 0 : min(64, max(8, size.height - (side ? 348 : 236))))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
    }

    private func dismiss() {
        cancelPreview()
        isPresented = false
    }
}

/// The gesture owns its draft. Its automatic reset also restores the saved speed after an interrupted drag.
struct PlaybackSpeedControls: View {
    let speed: Float
    let accent: Color
    let identifier: String
    var title = "播放倍速"
    var style: SpeedPopupStyle?
    var availableHeight: CGFloat = 0
    var preview: ((Float) -> Void)?
    var cancelPreview: (() -> Void)?
    let commit: (Float) -> Void
    var dismiss: (() -> Void)?

    @GestureState private var draft: Float?
    @Environment(\.scenePhase) private var scenePhase

    private var current: Float { draft ?? speed }
    private var fraction: CGFloat {
        CGFloat((current - PlaybackSpeed.range.lowerBound) / (PlaybackSpeed.range.upperBound - PlaybackSpeed.range.lowerBound))
    }
    private var ink: Color {
        switch style {
        case .ruler: return Color(hex: 0x271F1D)
        case .glass, .side: return .white
        case nil: return .primary
        }
    }

    var body: some View {
        Group {
            switch style {
            case .glass: glassCard
            case .ruler: rulerCard
            case .side: sideCard
            case nil: inlineControls
            }
        }
        .buttonStyle(.plain)
        .onChange(of: draft) { value in
            if let value, scenePhase == .active { preview?(value) }
            else { cancelPreview?() }
        }
        .onChange(of: scenePhase) { phase in if phase != .active { cancelPreview?() } }
        .onDisappear { cancelPreview?() }
    }

    private var glassCard: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "speedometer").foregroundStyle(accent)
                        Text(title).foregroundStyle(.white.opacity(0.86))
                    }.font(.system(size: 13, weight: .medium))
                    readout(size: 36, color: .white)
                }
                Spacer(minLength: 6)
                HStack(spacing: 0) {
                    stepButton(increase: false)
                    Rectangle().fill(.white.opacity(0.17)).frame(width: 1, height: 18)
                    stepButton(increase: true)
                }
                .background(.white.opacity(0.10), in: Capsule())
            }
            track(height: 44)
            HStack(spacing: 0) {
                ForEach(1...6, id: \.self) { index in
                    if index != 1 { Spacer(minLength: 0) }
                    Text(PlaybackSpeed.label(Float(index) / 2)).frame(width: 28)
                }
            }
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.white.opacity(0.72))
            .accessibilityHidden(true)
            presets.padding(.top, 12)
        }
        .padding(16)
    }

    private var rulerCard: some View {
        VStack(spacing: 4) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button("完成") { dismiss?() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accent)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("\(identifier).done")
            }
            .padding(.horizontal, 18)
            HStack(spacing: 6) {
                stepButton(increase: false, showAmount: true)
                Spacer(minLength: 0)
                readout(size: 40, color: ink)
                Spacer(minLength: 0)
                stepButton(increase: true, showAmount: true)
            }
            .padding(.horizontal, 18)
            track(height: 72)
            presets.padding(.horizontal, 18).padding(.top, 6)
        }
        .padding(.top, 4)
        .padding(.bottom, 16)
    }

    private var sideCard: some View {
        let height = min(264, max(194, availableHeight - 72))
        return VStack(spacing: 12) {
            HStack {
                Text(title).font(.system(size: 12, weight: .medium))
                Spacer(minLength: 4)
                readout(size: 21, color: accent)
            }
            HStack(spacing: 12) {
                VStack(spacing: 6) {
                    ForEach(PlaybackSpeed.presets.reversed(), id: \.self) { value in
                        preset(value).frame(maxHeight: .infinity)
                    }
                }
                VStack(spacing: 6) {
                    stepButton(increase: true)
                    track(height: height - 100)
                    stepButton(increase: false)
                }
                .frame(width: 44)
            }
            .frame(height: height)
        }
        .padding(14)
    }

    private var inlineControls: some View {
        VStack(spacing: 5) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                readout(size: 22, color: accent)
            }
            HStack(spacing: 8) {
                stepButton(increase: false, showAmount: true)
                track(height: 44)
                stepButton(increase: true, showAmount: true)
            }
            presets
        }
    }

    private func readout(size: CGFloat, color: Color) -> some View {
        Text(PlaybackSpeed.label(current))
            .font(.system(size: size, weight: .bold, design: .rounded).monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(color)
            .accessibilityIdentifier("\(identifier).value")
    }

    private func stepButton(increase: Bool, showAmount: Bool = false) -> some View {
        let enabled = increase ? current < PlaybackSpeed.range.upperBound : current > PlaybackSpeed.range.lowerBound
        return Button { adjust(increase) } label: {
            Group {
                if showAmount {
                    Text(increase ? "+0.01" : "−0.01").font(.system(size: 13, weight: .medium).monospacedDigit())
                } else {
                    Image(systemName: increase ? "plus" : "minus").font(.system(size: 17, weight: .medium))
                }
            }
            .foregroundStyle(ink.opacity(enabled ? 1 : 0.3))
            .frame(width: showAmount ? 56 : (style == .side ? 44 : 50), height: 44)
            .background(ink.opacity(style == .glass ? 0 : 0.08), in: Capsule())
            .contentShape(Rectangle())
        }
        .disabled(!enabled || draft != nil)
        .accessibilityLabel(increase ? "提高 0.01 倍" : "降低 0.01 倍")
        .accessibilityIdentifier("\(identifier).\(increase ? "plus" : "minus")")
    }

    private var presets: some View {
        HStack(spacing: 6) {
            ForEach(PlaybackSpeed.presets, id: \.self) { value in
                preset(value)
            }
        }
        .frame(height: 44)
    }

    private func preset(_ value: Float) -> some View {
        let selected = current == value
        let selectedInk: Color = style == .ruler ? .white : Color(hex: 0x2B1C17)
        let shape = RoundedRectangle(cornerRadius: style == .ruler ? 22 : 12, style: .continuous)
        return Button {
            commit(value)
            dismiss?()
        } label: {
            Text(PlaybackSpeed.label(value))
                .font(.system(size: style == .side ? 15 : 13, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(selected ? (style == nil ? accent : selectedInk) : ink.opacity(0.9))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(selected ? accent.opacity(style == nil ? 0.15 : 1) : ink.opacity(0.08), in: shape)
                .overlay(shape.strokeBorder(selected && style == nil ? accent : .clear))
                .contentShape(shape)
        }
        .disabled(draft != nil)
        .accessibilityIdentifier("\(identifier).\(PlaybackSpeed.label(value))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func adjust(_ increase: Bool) {
        commit(clamp(current + (increase ? PlaybackSpeed.step : -PlaybackSpeed.step)))
    }

    private func clamp(_ raw: Float) -> Float {
        PlaybackSpeed.normalize(min(PlaybackSpeed.range.upperBound, max(PlaybackSpeed.range.lowerBound, raw)))
    }

    private func track(height: CGFloat) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            Group {
                switch style {
                case .ruler: SpeedRuler(value: current, accent: accent)
                case .side: verticalBar(size: size)
                default: horizontalBar(size: size)
                }
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(adjustmentGesture(in: size))
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityIdentifier("\(identifier).slider")
        .accessibilityLabel(title)
        .accessibilityValue(PlaybackSpeed.label(current))
        .accessibilityAdjustableAction { direction in adjust(direction == .increment) }
    }

    private func adjustmentGesture(in size: CGSize) -> some Gesture {
        // Once the ruler has moved, returning the finger to its origin must restore the initial rate.
        // A tap on the scale, on the other hand, selects the mark under the finger.
        DragGesture(minimumDistance: style == .ruler ? 4 : 0)
            .updating($draft) { gesture, state, _ in
                state = rate(at: gesture, size: size)
            }
            .onEnded { gesture in
                if scenePhase == .active, let value = rate(at: gesture, size: size) { commit(value) }
            }
            .exclusively(before: SpatialTapGesture().onEnded { tap in
                guard style == .ruler, scenePhase == .active else { return }
                commit(rulerRate(offset: tap.location.x - size.width / 2))
            })
    }

    private func rulerRate(offset: CGFloat) -> Float {
        clamp(speed + Float(offset / SpeedRuler.spacing) * PlaybackSpeed.step)
    }

    private func rate(at gesture: DragGesture.Value, size: CGSize) -> Float? {
        let position: CGFloat
        switch style {
        case .ruler:
            let delta = gesture.translation
            if abs(delta.height) > 6 && abs(delta.height) > abs(delta.width) { return nil }
            return rulerRate(offset: -delta.width)
        case .side:
            position = 1 - gesture.location.y / max(1, size.height)
        default:
            position = (gesture.location.x - 12) / max(1, size.width - 24)
        }
        let range = PlaybackSpeed.range
        return clamp(range.lowerBound + Float(position) * (range.upperBound - range.lowerBound))
    }

    private func horizontalBar(size: CGSize) -> some View {
        let length = max(0, size.width - 24)
        return ZStack(alignment: .leading) {
            Capsule().fill(ink.opacity(0.18)).frame(width: length, height: 5)
            Capsule().fill(accent).frame(width: fraction * length, height: 5)
            Circle().fill(style == .glass ? Color.white : accent)
                .frame(width: 19, height: 19)
                .background(Circle().fill(accent.opacity(0.20)).padding(-4))
                .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                .offset(x: fraction * length - 9.5)
        }
    }

    private func verticalBar(size: CGSize) -> some View {
        ZStack(alignment: .bottom) {
            ink.opacity(0.10)
            accent.frame(height: fraction * size.height)
            if fraction < 0.8 {
                Text("3×").foregroundStyle(ink).padding(.top, 9)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
            if fraction > 0.2 {
                Text("0.5×").foregroundStyle(Color(hex: 0x2B1C17)).padding(.bottom, 9)
            }
            Capsule().fill(.white).frame(width: 24, height: 4)
                .offset(y: -min(max(4, size.height * fraction - 2), size.height - 8))
        }
        .font(.system(size: 11, weight: .semibold).monospacedDigit())
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct SpeedRuler: View {
    // One hundredth of playback speed moves the ruler by 2.6 points.
    static let spacing: CGFloat = 2.6
    let value: Float
    let accent: Color

    var body: some View {
        Canvas { context, size in
            let mid = size.width / 2
            let selected = CGFloat(value / PlaybackSpeed.step)
            for tick in stride(from: 50, through: 300, by: 5) {
                let x = mid + (CGFloat(tick) - selected) * Self.spacing
                guard x >= 0 && x <= size.width else { continue }
                let major = tick.isMultiple(of: 25)
                let height: CGFloat = major ? 29 : (tick.isMultiple(of: 10) ? 18 : 11)
                let alpha = major ? 0.68 : (tick.isMultiple(of: 10) ? 0.44 : 0.27)
                var mark = Path()
                mark.move(to: CGPoint(x: x, y: 47 - height))
                mark.addLine(to: CGPoint(x: x, y: 47))
                context.stroke(mark, with: .color(Color(hex: 0x412F29).opacity(alpha)), lineWidth: major ? 2 : 1.5)
                if major {
                    let label = Text(PlaybackSpeed.label(Float(tick) / 100))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundColor(Color(hex: 0x6A5B55))
                    context.draw(label, at: CGPoint(x: x, y: 61))
                }
            }
            var needle = Path()
            needle.move(to: CGPoint(x: mid, y: 8))
            needle.addLine(to: CGPoint(x: mid, y: 51))
            context.stroke(needle, with: .color(accent), style: StrokeStyle(lineWidth: 3, lineCap: .round))
            var tip = Path()
            tip.move(to: CGPoint(x: mid - 6, y: 8))
            tip.addLine(to: CGPoint(x: mid + 6, y: 8))
            tip.addLine(to: CGPoint(x: mid, y: 16))
            tip.closeSubpath()
            context.fill(tip, with: .color(accent))
        }
        .mask(LinearGradient(colors: [.clear, .black, .black, .clear], startPoint: .leading, endPoint: .trailing)
            .scaleEffect(x: 1.3, y: 1))
    }
}
