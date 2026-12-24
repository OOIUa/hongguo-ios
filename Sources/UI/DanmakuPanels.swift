// SPDX-License-Identifier: GPL-3.0-only
// Ported from hongguo-android 0.9.2, DanmakuPanels.kt — the danmaku entry buttons in the
// player's bottom bar and the upgraded two-tab settings sheet (style + blocklist).
import SwiftUI

/// 弹幕开关与设置的图标入口，尺寸贴在倍速左边，横竖屏一致。
struct DanmakuControl: View {
    let enabled: Bool
    let onToggle: () -> Void
    let onSettings: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggle) {
                DanmakuGlyph(enabled: enabled, tint: enabled ? Color(hex: 0xF08058) : .white.opacity(0.6))
                    .frame(width: 34, height: 44)
                    .background(enabled ? Color(hex: 0xF08058).opacity(0.22) : .white.opacity(0.10),
                                in: RoundedRectangle(cornerRadius: 9))
            }
            .accessibilityLabel(enabled ? "关闭弹幕" : "开启弹幕")
            .accessibilityIdentifier("player.danmaku")
            Button(action: onSettings) {
                DanmakuGlyph(enabled: true, tint: .white.opacity(0.82), settings: true)
                    .frame(width: 34, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("弹幕设置")
            .accessibilityIdentifier("player.danmakuSettings")
        }.buttonStyle(.plain)
    }
}

private enum DanmakuPanelTab: Hashable {
    case style
    case blocklist
}

private let danmakuAccent = Color(hex: 0xF08058)
private let danmakuAccentGlow = Color(hex: 0xFF8659)
private let coverageVisualFractions: [CGFloat] = [0.22, 0.34, 0.46, 0.60, 1.0]

/// 弹幕设置在窄屏和横屏时也可以滚动访问。
struct DanmakuSettingsPanel: View {
    @ObservedObject var model: AppModel
    @State private var activeTab: DanmakuPanelTab = .style
    @State private var blockInput = ""
    @State private var contentWidth: CGFloat = 340
    @Namespace private var tabNamespace
    private var settings: DanmakuSettings { model.danmaku }

