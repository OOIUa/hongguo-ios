// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Combine

enum SleepTimerMode: Equatable {
    case off
    case endOfEpisode
    case countdown(deadline: Date, label: String, presetMinutes: Int?)
}

enum SleepTimerExpiryAction: Equatable {
    case pauseImmediately
    case waitForEpisodeEnd
}

enum SleepTimerRules {
    static let presetMinutes: [Int] = [15, 30, 60]
    static let minimumCustomMinutes = 1
    static let maximumCustomMinutes = 300

    static func clampCustomDuration(hours: Int, minutes: Int) -> (hours: Int, minutes: Int, totalMinutes: Int) {
        let raw = max(minimumCustomMinutes, min(maximumCustomMinutes, hours * 60 + minutes))
        return (raw / 60, raw % 60, raw)
    }

    static func durationDeadline(from now: Date, hours: Int, minutes: Int) -> (deadline: Date, label: String, totalMinutes: Int) {
        let clamped = clampCustomDuration(hours: hours, minutes: minutes)
        let deadline = now.addingTimeInterval(TimeInterval(clamped.totalMinutes * 60))
        let label: String
        if clamped.hours > 0 && clamped.minutes > 0 {
            label = "\(clamped.hours)小时\(clamped.minutes)分"
        } else if clamped.hours > 0 {
            label = "\(clamped.hours)小时"
        } else {
            label = "\(clamped.totalMinutes)分钟"
        }
        return (deadline, label, clamped.totalMinutes)
    }

    static func clockDeadline(from now: Date, hour: Int, minute: Int, calendar: Calendar = .current)
        -> (deadline: Date, label: String, isTomorrow: Bool)
    {
        let h = ((hour % 24) + 24) % 24
        let m = ((minute % 60) + 60) % 60
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = h
        comps.minute = m
        comps.second = 0
        var target = calendar.date(from: comps) ?? now.addingTimeInterval(3600)
        var isTomorrow = false
        if target <= now {
            target = calendar.date(byAdding: .day, value: 1, to: target) ?? target.addingTimeInterval(86_400)
            isTomorrow = true
        }
        let clock = String(format: "%02d:%02d", h, m)
        return (target, isTomorrow ? "次日 \(clock)" : clock, isTomorrow)
    }

    static func remainingSeconds(until deadline: Date, from now: Date) -> Int {
        max(0, Int(ceil(deadline.timeIntervalSince(now))))
    }

    static func formatCountdown(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func expiryAction(finishCurrentEpisode: Bool, isActivelyPlaying: Bool) -> SleepTimerExpiryAction {
        (finishCurrentEpisode && isActivelyPlaying) ? .waitForEpisodeEnd : .pauseImmediately
    }
}

@MainActor
final class SleepTimerController: ObservableObject {
    private static let finishEpisodeKey = "sleepTimerFinishCurrentEpisode"

    @Published private(set) var mode: SleepTimerMode = .off
    @Published private(set) var waitingForEpisodeEnd = false
    @Published private(set) var remainingSeconds = 0
    @Published var finishCurrentEpisodeAfterCountdown: Bool {
        didSet {
            UserDefaults.standard.set(finishCurrentEpisodeAfterCountdown, forKey: Self.finishEpisodeKey)
            handleFinishPreferenceChanged()
        }
    }

    var isActivelyPlaying: (() -> Bool)?
    var onPauseRequested: (() -> Void)?
    var onAutoAdvancePolicyChanged: (() -> Void)?
    var onNotice: ((String) -> Void)?

