// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Show completed compositor work, never a prediction from the selected setting.
/// No URLs, account information, episode titles or raw errors go on the overlay.
struct TVEnhancementStatus {
    typealias Frames = (label: String, input: String, output: String, enhanced: Int, original: Int, failed: Bool)

    var selected: EnhancementMode = .original
    var playing = false
    var waiting = false
    var prepared: String?
    var ahead: String?
    var frames: Frames?
    var fallback: String?
    var installing = false
    var heat: EnhancementHeat = .unknown
    var stalled = false

    private var pressure: String {
        switch heat {
        case .critical: return "Critical · 建议降温"
        case .unknown: return "热状态未知"
        default: return "热状态 " + heat.name
        }
    }

    private var transport: String {
        waiting ? "缓冲中" : (playing ? "" : "暂停")
    }

    private func join(_ parts: String...) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// A running total drops when either encoder finishes. Label individual
    /// counters so moving to the next episode is distinguishable from a restart.
    static func exportProgress(_ work: [(episode: Int, frames: Int)], jobs: Int, ready: Int) -> String {
        let counts = work.sorted { $0.episode < $1.episode }.map {
            let progress = $0.frames > 0 ? "\($0.frames) 帧" : "准备中"
            return "第\($0.episode)集 " + progress
        }
        let active = counts.isEmpty ? "\(jobs) 路准备中" : counts.joined(separator: " / ")
        return active + " · 完成 \(ready) 集"
    }

    var lines: [String] {
        guard selected != .original || prepared != nil else { return [] }
        if let prepared {
            return ["本集已提前处理", prepared, join(transport, ahead ?? "", pressure)]
        }
        if let ahead {
            return [join("本集原画", transport), "后续集 · " + ahead, join(selected.title, pressure)]
        }
        if let fallback {
            let count = (frames?.enhanced ?? 0)
            return [join(count > 0 ? "已回到原画" : "本集原画", transport),
                    fallback, join(count > 0 ? "此前增强 \(count) 帧" : "未增强", pressure)]
        }
        guard let frames else {
            return [join("本集原画", transport), join(selected.title, installing ? "正在初始化" : "等待首帧"), pressure]
        }
        if frames.failed {
            return ["已回到原画", "处理失败", join("此前增强 \(frames.enhanced) 帧", pressure)]
        }
        let sizes = frames.input == frames.output ? "原尺寸 " + frames.output : frames.input + " → " + frames.output
        let mode = selected == .ai && frames.input == frames.output ? "未超分 · " + frames.label : frames.label
        let count = frames.enhanced == 0 ? "等待增强帧" : "已增强 \(frames.enhanced) 帧"
        let extra = frames.original > 0 ? "原帧 \(frames.original)" : ""
        return [join(mode, transport), join(sizes, stalled && playing ? "暂无新帧" : ""),
                join(count, extra, pressure)]
    }

    /// Track time since the last observed change, excluding pauses, seeks and buffering.
    struct Activity {
        private var last: (count: Int, time: Double)?
        mutating func stalled(_ count: Int?, playing: Bool, now: Double) -> Bool {
            guard let count, playing else { last = nil; return false }
            if let last, last.count == count { return now - last.time >= 2 }
            last = (count, now)
            return false
        }
    }
}