    var body: some View {
        if #available(iOS 16.4, *) {
            ScrollView { options }.scrollBounceBehavior(.basedOnSize)
        } else {
            ScrollView { options }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            Group {
                switch activeTab {
                case .style:
                    styleTab
                case .blocklist:
                    blocklistTab
                }
            }
            .animation(.easeInOut(duration: 0.16), value: activeTab)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { contentWidth = max(220, proxy.size.width - 36) }
                    .onChange(of: proxy.size.width) { width in
                        contentWidth = max(220, width - 36)
                    }
            }
        )
        .accessibilityIdentifier("player.danmakuPanel")
    }

    private var headerBar: some View {
        let blockLabel = settings.blockedWords.isEmpty ? "屏蔽词" : "屏蔽词 \(settings.blockedWords.count)"
        return HStack(spacing: 8) {
            HStack(spacing: 2) {
                headerTabButton(title: "显示样式", tab: .style, identifier: "player.danmakuTabStyle")
                headerTabButton(title: blockLabel, tab: .blocklist, identifier: "player.danmakuTabBlock")
            }
            .padding(3)
            .background(Color.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(Color.white.opacity(0.09), lineWidth: 1))

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                Button {
                    // 只重置显示参数，开关状态和屏蔽词列表保持用户当前的选择。
                    model.setDanmaku(DanmakuSettings(enabled: settings.enabled, mergeDuplicates: settings.mergeDuplicates,
                                                    blockedWords: settings.blockedWords))
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Color.white.opacity(0.09), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("恢复弹幕默认设置")
                .accessibilityIdentifier("player.danmakuReset")

                Toggle("", isOn: Binding(get: { settings.enabled }, set: { model.setDanmaku(settings.copy(enabled: $0)) }))
                    .labelsHidden()
                    .tint(danmakuAccent)
                    .fixedSize()
                    .scaleEffect(0.84)
            }
        }
    }

    private func headerTabButton(title: String, tab: DanmakuPanelTab, identifier: String) -> some View {
        let active = activeTab == tab
        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                activeTab = tab
            }
        } label: {
            Text(title)
                .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? .white : .white.opacity(0.58))
                .lineLimit(1)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background {
                    if active {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(danmakuAccent.opacity(0.92))
                            .matchedGeometryEffect(id: "danmakuHeaderPill", in: tabNamespace)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    private var styleTab: some View {
        let enabled = settings.enabled
        return VStack(alignment: .leading, spacing: 12) {
            Toggle("合并相同弹幕", isOn: $model.danmaku.mergeDuplicates)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .tint(danmakuAccent)
                .accessibilityHint("3 秒内相同的弹幕只显示一次，并标注条数")
                .accessibilityIdentifier("player.danmakuMerge")
            DanmakuCoveragePicker(selected: settings.coverage, enabled: enabled) {
                model.setDanmaku(settings.copy(coverage: $0))
            }

            VStack(spacing: 6) {
                DanmakuSliderRow(label: "字体大小", labels: DanmakuPrefs.fontLabels, selected: settings.font, enabled: enabled) {
                    model.setDanmaku(settings.copy(font: $0))
                }
                Divider().overlay(Color.white.opacity(0.06))
                DanmakuSliderRow(
                    label: "不透明度",
                    labels: DanmakuPrefs.opacityLabels,
                    selected: DanmakuPrefs.opacityIndex(settings.opacity),
                    enabled: enabled
                ) {
                    model.setDanmaku(settings.copy(opacity: DanmakuPrefs.opacitySteps[$0]))
                }
                Divider().overlay(Color.white.opacity(0.06))
                DanmakuSliderRow(label: "移动速度", labels: DanmakuPrefs.speedLabels, selected: settings.speed, enabled: enabled) {
                    model.setDanmaku(settings.copy(speed: $0))
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))

            if contentWidth >= 306 {
                let spacing: CGFloat = 10
                let available = max(296, contentWidth - spacing)
                HStack(alignment: .top, spacing: spacing) {
                    DanmakuInlineSegment(
                        label: "文字效果",
                        labels: DanmakuPrefs.effectLabels,
                        selected: settings.effect,
                        enabled: enabled,
                        previewEffect: true
                    ) {
                        model.setDanmaku(settings.copy(effect: $0))
                    }
                    .frame(width: available * 1.45 / 2.45)

                    DanmakuInlineSegment(
                        label: "弹幕密度",
                        labels: DanmakuPrefs.densityLabels,
                        selected: settings.density,
                        enabled: enabled,
                        previewEffect: false
                    ) {
                        model.setDanmaku(settings.copy(density: $0))
                    }
                    .frame(width: available * 1.0 / 2.45)
                }
            } else {
                VStack(spacing: 8) {
                    DanmakuInlineSegment(
                        label: "文字效果",
                        labels: DanmakuPrefs.effectLabels,
                        selected: settings.effect,
                        enabled: enabled,
                        previewEffect: true
                    ) {
                        model.setDanmaku(settings.copy(effect: $0))
                    }
                    DanmakuInlineSegment(
                        label: "弹幕密度",
                        labels: DanmakuPrefs.densityLabels,
                        selected: settings.density,
                        enabled: enabled,
                        previewEffect: false
                    ) {
                        model.setDanmaku(settings.copy(density: $0))
                    }
                }
            }
        }
        .opacity(enabled ? 1 : 0.52)
    }

    private var blocklistTab: some View {
        let words = settings.blockedWords
        let canAdd = !blockInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && words.count < DanmakuPrefs.maxBlockedWords
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("输入关键词（逗号分隔可批量添加）", text: $blockInput)
                    .font(.system(size: 13))
                    .foregroundStyle(.white)
                    .tint(danmakuAccent)
                    .submitLabel(.done)
                    .onSubmit(addBlockedWords)
                    .onChange(of: blockInput) { value in
                        if value.count > 120 { blockInput = String(value.prefix(120)) }
                    }
                    .accessibilityIdentifier("player.danmakuBlockInput")

                Button(action: addBlockedWords) {
                    Text("添加")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(canAdd ? .white : .white.opacity(0.38))
                        .padding(.horizontal, 13)
                        .frame(height: 32)
                        .background(canAdd ? danmakuAccent : Color.white.opacity(0.10),
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!canAdd)
                .accessibilityLabel("添加屏蔽词")
                .accessibilityIdentifier("player.danmakuBlockAdd")
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 1))

            HStack {
                HStack(spacing: 6) {
                    Text("已添加屏蔽词")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(settings.enabled ? 0.76 : 0.46))
                    Text("\(words.count)/\(DanmakuPrefs.maxBlockedWords)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.62))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.09), in: Capsule())
                }
                Spacer()
                if !words.isEmpty {
                    Button("清空") {
                        model.setDanmaku(settings.copy(blockedWords: []))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(danmakuAccentGlow.opacity(0.9))
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空弹幕屏蔽词")
                    .accessibilityIdentifier("player.danmakuBlockClear")
                }
            }

            if words.isEmpty {
                Text("包含屏蔽词的弹幕会自动隐藏，不区分大小写，最多支持 \(DanmakuPrefs.maxBlockedWords) 条。")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.48))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 18)
                    .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.07), lineWidth: 1))
            } else {
                WrapFlowLayout(spacing: 7) {
                    ForEach(words, id: \.self) { word in
                        Button {
                            model.setDanmaku(settings.copy(blockedWords: words.filter { $0 != word }))
                        } label: {
                            HStack(spacing: 5) {
                                Text(word)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .lineLimit(1)
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.56))
                            }
                            .padding(.leading, 11)
                            .padding(.trailing, 8)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.10), in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("移除屏蔽词 \(word)")
                    }
                }
                .accessibilityIdentifier("player.danmakuBlockList")
            }
        }
    }

    private func addBlockedWords() {
        let parsed = DanmakuPrefs.parseBlockedInput(blockInput)
        guard !parsed.isEmpty else { return }
        model.setDanmaku(settings.copy(blockedWords: DanmakuPrefs.normalizeBlockedWords(settings.blockedWords + parsed)))
        blockInput = ""
    }
}

