// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AVKit

/// Softly rounded, background-free play triangle matching the official short-drama paused style.
struct RoundedPlayTriangleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 64.0
        let sy = rect.height / 64.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: pt(25.79, 14.51))
        path.addLine(to: pt(48.21, 27.49))
        path.addQuadCurve(to: pt(48.21, 36.51), control: pt(56, 32))
        path.addLine(to: pt(25.79, 49.49))
        path.addQuadCurve(to: pt(18, 45), control: pt(18, 54))
        path.addLine(to: pt(18, 19))
        path.addQuadCurve(to: pt(25.79, 14.51), control: pt(18, 10))
        path.closeSubpath()
        return path
    }
}

struct RoundedPlayIcon: View {
    var size: CGFloat = 64
    var opacity: Double = 0.80

    var body: some View {
        RoundedPlayTriangleShape()
            .fill(Color.white.opacity(opacity))
            .frame(width: size, height: size)
            .shadow(color: .black.opacity(0.38), radius: 10, y: 3)
    }
}

extension Color {
    static let playerControlAccent = Color(hex: 0xFF805F)
}

/// Both orientations use the same played, buffered and remaining layers.
struct PlayerSeekBar: View {
    @ObservedObject var session: PlayerSession
    let landscape: Bool

    @Environment(\.scenePhase) private var scenePhase
    @GestureState private var dragging = false
    @State private var dragTicket: UUID?

    private var enabled: Bool {
        session.player != nil && session.duration > 0 && session.error == nil && (landscape || session.rendered)
    }

    private func fraction(_ time: Double) -> Double {
        guard session.duration > 0, time.isFinite else { return 0 }
        return min(max(time / session.duration, 0), 1)
    }

    var body: some View {
        let played = fraction(session.scrubbing ? session.previewPosition : session.position)
        let buffered = fraction(session.bufferedPosition)
        let height: CGFloat = landscape ? (dragging ? 5 : 3) : (dragging ? 4 : 2)
        let thumb: CGFloat = landscape ? (dragging ? 16 : 12) : (dragging ? 12 : 6)
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(landscape ? 0.22 : 0.24)).frame(height: height)
                Capsule().fill(.white.opacity(landscape ? 0.42 : 0.38))
                    .frame(width: width * buffered, height: height)
                Capsule().fill(Color.playerControlAccent)
                    .frame(width: width * played, height: height)
                if enabled {
                    Circle().fill(.white).frame(width: thumb, height: thumb)
                        .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                        .offset(x: width * played - thumb / 2)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { gesture in
                    guard enabled else { return }
                    if dragTicket == nil {
                        guard !session.scrubbing else { return }
                        if landscape { session.setSeeking(true) }
                        else if !session.beginPortraitScrub() { return }
                        dragTicket = session.playID
                    }
                    guard dragTicket == session.playID, session.scrubbing else { return }
                    let target = min(max(gesture.location.x / width, 0), 1) * session.duration
                    if landscape { session.previewPosition = target }
                    else { session.previewPortraitScrub(at: target) }
                }
                .onEnded { gesture in
                    defer { dragTicket = nil }
                    guard dragTicket == session.playID, session.scrubbing else { return }
                    guard enabled else { cancelDrag(); return }
                    session.previewPosition = min(max(gesture.location.x / width, 0), 1) * session.duration
                    session.setSeeking(false)
                })
        }
        .frame(height: landscape ? 48 : 28)
        .padding(.horizontal, landscape ? 8 : 6)
        .onChange(of: dragging) { if !$0 { cancelDrag() } }
        .onChange(of: enabled) { if !$0 { cancelDrag() } }
        .onChange(of: scenePhase) { if $0 != .active { cancelDrag() } }
        .onDisappear(perform: cancelDrag)
        .accessibilityRepresentation {
            Slider(value: Binding(get: { played }, set: { target in
                guard enabled, !session.scrubbing else { return }
                session.previewPosition = target * session.duration
                session.setSeeking(false)
            }))
            .accessibilityLabel("播放进度")
        }
        .disabled(!enabled)
    }

    private func cancelDrag() {
        defer { dragTicket = nil }
        guard dragTicket == session.playID else { return }
        session.endDragSeek(from: session.position, commit: false)
    }
}

enum PlayerMoreSubview: Equatable {
    case main
    case timer
    case timerCustom
    case danmaku
}

