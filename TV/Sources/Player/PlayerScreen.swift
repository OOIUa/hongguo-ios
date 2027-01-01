// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AVKit
import AVFoundation
import UIKit

@MainActor
struct PlayerScreen: View {
    @StateObject private var session: PlayerSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var running = false
    @State private var resumeOnReturn: UUID?
    @State private var reported = false

    init(route: PlayRoute, store: Store) {
        _session = StateObject(wrappedValue: PlayerSession(request: PlaybackRequest(route), app: store))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player = session.player {
                SystemPlayer(player: player, session: session, timer: session.sleepTimer, settings: session.app, exit: { dismiss() })
                    .ignoresSafeArea()
                    .disabled(session.error != nil || session.endMessage != nil)
            }
            if let error = session.error {
                panel("无法播放第 \(session.episode.index) 集", message: error) {
                    Button("重试") { session.retry() }
                    if let remaining = session.retrySeconds { Text("\(remaining) 秒后重试") }
                    Button("返回选集") { dismiss() }
                }
            } else if let pause = session.endMessage, !session.episodeFinished {
                panel(pause, message: session.detail.drama.title) {
                    Button("继续播放") { session.toggle() }
                    Button("返回选集") { dismiss() }
                }
            } else if let message = session.endMessage {
                let more = session.index + 1 < session.detail.episodes.count
                let partial = !more && session.needsCatalogueRefresh
                let end = partial ? "已播完当前目录的分集" : "已播完最后一集"
                let heading = message.hasPrefix("正在加载") ? message : (more ? "本集播放已结束" : end)
                let note = partial ? "可在本剧详情页选择「重试完整目录」。" : session.detail.drama.title
                panel(heading, message: note) {
                    if partial { Button("返回选集") { dismiss() } }
                    if more { Button("下一集") { session.next() } }
                    Button("再看一遍") { session.load(index: session.index, startAt: 0) }
                    if !partial { Button("返回选集") { dismiss() } }
                }
            } else if session.preparing || session.player == nil {
                VStack(spacing: 24) {
                    ProgressView()
                    Text(session.detail.drama.title).font(.title2.bold()).lineLimit(1)
                    Text("第 \(session.episode.index) 集  ·  \(session.stage)")
                        .foregroundStyle(Palette.secondary)
                    Button("返回选集") { dismiss() }
                }
                .padding(50).background(.black.opacity(0.74), in: RoundedRectangle(cornerRadius: 28))
            } else if let notice = session.qualityNotice {
                VStack {
                    Text(notice).padding(26).background(.black.opacity(0.78), in: Capsule())
                    Spacer()
                }.padding(.top, 65).allowsHitTesting(false)
            }
        }
        .buttonStyle(TVButtonStyle())
        .onAppear {
            guard !running else { return }
            running = true
            session.setSceneActive(scene == .active)
            session.start()
            if scene != .active { updateScene(scene) }
        }
        .onChange(of: scene) { _, phase in updateScene(phase) }
        .onChange(of: session.position) { _, position in
            #if DEBUG
            guard !reported, let runID = TestReel.smokeID,
                  session.detail.drama.id == TestReel.id, session.index == 1,
                  session.rendered, session.isPlaying, position >= 1 else { return }
            reported = true
            UserDefaults.standard.set(runID, forKey: "smoke.playing")
            #endif
        }
        .onExitCommand { dismiss() }
        .onDisappear {
            running = false
            resumeOnReturn = nil
            session.stop()
        }
    }

    private func updateScene(_ phase: ScenePhase) {
        guard running else { return }
        session.setSceneActive(phase == .active)
        switch phase {
        case .inactive, .background:
            // One departure can deliver both inactive and background.
            if resumeOnReturn == nil || session.playbackRequested {
                resumeOnReturn = session.pauseTemporarily()
            }
        case .active:
            defer { resumeOnReturn = nil }
            session.resumeIfUnchanged(resumeOnReturn)
        @unknown default: session.pause()
        }
    }

    private func panel<Actions: View>(_ title: String, message: String,
                                      @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 32) {
            Text(title).font(.title2.bold())
            Text(message).foregroundStyle(Palette.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 1100).lineLimit(4)
            HStack(spacing: 36) { actions() }.focusSection()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.82))
    }
}

