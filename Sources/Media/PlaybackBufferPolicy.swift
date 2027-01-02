// SPDX-License-Identifier: GPL-3.0-only
#if canImport(AVFoundation)
import AVFoundation
#endif

/// The transport owns the pending rate during a stall. A pause from AVKit can
/// cancel that request without ever going through PlayerSession.pause().
@MainActor
protocol PlaybackTransport: AnyObject {
    var automaticallyWaitsToMinimizeStalling: Bool { get set }
    var rate: Float { get set }
}

#if canImport(AVFoundation)
extension AVPlayer: PlaybackTransport {}
#endif

enum PlaybackBufferPolicy {
    static let bufferSeconds: Double = 12
    static let waitsForBuffer = true

    /// Use the normal rate setter so the player may wait for data at any speed.
    /// Never schedule another play command on a buffer or time-control callback.
    @MainActor static func start(_ player: PlaybackTransport, rate: Float) {
        player.automaticallyWaitsToMinimizeStalling = waitsForBuffer
        player.rate = rate
    }

    /// During preparation the previous item may still be attached. Otherwise
    /// consult the live transport, even if a UI observation is still in flight.
    @MainActor static func requested(_ player: PlaybackTransport?, pending: Bool, desired: Bool) -> Bool {
        if pending { return desired }
        return (player?.rate ?? 0) > 0
    }

    /// The inline player can retry a stuck handoff. Native controls can pause
    /// the underlying player directly, so a stopped rate vetoes that retry.
    @MainActor static func allowsRecovery(_ player: PlaybackTransport?, desired: Bool,
                                          systemControls: Bool, itemFailed: Bool = false) -> Bool {
        // A failed item can reset its own rate. Use the intent saved while
        // it was healthy in that case. PlaybackRetry still filters errors.
        desired && (itemFailed || !systemControls || (player?.rate ?? 0) > 0)
    }
}
