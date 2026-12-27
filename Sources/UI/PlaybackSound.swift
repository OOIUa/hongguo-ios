// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Combine
import Foundation
#if os(iOS)
import SwiftUI
import UIKit
#endif

/// The feed and full player share one launch's sound choice. Only the startup preference persists.
@MainActor
final class PlaybackSound: ObservableObject {
    static let shared = PlaybackSound()
    private let defaults: UserDefaults
    private static let key = "defaultMuted"
    private static let mixingKey = "playAlongsideApps"
    private var ignoreSystemVolumeUntil: TimeInterval = 0
    @Published private(set) var defaultMuted: Bool
    @Published private(set) var isMuted: Bool
    @Published var playAlongsideApps: Bool {
        didSet { defaults.set(playAlongsideApps, forKey: Self.mixingKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let muted = defaults.bool(forKey: Self.key)
        defaultMuted = muted
        isMuted = muted
        playAlongsideApps = defaults.bool(forKey: Self.mixingKey)
    }

    func setDefaultMuted(_ enabled: Bool) {
        guard enabled != defaultMuted else { return }
        defaults.set(enabled, forKey: Self.key)
        defaultMuted = enabled
        isMuted = enabled
    }

    func toggleSound() {
        guard defaultMuted else { return }
        isMuted.toggle()
    }

    /// A full-screen drag compares against its starting level, even when the finger reverses.
    /// Ignore the asynchronous outputVolume echo of the application's own slider writes.
    func adjustedVolume(from reference: Double, to level: Double, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        ignoreSystemVolumeUntil = max(ignoreSystemVolumeUntil, now + 0.25)
        if isMuted && level > reference { isMuted = false }
    }

    func volumeChanged(from old: Float, to new: Float, sameOutput: Bool, foreground: Bool,
                       now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        // A new device's saved volume can arrive after its route notification.
        guard sameOutput, foreground else {
            ignoreSystemVolumeUntil = now + 0.5
            return
        }
        if isMuted && now >= ignoreSystemVolumeUntil && new > old { isMuted = false }
    }

    /// The initial value is delivered synchronously, before the first frame or a handoff resumes.
    func bind(to player: AVPlayer) -> AnyCancellable {
        let mute = $isMuted.removeDuplicates().sink { [weak player] muted in player?.isMuted = muted }
        // Configure the session before activation so the first frame doesn't interrupt other apps.
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .moviePlayback, options: playAlongsideApps ? .mixWithOthers : [])
        try? audio.setActive(true)
        #if os(iOS)
        var level = audio.outputVolume
        var outputs = audio.currentRoute.outputs.map(\.uid)
        // Reset the baseline when headphones change or the app returns to the foreground.
        let resets = NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification))
            .map { _ in false }
        let volume = audio.publisher(for: \.outputVolume, options: [.new]).map { _ in true }
            .merge(with: resets)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] changed in
                let next = audio.outputVolume
                let route = audio.currentRoute.outputs.map(\.uid)
                self?.volumeChanged(from: level, to: next, sameOutput: changed && !route.isEmpty && outputs == route,
                                    foreground: UIApplication.shared.applicationState == .active)
                level = next
                outputs = route
            }
        return AnyCancellable { mute.cancel(); volume.cancel() }
        #else
        return mute
        #endif
    }
}

#if os(iOS)
struct PlaybackSoundButton<Icon: View>: View {
    @ObservedObject private var sound = PlaybackSound.shared
    let identifier: String
    var hidden = false
    let icon: (String) -> Icon

    var body: some View {
        if sound.defaultMuted {
            if hidden {
                // Keep the title in place while the controls fade, without leaving an actionable button.
                Color.clear.frame(width: 44, height: 44).allowsHitTesting(false)
            } else {
                Button(action: sound.toggleSound) {
                    icon(sound.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .contentTransition(.identity)
                }
                .accessibilityLabel(sound.isMuted ? "开启声音" : "静音")
                .accessibilityValue(sound.isMuted ? "已静音" : "声音已开启")
                .accessibilityIdentifier(identifier)
            }
        }
    }
}
#endif
