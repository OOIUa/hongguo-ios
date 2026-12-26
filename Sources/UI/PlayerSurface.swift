import AVKit
import Combine
import SwiftUI
import UIKit

/// One picture layer for the whole player screen. Episodes share the queue player and its layer,
/// so 小窗播放 (picture in picture) keeps running when autoplay moves to the next episode.
@MainActor
final class PlayerSurface: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    let view = PlayerLayerHost()
    @Published private(set) var pipPossible = false
    @Published private(set) var pipActive = false
    /// Keep playback running while a manual or system request is opening the small window.
    @Published private(set) var pipStarting = false
    private var backgrounded = false
    private var backgroundFallback: Task<Void, Never>?
    private var pip: AVPictureInPictureController?
    private var layerObservation: NSKeyValueObservation?
    private var pipObservation: NSKeyValueObservation?
    private var automaticPiPSubscription: AnyCancellable?
    private var playerSubscription: AnyCancellable?
    private var automaticPiPEnabled = false
    private var videoLayerAttached = true
    private var manualPiPWaitingForAvailability = false
    private var manualPiPStartTimeout: Task<Void, Never>?
    private weak var session: PlayerSession?

    override init() {
        super.init()
        view.backgroundColor = .black
        view.clipsToBounds = true
        view.playerLayer.videoGravity = .resizeAspect
    }

    private let pipSupported = AVPictureInPictureController.isPictureInPictureSupported()

    func bind(_ session: PlayerSession) {
        guard self.session !== session else { return }
        if playerSubscription != nil { unbind() }
        self.session = session
        playerSubscription = session.$player.sink { [weak self] player in
            guard let self else { return }
            self.view.playerLayer.player = self.videoLayerAttached ? player : nil
            self.updatePiPAvailability()
        }
        layerObservation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, let session = self.session else { return }
                let ready = self.view.playerLayer.isReadyForDisplay && session.player === self.view.playerLayer.player
                session.surfaceDisplayChanged(ready)
                self.updatePiPAvailability()
            }
        }
        // @Published emits before the stored preference is updated. Use the emitted value.
        automaticPiPSubscription = session.app.$automaticPictureInPicture.sink { [weak self] enabled in
            self?.setAutomaticPiP(enabled)
        }
    }

    func unbind() {
        backgroundFallback?.cancel()
        backgroundFallback = nil
        backgrounded = false
        clearManualPiPRequest()
        pip?.stopPictureInPicture()
        releasePiPController()
        layerObservation = nil
        playerSubscription = nil
        automaticPiPSubscription = nil
        view.playerLayer.player = nil
        videoLayerAttached = true
        automaticPiPEnabled = false
        pipActive = false; pipStarting = false; pipPossible = false; session = nil
    }

    func setBackgrounded(_ backgrounded: Bool) {
        self.backgrounded = backgrounded
        backgroundFallback?.cancel()
        backgroundFallback = nil
        guard backgrounded else {
            setVideoLayerAttached(true)
            return
        }
        guard !pipActive, !pipStarting else { return }
        guard automaticPiPEnabled, pip != nil else { return applyBackgroundFallback() }
        // Keep the inline layer attached while AVKit takes over, even when background audio is enabled.
        backgroundFallback = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            self?.applyBackgroundFallback()
        }
    }

    private func applyBackgroundFallback() {
        guard backgrounded, !pipActive, !pipStarting, let session else { return }
        if session.app.backgroundPlayback { setVideoLayerAttached(false) }
        else { session.suspend() }
    }

    private func setVideoLayerAttached(_ attached: Bool) {
        guard videoLayerAttached != attached else { return }
        videoLayerAttached = attached
        view.playerLayer.player = attached ? session?.player : nil
        if attached, let session {
            let ready = view.playerLayer.isReadyForDisplay && session.player === view.playerLayer.player
            session.surfaceDisplayChanged(ready)
        }
        updatePiPAvailability()
    }

    private func setAutomaticPiP(_ enabled: Bool) {
        automaticPiPEnabled = enabled
        pip?.canStartPictureInPictureAutomaticallyFromInline = enabled
        if enabled {
            _ = preparePiPController()
        } else if !pipStarting && !pipActive {
            // AVKit's inline flag alone does not veto automatic entry for all layouts.
            releasePiPController()
        }
        updatePiPAvailability()
    }

    private func preparePiPController() -> AVPictureInPictureController? {
        if let pip { return pip }
        guard pipSupported, let controller = AVPictureInPictureController(playerLayer: view.playerLayer) else { return nil }
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = automaticPiPEnabled
        pip = controller
        pipObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] controller, _ in
            Task { @MainActor [weak controller] in
                guard let self, let controller, self.pip === controller else { return }
                self.updatePiPAvailability()
                self.startManualPiPIfPossible(controller)
            }
        }
        return controller
    }

    private func releasePiPController() {
        pipObservation = nil
        pip?.delegate = nil
        pip?.contentSource = nil
        pip = nil
    }

    private func updatePiPAvailability() {
        // In manual mode the button must be usable before a controller is registered with AVKit.
        let layer = view.playerLayer
        let possible = pipActive || (pip?.isPictureInPicturePossible ?? (pipSupported && layer.player != nil && layer.isReadyForDisplay))
        if pipPossible != possible { pipPossible = possible }
    }

    func startPictureInPicture() {
        guard pipPossible, !pipStarting, !pipActive, let controller = preparePiPController() else { return }
        pipStarting = true
        manualPiPWaitingForAvailability = true
        // A new controller may report readiness later. Release it if AVKit never starts the transition.
        manualPiPStartTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.finishPictureInPicture()
        }
        startManualPiPIfPossible(controller)
    }

    func stopPictureInPicture() { pip?.stopPictureInPicture() }

    private func startManualPiPIfPossible(_ controller: AVPictureInPictureController) {
        guard manualPiPWaitingForAvailability, controller.isPictureInPicturePossible else { return }
        manualPiPWaitingForAvailability = false
        controller.startPictureInPicture()
    }

    private func clearManualPiPRequest() {
        manualPiPWaitingForAvailability = false
        manualPiPStartTimeout?.cancel()
        manualPiPStartTimeout = nil
    }

    private func finishPictureInPicture() {
        clearManualPiPRequest()
        pipStarting = false
        if pipActive {
            pipActive = false
            session?.setPictureInPicture(false)
        }
        if !automaticPiPEnabled { releasePiPController() }
        updatePiPAvailability()
        applyBackgroundFallback()
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self, weak controller] in
            guard let self, let controller, self.pip === controller else { return }
            self.clearManualPiPRequest()
            self.setVideoLayerAttached(true)
            self.pipStarting = true
        }
    }
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self, weak controller] in
            guard let self, let controller, self.pip === controller else { return }
            self.clearManualPiPRequest()
            self.pipStarting = false; self.pipActive = true
            self.session?.setPictureInPicture(true)
            self.updatePiPAvailability()
        }
    }
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor [weak self, weak controller] in
            guard let self, let controller, self.pip === controller else { return }
            self.finishPictureInPicture()
        }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self, weak controller] in
            guard let self, let controller, self.pip === controller else { return }
            self.finishPictureInPicture()
        }
    }
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        // The player screen stays presented underneath, so there is nothing to rebuild.
        completionHandler(true)
    }
}

