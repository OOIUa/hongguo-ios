// SPDX-License-Identifier: GPL-3.0-only
// Only synthetic dates and temporary, injected storage. Never access WatchStatsStore.shared.
import Foundation

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ value: Bool, _ description: String) throws {
    guard value else { throw Failure(description: description) }
}

@main @MainActor
struct WatchStatsSelfTest {
    private static let calendar = Calendar(identifier: .gregorian)
    private static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private static func offset(_ day: Date, _ count: Int) -> Date {
        calendar.date(byAdding: .day, value: count, to: day)!
    }

    static func main() async {
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("watch-stats-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try heatmap()
            try summary(root.appendingPathComponent("summary"))
            try retentionAndRecovery(root.appendingPathComponent("recovery"))
            try playbackAcrossMidnight(root.appendingPathComponent("playback"))
            try await persistenceAndClear(root.appendingPathComponent("local"))
            print("PASS [\(TimeZone.current.identifier)] 16-week grid, local days and streaks, 730-day retention, recovery, backup exclusion, cache independence and ordered clear")
        } catch {
            print("FAIL [\(TimeZone.current.identifier)] \(error)")
            exit(1)
        }
    }

    private static func heatmap() throws {
        let today = date(2026, 12, 9, 18)
        let dates = watchHeatmapDates(today: today)
        try expect(dates.count == 112 && dates.first == date(2026, 8, 24) && dates.last == date(2026, 12, 13),
                   "Expected 16 weeks from Monday through Sunday")
        let labels = watchHeatmapMonths(dates: dates, today: today)
        try expect(labels.map(\.column) == [1, 5, 9, 14] && labels.map(\.month) == [9, 10, 11, 12],
                   "Each month starts at its real week column")
        let lastNovember = date(2026, 11, 30)
        try expect(watchHeatmapMonths(dates: watchHeatmapDates(today: lastNovember), today: lastNovember).last?.month == 11,
                   "Do not show a future month in the current week")
        for anchor in [date(2026, 3, 11), today] {
            let grid = watchHeatmapDates(today: anchor)
            for index in grid.indices {
                let day = grid[index]
                try expect(day == calendar.startOfDay(for: day) && day == offset(calendar.startOfDay(for: anchor), index - 107),
                           "DST must not displace a cell from its local day")
            }
        }
        try expect([0, 1, 599_999, 600_000, 1_800_000, 3_600_000].map(watchHeatLevel) == [0, 1, 1, 2, 3, 4],
                   "Expected the Android heat levels")
        try expect([0, 1, 59_999, 60_000, 599_999, 90_300_000].map(formatWatchDuration) ==
                   ["0分钟", "不足1分钟", "不足1分钟", "1分钟", "9分钟", "1天1小时5分钟"], "Unexpected duration rounding")
    }

    private static func summary(_ root: URL) throws {
        let today = date(2026, 3, 10, 12)
        let store = WatchStatsStore(directory: root, now: { today })
        try expect(store.snapshot == WatchStatsSnapshot(), "New store must be empty")
        store.add(milliseconds: 50_000, on: date(2026, 3, 8))
        store.add(milliseconds: 10_000, on: date(2026, 3, 8, 23))
        store.add(milliseconds: 2_000, on: date(2026, 3, 9, 23))
        try expect(store.snapshot.streakDays(today: today) == 2, "A streak survives an unwatched morning")
        store.add(milliseconds: 3_000, on: date(2026, 3, 10))
        store.add(milliseconds: -1, on: today)
        store.add(milliseconds: 1_000, on: offset(today, 1))
        try expect(store.snapshot.millis(on: date(2026, 3, 8, 1)) == 60_000, "Group by local day across a DST boundary")
        try expect(store.snapshot.weekMillis(today: today) == 5_000, "Sunday must not count towards Monday's week")
        try expect(store.snapshot.streakDays(today: today) == 3 && store.snapshot.totalMillis == 65_000, "Unexpected streak or total")
        store.flush()
        let restored = WatchStatsStore(directory: root, now: { today })
        try expect(restored.snapshot == store.snapshot, "Expected an exact round trip")
    }

