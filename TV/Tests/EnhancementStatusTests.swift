// SPDX-License-Identifier: GPL-3.0-only
import Foundation

extension TVCoreTests {
    static func enhancementStatusTests() {
        var status = TVEnhancementStatus()
        expect(status.lines.isEmpty, "original mode keeps the picture clean")
        status.selected = .ai
        status.installing = true
        status.playing = true
        expect(status.lines[1].contains("初始化"), "setting is not proof of an enhanced frame")
        status.installing = false
        status.heat = .critical
        status.frames = ("原生 AI 超分", "960×540", "1920×1080", 0, 0, false)
        expect(status.lines[2].contains("等待增强帧"), "zero frames never claim success")
        status.frames?.enhanced = 39
        expect(status.lines[1] == "960×540 → 1920×1080" && status.lines[2].contains("39 帧") &&
               status.lines[2].contains("Critical"), "actual successful returns under heat pressure")
        status.frames = ("清晰增强 · Metal", "720×1280", "720×1280", 11, 0, false)
        expect(status.lines[0].contains("未超分") && status.lines[1].contains("原尺寸"), "same size AI fallback")
        status.playing = false
        status.waiting = true
        expect(status.lines[0].contains("缓冲中"), "waiting for bytes")
        status.waiting = false
        expect(status.lines[0].contains("暂停"), "manual pause")
        status.fallback = "视频帧处理失败"
        expect(status.lines[0].contains("回到原画") && status.lines[1] == status.fallback &&
               status.lines[2].contains("此前增强 11 帧"), "preserve the reason and completed count")
        status.frames = nil
        expect(status.lines[2].contains("未增强"), "initialization failure")
        status.ahead = "等待后续集完整缓存"
        expect(status.lines[0].contains("原画") && status.lines[1].contains("后续集"), "no advance claims")
        status.ahead = TVEnhancementStatus.exportProgress([(5, 42), (4, 125)], jobs: 2, ready: 0)
        expect(status.lines[1].contains("第4集 125 帧 / 第5集 42 帧"), "separate counters in playback order")
        status.ahead = TVEnhancementStatus.exportProgress([(5, 42)], jobs: 1, ready: 1)
        expect(status.lines[0].contains("暂停") && status.lines[1].contains("42 帧"),
               "paused playback can have an active ahead export")
        status.prepared = "分块 AI 超分 · 1440×2560"
        expect(status.lines[2].contains("暂停") && status.lines[2].contains("42 帧"),
               "prepared current episode still shows work during pause")
        status.selected = .original
        expect(status.lines[0].contains("已提前处理") && status.lines[1] == status.prepared, "actual file wins")
        var activity = TVEnhancementStatus.Activity()
        expect(!activity.stalled(2, playing:true, now:0), "first observation")
        expect(!activity.stalled(2, playing:true, now:1.9), "grace period")
        expect(activity.stalled(2, playing:true, now:2), "no new frames")
        expect(!activity.stalled(3, playing:true, now:3), "resumed")
        expect(!activity.stalled(3, playing:false, now:30), "paused time excluded")
        expect(!activity.stalled(3, playing:true, now:90), "resume gets new baseline")
        print("PASS  Enhancement HUD actual renderer, completed frames, thermal pressure, stalls, fallback, advance and pause")
    }
}
