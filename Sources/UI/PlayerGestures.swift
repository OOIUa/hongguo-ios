// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Drag on the stationary button relative to the last touch, even after reaching a limit.
struct PlayerLevelPress {
    let wasOpen: Bool
    private(set) var level: Double
    private(set) var held = false
    private(set) var dragged = false
    private var lastY: CGFloat = 0
    private var excess: CGFloat = 0

    init(level: Double, wasOpen: Bool) {
        self.level = min(max(level, 0), 1)
        self.wasOpen = wasOpen
    }

    var keepOpenOnRelease: Bool { !dragged && !wasOpen }
    var offset: CGFloat { 4 * excess / (16 + abs(excess)) }

    mutating func hold() { held = true }

    mutating func move(to y: CGFloat) {
        var delta = y - lastY
        if !dragged {
            let slop: CGFloat = held ? 4 : 8
            guard abs(delta) > slop else { return }
            delta += delta < 0 ? slop : -slop
            dragged = true
        }
        lastY = y
        let target = level - Double(delta / 140)
        level = min(max(target, 0), 1)
        if target < 0 || target > 1 {
            excess = (excess.sign == delta.sign ? excess : 0) + CGFloat(level - target) * 140
        } else {
            excess = 0
        }
    }

    static func trackLevel(at y: CGFloat, height: CGFloat) -> Double {
        guard height > 0 else { return 0 }
        return min(max(1 - Double(y / height), 0), 1)
    }
}

#if os(iOS)
import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit

/// Reads and writes screen brightness on the active window scene without using deprecated `UIScreen.main`.
@MainActor
enum SystemBrightnessController {
    private static var activeScreen: UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive })?.screen ?? scenes.first?.screen
    }

    static func currentLevel() -> Double {
        Double(min(max(activeScreen?.brightness ?? 0.5, 0), 1))
    }

    @discardableResult
    static func setLevel(_ level: Double) -> Double {
        let clamped = min(max(level, 0), 1)
        activeScreen?.brightness = CGFloat(clamped)
        return clamped
    }
}

/// Bridges landscape volume drags to the system output volume through an offscreen `MPVolumeView`.
/// Keeps the view hidden outside active drags so physical hardware volume buttons still display Apple's HUD.
@MainActor
final class SystemVolumeController: ObservableObject {
    let volumeView: MPVolumeView
    private var hideTask: Task<Void, Never>?

    init() {
        let view = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 100, height: 40))
        view.showsVolumeSlider = true
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.isHidden = true
        volumeView = view
    }

    private var slider: UISlider? {
        volumeView.subviews.compactMap { $0 as? UISlider }.first
    }

    func currentLevel() -> Double {
        let output = Double(AVAudioSession.sharedInstance().outputVolume)
        if output.isFinite {
            return min(max(output, 0), 1)
        }
        return Double(min(max(slider?.value ?? 0.5, 0), 1))
    }

    func beginGesture() {
        hideTask?.cancel()
        hideTask = nil
        volumeView.isHidden = false
    }

    @discardableResult
    func setLevel(_ level: Double, relativeTo reference: Double) -> Double {
        let clamped = min(max(level, 0), 1)
        PlaybackSound.shared.adjustedVolume(from: reference, to: clamped)
        if let slider {
            slider.setValue(Float(clamped), animated: false)
            slider.sendActions(for: .valueChanged)
        }
        return clamped
    }

    func endGesture() {
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            self?.volumeView.isHidden = true
        }
    }

    func cleanup() {
        hideTask?.cancel()
        hideTask = nil
        volumeView.isHidden = true
    }
}

/// Mounts the offscreen `MPVolumeView` inside the player view hierarchy so its internal slider is always ready.
struct SystemVolumeBridgeView: UIViewRepresentable {
    let controller: SystemVolumeController

    func makeUIView(context: Context) -> UIView {
        let host = UIView(frame: .zero)
        host.backgroundColor = .clear
        host.isUserInteractionEnabled = false
        host.clipsToBounds = false
        if controller.volumeView.superview !== host {
            controller.volumeView.removeFromSuperview()
            host.addSubview(controller.volumeView)
        }
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if controller.volumeView.superview !== uiView {
            controller.volumeView.removeFromSuperview()
            uiView.addSubview(controller.volumeView)
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
        uiView.subviews.forEach { $0.removeFromSuperview() }
    }
}

enum PlayerLevelControl: String {
    case brightness, volume

    var label: String { self == .brightness ? "亮度" : "音量" }
}

/// The hit area never moves when the capsule expands, so the original finger retains the gesture.
struct PlayerLevelButton: View {
    let kind: PlayerLevelControl
    let volume: SystemVolumeController
    let height: CGFloat
    @Binding var selection: PlayerLevelControl?
    @Binding var touching: PlayerLevelControl?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var buttonDown = false
    @GestureState private var trackDown = false
    @State private var press: PlayerLevelPress?
    @State private var level = 0.5

