// SPDX-License-Identifier: GPL-3.0-only
import Foundation

extension TVCoreTests {
    static func enhancementSpeedTests() {
        let fast = EnhancementSpeed(clip: 6, jobs: 1, elapsed: 4, first: 4, fps: 24)!
        expect(fast.factor == 1.5 && fast.framesPerSecond == 36 && fast.secondsPerMinute == 40, "real-time ratio")
        expect(fast.verdict(rate: 1).contains("25%") && fast.verdict(rate: 1.5).contains("余量较小"), "speed headroom")
        let dual = EnhancementSpeed(clip: 6, jobs: 2, elapsed: 8, first: 7, fps: 24)!
        expect(dual.factor == 1.5 && dual.firstMinuteSeconds == 70, "overlapping workers and first deadline")
        expect(dual.verdict(rate: 1).contains("来不及") && dual.verdict(rate: 2).contains("跟不上"), "first and steady")
        for bad in [0.0, -1, .infinity, .nan] {
            expect(EnhancementSpeed(clip: 6, jobs: 1, elapsed: bad, first: 4, fps: 24) == nil, "bad clock")
        }
        let suite = "test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        for prefix in ["", "tv."] {
            let empty = EnhancementPreferences(defaults, prefix: prefix)
            expect(empty.mode == .original && !empty.preparesFiles && empty.jobs == 1,
                   "fresh installs do not use any enhancement")
            defaults.set(true, forKey: prefix + "autoUpscale")
            let migrated = EnhancementMode.restored(defaults, prefix: prefix)
            expect(migrated == (EnhancementMode.available.contains(.ai) ? .ai : .original),
                   "migrate explicit opt-in only where supported")
            defaults.set("unknown", forKey: prefix + "enhancementMode")
            expect(EnhancementMode.restored(defaults, prefix: prefix) == .original,
                   "invalid preferences never activate legacy AI")
            var chosen = empty
            chosen.mode = .clear
            chosen.save(defaults, prefix: prefix)
            expect(EnhancementPreferences(defaults, prefix: prefix) == chosen, "explicit choice persists")
            expect(EnhancementPreferences(defaults, prefix: prefix, disabled: true).mode == .original,
                   "smoke tests ignore enhancement preferences")
            empty.save(defaults, prefix: prefix)
            expect(EnhancementMode.restored(defaults, prefix: prefix) == .original,
                   "explicit off overrides old opt-in")
            defaults.removeObject(forKey: prefix + "enhancementMode")
        }
        defaults.set(false, forKey: "tv.autoUpscale")
        var prefs = EnhancementPreferences(defaults, prefix: "tv.")
        expect(prefs.mode == .original && prefs.timing == .realtime && prefs.jobs == 1, "retain previous opt out")
        prefs.mode = .smooth
        prefs.jobs = 2
        expect(prefs.timing == .ahead, "interpolation requires lookahead")
        prefs.save(defaults, prefix: "tv.")
        if EnhancementMode.available.contains(.smooth) {
            expect(EnhancementPreferences(defaults, prefix: "tv.") == prefs, "restore choices")
        }
        print("PASS  Batch timing, first deadline, rate, invalid clocks, preference migration")
    }
}
