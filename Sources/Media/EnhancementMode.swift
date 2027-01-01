// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum EnhancementMode: String, CaseIterable, Sendable {
    case original, clear, ai, smooth

    var title: String {
        switch self {
        case .original: return "原画"
        case .clear: return "清晰增强"
        case .ai: return "AI 超分"
        case .smooth: return "智能补帧 + 可用超分"
        }
    }

    static var available: [Self] {
        if #available(iOS 26, tvOS 26, macOS 26, *) { return allCases }
        return [.original, .clear]
    }

    static func restored(_ defaults: UserDefaults, prefix: String) -> Self {
        if let raw = defaults.string(forKey: prefix + "enhancementMode") {
            guard let mode = Self(rawValue: raw), available.contains(mode) else { return .original }
            return mode
        }
        // Migrate only an explicit opt-in from versions with the old switch.
        return defaults.bool(forKey: prefix + "autoUpscale") && available.contains(.ai) ? .ai : .original
    }
}

enum EnhancementTiming: String, CaseIterable, Sendable {
    case realtime, ahead
    var title: String { self == .realtime ? "实时" : "提前处理" }
    static var canExport: Bool {
        if #available(iOS 18, tvOS 18, macOS 15, *) { return true }
        return false
    }
}

/// Time the entire batch until the last file is checked. Parallel throughput
/// alone cannot guarantee that the first handoff will meet its deadline.
struct EnhancementSpeed: Sendable {
    let clip: Double
    let jobs: Int
    let elapsed: Double
    let first: Double
    let fps: Double
    var factor: Double { clip * Double(jobs) / elapsed }
    var framesPerSecond: Double { factor * fps }
    var secondsPerMinute: Double { 60 / factor }
    var firstMinuteSeconds: Double { 60 * first / clip }

    init?(clip: Double, jobs: Int, elapsed: Double, first: Double, fps: Double) {
        guard (1...2).contains(jobs), [clip, elapsed, first, fps].allSatisfy({ $0.isFinite && $0 > 0 }),
              first <= elapsed else { return nil }
        self.clip = clip
        self.jobs = jobs
        self.elapsed = elapsed
        self.first = first
        self.fps = fps
    }

    func verdict(rate: Double) -> String {
        if factor < rate { return "长期跟不上，建议降低档位" }
        if clip / first < rate { return "总速度够，但下一集可能来不及" }
        if min(factor, clip / first) < rate * 1.25 { return "余量较小，建议优先单路" }
        return "短片测速有 25% 以上余量，仍需长播验证"
    }
}

struct EnhancementPreferences: Equatable, Sendable {
    var mode: EnhancementMode {
        didSet { if mode == .smooth { timing = .ahead } }
    }
    var timing: EnhancementTiming
    var jobs: Int
    var preparesFiles: Bool { mode != .original && timing == .ahead && EnhancementTiming.canExport }

    init(_ defaults: UserDefaults, prefix: String, disabled: Bool = false) {
        let restored = EnhancementMode.restored(defaults, prefix: prefix)
        mode = disabled ? .original : restored
        timing = EnhancementTiming.canExport && (restored == .smooth || defaults.bool(forKey: prefix + "enhanceAhead")) ? .ahead : .realtime
        jobs = defaults.integer(forKey: prefix + "enhanceJobs") == 2 ? 2 : 1
    }

    func save(_ defaults: UserDefaults, prefix: String) {
        defaults.set(mode.rawValue, forKey: prefix + "enhancementMode")
        defaults.set(timing == .ahead, forKey: prefix + "enhanceAhead")
        defaults.set(jobs, forKey: prefix + "enhanceJobs")
    }
}