    private var expanded: Bool { selection == kind }
    private var active: Bool { press?.held == true || press?.dragged == true || trackDown }
    private var percent: Int { Int((level * 100).rounded()) }
    private var trackHeight: CGFloat { max(44, height - 60) }
    private var tint: Color { Color(hex: 0xF08058) }
    private var icon: String {
        if kind == .brightness { return "sun.max.fill" }
        if !expanded { return "speaker.wave.3.fill" }
        if percent == 0 { return "speaker.slash.fill" }
        return percent < 50 ? "speaker.wave.1.fill" : "speaker.wave.3.fill"
    }

    var body: some View {
        ZStack(alignment: .top) {
            capsule.allowsHitTesting(false).accessibilityHidden(true)
            if expanded {
                trackTouchArea.padding(.top, 48)
            }
            Color.clear.frame(width: 48, height: 48)
                .contentShape(Rectangle())
                .gesture(buttonGesture)
                .accessibilityElement()
                .accessibilityLabel((expanded ? "关闭" : "调节") + kind.label)
                .accessibilityIdentifier("player." + kind.rawValue)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    level = readLevel()
                    selection = expanded ? nil : kind
                }
        }
        .frame(width: 48, height: height, alignment: .top)
        .allowsHitTesting(touching == nil || touching == kind)
        .task(id: buttonDown) {
            guard buttonDown else { return }
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, press?.dragged == false else { return }
            press?.hold()
            beginAdjustment()
        }
        .onChange(of: buttonDown) { down in
            // A system interruption can cancel a drag without calling onEnded.
            if !down, press != nil { release(cancelled: true) }
        }
        .onChange(of: trackDown) { down in if !down && press == nil { finishAdjustment() } }
    }

    private var capsule: some View {
        let offset = reduceMotion ? 0 : press?.offset ?? 0
        return ZStack(alignment: .top) {
            Capsule().fill(.black.opacity(expanded ? 0.78 : 0.56))
                .overlay(Capsule().strokeBorder(.white.opacity(active ? 0.28 : 0.14), lineWidth: 1))
                .frame(width: expanded ? 46 : 38, height: expanded ? height : 38)
                .padding(.top, expanded ? 0 : 5)
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(expanded || buttonDown ? tint : .white)
                .frame(width: 48, height: 48)
            if expanded {
                Capsule().fill(.white.opacity(0.22))
                    .overlay(alignment: .bottom) {
                        LinearGradient(colors: [Color(hex: 0xFFB08B), tint], startPoint: .top, endPoint: .bottom)
                            .frame(height: trackHeight * level)
                    }
                    .frame(width: active ? 14 : 10, height: trackHeight)
                    .clipShape(Capsule())
                    .padding(.top, 48)
                    .transition(.opacity)
                HStack(spacing: 6) {
                    Text(kind.label).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                    Text("\(percent)%").font(.system(size: 14, weight: .semibold).monospacedDigit())
                }
                .foregroundStyle(.white)
                .fixedSize().padding(.horizontal, 11).padding(.vertical, 7)
                .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.14)))
                .offset(x: kind == .brightness ? 78 : -78, y: 32 + trackHeight / 2)
                .transition(.opacity)
            }
        }
        .scaleEffect(reduceMotion ? 1 : active ? 1.04 : buttonDown ? 0.92 : 1, anchor: .top)
        .offset(y: offset)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82), value: expanded)
        .animation(reduceMotion ? nil : .spring(response: 0.20, dampingFraction: 0.75), value: active)
    }

    private var buttonGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($buttonDown) { _, down, _ in down = true }
            .onChanged { event in
                if press == nil {
                    guard touching == nil else { return }
                    touching = kind
                    level = readLevel()
                    press = PlayerLevelPress(level: level, wasOpen: expanded)
                }
                guard var next = press else { return }
                let adjusting = next.held || next.dragged
                next.move(to: event.translation.height)
                if next.dragged && !adjusting { beginAdjustment() }
                if next.offset != 0, press?.offset == 0 { UISelectionFeedbackGenerator().selectionChanged() }
                if next.level != level { apply(next.level) }
                press = next
            }
            .onEnded { _ in release(cancelled: false) }
    }

    private var trackTouchArea: some View {
        Color.clear.frame(width: 48, height: trackHeight)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($trackDown) { _, down, _ in down = true }
                .onChanged { event in
                    guard press == nil, touching == nil || touching == kind else { return }
                    if touching != kind {
                        touching = kind
                        if kind == .volume { volume.beginGesture() }
                    }
                    apply(PlayerLevelPress.trackLevel(at: event.location.y, height: trackHeight))
                }
                .onEnded { _ in if press == nil { finishAdjustment() } })
            .accessibilityElement()
            .accessibilityLabel(kind.label)
            .accessibilityValue("\(percent)%")
            .accessibilityIdentifier("player." + kind.rawValue + ".slider")
            .accessibilityAdjustableAction { direction in
                if kind == .volume { volume.beginGesture() }
                apply(level + (direction == .increment ? 0.05 : -0.05))
                if kind == .volume { volume.endGesture() }
            }
    }

    private func readLevel() -> Double {
        kind == .brightness ? SystemBrightnessController.currentLevel() : volume.currentLevel()
    }

    private func apply(_ target: Double) {
        level = kind == .brightness ? SystemBrightnessController.setLevel(target) : volume.setLevel(target, relativeTo: level)
    }

    private func beginAdjustment() {
        selection = kind
        if kind == .volume { volume.beginGesture() }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func release(cancelled: Bool) {
        guard let press else { return }
        self.press = nil
        selection = !cancelled && press.keepOpenOnRelease ? kind : nil
        finishAdjustment()
    }

    private func finishAdjustment() {
        guard touching == kind else { return }
        touching = nil
        if kind == .volume { volume.endGesture() }
    }
}