    private var ticker: Task<Void, Never>?

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.finishEpisodeKey) != nil {
            finishCurrentEpisodeAfterCountdown = defaults.bool(forKey: Self.finishEpisodeKey)
        } else {
            finishCurrentEpisodeAfterCountdown = true
        }
    }

    var isActive: Bool { mode != .off }

    var isTimedCountdown: Bool {
        if case .countdown = mode { return true }
        return false
    }

    /// True whenever the current episode should stop at its boundary instead of auto-advancing.
    var blocksAutoAdvance: Bool {
        mode == .endOfEpisode || waitingForEpisodeEnd
    }

    var customLabel: String? {
        if case let .countdown(_, label, preset) = mode, preset == nil {
            return label
        }
        return nil
    }

    var activePresetMinutes: Int? {
        if case let .countdown(_, _, preset) = mode {
            return preset
        }
        return nil
    }

    var badgeText: String? {
        switch mode {
        case .off:
            return nil
        case .endOfEpisode:
            return "播完本集"
        case .countdown:
            if waitingForEpisodeEnd { return "等本集播完" }
            return SleepTimerRules.formatCountdown(remainingSeconds)
        }
    }

    var detailedStatusText: String {
        guard let badge = badgeText else { return "未开启" }
        if isTimedCountdown && finishCurrentEpisodeAfterCountdown && !waitingForEpisodeEnd {
            return "\(badge) + 播完本集"
        }
        return badge
    }

    func setOff(silent: Bool = false) {
        ticker?.cancel()
        ticker = nil
        let wasBlocking = blocksAutoAdvance
        mode = .off
        waitingForEpisodeEnd = false
        remainingSeconds = 0
        if wasBlocking { onAutoAdvancePolicyChanged?() }
        if !silent { onNotice?("已关闭定时暂停") }
    }

    func setEndOfEpisode() {
        ticker?.cancel()
        ticker = nil
        mode = .endOfEpisode
        waitingForEpisodeEnd = false
        remainingSeconds = 0
        onAutoAdvancePolicyChanged?()
        onNotice?("已设为播完本集后自动暂停")
    }

    func setPresetMinutes(_ minutes: Int) {
        let now = Date()
        let deadline = now.addingTimeInterval(TimeInterval(max(1, minutes) * 60))
        startCountdown(deadline: deadline, label: "\(minutes)分钟", presetMinutes: minutes, now: now)
        let tail = finishCurrentEpisodeAfterCountdown ? "播完当前集暂停" : "自动暂停"
        onNotice?("已开启：\(minutes) 分钟后\(tail)")
    }

    func setCustomDuration(hours: Int, minutes: Int) {
        let now = Date()
        let spec = SleepTimerRules.durationDeadline(from: now, hours: hours, minutes: minutes)
        startCountdown(deadline: spec.deadline, label: spec.label, presetMinutes: nil, now: now)
        let tail = finishCurrentEpisodeAfterCountdown ? "播完当前集暂停" : "自动暂停"
        onNotice?("已设为 \(spec.label)后\(tail)")
    }

    func setCustomClock(hour: Int, minute: Int) {
        let now = Date()
        let spec = SleepTimerRules.clockDeadline(from: now, hour: hour, minute: minute)
        startCountdown(deadline: spec.deadline, label: spec.label, presetMinutes: nil, now: now)
        let tail = finishCurrentEpisodeAfterCountdown ? "播完当前集暂停" : "自动暂停"
        onNotice?("已设为 \(spec.label) \(tail)")
    }

    /// Called when the current episode finishes playing. Returns true if sleep timer handled the end and should pause.
    func consumeEpisodeEnded() -> Bool {
        guard blocksAutoAdvance else { return false }
        setOff(silent: true)
        return true
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
        mode = .off
        waitingForEpisodeEnd = false
        remainingSeconds = 0
    }

    private func startCountdown(deadline: Date, label: String, presetMinutes: Int?, now: Date) {
        ticker?.cancel()
        let wasBlocking = blocksAutoAdvance
        waitingForEpisodeEnd = false
        mode = .countdown(deadline: deadline, label: label, presetMinutes: presetMinutes)
        remainingSeconds = SleepTimerRules.remainingSeconds(until: deadline, from: now)
        if wasBlocking { onAutoAdvancePolicyChanged?() }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.refresh()
            }
        }
    }

    /// A suspended app may resume an outstanding playback retry before the next timer tick.
    func refresh(now: Date = Date()) {
        guard case let .countdown(deadline, _, _) = mode, !waitingForEpisodeEnd else { return }
        let left = SleepTimerRules.remainingSeconds(until: deadline, from: now)
        remainingSeconds = left
        guard left == 0 else { return }
        ticker?.cancel()
        ticker = nil
        let action = SleepTimerRules.expiryAction(
            finishCurrentEpisode: finishCurrentEpisodeAfterCountdown,
            isActivelyPlaying: isActivelyPlaying?() ?? false
        )
        switch action {
        case .waitForEpisodeEnd:
            waitingForEpisodeEnd = true
            onAutoAdvancePolicyChanged?()
            onNotice?("定时已到，将在本集播完后自动暂停")
        case .pauseImmediately:
            setOff(silent: true)
            onPauseRequested?()
        }
    }

    private func handleFinishPreferenceChanged() {
        if !finishCurrentEpisodeAfterCountdown && waitingForEpisodeEnd {
            setOff(silent: true)
            onPauseRequested?()
        }
    }
}
