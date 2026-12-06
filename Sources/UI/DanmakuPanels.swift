// SPDX-License-Identifier: GPL-3.0-only
// Ported from hongguo-android 0.7.32 (PR #13), DanmakuPanels.kt — the danmaku entry buttons in the
// player's bottom bar and the settings sheet. 参数面板：开关独占最上一行，往下每行「左边名称、
// 右边一整条分段按钮」；屏占比决定弹幕层的高度，行数由字号和这块高度自动换算。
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

/// 弹幕设置在窄屏和横屏时也可以滚动访问。
struct DanmakuSettingsPanel: View {
    @ObservedObject var model: AppModel
    @State private var blockInput = ""
    private var settings: DanmakuSettings { model.danmaku }

    var body: some View {
        if #available(iOS 16.4, *) {
            ScrollView { options }.scrollBounceBehavior(.basedOnSize)
        } else {
            ScrollView { options }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("弹幕").font(.headline).foregroundStyle(.white)
                Spacer()
                Toggle("", isOn: Binding(get: { settings.enabled }, set: { model.setDanmaku(settings.copy(enabled: $0)) }))
                    .labelsHidden().tint(Color(hex: 0xF08058))
                    .fixedSize()
            }
            DanmakuChoiceRow(label: "屏幕占比", labels: DanmakuPrefs.coverageLabels, selected: settings.coverage, enabled: settings.enabled) {
                model.setDanmaku(settings.copy(coverage: $0))
            }
            DanmakuChoiceRow(label: "字体大小", labels: DanmakuPrefs.fontLabels, selected: settings.font, enabled: settings.enabled) {
                model.setDanmaku(settings.copy(font: $0))
            }
            // 存的是百分比，按钮按下标排，这里把两者对上，才不会出现「一格都不亮」的情况。
            DanmakuChoiceRow(label: "不透明度", labels: DanmakuPrefs.opacityLabels,
                selected: DanmakuPrefs.opacityIndex(settings.opacity), enabled: settings.enabled) {
                model.setDanmaku(settings.copy(opacity: DanmakuPrefs.opacitySteps[$0]))
            }
            DanmakuChoiceRow(label: "文字效果", labels: DanmakuPrefs.effectLabels, selected: settings.effect, enabled: settings.enabled) {
                model.setDanmaku(settings.copy(effect: $0))
            }
            DanmakuChoiceRow(label: "弹幕密度", labels: DanmakuPrefs.densityLabels, selected: settings.density, enabled: settings.enabled) {
                model.setDanmaku(settings.copy(density: $0))
            }
            DanmakuChoiceRow(label: "移动速度", labels: DanmakuPrefs.speedLabels, selected: settings.speed, enabled: settings.enabled) {
                model.setDanmaku(settings.copy(speed: $0))
            }
            HStack {
                Spacer()
                Button {
                    // 只重置显示参数，开关状态和屏蔽词列表保持用户当前的选择。
                    model.setDanmaku(DanmakuSettings(enabled: settings.enabled, blockedWords: settings.blockedWords))
                } label: {
                    Text("恢复默认设置").font(.caption).foregroundStyle(.white.opacity(0.7))
                        .padding(.horizontal, 8).padding(.vertical, 5)
                }
                .accessibilityIdentifier("player.danmakuReset")
            }
            Divider().overlay(.white.opacity(0.12))
            blocklistSection
        }
        .padding(20)
        .accessibilityIdentifier("player.danmakuPanel")
    }

    private var blocklistSection: some View {
        let words = settings.blockedWords
        let canAdd = !blockInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && words.count < DanmakuPrefs.maxBlockedWords
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 6) {
                    Text("屏蔽词")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(settings.enabled ? 0.94 : 0.48))
                    Text("\(words.count)/\(DanmakuPrefs.maxBlockedWords)")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.5))
                }
                Spacer()
                if !words.isEmpty {
                    Button("清空") {
                        model.setDanmaku(settings.copy(blockedWords: []))
                    }
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("player.danmakuBlockClear")
                }
            }
            HStack(spacing: 8) {
                TextField("输入关键词（逗号分隔可批量添加）", text: $blockInput)
                    .font(.caption)
                    .foregroundStyle(.white)
                    .tint(Color(hex: 0xF08058))
                    .submitLabel(.done)
                    .onSubmit(addBlockedWords)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(.white.opacity(0.14), lineWidth: 1))
                    .accessibilityIdentifier("player.danmakuBlockInput")
                Button(action: addBlockedWords) {
                    Text("添加")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(canAdd ? .white : .white.opacity(0.4))
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(canAdd ? Color(hex: 0xF08058) : .white.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!canAdd)
                .accessibilityIdentifier("player.danmakuBlockAdd")
            }
            if words.isEmpty {
                Text("包含屏蔽词的弹幕会自动隐藏，不区分大小写，最多支持 \(DanmakuPrefs.maxBlockedWords) 条。")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.48))
            } else {
                WrapFlowLayout(spacing: 6) {
                    ForEach(words, id: \.self) { word in
                        Button {
                            model.setDanmaku(settings.copy(blockedWords: words.filter { $0 != word }))
                        } label: {
                            HStack(spacing: 4) {
                                Text(word)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.88))
                                    .lineLimit(1)
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.6))
                            }
                            .padding(.leading, 10)
                            .padding(.trailing, 7)
                            .padding(.vertical, 5)
                            .background(.white.opacity(0.12), in: Capsule())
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

/// 名称在左、候选在右的一行；候选挤在同一个圆角矩形里，靠一条细分隔线分开。
private struct DanmakuChoiceRow: View {
    let label: String
    let labels: [String]
    let selected: Int
    let enabled: Bool
    let onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.white.opacity(enabled ? 0.9 : 0.45)).frame(width: 62, alignment: .leading).lineLimit(1)
            HStack(spacing: 0) {
                ForEach(labels.indices, id: \.self) { index in
                    if index > 0 { Rectangle().fill(.white.opacity(0.16)).frame(width: 1, height: 24) }
                    let active = index == selected
                    Button { onSelect(index) } label: {
                        Text(labels[index]).font(.caption.weight(active ? .semibold : .regular))
                            .foregroundStyle(active ? .white : .white.opacity(enabled ? 0.72 : 0.32))
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .background(active ? Color(hex: 0xF08058).opacity(0.92) : .clear)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!enabled)
                    .accessibilityLabel("\(label) \(labels[index])")
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .frame(maxWidth: .infinity)
        }
    }
}

private extension DanmakuSettings {
    func copy(enabled: Bool? = nil, coverage: Int? = nil, font: Int? = nil, opacity: Int? = nil, effect: Int? = nil, speed: Int? = nil, density: Int? = nil, blockedWords: [String]? = nil) -> DanmakuSettings {
        DanmakuSettings(enabled: enabled ?? self.enabled, coverage: coverage ?? self.coverage, font: font ?? self.font,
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