/// Center overlay shown while dragging brightness or volume during landscape full-screen playback.
struct PlayerGestureHud: View {
    let kind: LandscapeGestureKind
    let level: Double

    private var clamped: Double { min(max(level, 0), 1) }
    private var percent: Int { Int((clamped * 100).rounded()) }

    private var title: String {
        switch kind {
        case .brightness: return "亮度"
        case .volume: return "音量"
        case .horizontalSeek, .switchEpisode: return ""
        }
    }

    private var symbol: String {
        switch kind {
        case .brightness:
            return percent <= 35 ? "sun.min.fill" : "sun.max.fill"
        case .volume:
            if percent == 0 { return "speaker.slash.fill" }
            if percent < 34 { return "speaker.wave.1.fill" }
            if percent < 67 { return "speaker.wave.2.fill" }
            return "speaker.wave.3.fill"
        case .horizontalSeek, .switchEpisode:
            return "forward.fill"
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 20)
                Text(title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.86))
                Text("\(percent)%")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .frame(minWidth: 38, alignment: .trailing)
            }
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.24))
                    .frame(width: 126, height: 4)
                Capsule()
                    .fill(Color(hex: 0xF08058))
                    .frame(width: max(0, 126 * clamped), height: 4)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(percent)%")
        .accessibilityIdentifier("player.gestureHud")
    }
}

/// Live system clock and battery badge for the landscape full-screen player top bar (where the status bar is hidden).
struct PlayerSystemStatusView: View {
    @State private var clockText = PlayerGestureRules.formatClock(Date())
    @State private var batteryPercent: Int?
    @State private var charging = false
    @State private var previousBatteryMonitoring = false

    private var statusLabel: String {
        var text = "当前时间 \(clockText)"
        if let batteryPercent {
            text += "，电量 \(batteryPercent)%"
            if charging { text += "，充电中" }
        }
        return text
    }

    var body: some View {
        HStack(spacing: 7) {
            Text(clockText)
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))
                .fixedSize()
                .accessibilityIdentifier("player.clock")
            if let batteryPercent {
                HStack(spacing: 3) {
                    PlayerBatteryGlyph(percent: batteryPercent, charging: charging)
                    Text("\(batteryPercent)%")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.85))
                        .fixedSize()
                }
                .accessibilityIdentifier("player.battery")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(.white.opacity(0.12), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(statusLabel)
        .accessibilityIdentifier("player.systemStatus")
        .onAppear {
            previousBatteryMonitoring = UIDevice.current.isBatteryMonitoringEnabled
            UIDevice.current.isBatteryMonitoringEnabled = true
            refreshClock()
            refreshBattery()
        }
        .onDisappear {
            UIDevice.current.isBatteryMonitoringEnabled = previousBatteryMonitoring
        }
        .task {
            while !Task.isCancelled {
                refreshClock()
                let seconds = Calendar.current.component(.second, from: Date())
                let waitSeconds = max(1, 60 - seconds)
                try? await Task.sleep(for: .seconds(waitSeconds))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            refreshClock()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in
            refreshBattery()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in
            refreshBattery()
        }
    }

    private func refreshClock() {
        clockText = PlayerGestureRules.formatClock(Date())
    }

    private func refreshBattery() {
        let device = UIDevice.current
        batteryPercent = PlayerGestureRules.batteryPercent(from: device.batteryLevel)
        charging = device.batteryState == .charging || device.batteryState == .full
    }
}

private struct PlayerBatteryGlyph: View {
    let percent: Int
    let charging: Bool

    private var fillColor: Color {
        if charging { return Color(hex: 0x4ADE80) }
        if percent <= 20 { return Color(hex: 0xFF6B57) }
        return .white.opacity(0.92)
    }

    var body: some View {
        HStack(spacing: 1) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .stroke(.white.opacity(0.78), lineWidth: 1.1)
                    .frame(width: 18, height: 10.5)
                let fraction = CGFloat(min(max(percent, 0), 100)) / 100
                if fraction > 0 {
                    RoundedRectangle(cornerRadius: 1.2, style: .continuous)
                        .fill(fillColor)
                        .frame(width: max(1.5, 14 * fraction), height: 6.5)
                        .padding(.leading, 2)
                }
                if charging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.black.opacity(0.85))
                        .frame(width: 18, height: 10.5)
                }
            }
            Capsule()
                .fill(.white.opacity(0.78))
                .frame(width: 1.5, height: 4.5)
        }
    }
}
#endif