/// 5 格可视化迷你屏占比选择器。
private struct DanmakuCoveragePicker: View {
    let selected: Int
    let enabled: Bool
    let onSelect: (Int) -> Void

    var body: some View {
        let labels = DanmakuPrefs.coverageLabels
        let safeSelected = min(max(selected, 0), labels.count - 1)
        let valueText = labels[safeSelected] == "全屏" ? "全屏" : "\(labels[safeSelected]) 屏"

        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("屏幕占比")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
                Spacer()
                Text(valueText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(enabled ? danmakuAccentGlow : .white.opacity(0.45))
            }

            HStack(spacing: 7) {
                ForEach(labels.indices, id: \.self) { index in
                    let active = index == safeSelected
                    let fillFraction = index < coverageVisualFractions.count ? coverageVisualFractions[index] : 0.34
                    Button { onSelect(index) } label: {
                        VStack(spacing: 4) {
                            Canvas { context, size in
                                let outer = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3)
                                context.fill(outer, with: .color(.white.opacity(active ? 0.10 : 0.06)))

                                let bandHeight = max(3.5, size.height * fillFraction)
                                let band = Path(roundedRect: CGRect(x: 0, y: 0, width: size.width, height: bandHeight), cornerRadius: 2.5)
                                if active {
                                    context.fill(band, with: .linearGradient(
                                        Gradient(colors: [danmakuAccent, danmakuAccentGlow]),
                                        startPoint: CGPoint(x: 0, y: 0),
                                        endPoint: CGPoint(x: size.width, y: 0)
                                    ))
                                } else {
                                    context.fill(band, with: .color(.white.opacity(0.28)))
                                }

                                let lineColor = Color.white.opacity(active ? 0.85 : 0.42)
                                let y1 = max(2, bandHeight * 0.45)
                                var line1 = Path()
                                line1.move(to: CGPoint(x: 3, y: y1))
                                line1.addLine(to: CGPoint(x: size.width * 0.56, y: y1))
                                context.stroke(line1, with: .color(lineColor), lineWidth: 1.2)

                                if fillFraction >= 0.42 {
                                    let y2 = bandHeight * 0.78
                                    var line2 = Path()
                                    line2.move(to: CGPoint(x: size.width * 0.32, y: y2))
                                    line2.addLine(to: CGPoint(x: size.width - 3, y: y2))
                                    context.stroke(line2, with: .color(lineColor), lineWidth: 1.2)
                                }

                                context.stroke(
                                    outer,
                                    with: .color(active ? danmakuAccent.opacity(0.65) : .white.opacity(0.22)),
                                    lineWidth: 0.8
                                )
                            }
                            .frame(width: 28, height: 17)

                            Text(labels[index])
                                .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                                .foregroundStyle(active ? .white : .white.opacity(0.68))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(active ? danmakuAccent.opacity(0.16) : Color.white.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(active ? danmakuAccent.opacity(0.85) : Color.white.opacity(0.09),
                                        lineWidth: active ? 1.2 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!enabled)
                    .accessibilityLabel("屏幕占比 \(labels[index])")
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
        }
    }
}

/// 紧凑步进滑块：支持平滑拖动与点按直达档位。
private struct DanmakuSliderRow: View {
    let label: String
    let labels: [String]
    let selected: Int
    let enabled: Bool
    let onSelect: (Int) -> Void

    @State private var isDragging = false
    @State private var dragFraction: CGFloat = 0

    var body: some View {
        let count = max(2, labels.count)
        let lastIndex = count - 1
        let safeSelected = min(max(selected, 0), lastIndex)
        let fraction = isDragging ? dragFraction : CGFloat(safeSelected) / CGFloat(lastIndex)

        VStack(spacing: 2) {
            HStack {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.76))
                Spacer()
                Text(labels[safeSelected])
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(enabled ? danmakuAccentGlow : .white.opacity(0.45))
            }

            GeometryReader { proxy in
                let thumbRadius: CGFloat = 7
                let usableWidth = max(1, proxy.size.width - thumbRadius * 2)
                let activeX = thumbRadius + usableWidth * min(max(fraction, 0), 1)
                let centerY = proxy.size.height / 2

                ZStack {
                    Capsule()
                        .fill(Color.white.opacity(0.14))
                        .frame(height: 4)
                        .padding(.horizontal, thumbRadius)

                    HStack(spacing: 0) {
                        Capsule()
                            .fill(LinearGradient(colors: [danmakuAccent, danmakuAccentGlow], startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(4, usableWidth * min(max(fraction, 0), 1)), height: 4)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, thumbRadius)

                    ForEach(0..<count, id: \.self) { index in
                        let stepFraction = CGFloat(index) / CGFloat(lastIndex)
                        let stepX = thumbRadius + usableWidth * stepFraction
                        Circle()
                            .fill(index <= safeSelected ? Color.white.opacity(0.9) : Color.white.opacity(0.28))
                            .frame(width: 4, height: 4)
                            .position(x: stepX, y: centerY)
                    }

                    ZStack {
                        Circle()
                            .fill(Color.white)
                            .frame(width: thumbRadius * 2, height: thumbRadius * 2)
                            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                        Circle()
                            .fill(danmakuAccent)
                            .frame(width: 5, height: 5)
                    }
                    .position(x: activeX, y: centerY)
                    .animation(isDragging ? nil : .spring(response: 0.24, dampingFraction: 0.82), value: safeSelected)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard enabled else { return }
                            isDragging = true
                            let raw = (value.location.x - thumbRadius) / usableWidth
                            let clamped = min(max(raw, 0), 1)
                            dragFraction = clamped
                            let snapped = Int((clamped * CGFloat(lastIndex)).rounded())
                            if snapped != safeSelected {
                                onSelect(snapped)
                            }
                        }
                        .onEnded { value in
                            guard enabled else { return }
                            let raw = (value.location.x - thumbRadius) / usableWidth
                            let clamped = min(max(raw, 0), 1)
                            let snapped = Int((clamped * CGFloat(lastIndex)).rounded())
                            isDragging = false
                            if snapped != safeSelected {
                                onSelect(snapped)
                            }
                        }
                )
            }
            .frame(height: 26)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(labels[safeSelected])
            .accessibilityAdjustableAction { direction in
                guard enabled else { return }
                switch direction {
                case .increment:
                    if safeSelected < lastIndex { onSelect(safeSelected + 1) }
                case .decrement:
                    if safeSelected > 0 { onSelect(safeSelected - 1) }
                @unknown default:
                    break
                }
            }
        }
    }
}

/// 底部行内分段胶囊（文字效果带实时预览，弹幕密度紧跟右侧或窄屏折行）。
private struct DanmakuInlineSegment: View {
    let label: String
    let labels: [String]
    let selected: Int
    let enabled: Bool
    let previewEffect: Bool
    let onSelect: (Int) -> Void