final class PlayerLayerHost: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private extension PlayerAspectMode {
    var videoGravity: AVLayerVideoGravity {
        switch self {
        case .fit: return .resizeAspect
        case .zoom: return .resizeAspectFill
        case .fill: return .resize
        }
    }
}

/// A layer of its own per player, for the home feed's previews.
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    let aspectMode: PlayerAspectMode
    let onFirstFrame: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onFirstFrame) }
    private var gravity: AVLayerVideoGravity { aspectMode.videoGravity }
    func makeUIView(context: Context) -> PlayerLayerHost {
        let view = PlayerLayerHost()
        view.clipsToBounds = true
        view.playerLayer.videoGravity = gravity
        view.playerLayer.player = player
        context.coordinator.observation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak coordinator = context.coordinator] layer, _ in if layer.isReadyForDisplay { DispatchQueue.main.async { coordinator?.ready() } } }
        return view
    }
    func updateUIView(_ uiView: PlayerLayerHost, context: Context) {
        if uiView.playerLayer.videoGravity != gravity { uiView.playerLayer.videoGravity = gravity }
        if uiView.playerLayer.player !== player { uiView.playerLayer.player = player }
    }
    static func dismantleUIView(_ uiView: PlayerLayerHost, coordinator: Coordinator) {
        coordinator.observation = nil
        uiView.playerLayer.player = nil
    }
    final class Coordinator { var observation: NSKeyValueObservation?; private var sent = false; let callback: () -> Void; init(_ callback: @escaping () -> Void) { self.callback = callback }; func ready() { guard !sent else { return }; sent = true; callback() } }
}

struct PlayerSurfaceView: UIViewRepresentable {
    let surface: PlayerSurface
    let aspectMode: PlayerAspectMode
    func makeUIView(context: Context) -> PlayerLayerHost { surface.view }
    func updateUIView(_ uiView: PlayerLayerHost, context: Context) {
        let gravity = aspectMode.videoGravity
        if uiView.playerLayer.videoGravity != gravity { uiView.playerLayer.videoGravity = gravity }
    }
}

/// The app follows the phone's rotation except while the player locks it: 全屏观看 holds landscape, and leaving
/// full screen holds portrait until the player closes.
@MainActor
enum InterfaceOrientationLock {
    static let free: UIInterfaceOrientationMask = UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    private(set) static var mask: UIInterfaceOrientationMask = free

    static func lock(_ mask: UIInterfaceOrientationMask, rotate: Bool) {
        self.mask = mask
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        for window in scene.windows {
            var controller = window.rootViewController
            while let current = controller { current.setNeedsUpdateOfSupportedInterfaceOrientations(); controller = current.presentedViewController }
        }
        if rotate { scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in } }
    }
}

final class HongguoAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { InterfaceOrientationLock.mask }
    }
}