    private static func retentionAndRecovery(_ root: URL) throws {
        var today = date(2026, 12, 9)
        let folder = root.appendingPathComponent("WatchStats")
        let file = folder.appendingPathComponent("days-v1.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let day = calendar.dateComponents([.day], from: date(1970, 1, 1), to: today).day!
        let mixed = """
        {"version":1,"days":{"\(day - 730)":500,"\(day - 729)":1000,"\(day + 1)":9000,
        "\(day)":1234,"\(day - 1)":false,"\(day - 2)":-1,"\(day - 3)":"bad","invalid":42}}
        """
        try Data(mixed.utf8).write(to: file)
        let store = WatchStatsStore(directory: root, now: { today })
        try expect(store.snapshot.totalMillis == 2_234, "Ignore malformed rows and dates outside the 730-day window")
        today = offset(today, 1)
        store.refresh()
        store.add(milliseconds: 100, on: offset(today, -730))
        try expect(store.snapshot.totalMillis == 1_234, "Advancing the date must prune even with no playback")
        let reopened = WatchStatsStore(directory: root, now: { today })
        try expect(reopened.snapshot == store.snapshot, "Pruning must persist")
        try Data("{broken".utf8).write(to: file)
        let repaired = WatchStatsStore(directory: root, now: { today })
        try expect(repaired.snapshot.totalMillis == 0, "Broken JSON should not create phantom time")
        repaired.add(milliseconds: 1, on: today)
        repaired.add(milliseconds: .max, on: today)
        repaired.flush()
        try expect(WatchStatsStore(directory: root, now: { today }).snapshot.totalMillis == 86_400_000,
                   "Repair on playback and saturate at one day without overflow")
    }

    private static func playbackAcrossMidnight(_ root: URL) throws {
        let midnight = date(2026, 3, 9)
        var now = midnight.addingTimeInterval(-0.75)
        var elapsed: Int64 = 0
        let store = WatchStatsStore(directory: root, now: { now })
        let tracker = WatchTimeTracker(store: store, elapsedMillis: { elapsed }, now: { now }, calendar: calendar)
        let token = tracker.bind()
        tracker.update(token, playing: true)
        elapsed += 2_000
        now.addTimeInterval(2)
        tracker.update(token, playing: false, visible: false)
        let reopened = WatchStatsStore(directory: root, now: { now })
        try expect(reopened.snapshot.millis(on: offset(midnight, -1)) == 750 && reopened.snapshot.millis(on: midnight) == 1_250,
                   "Tracker and store must agree on the local midnight after a DST change")
        tracker.update(token, playing: true)
        elapsed += 800
        now.addTimeInterval(0.8)
        tracker.clear()
        elapsed += 400
        now.addTimeInterval(0.4)
        tracker.close(token)
        try expect(WatchStatsStore(directory: root, now: { now }).snapshot.totalMillis == 400,
                   "Clearing during playback must discard the unreported part of the active session")
    }

    private static func persistenceAndClear(_ root: URL) async throws {
        let today = date(2026, 12, 9)
        let store = WatchStatsStore(directory: root, now: { today })
        let file = root.appendingPathComponent("WatchStats/days-v1.json")
        let library = root.appendingPathComponent("library-v1.json")
        let updates = root.appendingPathComponent("updates")
        try FileManager.default.createDirectory(at: updates, withIntermediateDirectories: true)
        try Data("unrelated".utf8).write(to: library)
        try Data("cache".utf8).write(to: updates.appendingPathComponent("test.bin"))
        store.add(milliseconds: 5_000, on: today)
        store.add(milliseconds: 500, on: today)
        store.flush()
        try expect(WatchStatsStore(directory: root, now: { today }).snapshot.totalMillis == 5_500, "Flush the short tail")
        try expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true,
                   "Atomic replacement must preserve backup exclusion")
        _ = try await CacheStorage.clearAll(clearMedia: {}, clearImage: {}, updatesDirectory: updates,
                                            measureMedia: { 0 }, measureImage: { 0 })
        try expect(CacheStorage.directorySize(at: updates) == 0, "The synthetic cache must be cleared")
        try expect(WatchStatsStore(directory: root, now: { today }).snapshot.totalMillis == 5_500, "Cache cleanup must keep statistics")

        for _ in 0..<10 { store.add(milliseconds: 5_000, on: today) }
        store.add(milliseconds: 1_000, on: today)
        store.clear()
        try expect(store.snapshot.totalMillis == 0, "Clear must update the UI immediately")
        try expect(WatchStatsStore(directory: root, now: { today }).snapshot.totalMillis == 0, "Older writes resurrected the data")
        try expect(!FileManager.default.fileExists(atPath: file.path), "Clear left a statistics file")
        try expect(try Data(contentsOf: library) == Data("unrelated".utf8), "Clear must not change library data")
        store.add(milliseconds: 250, on: today)
        if CommandLine.arguments.contains("--check-timer") {
            try await Task.sleep(nanoseconds: 5_300_000_000)
        } else {
            store.flush()
        }
        try expect(WatchStatsStore(directory: root, now: { today }).snapshot.totalMillis == 250, "Only new playback should survive clear")
    }
}
