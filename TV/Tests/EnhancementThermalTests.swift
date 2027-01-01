// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Dispatch

/// A short spike can be visible to just one of two encoder callbacks.
private final class ThermalSensor: @unchecked Sendable {
    private let lock = NSLock()
    private var heat: EnhancementHeat = .nominal
    private var transient: EnhancementHeat?
    private var uptime = 100.0

    func set(_ level: EnhancementHeat, after seconds: Double, spike: EnhancementHeat? = nil) {
        lock.lock()
        defer { lock.unlock() }
        heat = level
        transient = spike
        uptime += seconds
    }

    private func read() -> EnhancementHeat {
        lock.lock()
        defer { transient = nil; lock.unlock() }
        return transient ?? heat
    }

    private func clock() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return uptime
    }

    func monitor(_ purpose: EnhancementThermalGuard.Purpose) -> EnhancementThermalGuard {
        EnhancementThermalGuard(purpose, read: { self.read() }, clock: { self.clock() })
    }
}

extension TVCoreTests {
    static func enhancementThermalTests() {
        typealias Event = EnhancementThermalGuard.Event
        let tvSensor = ThermalSensor()
        let tv = tvSensor.monitor(.tvPlayback)
        for level in EnhancementHeat.allCases {
            tvSensor.set(level, after: 1)
            let stopped = level == .critical || level == .unknown
            expect(tv.blocked == stopped && tvSensor.monitor(.tvPlayback).blocked == stopped,
                   "TV enhancement stops at critical or unknown pressure")
            expect(tvSensor.monitor(.benchmark).blocked == stopped,
                   "benchmark and TV enhancement use the same cutoff")
            let defaultGuard = EnhancementThermalGuard(read: { level })
            #if os(tvOS)
            expect(EnhancementThermalGuard.playbackPurpose == .tvPlayback && defaultGuard.blocked == stopped,
                   "tvOS uses the critical cutoff")
            #else
            expect(EnhancementThermalGuard.playbackPurpose == .playback &&
                   defaultGuard.blocked == (level != .nominal && level != .fair),
                   "other platforms keep the playback cutoff")
            #endif
        }
        tvSensor.set(.nominal, after: 1)
        let tvRecord = tv.sample()
        expect(tvRecord.initial == .nominal && tvRecord.current == .nominal &&
               tvRecord.highest == .critical && tvRecord.stopped == Event(seconds: 4, heat: .critical),
               "TV keeps a stopped writer from publishing after cooldown")
        expect(!tvSensor.monitor(.tvPlayback).blocked, "a new job can start once the TV cools")
        expect(tvRecord.changes.map(\.heat) == [.fair, .serious, .critical, .unknown, .nominal],
               "TV records thermal changes through recovery")
        print("PASS  TV stops enhancement at Critical and permits new jobs after cooldown")

        let sensor = ThermalSensor()
        let playback = sensor.monitor(.playback)
        let benchmark = sensor.monitor(.benchmark)
        for level in [EnhancementHeat.nominal, .fair] {
            sensor.set(level, after: 1)
            expect(!playback.blocked && !benchmark.blocked, "low pressure allows both uses")
        }
        sensor.set(.serious, after: 1)
        expect(playback.blocked && !benchmark.blocked, "serious blocks non-TV playback but permits benchmarking")
        expect(sensor.monitor(.playback).blocked && !sensor.monitor(.benchmark).blocked,
               "same policy before starting")
        let warm = benchmark.sample()
        expect(warm.initial == .nominal && warm.current == .serious && warm.highest == .serious,
               "record initial, latest and peak levels")
        expect(warm.changes == [Event(seconds: 2, heat: .fair), Event(seconds: 3, heat: .serious)],
               "unchanged samples do not add events")
        sensor.set(.critical, after: 1)
        let hotStart = sensor.monitor(.benchmark).sample()
        expect(hotStart.stopped == Event(seconds: 0, heat: .critical) && hotStart.changes.isEmpty,
               "block before launching workers")
        expect(hotStart.stopMessage?.contains("Critical") == true, "initial stop names its cause")
        expect(playback.sample().highest == .critical && playback.sample().stopped == Event(seconds: 3, heat: .serious),
               "a higher peak never changes the first stop")
        print("PASS  Thermal startup and playback versus benchmark thresholds")

        // One read sees Critical. The other sees Nominal even if the callbacks
        // execute serially. Both must stop and report the same event.
        sensor.set(.nominal, after: 0.25, spike: .critical)
        let spike = Event(seconds: 4.25, heat: .critical)
        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            expect(benchmark.blocked, "both encoders stop on a single critical sample")
            for _ in 0..<32 {
                expect(benchmark.sample().stopped == spike, "shared first stop survives cooldown")
            }
        }
        let cooled = benchmark.sample()
        expect(cooled.current == .nominal && cooled.highest == .critical && cooled.stopMessage != nil,
               "cooled state retains the peak and cause")
        expect(cooled.changes == warm.changes + [spike, Event(seconds: 4.25, heat: .nominal)],
               "simultaneous callbacks preserve transition order")
        let fresh = sensor.monitor(.benchmark).sample()
        expect(fresh.initial == .nominal && fresh.highest == .nominal && fresh.changes.isEmpty &&
               fresh.stopped == nil && fresh.stopMessage == nil, "new benchmark starts clean")
        print("PASS  Single-sample critical spike, shared stop and clean restart")

        let history = sensor.monitor(.benchmark)
        sensor.set(.fair, after: 1)
        _ = history.sample()
        sensor.set(.unknown, after: 1)
        let unavailable = history.sample()
        expect(unavailable.stopped == Event(seconds: 2, heat: .unknown) && unavailable.highest == .fair,
               "unknown blocks without inflating the peak")
        expect(sensor.monitor(.playback).blocked && sensor.monitor(.benchmark).blocked,
               "unknown initial state blocks both uses")
        sensor.set(.critical, after: 1)
        _ = history.sample()
        for i in 4...21 {
            sensor.set(i.isMultiple(of: 2) ? .fair : .nominal, after: 1)
            _ = history.sample()
        }
        let end = history.sample()
        let recent = (6...21).map { Event(seconds: Double($0), heat: $0.isMultiple(of: 2) ? .fair : .nominal) }
        expect(end.changes == recent, "only the last 16 changes remain in order")
        expect(end.history == recent.suffix(4).map(\.text).joined(separator: "   →   "), "latest four displayed")
        expect(end.stopped == unavailable.stopped && end.highest == .critical && end.current == .nominal,
               "first stop and highest known pressure outlive the rolling history")
        print("PASS  Unknown state, peak ordering and bounded thermal history")
    }
}
