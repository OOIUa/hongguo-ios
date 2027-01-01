import SwiftUI
import AVFoundation
import UIKit

struct PlayerScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var account = AccountService.shared
    @ObservedObject private var model: AppModel
    @StateObject private var session: PlayerSession
    @StateObject private var surface = PlayerSurface()
    @StateObject private var volumeController = SystemVolumeController()
    private enum MenuPanel: String, Identifiable {
        case episodes, danmaku, more, detail
        var id: String { rawValue }
    }
    @State private var sheet: MenuPanel?
    @State private var drawer: MenuPanel?
    @State private var wideWindow = false
    @State private var pendingSeason: SeasonPlayback?
    @State private var speedsVisible = false
    @State private var commentsVisible = false
    @State private var moreSubview: PlayerMoreSubview = .main
    /// 短剧详情 over the player; the episode waits paused underneath and goes on when the sheet closes.
    @State private var resumeAfterDetail: UUID?
    // Page drag: the current picture follows the finger and the neighbouring episode number slides in.
    @State private var pageHeight: CGFloat = 1
    @State private var playerInsets = EdgeInsets()
    @State private var dragOffset: CGFloat = 0
    @State private var dragging = false
    @State private var sliding = false
    @State private var slideTarget: Int?
    @State private var slideCompletionTask: Task<Void, Never>?
    /// 清屏: only the picture remains until a tap brings the controls back.
    @State private var cleanScreen = false
    /// 竖屏沉浸: hides top status bar in portrait (pinch-out to enter, pinch-in to exit); stays active across episode swipes.
    @State private var portraitImmersive: Bool
    @State private var landscape = false
    @ScaledMetric(relativeTo: .subheadline) private var controlScale: CGFloat = 1
    @State private var orientationBeforeTouchLock: UIInterfaceOrientationMask?
    @State private var loadingAllowedFor: PlayerLoadingPhase?
    /// Where the progress was when a hold-then-drag began; set while that drag moves the progress.
    @State private var seekDragStart: Double?
    /// Set when the episode changed under a hold-then-drag; the rest of that gesture moves nothing.
    @State private var seekDragAbandoned = false
    /// Active landscape brightness/volume HUD state.
    @State private var gestureHudKind: LandscapeGestureKind?
    @State private var gestureHudLevel: Double = 0
    @State private var verticalGestureActive = false
    @State private var verticalGestureStart: Double = 0
    @State private var gestureHudHideTask: Task<Void, Never>?
    @State private var openLevel: PlayerLevelControl?
    @State private var touchingLevel: PlayerLevelControl?
    @State private var initialFavorite: Bool?
    private var touchLocked: Bool { orientationBeforeTouchLock != nil }
    /// Holding for 2× hides the same elements, for as long as the hold lasts.
    private var chromeHidden: Bool { touchLocked || cleanScreen || session.holding }
    private var playerPanelOpen: Bool { sheet != nil || drawer != nil || speedsVisible || commentsVisible }
    private var usingLevelControl: Bool { openLevel != nil || touchingLevel != nil }
    private var showLevelControls: Bool {
        landscape && scenePhase == .active && !chromeHidden && !playerPanelOpen && !surface.pipActive && !surface.pipStarting
            && !session.scrubbing && !verticalGestureActive && !dragging && !sliding
    }
    private var canDragEpisode: Bool {
        scenePhase == .active && !touchLocked && !playerPanelOpen && !usingLevelControl && !surface.pipActive && !surface.pipStarting && !session.scrubbing
    }
    private var loadingPhase: PlayerLoadingPhase { PlayerLoadingPhase(ticket: session.playID, rendered: session.rendered) }
    private var showsLoading: Bool { (!session.switchedEpisode && !session.seamlessTransition) || loadingAllowedFor == loadingPhase }
    private var sideMenuOpen: Bool { drawer != nil && (landscape || wideWindow) }
    private func menuWidth(_ width: CGFloat) -> CGFloat { min(width, max(320, min(480, width * 0.5))) }
    private var effectiveAspectMode: PlayerAspectMode {
        model.playerAspectModes[landscape: landscape].effective(
            commentsVisible: commentsVisible || sideMenuOpen,
            pictureInPicture: surface.pipStarting || surface.pipActive
        )
    }
    /// Just under a picture wider than tall, as in the official app.
    private var fullScreenOffered: Bool {
        !landscape && !chromeHidden && session.rendered && session.error == nil && !dragging && !sliding && !surface.pipActive
            && session.videoSize.width > session.videoSize.height
    }

    private let requestID: UUID

    init(request: PlaybackRequest, model: AppModel) {
        requestID = request.id
        self.model = model
        _session = StateObject(wrappedValue: PlayerSession(request: request, app: model))
        _portraitImmersive = State(initialValue: model.portraitHideStatusBar)
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = EpisodeCommentsLayout(in: geometry, visible: commentsVisible)
            let stageWidth = sideMenuOpen ? geometry.size.width - menuWidth(geometry.size.width) : layout.stage.width
            playbackStage(in: geometry)
                .frame(width: layout.stage.width, height: layout.stage.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .overlay(alignment: .bottomTrailing) {
                    if commentsVisible {
                        commentsPanel(side: layout.side)
                            .frame(width: layout.drawer.width, height: layout.drawer.height)
                            .transition(layout.transition)
                    }
                }
                .background {
                    // Keep the same layer centered in the area left by the drawer and keyboard.
                    GeometryReader { full in
                        let beside = sideMenuOpen || (commentsVisible && layout.side)
                        let videoHeight = commentsVisible
                            ? min(full.size.height, layout.stage.height + geometry.safeAreaInsets.top) : full.size.height
                        pages(height: videoHeight)
                            .frame(width: beside ? stageWidth : full.size.width)
                            .padding(.leading, beside ? geometry.safeAreaInsets.leading : 0)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .onAppear { updatePlaybackBounds(full.size) }
                            .onChange(of: full.size, perform: updatePlaybackBounds)
                    }.background(.black).ignoresSafeArea().allowsHitTesting(false)
                }
                .onAppear { playerInsets = geometry.safeAreaInsets }
                .onChange(of: geometry.safeAreaInsets) { insets in playerInsets = insets }
        }
        .allowsHitTesting(!speedsVisible && drawer == nil)
        .accessibilityHidden(speedsVisible || drawer != nil)
        .overlay {
            PlaybackSpeedPopup(isPresented: $speedsVisible, style: model.speedPopupStyle, speed: session.effectiveSpeed,
                               preview: session.previewSpeed, cancelPreview: session.cancelSpeedPreview,
                               commit: session.setSpeed)
        }
        .overlay { menuOverlay }
        .preferredColorScheme(.dark)
            .statusBarHidden(landscape || portraitImmersive)
            .persistentSystemOverlays(landscape && chromeHidden ? .hidden : .automatic)
            .sheet(item: $sheet, onDismiss: menuClosed, content: menuContent)
            .task {
                session.setSceneActive(scenePhase == .active)
                surface.bind(session)
                session.onSlide = { target in slide(to: target) }; session.start()
            }
            .onDisappear {
                gestureHudHideTask?.cancel()
                slideCompletionTask?.cancel()
                slideCompletionTask = nil
                volumeController.cleanup()
                session.stop()
                surface.unbind()
                orientationBeforeTouchLock = nil
                if model.playback == nil || model.playback?.id == requestID {
                    InterfaceOrientationLock.lock(InterfaceOrientationLock.free, rotate: false)
                }
            }
            .onChange(of: scenePhase) { phase in
                if phase != .active { speedsVisible = false }
                session.setSceneActive(phase == .active)
                surface.setBackgrounded(phase == .background)
                if phase == .active, !dragging && !sliding { session.releaseGesture() }
            }
            .onChange(of: landscape) { _ in
                speedsVisible = false
                dragCancelled()
                seekDragCancelled()
                session.endHold()
                cleanScreen = false
                clearLandscapeGestureHud()
            }
            .onChange(of: canDragEpisode) { allowed in if !allowed { dragCancelled() } }
            .onChange(of: showLevelControls) { visible in
                guard !visible else { return }
                if touchingLevel == .volume { volumeController.endGesture() }
                openLevel = nil
                touchingLevel = nil
            }
            .onChange(of: touchLocked) { _ in cleanScreen = false; session.endHold(); clearLandscapeGestureHud() }
            .task(id: loadingPhase) { [phase = loadingPhase] in
                guard session.switchedEpisode || session.seamlessTransition else { return }
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { loadingAllowedFor = phase }
            }
            // An episode that changes mid-drag (autoplay at the end of a 2× hold, for example) ends that drag. The
            // gesture view's own cancellation can arrive during a view update, where its state change is dropped.
            .onChange(of: session.playID) { _ in
                dragCancelled()
                if seekDragStart != nil { seekDragCancelled(); seekDragAbandoned = true }
            }
            // In full screen the controls step aside after a few seconds of playback.
            .task(id: autoHideKey) {
                guard landscape, !touchLocked, !cleanScreen, !voiceOver, !switchControl, session.isPlaying,
                      !session.scrubbing, !verticalGestureActive, !dragging, !sliding, !playerPanelOpen, !usingLevelControl else { return }
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { cleanScreen = true }
            }
            .onChange(of: speedsVisible) { shown in
                if shown { session.endHold(); clearLandscapeGestureHud() }
                else { session.cancelSpeedPreview() }
            }
            .onChange(of: surface.pipActive) { active in if active { clearLandscapeGestureHud() } }
            .onChange(of: session.app.preloadDepth) { _ in session.preferencesChanged() }
            .onChange(of: session.app.enhancement) { _ in session.enhancementChanged() }
            .onChange(of: session.app.preloadNext) { _ in session.preferencesChanged() }
            .onChange(of: session.app.autoNext) { _ in session.preferencesChanged() }
            .onChange(of: session.app.backgroundPlayback) { _ in session.preferencesChanged() }
            .onChange(of: account.message) { text in
                if let text, !text.isEmpty {
                    session.showNotice(text)
                    account.clearMessage()
                }
            }
            // Anything the viewer has to act on brings the controls back: an error, the end of the last episode, a pause they did not ask for.
            .onChange(of: session.error) { error in if error != nil { cleanScreen = false } }
            .onChange(of: session.endMessage) { message in if message != nil { cleanScreen = false } }
            .onChange(of: session.isPlaying) { playing in
                if !playing, !session.buffering, !session.preparing, session.rendered, !dragging, !sliding { cleanScreen = false }
            }
    }

    private func playbackStage(in geometry: GeometryProxy) -> some View {
        ZStack {
            SystemVolumeBridgeView(controller: volumeController)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if commentsVisible {
                Button(action: closeComments) {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭评论")
                .accessibilityIdentifier("player.commentVideo")
            } else {
                playbackControls(in: geometry).opacity(drawer == nil && !speedsVisible ? 1 : 0)
            }
        }.foregroundStyle(.white)
    }

    private func playbackControls(in geometry: GeometryProxy) -> some View {
        ZStack {
            VStack(spacing: 0) {
                // The insets keep touches near the controls from reaching the picture; with the controls gone the whole screen responds.
                Color.clear.frame(height: cleanScreen ? 0 : (geometry.size.height < 420 ? 58 : 64)).allowsHitTesting(false)
                videoGestures.id(landscape).id(session.playID)
                Color.clear.frame(height: cleanScreen ? 0 : (landscape ? 104 : 124)).allowsHitTesting(false)
            }.ignoresSafeArea(edges: cleanScreen ? .all : []).allowsHitTesting(!touchLocked).accessibilityHidden(touchLocked).zIndex(1)
            if let start = seekDragStart, session.duration > 0 {
                SeekDragBadge(target: session.previewPosition, duration: session.duration, delta: session.previewPosition - start)
                    .allowsHitTesting(false).transition(.opacity).zIndex(1.7)
            } else if !landscape, session.scrubbing, session.duration > 0 {
                HStack(spacing: 4) {
                    Text(timeLabel(session.previewPosition)).font(.title3.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
                    Text("/ \(timeLabel(session.duration))").font(.subheadline.monospacedDigit()).foregroundStyle(.white.opacity(0.55))
                }
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 138)
                .allowsHitTesting(false).transition(.opacity).zIndex(1.7)
            } else if let hudKind = gestureHudKind, landscape, !touchLocked, !surface.pipActive, !usingLevelControl {
                PlayerGestureHud(kind: hudKind, level: gestureHudLevel)
                    .allowsHitTesting(false).transition(.opacity).zIndex(1.7)
            }
            // 长按加速：控制栏淡出后，顶部中央提示加速进行中；开始拖动时由 SeekDragBadge 接管。
            if session.holding {
                HoldSpeedBadge(speed: session.holdSpeed, portraitPlayer: !landscape, locked: session.lockedSpeed != nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).padding(.top, 8)
                    .allowsHitTesting(false).transition(.opacity).zIndex(2.5)
            } else if let notice = session.qualityNotice {
                Text(notice).font(.caption.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.black.opacity(0.68), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).padding(.top, 8)
                    .allowsHitTesting(false).transition(.opacity).zIndex(2.5)
                    .accessibilityIdentifier("player.qualityNotice")
            }
            if fullScreenOffered {
                GeometryReader { full in
                    let pictureHeight = min(full.size.height, full.size.width * session.videoSize.height / session.videoSize.width)
                    Button(action: enterFullScreen) {
                        Label("全屏观看", systemImage: "rotate.right").font(.footnote.weight(.medium))
                            .padding(.horizontal, 13).padding(.vertical, 8)
                            .background(effectiveAspectMode != .fit ? Color.black.opacity(0.55) : Color.white.opacity(0.14),
                                        in: RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain).accessibilityIdentifier("player.fullScreen")
                    .position(x: full.size.width / 2, y: (full.size.height + pictureHeight) / 2 + 30)
                }.ignoresSafeArea().zIndex(1.5).transition(.opacity)
            }
            LinearGradient(colors: [.black.opacity(0.52), .clear], startPoint: .top, endPoint: .bottom).frame(height: 128).frame(maxHeight: .infinity, alignment: .top).ignoresSafeArea().opacity(chromeHidden ? 0 : 1).allowsHitTesting(false)
            LinearGradient(colors: landscape ? [.clear, .black.opacity(0.74)] : [.clear, .black.opacity(0.68), .black.opacity(0.94)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: landscape ? min(geometry.size.height * 0.45, 280) : 154 + geometry.safeAreaInsets.bottom)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .ignoresSafeArea().opacity(chromeHidden ? 0 : 1).allowsHitTesting(false)
            VStack(spacing: 0) {
                chrome { topBar }
                    .padding(.horizontal, landscape ? 20 : 14)
                    .padding(.top, 6)
                Spacer(minLength: 10)
                if dragging || sliding || (!landscape && session.scrubbing) { EmptyView() }
                else if let error = session.error { errorPanel(error) }
                else if session.preparing {
                    if showsLoading { preparationPanel.allowsHitTesting(false) }
                }
                else if chromeHidden { EmptyView() }
                else if session.buffering || (!session.rendered && session.player != nil) {
                    if showsLoading { ProgressView().tint(.white).scaleEffect(1.4).allowsHitTesting(false) }
                }
                else if !session.isPlaying && session.player != nil {
                    Button(action: session.toggle) {
                        RoundedPlayIcon(size: 64)
                            .frame(width: 84, height: 84)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("继续播放").accessibilityIdentifier("player.resume")
                }
                Spacer(minLength: 10)
                if let end = session.endMessage { chrome { Text(end).font(.caption).foregroundStyle(.white.opacity(0.82)).padding(.bottom, 10) } }
                chrome {
                    if landscape {
                        landscapeBottomBar(width: geometry.size.width)
                            .padding(.horizontal, 12)
                    } else {
                        portraitBottomBar
                    }
                }
            }.zIndex(2)
                .allowsHitTesting(!sliding && !touchLocked).accessibilityHidden(touchLocked)
            if !surface.pipActive, touchLocked || (landscape && !chromeHidden && openLevel == nil) {
                PlayerTouchLock(locked: touchLocked, alwaysShow: voiceOver || switchControl, onToggle: toggleTouchLock)
                    .zIndex(3)
            }
            chrome { playerActions }
                .padding(.trailing, landscape && geometry.size.height < 312 ? 68 : 12)
                .padding(.bottom, landscape ? 96 : 114)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .opacity(openLevel == .volume ? 0 : 1)
                .allowsHitTesting(!sliding && !touchLocked && openLevel == nil)
                .accessibilityHidden(touchLocked || openLevel != nil)
                .zIndex(2.2)
            if showLevelControls {
                levelControls(in: geometry.size).zIndex(4)
            }
        }
        .animation(.easeOut(duration: 0.18), value: chromeHidden)
    }

    private func levelControls(in size: CGSize) -> some View {
        // Keep the buttons above the lock and action rail, with room for the slider above the seek bar.
        let top = max(58, min(size.height / 2 - 80, size.height - 255))
        let height = min(164, max(104, size.height - top - 96))
        return ZStack(alignment: .top) {
            if openLevel != nil {
                Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                    .onTapGesture { if touchingLevel == nil { openLevel = nil } }
                    .accessibilityHidden(true)
            }
            HStack(spacing: 0) {
                PlayerLevelButton(kind: .brightness, volume: volumeController, height: height,
                                  selection: $openLevel, touching: $touchingLevel)
                Spacer(minLength: 0)
                PlayerLevelButton(kind: .volume, volume: volumeController, height: height,
                                  selection: $openLevel, touching: $touchingLevel)
            }
            .padding(.horizontal, 12)
            .padding(.top, top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityAction(.escape) { openLevel = nil }
    }

    private func updatePlaybackBounds(_ size: CGSize) {
        pageHeight = max(size.height, 1)
        landscape = size.width > size.height
        wideWindow = size.width >= 640
    }

    private var videoGestures: some View {
        VideoGestureView(
            enabled: !touchLocked && !sliding && !playerPanelOpen && !usingLevelControl
                && (landscape || (scenePhase == .active && !surface.pipActive && !surface.pipStarting))
                && (!session.scrubbing || seekDragStart != nil),
            landscape: landscape,
            canSeek: session.player != nil && session.rendered && session.duration > 0 && session.error == nil,
            gestureSettings: model.playerGestures,
            tap: videoTapped,
            doubleTap: videoDoubleTapped,
            holdBegan: { seekDragAbandoned = false; session.beginHold() },
            holdEnded: session.endHold,
            toggleSpeedLock: session.toggleSpeedLock,
            dragChanged: dragChanged,
            dragEnded: dragEnded,
            dragCancelled: dragCancelled,
            seekBegan: { seekDragAbandoned = false; seekDragChanged(0) },
            seekChanged: seekDragChanged,
            seekEnded: seekDragEnded,
            seekCancelled: seekDragCancelled,
            landscapeVerticalBegan: landscapeVerticalBegan,
            landscapeVerticalChanged: landscapeVerticalChanged,
            landscapeVerticalEnded: landscapeVerticalEnded,
            landscapeVerticalCancelled: landscapeVerticalCancelled,
            pinched: { expand in
                guard !landscape else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    if expand {
                        let entering = !portraitImmersive || !cleanScreen
                        portraitImmersive = true
                        cleanScreen = true
                        if entering { session.showNotice("已进入竖屏沉浸，双指捏合退出") }
                    } else {
                        let wasImmersive = portraitImmersive
                        portraitImmersive = false
                        cleanScreen = false
                        if wasImmersive { session.showNotice("已退出竖屏沉浸") }
                    }
                }
            }
        )
        .accessibilityElement().accessibilityLabel("视频画面").accessibilityHint(videoGestureHint).accessibilityAddTraits(.isButton)
        .accessibilityAction { session.toggle() }
        .accessibilityAction(named: cleanScreen ? "退出清屏" : "清屏播放") { cleanScreen.toggle() }
        .accessibilityAction(named: "下一集") { session.next() }
        .accessibilityAction(named: "上一集") { session.previous() }
    }

    /// A tap toggles controls and a double tap anywhere pauses or resumes.
    private func videoTapped(at fraction: CGFloat) { cleanScreen.toggle() }

    private func videoDoubleTapped(at fraction: CGFloat) { if session.player != nil { session.toggle() } }

    // Hold until 2×, then drag sideways to move the progress: the 2× ends, the time shows in the middle and the jump
    // happens on release. Direct landscape seeks share the same preview and commit on release.
    private func seekDragChanged(_ fraction: CGFloat) {
        guard !seekDragAbandoned else { return }
        if seekDragStart == nil {
            // At hold speed, the last half-second progress tick can be a full second behind.
            let start = landscape ? session.position : session.currentPlaybackPosition
            guard session.beginDragSeek() else { return }
            seekDragStart = start
        }
        guard let start = seekDragStart else { return }
        session.previewPosition = PlayerSession.dragSeekTarget(start: start, duration: session.duration, fraction: Double(fraction))
    }

    private func seekDragEnded(_ fraction: CGFloat) {
        seekDragAbandoned = false
        guard let start = seekDragStart else { return }
        session.previewPosition = PlayerSession.dragSeekTarget(start: start, duration: session.duration, fraction: Double(fraction))
        seekDragStart = nil
        session.endDragSeek(from: start, commit: true)
    }

    private func seekDragCancelled() {
        if seekDragStart == nil, seekDragAbandoned { seekDragAbandoned = false }
        guard let start = seekDragStart else { return }
        seekDragStart = nil
        session.endDragSeek(from: start, commit: false)
    }

    private func landscapeVerticalBegan(_ kind: LandscapeGestureKind) {
        guard landscape, !touchLocked, !surface.pipActive, seekDragStart == nil, !session.holding else { return }
        gestureHudHideTask?.cancel()
        gestureHudHideTask = nil
        let start: Double
        switch kind {
        case .brightness:
            start = SystemBrightnessController.currentLevel()
        case .volume:
            volumeController.beginGesture()
            start = volumeController.currentLevel()
        case .horizontalSeek, .switchEpisode:
            return
        }
        verticalGestureStart = start
        verticalGestureActive = true
        gestureHudKind = kind
        gestureHudLevel = start
    }

    private func landscapeVerticalChanged(_ kind: LandscapeGestureKind, _ totalDy: CGFloat) {
        guard verticalGestureActive, landscape, !touchLocked else { return }
        let next = PlayerGestureRules.adjustedVerticalLevel(
            startLevel: verticalGestureStart,
            totalDy: Double(totalDy),
            containerHeight: Double(max(pageHeight, 1)),
            maxSpan: 360
        )
        let applied: Double
        switch kind {
        case .brightness:
            applied = SystemBrightnessController.setLevel(next)
        case .volume:
            applied = volumeController.setLevel(next, relativeTo: verticalGestureStart)
        case .horizontalSeek, .switchEpisode:
            return
        }
        gestureHudKind = kind
        gestureHudLevel = applied
    }

    private func landscapeVerticalEnded() {
        guard verticalGestureActive else { return }
        let wasVolume = gestureHudKind == .volume
        verticalGestureActive = false
        if wasVolume { volumeController.endGesture() }
        scheduleGestureHudHide()
    }

    private func landscapeVerticalCancelled() {
        let wasVolume = gestureHudKind == .volume
        verticalGestureActive = false
        if wasVolume { volumeController.endGesture() }
        scheduleGestureHudHide()
    }

    private func scheduleGestureHudHide() {
        gestureHudHideTask?.cancel()
        gestureHudHideTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled, !verticalGestureActive else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                gestureHudKind = nil
            }
        }
    }

    private func clearLandscapeGestureHud() {
        gestureHudHideTask?.cancel()
        gestureHudHideTask = nil
        if gestureHudKind == .volume { volumeController.endGesture() }
        verticalGestureActive = false
        gestureHudKind = nil
    }

    private func openDetail() {
        resumeAfterDetail = session.playbackRequested ? session.pauseTemporarily() : nil
        showMenu(.detail)
    }

    private func detailClosed() {
        // Playing an episode from the detail page replaces this player, so nothing resumes behind the new one.
        if session.app.playback?.id == requestID { session.resumeIfUnchanged(resumeAfterDetail) }
        resumeAfterDetail = nil
    }

    private func openComments() {
        guard !dragging, !sliding, !playerPanelOpen else { return }
        session.endHold()
        clearLandscapeGestureHud()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            commentsVisible = true
        }
    }

    private func closeComments() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            commentsVisible = false
        }
    }

    private var videoGestureHint: String {
        let action = session.playbackRequested ? "暂停" : "继续播放"
        return "双击" + action + "，可通过辅助功能操作切换上一集或下一集"
    }

    private var autoHideKey: String { "\(landscape)-\(cleanScreen)-\(session.isPlaying)-\(session.scrubbing)-\(verticalGestureActive)-\(dragging || sliding)-\(playerPanelOpen)-\(usingLevelControl)-\(touchLocked)-\(voiceOver || switchControl)" }

    private func toggleTouchLock() {
        let current = InterfaceOrientationLock.mask
        let target: UIInterfaceOrientationMask
        if let previous = orientationBeforeTouchLock {
            orientationBeforeTouchLock = nil
            target = previous
        } else {
            orientationBeforeTouchLock = current
            target = .landscape
        }
        if target != current {
            InterfaceOrientationLock.lock(target, rotate: false)
        }
    }

    /// 全屏观看 holds landscape; leaving it holds portrait until the player closes, even with the phone held sideways.
    private func enterFullScreen() { InterfaceOrientationLock.lock(.landscape, rotate: true) }
    private var manuallyFullScreen: Bool { landscape && (orientationBeforeTouchLock ?? InterfaceOrientationLock.mask) == .landscape }
    private func exitFullScreen() { InterfaceOrientationLock.lock(.portrait, rotate: true) }

    /// Controls fade out with the screen and stop taking touches and VoiceOver focus.
    private func chrome(@ViewBuilder content: () -> some View) -> some View {
        content().opacity(chromeHidden ? 0 : 1).allowsHitTesting(!chromeHidden).accessibilityHidden(chromeHidden)
    }

    // MARK: Episode paging

    /// The episode whose page fills most of the screen, so labels change half-way through a drag like a pager.
    private var visibleEpisode: Episode {
        let episodes = session.detail.episodes
        if dragOffset <= -pageHeight / 2 { return episodes[min(slideTarget ?? session.index + 1, episodes.count - 1)] }
        if dragOffset >= pageHeight / 2 { return episodes[max(slideTarget ?? session.index - 1, 0)] }
        return session.episode
    }

    private func pages(height: CGFloat) -> some View {
        let count = session.detail.episodes.count
        let above = slideTarget.flatMap { $0 < session.index ? $0 : nil } ?? session.index - 1
        let below = slideTarget.flatMap { $0 > session.index ? $0 : nil } ?? session.index + 1
        return ZStack {
            if above >= 0 { neighbourPage(above).offset(y: dragOffset - height) }
            currentPage(height: height).offset(y: dragOffset)
            if below < count { neighbourPage(below).offset(y: dragOffset + height) }
        }.frame(maxWidth: .infinity).frame(height: height).clipped()
    }

    private func currentPage(height: CGFloat) -> some View {
        ZStack {
            Color.black
            PlayerSurfaceView(surface: surface, aspectMode: effectiveAspectMode)
            if effectiveAspectMode == .fit, !landscape, !commentsVisible, !surface.pipActive, !surface.pipStarting,
               scenePhase == .active, session.rendered, session.error == nil,
               session.videoSize.height > session.videoSize.width,
               let player = session.player, let item = player.currentItem {
                PortraitVideoBackdrop(player: player, item: item, videoSize: session.videoSize,
                                      pausedAt: session.isPlaying ? nil : session.position)
                    .id(ObjectIdentifier(item))
            }
            // 弹幕在画面之上、手势层之下：开关和设置都不影响单击、双击与长按手势。
            // 带子从顶部开始（竖屏让出顶栏和底部控制，横屏保留窄顶距），底部信息区不受影响。
            if model.danmaku.enabled, !session.offlineOnly, !surface.pipActive, session.duration > 0 {
                let headerPad: CGFloat = landscape ? 5 : max(80, playerInsets.top + 48)
                let footerPad: CGFloat = landscape || commentsVisible ? 0 : playerInsets.bottom + 124
                let usableHeight = max(0, height - headerPad - footerPad)
                let band = usableHeight * CGFloat(DanmakuPrefs.coverageFraction(model.danmaku.coverage))
                let slack = CGFloat(18 * DanmakuPrefs.fontScale(model.danmaku.font)) * 0.8
                if band > 0 {
                    DanmakuOverlay(seriesID: session.detail.drama.id, episodeID: session.episode.id,
                        durationSeconds: session.duration, player: session.player,
                        settings: model.danmaku, bandHeight: band)
                        .frame(maxWidth: .infinity)
                        .frame(height: min(band + slack, usableHeight))
                        .padding(.top, headerPad)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            // Fade the picture in once its first frame is on screen; keep the last frame visible during seamless transitions.
            Color.black.opacity((session.rendered || session.seamlessTransition) ? 0 : 1)
                .animation(session.rendered ? Animation.easeOut(duration: 0.24) : nil, value: session.rendered)
            if !session.rendered && !session.seamlessTransition && (dragging || sliding) { EpisodePlaceholder(number: session.episode.index, title: session.detail.drama.title) }
            if surface.pipActive {
                VStack(spacing: 10) { Image(systemName: "pip").font(.system(size: 34)); Text("正在小窗播放").font(.subheadline) }.foregroundStyle(.white.opacity(0.6))
            }
        }
    }

    private func neighbourPage(_ index: Int) -> some View {
        ZStack { Color.black; EpisodePlaceholder(number: session.detail.episodes[index].index, title: session.detail.drama.title) }
    }

    private func dragChanged(_ translation: CGFloat, _ inLandscape: Bool) {
        guard inLandscape == landscape, !sliding, canDragEpisode else { return }
        if !dragging { dragging = true; session.holdForGesture() }
        let atFirst = session.index == 0 && translation > 0
        let atLast = session.index + 1 >= session.detail.episodes.count && translation < 0
        dragOffset = atFirst || atLast ? translation * 0.28 : translation
    }

    private func dragEnded(_ dx: CGFloat, _ dy: CGFloat, _ velocity: CGFloat, _ inLandscape: Bool) {
        guard dragging else { return }
        guard inLandscape == landscape, canDragEpisode else { dragCancelled(); return }
        let direction = inLandscape
            ? PlayerGestureRules.episodeDirection(translation: dy, velocity: velocity, height: pageHeight)
            : PlayerGestureRules.portraitEpisodeDirection(dx: dx, dy: dy, velocity: velocity, height: pageHeight)
        let target = session.index + direction
        if direction != 0, session.detail.episodes.indices.contains(target) {
            dragging = false
            commitSlide(to: target)
            return
        }
        dragCancelled()
        if direction == 1 { session.next() } else if direction == -1 { session.previous() }
    }

    private func dragCancelled() {
        guard dragging else { return }
        dragging = false
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { dragOffset = 0 }
        if scenePhase == .active || surface.pipActive || model.backgroundPlayback { session.releaseGesture() }
    }

    /// Programmatic changes slide in portrait and switch in place in landscape, comments, and PiP.
    private func slide(to target: Int) {
        guard !sliding, !dragging, target != session.index, session.detail.episodes.indices.contains(target) else { return }
        // Keep playback in the same region while comments are open or the video is in full screen or PiP.
        if landscape || surface.pipActive || commentsVisible { session.load(index: target, startAt: 0); return }
        session.holdForGesture()
        commitSlide(to: target)
    }

    private func commitSlide(to target: Int) {
        let destination = target > session.index ? -pageHeight : pageHeight
        let duration = 0.32
        let animation = Animation.easeInOut(duration: duration)
        sliding = true
        slideTarget = target
        if #available(iOS 17, *) {
            withAnimation(animation) { dragOffset = destination } completion: {
                finishSlide(to: target)
            }
        } else {
            withAnimation(animation) { dragOffset = destination }
            // The animation completion overload starts with iOS 17. Keep the same slide duration on iOS 16.
            slideCompletionTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(duration))
                guard !Task.isCancelled else { return }
                slideCompletionTask = nil
                finishSlide(to: target)
            }
        }
    }

    private func finishSlide(to target: Int) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            session.load(index: target, startAt: 0)
            dragOffset = 0
            slideTarget = nil
            sliding = false
        }
        if (scenePhase != .active || UIApplication.shared.applicationState == .background) && !model.backgroundPlayback {
            session.suspend()
        }
    }

    @ViewBuilder
    private var topBar: some View {
        if landscape {
            landscapeTopBar
        } else {
            portraitTopBar
        }
    }

    private var portraitTopBar: some View {
        HStack(spacing: 6) {
            Button { session.stop(); dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.headline.weight(.semibold)).frame(width: 36, height: 36)
                    .playerCapsule().frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("关闭播放器")

            Text("第 \(visibleEpisode.index) 集")
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.75)
                .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("player.episodeLabel")

            SleepTimerBadge(timer: session.sleepTimer) {
                moreSubview = .timer
                showMenu(.more)
            }

            PlaybackSoundButton(identifier: "player.sound", hidden: chromeHidden) { symbol in
                Image(systemName: symbol).font(.headline.weight(.semibold)).frame(width: 36, height: 36)
                    .playerCapsule().frame(width: 44, height: 44).contentShape(Rectangle())
            }

            Button {
                moreSubview = .main
                showMenu(.more)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.title3.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .playerCapsule()
                    .overlay(alignment: .topTrailing) {
                        if model.backgroundPlayback {
                            Circle().fill(Color(hex: 0xF08058)).frame(width: 8, height: 8)
                                .accessibilityIdentifier("player.backgroundBadge")
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多设置")
            .accessibilityValue(model.backgroundPlayback ? "后台播放已开启" : "")
            .accessibilityIdentifier("player.more")
        }
        .buttonStyle(.plain)
    }

    private var landscapeTopBar: some View {
        HStack(alignment: .center, spacing: 8) {
            Button { if manuallyFullScreen { exitFullScreen() } else { session.stop(); dismiss() } } label: { Image(systemName: "chevron.left").font(.title3.weight(.semibold)).frame(width: 40, height: 44).background(.black.opacity(0.18), in: Circle()) }.accessibilityLabel(manuallyFullScreen ? "退出全屏" : "关闭播放器")
            Button(action: openDetail) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 3) { Text(session.detail.drama.title).font(.subheadline.weight(.semibold)).lineLimit(1); Image(systemName: "chevron.right").font(.caption2.weight(.bold)).foregroundStyle(.white.opacity(0.6)) }
                    Text("第 \(visibleEpisode.index) 集 / \(session.detail.episodeCountLabel())").font(.caption).foregroundStyle(.white.opacity(0.7))
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.accessibilityLabel("\(session.detail.drama.title)，第 \(visibleEpisode.index) 集").accessibilityHint("打开短剧详情").accessibilityIdentifier("player.dramaTitle")
            PlayerSystemStatusView()
            PlaybackSoundButton(identifier: "player.sound", hidden: chromeHidden) { symbol in
                Image(systemName: symbol).font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            Button { showMenu(.episodes) } label: {
                HStack(spacing: 3) {
                    Text("选集").font(.subheadline.weight(.semibold))
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                }
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 48, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityIdentifier("player.episodes")
            if surface.pipPossible {
                Button { if surface.pipActive { surface.stopPictureInPicture() } else { surface.startPictureInPicture() } } label: { Image(systemName: surface.pipActive ? "pip.exit" : "pip.enter").font(.title3).frame(width: 40, height: 44) }.accessibilityLabel(surface.pipActive ? "退出小窗" : "小窗播放").accessibilityIdentifier("player.pip")
            }
            Button {
                moreSubview = .main
                showMenu(.more)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.title3.weight(.semibold))
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多设置")
            .accessibilityIdentifier("player.more")
        }.buttonStyle(.plain)
    }

    private func landscapeQuality(compact: Bool) -> some View {
        let automatic = session.downloadedDefinition == nil && model.playbackQuality.isEmpty
        return Menu {
            if session.downloadedDefinition != nil {
                Section("切换到在线播放") {
                    ForEach(PlaybackQuality.options, id: \.self) { quality in
                        Button(PlaybackQuality.label(quality)) { session.setQuality(quality) }
                    }
                }
            } else {
                Picker("清晰度", selection: Binding(get: { model.playbackQuality }, set: { session.setQuality($0) })) {
                    ForEach(PlaybackQuality.options, id: \.self) { quality in
                        Text(PlaybackQuality.label(quality)).tag(quality)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(automatic ? "清晰度" : session.qualityLabel)
                    .font(.system(size: compact ? 13 : 14, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.75)
                Image(systemName: "chevron.up").font(.system(size: 11, weight: .semibold))
            }
            .frame(minHeight: 48).contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .frame(width: session.downloadedDefinition == nil ? (compact ? 64 : 78) : (compact ? 98 : 120))
        .accessibilityLabel("清晰度")
        .accessibilityValue(session.qualityLabel)
        .accessibilityIdentifier("player.quality")
    }

    private var playerActions: some View {
        let favorited = model.isFavorite(session.detail.drama)
        let favoriteBusy = model.isFavoriteBusy(session.detail.drama)
        let initial = initialFavorite ?? favorited
        let favoriteDelta: Int64 = (favorited && !initial) ? 1 : ((!favorited && initial) ? -1 : 0)
        let baseFavorites = session.detail.favorites
        let displayFavorites = baseFavorites > 0 ? max(0, baseFavorites + favoriteDelta) : 0
        let favoriteText = SeriesMetricFormat.railCount(displayFavorites, fallback: favorited ? "已收藏" : "收藏")
        let currentEpisodeCommentCount = session.detail.episodes.indices.contains(session.index)
            ? session.detail.episodes[session.index].commentCount
            : 0
        let commentText = SeriesMetricFormat.railCount(currentEpisodeCommentCount, fallback: "评论")
        return VStack(spacing: 7) {
            Button { model.toggleFavorite(session.detail.drama) } label: {
                VStack(spacing: 3) {
                    if favoriteBusy {
                        ProgressView().tint(.white).frame(height: 28)
                    } else {
                        Image(systemName: favorited ? "star.fill" : "star")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(favorited ? .yellow : .white)
                            .frame(height: 28)
                    }
                    Text(favoriteText)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }.frame(minHeight: 48).frame(width: 52).contentShape(Rectangle())
            }
            .disabled(favoriteBusy)
            .accessibilityLabel(favorited ? "取消收藏" : "收藏")
            .accessibilityIdentifier("player.favorite")

            Button(action: openComments) {
                VStack(spacing: 3) {
                    Image(systemName: "bubble.left").font(.system(size: 24, weight: .semibold)).frame(height: 28)
                    Text(commentText)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }.frame(minHeight: 48).frame(width: 52).contentShape(Rectangle())
            }
            .accessibilityLabel("本集评论")
            .accessibilityIdentifier("player.episodeComments")
        }
        .shadow(color: .black.opacity(0.65), radius: 4, y: 1)
        .buttonStyle(.plain)
        .onAppear { initialFavorite = model.isFavorite(session.detail.drama) }
        .onChange(of: session.detail.drama.id) { _ in initialFavorite = model.isFavorite(session.detail.drama) }
    }

    private var preparationPanel: some View {
        VStack(spacing: 15) { ProgressView().tint(.white).scaleEffect(1.2); Text(session.stage).font(.subheadline); Text("正在准备首帧，无需等待整集下载").font(.caption2).foregroundStyle(.white.opacity(0.5)) }.padding(25).background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 20))
    }

    private func errorPanel(_ message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.circle").font(.largeTitle)
            Text(message).font(.subheadline).multilineTextAlignment(.center).lineLimit(5)
            HStack(spacing: 15) {
                Button(session.retrySeconds.map { "重试（\($0) 秒）" } ?? "重试", action: session.retry)
                    .monospacedDigit().buttonStyle(.borderedProminent).tint(Color(hex: 0xC94426))
                Button("选择其他集") { session.pause(); showMenu(.episodes) }.buttonStyle(.bordered)
            }
            if session.retrySeconds != nil {
                Button("取消自动重试", action: session.pause).font(.footnote)
            }
        }.padding(25).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 20))
    }

    private var danmakuButton: some View {
        Button {
            var next = model.danmaku
            next.enabled.toggle()
            session.app.setDanmaku(next)
        } label: {
            DanmakuGlyph(enabled: model.danmaku.enabled)
        }
        .accessibilityLabel(model.danmaku.enabled ? "关闭弹幕" : "开启弹幕")
        .accessibilityIdentifier("player.danmaku")
    }

    private var speedButton: some View {
        let label = PlaybackSpeed.label(session.effectiveSpeed)
        return Button { speedsVisible = true } label: {
            Text(label).font(.subheadline.weight(.semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6).padding(.horizontal, 3)
        }
        .accessibilityLabel("播放倍速")
        .accessibilityValue(label)
        .accessibilityIdentifier("player.speed")
    }

    private func portraitEpisodePicker(width: CGFloat) -> some View {
        let available = width / controlScale
        let compact = available < 208
        let count = session.detail.episodeCountLabel()
        let label = compact ? count.replacingOccurrences(of: " ", with: "") : count
        return Button { showMenu(.episodes) } label: {
            HStack(spacing: 6) {
                if !compact {
                    Image(systemName: "list.bullet").foregroundStyle(Color.playerControlAccent)
                }
                Text(available < 106 ? "选集" : "选集 · \(label)")
                    .font(.system(size: (compact ? 13 : 14) * controlScale, weight: .medium))
                    .lineLimit(1).minimumScaleFactor(0.72)
                Spacer(minLength: 0)
                if available >= 156 || (available >= 70 && available < 106) {
                    Image(systemName: "chevron.up").font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .padding(.horizontal, compact ? 8 : 12)
        }
        .accessibilityLabel("选集，第 \(visibleEpisode.index) 集，\(count)")
        .accessibilityIdentifier("player.episodes")
    }

    private var portraitBottomBar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: openDetail) {
                HStack(spacing: 5) {
                    Text(session.detail.drama.title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    Image(systemName: "chevron.right").font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
                .shadow(color: .black.opacity(0.65), radius: 4)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(session.detail.drama.title)，第 \(visibleEpisode.index) 集")
            .accessibilityHint("打开短剧详情")
            .accessibilityIdentifier("player.dramaTitle")
            .padding(.leading, 16).padding(.trailing, 72)

            PlayerSeekBar(session: session, landscape: false).padding(.horizontal, 10)
            GeometryReader { geo in
                let actionWidth = min(64, max(48, geo.size.width / 4))
                let reserved = (actionWidth + 8) * (session.offlineOnly ? 1 : 2)
                HStack(spacing: 8) {
                    portraitEpisodePicker(width: geo.size.width - reserved)
                    if !session.offlineOnly { danmakuButton.frame(width: actionWidth) }
                    speedButton.frame(width: actionWidth)
                }
                .buttonStyle(PlayerActionStyle(portrait: true))
            }
            .frame(height: 48)
            .padding(.horizontal, 16)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .padding(.bottom, 4)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private func landscapeBottomBar(width: CGFloat) -> some View {
        let compact = width < 510
        let hitSize: CGFloat = width < 400 ? 44 : 48
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(timeLabel(session.scrubbing ? session.previewPosition : session.position))
                    .foregroundStyle(.white.opacity(0.9)).frame(minWidth: 40)
                PlayerSeekBar(session: session, landscape: true)
                Text(timeLabel(session.duration)).foregroundStyle(.white.opacity(0.62)).frame(minWidth: 40)
            }
            .font(.caption.monospacedDigit()).lineLimit(1).padding(.horizontal, 12)
            HStack(spacing: 0) {
                Button(action: session.toggle) {
                    Image(systemName: session.playbackRequested ? "pause.fill" : "play.fill").font(.system(size: 22))
                }
                .frame(width: hitSize).disabled(session.player == nil)
                .accessibilityLabel(session.playbackRequested ? "暂停" : "播放")
                Button(action: session.next) {
                    Image(systemName: "forward.end.fill").font(.system(size: 20))
                }
                .frame(width: hitSize).disabled(session.index + 1 >= session.detail.episodes.count)
                .accessibilityLabel("下一集")
                Spacer(minLength: 0)
                HStack(spacing: compact ? 2 : 5) {
                    if !session.offlineOnly {
                        danmakuButton.frame(width: hitSize)
                        Button { showMenu(.danmaku) } label: { DanmakuGlyph(enabled: true, settings: true) }
                            .frame(width: hitSize)
                            .accessibilityLabel("弹幕设置")
                            .accessibilityIdentifier("player.danmakuSettings")
                        Rectangle().fill(.white.opacity(0.21)).frame(width: 1, height: 17)
                        landscapeQuality(compact: compact)
                    }
                    speedButton.frame(width: 52)
                }
                Button(action: exitFullScreen) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left").font(.system(size: 20, weight: .medium))
                }
                .frame(width: hitSize)
                .accessibilityLabel("退出全屏").accessibilityIdentifier("player.exitFullScreen")
            }
            .buttonStyle(PlayerActionStyle(portrait: false))
        }
        .padding(.bottom, 4)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    // Choose the presentation at open time. Resizing an open drawer keeps its current subpage
    // and any pending input, and never replaces the underlying playback surface.
    private func showMenu(_ panel: MenuPanel) {
        session.endHold()
        clearLandscapeGestureHud()
        if landscape || wideWindow { drawer = panel }
        else { sheet = panel }
    }

    private func dismissMenu() {
        if drawer != nil {
            drawer = nil
            menuClosed()
        } else {
            sheet = nil
        }
    }

    private func menuClosed() {
        if resumeAfterDetail != nil { detailClosed() }
        if pendingSeason != nil { startPendingSeason() }
    }

    @ViewBuilder private func menuContent(_ panel: MenuPanel) -> some View {
        switch panel {
        case .episodes: episodeSheet
        case .danmaku: danmakuSheet
        case .more: moreSheet
        case .detail: detailSheet
        }
    }

    private var menuOverlay: some View {
        GeometryReader { geometry in
            let side = landscape || wideWindow
            ZStack(alignment: .bottomTrailing) {
                if let drawer {
                    Button(action: dismissMenu) {
                        Color.black.opacity(side ? 0 : 0.22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .ignoresSafeArea()
                    .accessibilityLabel("收起面板")
                    .accessibilityIdentifier("player.drawer.dismiss")
                    .transition(.opacity)
                    menuContent(drawer)
                        .frame(width: side ? menuWidth(geometry.size.width) : geometry.size.width,
                               height: geometry.size.height * (side ? 1 : 0.75))
                        .background(Color(hex: 0x18181C))
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .shadow(color: .black.opacity(0.3), radius: 18)
                        .accessibilityAddTraits(.isModal)
                        .accessibilityAction(.escape, dismissMenu)
                        .transition(reduceMotion ? .opacity : .move(edge: side ? .trailing : .bottom))
                        .zIndex(1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: drawer)
        }
        .allowsHitTesting(drawer != nil)
    }

    private func startPendingSeason() {
        guard let pendingSeason else { return }
        self.pendingSeason = nil
        guard model.playback?.id == requestID, pendingSeason.owner == account.playbackToken,
              !session.offlineOnly, !surface.pipActive, !surface.pipStarting else { return }
        // Save this season against its own drama before looking up the new season's progress.
        session.stop()
        model.play(pendingSeason.detail)
    }

    private var episodeSheet: some View {
        NavigationStack {
            EpisodeSelectionGrid(model: model, detail: session.detail, selected: session.index,
                                 inPlayer: true, offlineOnly: session.offlineOnly, selectSeason: { detail in
                pendingSeason = SeasonPlayback(detail: detail, owner: account.playbackToken)
                dismissMenu()
            }) { index in
                dismissMenu()
                if index != session.index { session.go(to: index) }
                else if session.error != nil { session.retry() }
            }
            .navigationTitle(session.detail.episodeCountLabel("全部"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成", action: dismissMenu) } }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible).preferredColorScheme(.dark)
    }

    private func commentsPanel(side: Bool) -> some View {
        let episode = session.episode
        return EpisodeCommentsPanel(seriesID: session.detail.drama.id, episodeID: episode.id,
                                    episodeNumber: episode.index, side: side, onClose: closeComments)
            .id(episode.id)
            .environmentObject(model)
            .environmentObject(library)
    }

    /// The same page the library and home open, themed like them rather than like the dark player.
    private var detailSheet: some View {
        NavigationStack {
            DetailView(drama: session.detail.drama)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成", action: dismissMenu) } }
        }.environment(\.colorScheme, session.app.isDark ? .dark : .light).preferredColorScheme(session.app.isDark ? .dark : .light)
        .presentationDragIndicator(.visible)
    }

    private var moreSheet: some View {
        PlayerMoreSheet(
            model: model,
            session: session,
            sleepTimer: session.sleepTimer,
            pipPossible: surface.pipPossible,
            pipActive: surface.pipActive,
            portraitImmersive: !landscape && portraitImmersive,
            isPortrait: !landscape,
            subview: $moreSubview,
            onTogglePiP: {
                if surface.pipActive { surface.stopPictureInPicture() }
                else { surface.startPictureInPicture() }
            },
            onCleanScreen: {
                if landscape {
                    cleanScreen = true
                } else {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if portraitImmersive {
                            portraitImmersive = false
                            cleanScreen = false
                            session.showNotice("已退出竖屏沉浸")
                        } else {
                            portraitImmersive = true
                            cleanScreen = true
                            session.showNotice("已进入竖屏沉浸，双指捏合退出")
                        }
                    }
                }
            },
            onDismiss: dismissMenu
        )
        .presentationDetents([.height(moreSubview == .main || moreSubview == .timer ? 500 : 410), .large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }

    private var danmakuSheet: some View {
        NavigationStack { DanmakuSettingsPanel(model: session.app)
            .navigationTitle("弹幕设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成", action: dismissMenu) } }
        }.presentationDetents([.height(415), .large]).presentationDragIndicator(.visible).preferredColorScheme(.dark)
    }
}

private struct SeasonPlayback {
    let detail: DramaDetail
    let owner: UUID
}

/// Both library channels can open a picker without starting the player or touching watch progress.
struct LibraryEpisodeSheet: View {
    let drama: Drama
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var account = AccountService.shared
    @State private var detail: DramaDetail?
    @State private var error: String?
    @State private var attempt = 0
    @State private var pendingIndex: Int?
    @State private var pendingSeason: SeasonPlayback?

    var body: some View {
        NavigationStack {
            Group {
                if let detail {
                    let selected = model.visibleHistory.first { $0.id == drama.id }?.resumeIndex(in: detail.episodes) ?? 0
                    EpisodeSelectionGrid(model: model, detail: detail, selected: selected, inPlayer: false, selectSeason: { season in
                        pendingSeason = SeasonPlayback(detail: season, owner: account.playbackToken)
                        dismiss()
                    }) { index in
                        pendingIndex = index
                        dismiss()
                    }
                } else if let error {
                    FailureView(message: error) { attempt += 1 }.padding(20)
                } else {
                    ProgressView("正在获取选集…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .appBackground(model.appearance)
            .navigationTitle(detail?.episodeCountLabel("全部") ?? "选集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task(id: attempt) {
            error = nil
            let owner = account.historyOwner
            do {
                let loaded = try await model.libraryDetail(drama)
                guard !Task.isCancelled, owner == account.historyOwner else { return }
                model.updateFollowingDetail(loaded)
                detail = loaded
            } catch {
                if !Task.isCancelled { self.error = friendlyError(error) }
            }
        }
        .onChange(of: account.historyOwner) { _ in pendingIndex = nil; pendingSeason = nil; dismiss() }
        .onDisappear {
            // Wait for the sheet to close before the root presents its full-screen player.
            if let pendingSeason {
                self.pendingSeason = nil
                if account.playbackToken == pendingSeason.owner { model.playFromLibrary(pendingSeason.detail) }
                return
            }
            guard let detail, let index = pendingIndex else { return }
            pendingIndex = nil
            model.playFromLibrary(detail, index: index)
        }
    }
}

private struct EpisodeSelectionGrid: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var library = LibraryStore.shared
    let detail: DramaDetail
    let selected: Int
    let inPlayer: Bool
    var offlineOnly = false
    let selectSeason: (DramaDetail) -> Void
    let select: (Int) -> Void
    @ObservedObject private var account = AccountService.shared
    @State private var related: [RelatedWork] = []

    var body: some View {
        let colors = inPlayer ? AppTheme.immersive.colors(dark: true) : model.appearance
        let unselectedBackground = inPlayer ? Color.white.opacity(0.08) : colors.surface
        let baseline = model.followingEntry(for: detail.drama.id)?.baseline
        let history = library.visibleHistory(owner: account.historyOwner, cloud: account.history).first { $0.id == detail.drama.id }
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text(detail.drama.title).font(.headline).foregroundStyle(colors.ink).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if detail.episodes.indices.contains(selected) {
                        Text("第 \(detail.episodes[selected].index) 集").font(.caption)
                            .foregroundStyle(colors.muted).fixedSize()
                    }
                }
                if !offlineOnly {
                    SeasonSelector(model: model, detail: detail, works: related, colors: colors, onPlay: selectSeason)
                        .id(detail.drama.id)
                    FollowSeriesRow(model: model, detail: detail, colors: colors)
                        .id(account.historyOwner)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 49), spacing: 10)], spacing: 12) {
                    ForEach(Array(detail.episodes.enumerated()), id: \.element.id) { index, episode in
                        let current = index == selected
                        let played = !current && history?.hasPlayed(episode) == true
                        Button { select(index) } label: {
                            Text("\(episode.index)").font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity).frame(height: 48)
                                .foregroundStyle(current ? Color.white : (played ? colors.muted : colors.ink))
                                .background(current ? Color(hex: 0xC94426) : unselectedBackground, in: RoundedRectangle(cornerRadius: 11))
                        }
                        .buttonStyle(.plain)
                        .episodeMarker(episode, played: played, newAfter: baseline, color: current ? .white : colors.accent)
                    }
                }
            }
            .padding(20)
        }
        .background(inPlayer ? Color(hex: 0x171719) : colors.background)
        .task(id: detail.drama.id) {
            if !offlineOnly { await loadRelatedWorks(for: detail.drama.id, into: $related) }
        }
    }
}

private struct SeekDragBadge: View {
    let target: Double
    let duration: Double
    let delta: Double
    var body: some View {
        VStack(spacing: 4) {
            Text("\(timeLabel(target)) / \(timeLabel(duration))").font(.title3.weight(.semibold).monospacedDigit())
            Text("\(delta >= 0 ? "快进" : "快退") \(Int(abs(delta))) 秒").font(.caption).foregroundStyle(.white.opacity(0.75))
        }.padding(.horizontal, 20).padding(.vertical, 12).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine).accessibilityIdentifier("player.dragSeek")
    }
}

private struct EpisodePlaceholder: View {
    let number: Int
    let title: String
    var body: some View {
        VStack(spacing: 6) {
            Text("第 \(number) 集").font(.system(size: 20, weight: .semibold)).foregroundStyle(.white.opacity(0.78))
            Text(title).font(.system(size: 13)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
        }.padding(.horizontal, 40).accessibilityHidden(true)
    }
}

/// Use the original touch in window coordinates even when the controls fade or the finger drifts.
private final class PortraitHoldRecognizer: UILongPressGestureRecognizer {
    private(set) var origin: CGPoint?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard origin == nil, touches.count == 1, let finger = touches.first else {
            state = state == .possible ? .failed : .cancelled
            return
        }
        origin = finger.location(in: nil)
        super.touchesBegan(touches, with: event)
    }

    override func reset() {
        origin = nil
        super.reset()
    }
}

private struct VideoGestureView: UIViewRepresentable {
    let enabled: Bool
    let landscape: Bool
    let canSeek: Bool
    let gestureSettings: PlayerGestureSettings
    /// Where the tap landed across the picture, 0 at the left edge and 1 at the right.
    let tap: (CGFloat) -> Void
    let doubleTap: (CGFloat) -> Void
    let holdBegan: () -> Void
    let holdEnded: () -> Void
    let toggleSpeedLock: () -> Bool
    let dragChanged: (CGFloat, Bool) -> Void
    let dragEnded: (CGFloat, CGFloat, CGFloat, Bool) -> Void
    let dragCancelled: () -> Void
    /// A sideways drag as a fraction of the width, negative to the left.
    let seekBegan: () -> Void
    let seekChanged: (CGFloat) -> Void
    let seekEnded: (CGFloat) -> Void
    let seekCancelled: () -> Void
    /// Landscape vertical swipe for brightness or volume.
    let landscapeVerticalBegan: (LandscapeGestureKind) -> Void
    let landscapeVerticalChanged: (LandscapeGestureKind, CGFloat) -> Void
    let landscapeVerticalEnded: () -> Void
    let landscapeVerticalCancelled: () -> Void
    /// true for fingers moving apart, false for fingers moving together. Fires once per gesture.
    let pinched: (Bool) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .clear
        let hold = landscape
            ? UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
            : PortraitHoldRecognizer(target: context.coordinator, action: #selector(Coordinator.portraitHeld(_:)))
        hold.minimumPressDuration = 0.35
        hold.allowableMovement = landscape ? 18 : 8
        hold.delegate = context.coordinator
        // A single tap waits for the double tap to fail (about a quarter second), so a double tap does not also toggle the controls.
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:))); doubleTap.numberOfTapsRequired = 2; doubleTap.require(toFail: hold)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:))); tap.require(toFail: hold); tap.require(toFail: doubleTap)
        // Portrait vertical pan drives episode paging; landscape pan follows the configured action.
        // Hold and pan are mutually exclusive via delegate checks so 2× acceleration and drag gestures never overlap.
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.panned(_:))); pan.maximumNumberOfTouches = 1; pan.delegate = context.coordinator
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinchChanged(_:)))
        context.coordinator.holdRecognizer = hold
        context.coordinator.panRecognizer = pan
        let recognizers: [UIGestureRecognizer] = [hold, doubleTap, tap, pan, pinch]
        recognizers.forEach { $0.isEnabled = enabled; view.addGestureRecognizer($0) }
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
        uiView.gestureRecognizers?.forEach { if $0.isEnabled != enabled { $0.isEnabled = enabled } }
    }
    /// Only the session is told: this runs while SwiftUI tears the player screen down, and writing the screen's
    /// `@State` from here aborts on iOS 18 as an exclusive-access conflict (issue #6). The session's stop covers the rest.
    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) { coordinator.parent.holdEnded() }
    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: VideoGestureView
        weak var holdRecognizer: UILongPressGestureRecognizer?
        weak var panRecognizer: UIPanGestureRecognizer?
        private var pinchDecided = false
        /// Where the finger was when the hold began, then where the seek began once it moved past the threshold.
        private var holdAnchorX: CGFloat?
        private var holdSeeking = false
        private var portraitHold = PlayerGestureRules.PortraitHold()
        private var portraitPaging = false
        private var activeLandscapeKind: LandscapeGestureKind?
        init(_ parent: VideoGestureView) { self.parent = parent }
        @objc func pinchChanged(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began { pinchDecided = false }
            guard gesture.state == .changed, !pinchDecided, gesture.scale >= 1.18 || gesture.scale <= 0.85 else { return }
            pinchDecided = true
            parent.pinched(gesture.scale > 1)
        }
        @objc func tapped(_ gesture: UITapGestureRecognizer) { if let x = fraction(gesture) { parent.tap(x) } }
        @objc func doubleTapped(_ gesture: UITapGestureRecognizer) { if let x = fraction(gesture) { parent.doubleTap(x) } }
        private func fraction(_ gesture: UIGestureRecognizer) -> CGFloat? {
            guard let view = gesture.view, view.bounds.width > 0 else { return nil }
            return gesture.location(in: view).x / view.bounds.width
        }
        @objc func portraitHeld(_ gesture: PortraitHoldRecognizer) {
            switch gesture.state {
            case .began:
                portraitHold = PlayerGestureRules.PortraitHold()
                parent.holdBegan()
            case .changed:
                guard let origin = gesture.origin, let view = gesture.view, let window = view.window else { return }
                let point = gesture.location(in: window)
                let safe = window.safeAreaInsets
                let awayFromEdges = origin.y >= max(safe.top + 16, 48) && origin.y <= window.bounds.height - max(safe.bottom + 8, 32)
                let starting = portraitHold.seekFraction == nil
                let action = portraitHold.move(dx: point.x - origin.x, dy: point.y - origin.y,
                                               width: view.bounds.width, canSeek: awayFromEdges && parent.canSeek)
                switch action {
                case .seek(let fraction):
                    if starting {
                        parent.holdEnded()
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                    parent.seekChanged(fraction)
                case .toggleSpeedLock:
                    if parent.toggleSpeedLock() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
                case nil: break
                }
            case .ended, .cancelled, .failed:
                if let fraction = portraitHold.seekFraction {
                    if gesture.state == .ended { parent.seekEnded(fraction) } else { parent.seekCancelled() }
                }
                parent.holdEnded()
                portraitHold = PlayerGestureRules.PortraitHold()
            default: break
            }
        }

        /// Landscape retains its existing hold-then-seek threshold and anchor.
        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            guard let view = gesture.view, view.bounds.width > 0 else { return }
            let x = gesture.location(in: view).x
            switch gesture.state {
            case .began:
                holdAnchorX = x; holdSeeking = false
                parent.holdBegan()
            case .changed:
                guard let anchor = holdAnchorX else { return }
                if !holdSeeking {
                    guard abs(x - anchor) > Self.seekThreshold else { return }
                    holdSeeking = true; holdAnchorX = x
                    parent.holdEnded()
                    UISelectionFeedbackGenerator().selectionChanged()
                }
                parent.seekChanged((x - (holdAnchorX ?? x)) / view.bounds.width)
            case .ended:
                if holdSeeking { parent.seekEnded((x - (holdAnchorX ?? x)) / view.bounds.width) } else { parent.holdEnded() }
                holdAnchorX = nil; holdSeeking = false
            case .cancelled, .failed:
                if holdSeeking { parent.seekCancelled() }
                parent.holdEnded()
                holdAnchorX = nil; holdSeeking = false
            default: break
            }
        }
        static let seekThreshold: CGFloat = 10
        @objc func panned(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            if let kind = activeLandscapeKind {
                switch kind {
                case .horizontalSeek:
                    let width = max(view.bounds.width, 1)
                    switch gesture.state {
                    case .began:
                        gesture.setTranslation(.zero, in: view)
                        UISelectionFeedbackGenerator().selectionChanged()
                        parent.seekBegan()
                    case .changed:
                        parent.seekChanged(gesture.translation(in: view).x / width)
                    case .ended:
                        parent.seekEnded(gesture.translation(in: view).x / width)
                        activeLandscapeKind = nil
                    case .cancelled, .failed:
                        parent.seekCancelled()
                        activeLandscapeKind = nil
                    default: break
                    }
                case .switchEpisode:
                    pageDrag(gesture, in: view, landscape: true)
                    if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
                        activeLandscapeKind = nil
                    }
                case .brightness, .volume:
                    switch gesture.state {
                    case .began:
                        gesture.setTranslation(.zero, in: view)
                        parent.landscapeVerticalBegan(kind)
                    case .changed:
                        parent.landscapeVerticalChanged(kind, gesture.translation(in: view).y)
                    case .ended:
                        parent.landscapeVerticalEnded()
                        activeLandscapeKind = nil
                    case .cancelled, .failed:
                        parent.landscapeVerticalCancelled()
                        activeLandscapeKind = nil
                    default: break
                    }
                }
                return
            }
            // A sideways start can turn into a page swipe. Leave the player alone until it does.
            if !portraitPaging {
                let translation = gesture.translation(in: view)
                guard gesture.state == .began || gesture.state == .changed,
                      abs(translation.y) > abs(translation.x) else { return }
                portraitPaging = true
            }
            pageDrag(gesture, in: view, landscape: false)
        }

        private func pageDrag(_ gesture: UIPanGestureRecognizer, in view: UIView, landscape: Bool) {
            switch gesture.state {
            case .began, .changed: parent.dragChanged(gesture.translation(in: view).y, landscape)
            case .ended:
                let translation = gesture.translation(in: view)
                parent.dragEnded(translation.x, translation.y, gesture.velocity(in: view).y, landscape)
            case .cancelled, .failed: parent.dragCancelled()
            default: break
            }
        }
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === holdRecognizer {
                return (panRecognizer?.state ?? .possible) == .possible
            }
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer, let view = pan.view else { return true }
            let holdState = holdRecognizer?.state ?? .possible
            guard holdState == .possible || holdState == .failed else { return false }
            // A second finger makes this a pinch rather than a page drag or a landscape adjustment.
            guard pan.numberOfTouches <= 1 else { return false }
            let translation = pan.translation(in: view)
            if !parent.landscape {
                activeLandscapeKind = nil
                portraitPaging = false
                return true
            }
            let location = pan.location(in: view)
            let startInView = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
            let boundsView = view.window ?? view
            let startInBounds = view.convert(startInView, to: boundsView)
            let safe = boundsView.safeAreaInsets
            guard PlayerGestureRules.mayStartLandscapeDrag(
                downX: Double(startInBounds.x),
                downY: Double(startInBounds.y),
                width: Double(boundsView.bounds.width),
                height: Double(boundsView.bounds.height),
                leftEdge: Double(max(safe.left, 20)),
                rightEdge: Double(max(safe.right, 20)),
                topEdge: Double(max(safe.top + 12, 44)),
                bottomEdge: Double(max(safe.bottom + 8, 32))
            ) else {
                activeLandscapeKind = nil
                return false
            }
            let velocity = pan.velocity(in: view)
            let useTranslation = abs(translation.x) > 1 || abs(translation.y) > 1
            let dx = useTranslation ? Double(translation.x) : Double(velocity.x)
            let dy = useTranslation ? Double(translation.y) : Double(velocity.y)
            guard let kind = PlayerGestureRules.resolveLandscapeGestureKind(
                downX: Double(startInBounds.x),
                width: Double(boundsView.bounds.width),
                dx: dx,
                dy: dy,
                settings: parent.gestureSettings
            ), holdState == .possible || kind == .switchEpisode else {
                activeLandscapeKind = nil
                return false
            }
            if kind == .horizontalSeek && !parent.canSeek {
                activeLandscapeKind = nil
                return false
            }
            activeLandscapeKind = kind
            return true
        }
    }
}