/// AVKit owns the remote, scrubbing and native transport controls. The original
/// PlayerSession owns playback, transitions, retries and history on both platforms.
@MainActor
private struct SystemPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    @ObservedObject var session: PlayerSession
    @ObservedObject var timer: SleepTimerController
    @ObservedObject var settings: Store
    let exit: () -> Void

    @MainActor final class Coordinator {
        weak var session: PlayerSession?
        var observation: NSKeyValueObservation?
        weak var lastItem: AVPlayerItem?
        var lastMenu: MenuState?
    }

    struct MenuState: Equatable {
        let ticket: UUID
        let index: Int
        let quality: String
        let speed: Float
        let mode: SleepTimerMode
        let currentPercent: Int
        let buffered: Int
        let preloadDepth: Int
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = false
        controller.speeds = [] // The shared rate preference is exposed once in our menu.
        let coordinator = context.coordinator
        coordinator.session = session
        coordinator.observation = controller.observe(\.isReadyForDisplay, options: [.initial, .new]) {
            [weak coordinator] controller, _ in
            Task { @MainActor [weak controller] in
                guard let controller, controller.player != nil else { return }
                coordinator?.session?.surfaceDisplayChanged(controller.isReadyForDisplay)
            }
        }
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
        controller.videoGravity = settings.crop ? .resizeAspectFill : .resizeAspect
        if player.defaultRate != session.effectiveSpeed { player.defaultRate = session.effectiveSpeed }
        let state = MenuState(ticket: session.playID, index: session.index, quality: settings.playbackQuality,
                              speed: session.effectiveSpeed, mode: timer.mode, currentPercent: cachedPercent,
                              buffered: session.bufferedEpisodes,
                              preloadDepth: settings.preloadNext ? settings.preloadDepth : 0)
        let coordinator = context.coordinator
        guard state != coordinator.lastMenu || coordinator.lastItem !== player.currentItem else { return }
        coordinator.lastMenu = state
        coordinator.lastItem = player.currentItem
        controller.transportBarCustomMenuItems = menus()
        if let item = player.currentItem, !session.preparing {
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = "\(session.detail.drama.title)  ·  第 \(session.episode.index) 集" as NSString
            title.extendedLanguageTag = "zh-Hans"
            item.externalMetadata = [title]
            Task { @MainActor [weak controller, weak session] in
                guard let controller, let session, session.playID == state.ticket,
                      controller.player?.currentItem === item else { return }
                session.surfaceDisplayChanged(controller.isReadyForDisplay)
            }
        }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.observation?.invalidate()
        coordinator.session = nil
        controller.player = nil
        controller.transportBarCustomMenuItems = []
    }

    // Avoid rebuilding the transport bar for every single cache block.
    private var cachedPercent: Int { Int(min(1, max(0, session.progress)) * 20) * 5 }

    private func menus() -> [UIMenuElement] {
        var items: [UIMenuElement] = []
        let index = session.index
        let episodes = session.detail.episodes
        let ticket = session.playID
        if index + 1 < episodes.count {
            items.append(UIAction(title: "下一集", image: UIImage(systemName: "forward.end.fill")) { [weak session] _ in
                guard let session, session.playID == ticket else { return }
                session.next()
            })
        }
        let range = EpisodePages.nearby(index: index, count: episodes.count)
        let choices = range.map { offset in
            let ep = episodes[offset]
            return UIAction(title: ep.title.isEmpty ? "第 \(ep.index) 集" : ep.title,
                            state: offset == index ? .on : .off) { [weak session] _ in
                guard let session, session.playID == ticket else { return }
                session.go(to: offset)
            }
        }
        items.append(UIMenu(title: "选集", image: UIImage(systemName: "rectangle.stack"), children: choices))
        let rates = PlaybackSpeed.presets.map { speed in
            UIAction(title: PlaybackSpeed.label(speed), state: speed == session.effectiveSpeed ? .on : .off) {
                [weak session] _ in session?.setSpeed(speed)
            }
        }
        items.append(UIMenu(title: "倍速", image: UIImage(systemName: "speedometer"), children: rates))
        if !session.offlineOnly {
            let options = PlaybackQuality.options.map { level in
                UIAction(title: PlaybackQuality.label(level), state: level == settings.playbackQuality ? .on : .off) {
                    [weak session] _ in session?.setQuality(level)
                }
            }
            items.append(UIMenu(title: "清晰度", image: UIImage(systemName: "tv"), children: options))
        }
        var status: [UIMenuElement] = []
        if !session.offlineOnly, settings.preloadNext {
            status.append(UIAction(title: "本集已缓存  \(cachedPercent)%", attributes: .disabled) { _ in })
            let goal = min(settings.preloadDepth, max(0, episodes.count - index - 1))
            if goal > 0 {
                status.append(UIAction(title: "后续已缓存  \(session.bufferedEpisodes) / \(goal) 集", attributes: .disabled) { _ in })
            }
        }
        if !status.isEmpty {
            items.append(UIMenu(title: "缓存进度", image: UIImage(systemName: "arrow.down.circle"), children: status))
        }
        var delays: [UIAction] = [
            UIAction(title: "关闭定时", state: !timer.isActive ? .on : .off) { [weak timer] _ in timer?.setOff() },
            UIAction(title: "播完本集", state: timer.mode == .endOfEpisode ? .on : .off) {
                [weak timer] _ in timer?.setEndOfEpisode()
            }
        ]
        for minutes in SleepTimerRules.presetMinutes {
            delays.append(UIAction(title: "\(minutes) 分钟", state: timer.activePresetMinutes == minutes ? .on : .off) {
                [weak timer] _ in timer?.setPresetMinutes(minutes)
            })
        }
        items.append(UIMenu(title: "定时暂停", image: UIImage(systemName: "moon.zzz"), children: delays))
        items.append(UIAction(title: "返回详情", image: UIImage(systemName: "arrow.uturn.backward")) { [exit] _ in exit() })
        return items
    }
}
