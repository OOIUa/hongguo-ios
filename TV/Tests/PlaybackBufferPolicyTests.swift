// SPDX-License-Identifier: GPL-3.0-only
// Portable transport model. The separate StallSmoke test exercises AVFoundation.
@MainActor
private final class TestTransport: PlaybackTransport {
    var automaticallyWaitsToMinimizeStalling = false
    var playCommands = 0
    var rate: Float = 0 {
        didSet {
            if rate > 0 { playCommands += 1 }
        }
    }
    var starved = false {
        didSet {
            if starved && !automaticallyWaitsToMinimizeStalling { rate = 0 }
        }
    }
    var effectiveRate: Float { starved ? 0 : rate }
}

extension TVCoreTests {
    @MainActor static func playbackTests() {
        // Negative control for the old progressive configuration.
        let old = TestTransport()
        old.rate = 1
        old.starved = true
        old.starved = false
        expect(old.effectiveRate == 0, "the old transport loses the playback request")
        expect(PlaybackBufferPolicy.bufferSeconds == 12, "forward buffer for progressive items")

        for speed: Float in [0.75, 1, 1.5, 2.41] {
            let player = TestTransport()
            PlaybackBufferPolicy.start(player, rate: speed)
            for _ in 0..<3 {
                player.starved = true
                expect(player.effectiveRate == 0, "time cannot progress without data")
                expect(PlaybackBufferPolicy.requested(player, pending: false, desired: true), "a tap while waiting pauses")
                player.starved = false
                expect(player.effectiveRate == speed && player.playCommands == 1, "keep speed without another play")
            }
            for system in [true, false] {
                for waiting in [false, true] {
                    PlaybackBufferPolicy.start(player, rate: speed)
                    player.starved = waiting
                    player.rate = 0
                    // A remote/PiP pause bypasses the session and leaves its old intent set.
                    let desired = system
                    let commands = player.playCommands
                    for _ in 0..<3 {
                        player.starved = true
                        player.starved = false
                        expect(!PlaybackBufferPolicy.requested(player, pending: false, desired: desired),
                               "manual pause survives a quality change and returning from background")
                        expect(!PlaybackBufferPolicy.allowsRecovery(player, desired: desired, systemControls: system),
                               "a pending handoff or retry cannot override a manual pause")
                        expect(player.effectiveRate == 0 && player.playCommands == commands, "still paused after refill")
                    }
                    PlaybackBufferPolicy.start(player, rate: speed)
                    expect(player.effectiveRate == speed, "explicit play after a pause")
                }
            }
        }
        let oldPlayer = TestTransport()
        oldPlayer.rate = 1
        expect(!PlaybackBufferPolicy.requested(oldPlayer, pending: true, desired: false), "ignore a previous item's live rate")
        expect(PlaybackBufferPolicy.requested(nil, pending: true, desired: true), "loading without an installed player")
        expect(!PlaybackBufferPolicy.allowsRecovery(oldPlayer, desired: false, systemControls: true), "pause beats a stale rate")
        oldPlayer.rate = 0
        expect(PlaybackBufferPolicy.allowsRecovery(oldPlayer, desired: true, systemControls: true, itemFailed: true),
               "terminal transport loss retains an active request for bounded retry")
        expect(!PlaybackBufferPolicy.allowsRecovery(oldPlayer, desired: false, systemControls: true, itemFailed: true),
               "a recorded native pause survives transport failure and PiP exit")
        expect(PlaybackBufferPolicy.allowsRecovery(oldPlayer, desired: true, systemControls: false),
               "keep bounded inline recovery of a stopped queue clock")
        print("PASS  Playback requests, repeat stalls, pause before/during starvation, PiP and queue recovery (model)")
    }
}