private struct PlayerLoadingPhase: Equatable {
    let ticket: UUID
    let rendered: Bool
}

private struct PlayerTouchLock: View {
    let locked: Bool
    let alwaysShow: Bool
    let onToggle: () -> Void
    @State private var reveal = 0
    @State private var showUnlock = true

    var body: some View {
        ZStack(alignment: .leading) {
            if locked {
                Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                    .onTapGesture { reveal += 1; showUnlock = true }
                    .accessibilityHidden(true)
            }
            if !locked || showUnlock || alwaysShow {
                Button {
                    onToggle()
                    showUnlock = true
                } label: {
                    Image(systemName: locked ? "lock.open.fill" : "lock.fill")
                        .frame(width: 48, height: 48).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain).padding(.leading, 12)
                .accessibilityLabel(locked ? "解锁播放器" : "锁定播放器")
                .accessibilityIdentifier(locked ? "player.touchUnlock" : "player.touchLock")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .task(id: "\(locked)-\(reveal)-\(alwaysShow)") {
            guard locked, !alwaysShow else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { showUnlock = false }
        }
    }
}

/// The player owns the timer. Rebuilding the screen must not replace it with a new session's timer.
private struct SleepTimerBadge: View {
    @ObservedObject var timer: SleepTimerController
    let open: () -> Void

    var body: some View {
        if let badge = timer.badgeText {
            Button(action: open) {
                Label(badge, systemImage: "moon.zzz.fill")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Color(hex: 0xF08058))
                    .padding(.horizontal, 9).frame(height: 34)
                    .playerCapsule().frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("定时关闭，\(badge)")
            .accessibilityIdentifier("player.sleepTimerBadge")
        }
    }
}

/// The visible portrait surface is inset inside the full 48-point tap target.
private struct PlayerActionStyle: ButtonStyle {
    let portrait: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background(.white.opacity(portrait ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 10))
            .frame(height: 48)
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.65 : 1) : 0.35)
    }
}

private extension View {
    func playerCapsule() -> some View {
        background(Color(hex: 0x25292E).opacity(0.66), in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.19), lineWidth: 1))
    }
}