    @Namespace private var pillNamespace

    var body: some View {
        let safeSelected = min(max(selected, 0), labels.count - 1)
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)

            HStack(spacing: 0) {
                ForEach(labels.indices, id: \.self) { index in
                    let active = index == safeSelected
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            onSelect(index)
                        }
                    } label: {
                        effectLabel(labels[index], index: index, active: active)
                            .frame(maxWidth: .infinity)
                            .frame(height: 28)
                            .background {
                                if active {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(danmakuAccent.opacity(0.9))
                                        .matchedGeometryEffect(id: "segmentPill_\(label)", in: pillNamespace)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!enabled)
                    .accessibilityLabel("\(label) \(labels[index])")
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(3)
            .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.09), lineWidth: 1))
        }
    }

    @ViewBuilder
    private func effectLabel(_ text: String, index: Int, active: Bool) -> some View {
        let base = Text(text)
            .font(.system(size: 12, weight: active ? .semibold : .medium))
            .foregroundStyle(active ? .white : .white.opacity(0.70))
            .lineLimit(1)
        if previewEffect && index == DanmakuPrefs.effectStroke {
            base.shadow(color: .black.opacity(0.95), radius: 1.2, x: 0, y: 0)
        } else if previewEffect && index == DanmakuPrefs.effectShadow {
            base.shadow(color: .black.opacity(0.85), radius: 2.2, x: 1.2, y: 1.5)
        } else {
            base
        }
    }
}