struct PlayerMoreSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: PlayerSession
    @ObservedObject var sleepTimer: SleepTimerController
    let pipPossible: Bool
    let pipActive: Bool
    var portraitImmersive: Bool = false
    var isPortrait: Bool = true
    @Binding var subview: PlayerMoreSubview
    let onTogglePiP: () -> Void
    let onCleanScreen: () -> Void
    let onDismiss: () -> Void

    @State private var customTab: CustomTimerTab = .duration
    @State private var customDurHours = 0
    @State private var customDurMinutes = 45
    @State private var customClockHour = 23
    @State private var customClockMinute = 30

    private enum CustomTimerTab { case duration, clock }

    private let accent = Color(hex: 0xF08058)
    private let accentDeep = Color(hex: 0xD4522F)
    private let sheetBG = Color(hex: 0x18181C)
    private let qualityOrder = ["", "1080p", "720p", "480p"]

    private func qualityHint(_ quality: String) -> String {
        switch PlaybackQuality.normalize(quality) {
        case "1080p": return "超清画质 · 细节更锐利"
        case "720p": return "高清均衡 · 兼顾流量"
        case "480p": return "标清省流 · 弱网更稳"
        default: return "智能匹配当前网络"
        }
    }

    private var currentQualityHint: String {
        if session.offlineOnly { return session.qualityLabel }
        if session.downloadedDefinition != nil { return "\(session.qualityLabel) · 选择画质切回在线" }
        return qualityHint(model.playbackQuality)
    }

    private func qualityShortLabel(_ quality: String) -> String {
        let normalized = PlaybackQuality.normalize(quality)
        return normalized.isEmpty ? "自动" : normalized.uppercased()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                switch subview {
                case .main:
                    mainContent
                case .timer:
                    timerContent
                case .timerCustom:
                    timerCustomContent
                case .danmaku:
                    danmakuContent
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 22)
        }
        .background(sheetBG.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .accessibilityIdentifier("player.moreSheet")
    }

    // MARK: - Main View

    private var mainContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("更多设置")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Text(headerSummary)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.68))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .lineLimit(1)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭更多设置")
            }

            // 3x2 Control-Center Pill Grid
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                actionTile(
                    icon: "moon.zzz",
                    title: sleepTimer.badgeText ?? "定时关闭",
                    active: sleepTimer.isActive,
                    id: "player.more.sleepTimer"
                ) {
                    withAnimation(.easeInOut(duration: 0.18)) { subview = .timer }
                }

                actionTile(
                    icon: "headphones",
                    title: model.backgroundPlayback ? "后台已开" : "后台播放",
                    active: model.backgroundPlayback,
                    id: "player.more.backgroundPlayback"
                ) {
                    model.backgroundPlayback.toggle()
                    session.preferencesChanged()
                    session.showNotice(model.backgroundPlayback ? "已开启后台播放（息屏/切后台继续听剧）" : "已关闭后台播放")
                }

                actionTile(
                    icon: pipActive ? "pip.exit" : "pip.enter",
                    title: pipActive ? "退出小窗" : "小窗播放",
                    active: pipActive,
                    enabled: pipPossible,
                    id: "player.more.pip"
                ) {
                    onDismiss()
                    onTogglePiP()
                }

                actionTile(
                    icon: "captions.bubble",
                    title: "弹幕设置",
                    active: false,
                    showDot: model.danmaku.enabled,
                    id: "player.more.danmakuSettings"
                ) {
                    withAnimation(.easeInOut(duration: 0.18)) { subview = .danmaku }
                }

                actionTile(
                    icon: "arrow.up.left.and.arrow.down.right",
                    title: isPortrait ? (portraitImmersive ? "退出沉浸" : "竖屏沉浸") : "清屏播放",
                    active: isPortrait && portraitImmersive,
                    id: "player.more.cleanScreen"
                ) {
                    onDismiss()
                    onCleanScreen()
                }

                actionTile(
                    icon: "repeat",
                    title: model.autoNext ? "自动连播" : "连播已关",
                    active: model.autoNext,
                    id: "player.more.autoNext"
                ) {
                    model.autoNext.toggle()
                    session.preferencesChanged()
                    session.showNotice(model.autoNext ? "已开启自动连播下一集" : "已关闭自动连播")
                }
            }

            HStack(spacing: 8) {
                PlayerTransferActions(session: session)
                AirPlayPicker()
                    .frame(width: 58, height: 44)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("player.more.airPlay")
            }

            aspectModeCard

            // Quality Grouped Card
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("清晰度")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    Text(currentQualityHint)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.5))
                }
                if !session.offlineOnly {
                    HStack(spacing: 4) {
                        ForEach(qualityOrder, id: \.self) { quality in
                            let selected = session.downloadedDefinition == nil && PlaybackQuality.normalize(model.playbackQuality) == quality
                            Button {
                                session.setQuality(quality)
                            } label: {
                                Text(qualityShortLabel(quality))
                                    .font(.caption.weight(selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? .white : .white.opacity(0.72))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 32)
                                    .background(segmentedFill(selected: selected), in: RoundedRectangle(cornerRadius: 9))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("player.more.quality.\(quality.isEmpty ? "auto" : quality)")
                        }
                    }
                    .padding(4)
                    .background(Color.black.opacity(0.34), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.06), lineWidth: 1))
                }
            }
            .padding(12)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.07), lineWidth: 1))

            VStack(alignment: .leading, spacing: 8) {
                PlaybackSpeedControls(speed: session.effectiveSpeed, accent: accent, identifier: "player.more.speed",
                                      preview: session.previewSpeed, cancelPreview: session.cancelSpeedPreview,
                                      commit: session.setSpeed)
                Text(holdHint)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.55))
            }
            .padding(12)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.07), lineWidth: 1))
        }
    }

    private var aspectModeCard: some View {
        let current = model.playerAspectModes[landscape: !isPortrait]
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text(isPortrait ? "竖屏画面比例" : "横屏画面比例")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
                Spacer(minLength: 0)
                Text(current.hint)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.trailing)
            }
            HStack(spacing: 4) {
                ForEach(PlayerAspectMode.allCases, id: \.self) { mode in
                    let selected = current == mode
                    Button {
                        if !selected { model.playerAspectModes[landscape: !isPortrait] = mode }
                    } label: {
                        Text(mode.label)
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? .white : .white.opacity(0.72))
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .background(segmentedFill(selected: selected), in: RoundedRectangle(cornerRadius: 9))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("player.more.aspect.\(mode.rawValue)")
                }
            }
            .padding(4)
            .background(Color.black.opacity(0.34), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.06), lineWidth: 1))
        }
        .padding(12)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.07), lineWidth: 1))
    }

    private var holdHint: String {
        let speed = PlaybackSpeed.label(session.holdSpeed)
        if !isPortrait { return "长按画面临时 \(speed)" }
        return session.lockedSpeed == nil ? "长按画面临时 \(speed)，下滑锁定，横滑调进度" : "已锁定 \(speed)，长按画面下滑解除"
    }

    private var headerSummary: String {
        let base = "\(session.qualityLabel) · \(PlaybackSpeed.label(session.effectiveSpeed))"
        if sleepTimer.isActive { return "\(base) · 定时" }
        return base
    }

    private func segmentedFill(selected: Bool) -> AnyShapeStyle {
        if selected {
            return AnyShapeStyle(LinearGradient(colors: [accent, accentDeep], startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        return AnyShapeStyle(Color.clear)
    }

    private func actionTile(icon: String, title: String, active: Bool, enabled: Bool = true, showDot: Bool = false, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                HStack(spacing: 5) {
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .semibold))
                    Text(title)
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .foregroundStyle(active ? accent : Color.white.opacity(enabled ? 0.88 : 0.35))
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .padding(.horizontal, 6)
                .background(active ? accent.opacity(0.18) : Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(active ? accent.opacity(0.42) : Color.white.opacity(0.08), lineWidth: 1))

                if showDot {
                    Circle()
                        .fill(accent)
                        .frame(width: 6, height: 6)
                        .padding(6)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityIdentifier(id)
    }

    // MARK: - Sleep Timer Subview

    private var timerContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { subview = .main }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.caption.weight(.bold))
                        Text("返回").font(.subheadline)
                    }
                    .foregroundStyle(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
                Spacer()
                Text("定时关闭")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Text(sleepTimer.detailedStatusText)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(sleepTimer.isActive ? accent : .white.opacity(0.48))
                    .lineLimit(1)
            }

            VStack(spacing: 0) {
                timerRow(title: "不开启", subtitle: "持续播放，不自动暂停", selected: sleepTimer.mode == .off) {
                    sleepTimer.setOff()
                }
                Divider().overlay(Color.white.opacity(0.08))
                timerRow(title: "播完本集关闭", subtitle: "当前集播放结束后自动暂停", selected: sleepTimer.mode == .endOfEpisode) {
                    sleepTimer.setEndOfEpisode()
                }
                ForEach(SleepTimerRules.presetMinutes, id: \.self) { mins in
                    Divider().overlay(Color.white.opacity(0.08))
                    let desc = mins == 15 ? "适合午休或睡前小听一会" : (mins == 30 ? "睡前推荐时长" : "完整连播约 20～30 集")
                    timerRow(title: "\(mins) 分钟", subtitle: desc, selected: sleepTimer.activePresetMinutes == mins) {
                        sleepTimer.setPresetMinutes(mins)
                    }
                }
                Divider().overlay(Color.white.opacity(0.08))
                let customActive = sleepTimer.customLabel != nil
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { subview = .timerCustom }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自定义关闭时间")
                                .font(.subheadline.weight(customActive ? .semibold : .medium))
                                .foregroundStyle(customActive ? accent : .white.opacity(0.92))
                            Text(customActive ? "已设定：\(sleepTimer.customLabel ?? "")（剩余 \(SleepTimerRules.formatCountdown(sleepTimer.remainingSeconds))）" : "自由选择倒计时长或指定时刻")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(customActive ? accent.opacity(0.85) : .white.opacity(0.48))
                        }
                        Spacer()
                        HStack(spacing: 4) {
                            Text(customActive ? (sleepTimer.customLabel ?? "") : "去设置")
                                .font(.caption.monospacedDigit())
                            Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                        }
                        .foregroundStyle(customActive ? accent : .white.opacity(0.48))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("player.sleepTimer.custom")
            }
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.07), lineWidth: 1))

            // Finish current episode after countdown toggle card
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("计时结束播完当前集再关闭")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.92))
                    Text(sleepTimer.mode == .endOfEpisode
                         ? "当前已选「播完本集关闭」，无需叠加"
                         : (sleepTimer.finishCurrentEpisodeAfterCountdown ? "倒计时归零后，等该集播完再自动暂停" : "倒计时归零后立即暂停播放"))
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.5))
                }
                Spacer()
                Toggle("", isOn: $sleepTimer.finishCurrentEpisodeAfterCountdown)
                    .labelsHidden()
                    .tint(accent)
                    .fixedSize()
                    .accessibilityIdentifier("player.sleepTimer.finishEpisode")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .opacity(sleepTimer.mode == .endOfEpisode ? 0.45 : 1)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.07), lineWidth: 1))

            Text("到时或播完本集后自动暂停并保存当前进度；若开启了「后台播放」会同步停止音频。")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.45))
                .padding(.horizontal, 4)
        }
    }

    private func timerRow(title: String, subtitle: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(selected ? .semibold : .medium))
                        .foregroundStyle(selected ? accent : .white.opacity(0.92))
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.48))
                }
                Spacer()
                ZStack {
                    Circle()
                        .stroke(selected ? accent : Color.white.opacity(0.28), lineWidth: 1.5)
                        .frame(width: 18, height: 18)
                    if selected {
                        Circle().fill(accent).frame(width: 18, height: 18)
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Custom Sleep Timer Subview

    private var timerCustomContent: some View {
        let durClamped = SleepTimerRules.clampCustomDuration(hours: customDurHours, minutes: customDurMinutes)
        let clockInfo = SleepTimerRules.clockDeadline(from: Date(), hour: customClockHour, minute: customClockMinute)
        let clockRemMins = max(1, Int(round(Double(SleepTimerRules.remainingSeconds(until: clockInfo.deadline, from: Date())) / 60.0)))
        let clockRemStr = clockRemMins >= 60 ? "\(clockRemMins / 60) 小时 \(clockRemMins % 60) 分钟" : "\(clockRemMins) 分钟"

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { subview = .timer }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.caption.weight(.bold))
                        Text("返回").font(.subheadline)
                    }
                    .foregroundStyle(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
                Spacer()
                Text("自定义关闭时间")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Color.clear.frame(width: 44, height: 1)
            }

            HStack(spacing: 4) {
                Button { customTab = .duration } label: {
                    Text("按倒计时长")
                        .font(.caption.weight(customTab == .duration ? .semibold : .regular))
                        .foregroundStyle(customTab == .duration ? .white : .white.opacity(0.72))
                        .frame(maxWidth: .infinity).frame(height: 32)
                        .background(segmentedFill(selected: customTab == .duration), in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)

                Button { customTab = .clock } label: {
                    Text("按指定时刻")
                        .font(.caption.weight(customTab == .clock ? .semibold : .regular))
                        .foregroundStyle(customTab == .clock ? .white : .white.opacity(0.72))
                        .frame(maxWidth: .infinity).frame(height: 32)
                        .background(segmentedFill(selected: customTab == .clock), in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
            }
            .padding(4)
            .background(Color.black.opacity(0.34), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.06), lineWidth: 1))

            if customTab == .duration {
                VStack(spacing: 12) {
                    HStack(spacing: 12) {
                        stepperBox(label: "小时", value: "\(customDurHours)") {
                            customDurHours = max(0, customDurHours - 1)
                            if customDurHours == 0 && customDurMinutes == 0 { customDurMinutes = 5 }
                        } onPlus: {
                            customDurHours = min(5, customDurHours + 1)
                            if customDurHours == 5 { customDurMinutes = 0 }
                        }
                        stepperBox(label: "分钟", value: String(format: "%02d", customDurMinutes)) {
                            let next = SleepTimerRules.clampCustomDuration(hours: customDurHours, minutes: customDurMinutes - 5)
                            customDurHours = next.hours; customDurMinutes = next.minutes
                        } onPlus: {
                            let next = SleepTimerRules.clampCustomDuration(hours: customDurHours, minutes: customDurMinutes + 5)
                            customDurHours = next.hours; customDurMinutes = next.minutes
                        }
                    }
                    HStack(spacing: 8) {
                        ForEach([(0, 20, "20分"), (0, 45, "45分"), (1, 30, "1.5小时"), (2, 0, "2小时")], id: \.2) { h, m, title in
                            Button {
                                customDurHours = h; customDurMinutes = m
                            } label: {
                                Text(title)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.85))
                                    .frame(maxWidth: .infinity).frame(height: 30)
                                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(14)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.07), lineWidth: 1))
            } else {
                VStack(spacing: 10) {
                    HStack(spacing: 12) {
                        stepperBox(label: "时", value: String(format: "%02d", customClockHour)) {
                            customClockHour = (customClockHour + 23) % 24
                        } onPlus: {
                            customClockHour = (customClockHour + 1) % 24
                        }
                        Text(":").font(.title2.bold()).foregroundStyle(.white.opacity(0.5))
                        stepperBox(label: "分", value: String(format: "%02d", customClockMinute)) {
                            let total = (customClockHour * 60 + customClockMinute - 5 + 1440) % 1440
                            customClockHour = total / 60; customClockMinute = total % 60
                        } onPlus: {
                            let total = (customClockHour * 60 + customClockMinute + 5) % 1440
                            customClockHour = total / 60; customClockMinute = total % 60
                        }
                    }
                    Text("将在 \(clockInfo.label) 暂停（约 \(clockRemStr)后）")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.58))
                }
                .padding(14)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.07), lineWidth: 1))
            }

            let durText = durClamped.hours > 0
                ? "\(durClamped.hours) 小时\(durClamped.minutes > 0 ? " \(durClamped.minutes) 分钟" : "")"
                : "\(durClamped.totalMinutes) 分钟"

            Button {
                if customTab == .duration {
                    sleepTimer.setCustomDuration(hours: customDurHours, minutes: customDurMinutes)
                } else {
                    sleepTimer.setCustomClock(hour: customClockHour, minute: customClockMinute)
                }
                withAnimation(.easeInOut(duration: 0.18)) { subview = .timer }
            } label: {
                Text(customTab == .duration ? "确认开启（\(durText)后关闭）" : "确认开启（\(clockInfo.label) 关闭）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(segmentedFill(selected: true), in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("player.sleepTimer.customConfirm")
        }
    }

    private func stepperBox(label: String, value: String, onMinus: @escaping () -> Void, onPlus: @escaping () -> Void) -> some View {
        VStack(spacing: 6) {
            Text(label).font(.caption2).foregroundStyle(.white.opacity(0.5))
            HStack(spacing: 12) {
                Button(action: onMinus) {
                    Image(systemName: "minus")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                Text(value)
                    .font(.title3.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(minWidth: 30)
                Button(action: onPlus) {
                    Image(systemName: "plus")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.06), lineWidth: 1))
    }

    // MARK: - Danmaku Subview

    private var danmakuContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { subview = .main }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.caption.weight(.bold))
                        Text("返回").font(.subheadline)
                    }
                    .foregroundStyle(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
                Spacer()
                Text("弹幕设置")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button("完成", action: onDismiss)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .buttonStyle(.plain)
            }
            .padding(.bottom, 2)

            DanmakuSettingsPanel(model: model)
        }
    }
}

/// AVKit handles both discovery and the active external route.
private struct AirPlayPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = true
        picker.tintColor = .white
        picker.activeTintColor = .systemOrange
        picker.accessibilityLabel = "AirPlay 投屏"
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
