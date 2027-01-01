// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// ProcessInfo reports system thermal pressure in levels, not degrees Celsius.
enum EnhancementHeat: Int, Sendable, CaseIterable {
    case nominal, fair, serious, critical, unknown

    static var system: Self {
        #if canImport(Darwin)
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .unknown
        }
        #else
        return .unknown
        #endif
    }

    var name: String {
        switch self {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        case .unknown: return "Unknown"
        }
    }

    var description: String {
        switch self {
        case .nominal: return "正常"
        case .fair: return "略高"
        case .serious: return "偏高"
        case .critical: return "临界"
        case .unknown: return "无法识别"
        }
    }
}

/// One instance per playback job or benchmark run, including both lanes.
/// Capture the first stop even when pressure falls during encoder teardown.
final class EnhancementThermalGuard: @unchecked Sendable {
    enum Purpose: Sendable {
        case playback, tvPlayback, benchmark

        func permits(_ heat: EnhancementHeat) -> Bool {
            switch heat {
            case .nominal, .fair: return true
            case .serious: return self == .benchmark || self == .tvPlayback
            case .critical, .unknown: return false
            }
        }
    }

    static var playbackPurpose: Purpose {
        #if os(tvOS)
        return .tvPlayback
        #else
        return .playback
        #endif
    }

    struct Event: Equatable, Sendable {
        let seconds: Double
        let heat: EnhancementHeat

        var text: String { String(format: "%.1f s  %@", seconds, heat.name) }
    }

    struct Snapshot: Equatable, Sendable {
        let initial: EnhancementHeat
        fileprivate(set) var current: EnhancementHeat
        fileprivate(set) var highest: EnhancementHeat
        fileprivate(set) var changes: [Event] = []
        fileprivate(set) var stopped: Event?

        var history: String {
            if changes.isEmpty { return "暂无变化" }
            return changes.suffix(4).map(\.text).joined(separator: "   →   ")
        }

        var stopMessage: String? {
            guard let stopped else { return nil }
            if stopped.heat == .unknown { return "无法识别系统热状态，已停止测速" }
            if stopped.seconds == 0 {
                return "启动前已是 \(stopped.heat.name)，未开始测速"
            }
            return String(format: "第 %.1f 秒达到 %@，已停止测速", stopped.seconds, stopped.heat.name)
        }
    }

    private let lock = NSLock()
    private let purpose: Purpose
    private let read: @Sendable () -> EnhancementHeat
    private let clock: @Sendable () -> Double
    private let start: Double
    private var record: Snapshot

    init(_ purpose: Purpose = EnhancementThermalGuard.playbackPurpose,
         read: @escaping @Sendable () -> EnhancementHeat = { .system },
         clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.purpose = purpose
        self.read = read
        self.clock = clock
        self.start = clock()
        let heat = read()
        self.record = Snapshot(initial: heat, current: heat, highest: heat,
                               stopped: purpose.permits(heat) ? nil : Event(seconds: 0, heat: heat))
    }

    var blocked: Bool { sample().stopped != nil }

    @discardableResult func sample() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let heat = read()
        if record.current != heat {
            let event = Event(seconds: max(0, clock() - start), heat: heat)
            record.current = heat
            if heat != .unknown && (record.highest == .unknown || heat.rawValue > record.highest.rawValue) {
                record.highest = heat
            }
            if record.stopped == nil && !purpose.permits(heat) { record.stopped = event }
            if record.changes.count == 16 { record.changes.removeFirst() }
            record.changes.append(event)
        }
        return record
    }
}