private extension DanmakuSettings {
    func copy(enabled: Bool? = nil, coverage: Int? = nil, font: Int? = nil, opacity: Int? = nil, effect: Int? = nil, speed: Int? = nil, density: Int? = nil, blockedWords: [String]? = nil) -> DanmakuSettings {
        DanmakuSettings(enabled: enabled ?? self.enabled, mergeDuplicates: mergeDuplicates,
                        coverage: coverage ?? self.coverage, font: font ?? self.font,
                        opacity: opacity ?? self.opacity, effect: effect ?? self.effect, speed: speed ?? self.speed,
                        density: density ?? self.density, blockedWords: blockedWords ?? self.blockedWords)
    }
}

/// 弹幕开关的「弹」字形图标（带/不带设置齿轮），与 Android 的 DanmakuGlyph 同一形状语义。
struct DanmakuGlyph: View {
    let enabled: Bool
    let tint: Color
    var settings = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5).strokeBorder(tint, lineWidth: enabled ? 2 : 1.4)
                .background(RoundedRectangle(cornerRadius: 5).fill(enabled ? tint.opacity(0.16) : .clear))
                .frame(width: 22, height: 20)
            Text("弹").font(.system(size: 12, weight: .bold)).foregroundStyle(tint)
            if settings {
                Image(systemName: "gearshape.fill").font(.system(size: 8)).foregroundStyle(.white.opacity(0.85))
                    .offset(x: 9, y: 9)
            } else if enabled {
                Image(systemName: "checkmark").font(.system(size: 7, weight: .bold)).foregroundStyle(.white)
                    .offset(x: 8, y: 9)
            }
        }
    }
}
