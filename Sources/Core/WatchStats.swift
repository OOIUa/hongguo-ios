// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Combine

/// Local Gregorian day number. Apply the offset at the observation, not today's offset.
/// Persistent keys keep their original calendar labels even after a time-zone change.
private func watchDay(_ date: Date) -> Int {
    let offset = TimeInterval(TimeZone.current.secondsFromGMT(for: date))
    return Int(floor((date.timeIntervalSince1970 + offset) / 86_400))
}

private func daysSinceMonday(_ date: Date) -> Int {
    (Calendar(identifier: .gregorian).component(.weekday, from: date) + 5) % 7
}

struct WatchStatsSnapshot: Equatable, Sendable {
    fileprivate var days: [Int: Int64] = [:]

    init() {}

    func millis(on date: Date) -> Int64 { days[watchDay(date), default: 0] }
    var totalMillis: Int64 { days.values.reduce(0, +) }

    func weekMillis(today: Date) -> Int64 {
        let end = watchDay(today)
        return (0...daysSinceMonday(today)).reduce(0) { $0 + days[end - $1, default: 0] }
    }

    func streakDays(today: Date) -> Int {
        var day = watchDay(today)
        if days[day] == nil { day -= 1 }
        let end = day
        while days[day] != nil { day -= 1 }
        return end - day
    }
}

func watchHeatmapDates(today: Date) -> [Date] {
    let calendar = Calendar(identifier: .gregorian)
    let offset = 15 * 7 + daysSinceMonday(today)
    let start = calendar.startOfDay(for: today)
    return (0..<112).map { index in
        // Advancing by a calendar day keeps the grid aligned through DST transitions.
        calendar.startOfDay(for: calendar.date(byAdding: .day, value: index - offset, to: start)!)
    }
}

func watchHeatmapMonths(dates: [Date], today: Date) -> [(column: Int, month: Int)] {
    let calendar = Calendar(identifier: .gregorian)
    return dates.enumerated().compactMap { index, date in
        guard date <= today, calendar.component(.day, from: date) == 1 else { return nil }
        return (index / 7, calendar.component(.month, from: date))
    }
}

func watchHeatLevel(_ millis: Int64) -> Int {
    switch millis {
    case ...0: return 0
    case ..<600_000: return 1
    case ..<1_800_000: return 2
    case ..<3_600_000: return 3
    default: return 4
    }
}

func formatWatchDuration(_ millis: Int64) -> String {
    guard millis > 0 else { return "0分钟" }
    let totalMinutes = millis / 60_000
    guard totalMinutes > 0 else { return "不足1分钟" }
    let days = totalMinutes / 1_440
    let hours = totalMinutes / 60 % 24
    let minutes = totalMinutes % 60
    return (days > 0 ? "\(days)天" : "") + (hours > 0 ? "\(hours)小时" : "") + (minutes > 0 ? "\(minutes)分钟" : "")
}

/// One device-wide store. Nothing in this file identifies an account, drama or episode.
@MainActor
final class WatchStatsStore: ObservableObject {
    #if os(tvOS)
    static let shared = WatchStatsStore(directory: URL.cachesDirectory.appendingPathComponent("Hongguo"))
    #else
    static let shared = WatchStatsStore()
    #endif
    @Published private(set) var snapshot = WatchStatsSnapshot()

    private let file: URL
    private let now: () -> Date
    private var today: Int
    private var delayedFlush: Task<Void, Never>?
    private var pendingMillis: Int64 = 0
    private var dirty = false
    private var writable = true
    private static let saveInterval: Int64 = 5_000
    private static let maxDayMillis: Int64 = 86_400_000
    private static let io = DispatchQueue(label: "com.hongguo.watch-stats", qos: .utility)

    init(directory: URL? = nil, now: @escaping () -> Date = Date.init) {
        self.now = now
        today = watchDay(now())
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hongguo", isDirectory: true)
        file = root.appendingPathComponent("WatchStats", isDirectory: true).appendingPathComponent("days-v1.json")
        // A bounded first read also orders a reopened store after any outstanding writes.
        do {
            let archive = try Self.io.sync { try WatchStatsArchive.read(file) }
            guard archive.version == 1 else { writable = false; return }
            var restored: [Int: Int64] = [:]
            for (key, value) in archive.days {
                guard let day = Int(key), let millis = value.millis, millis > 0 else { continue }
                restored[day] = min(Self.maxDayMillis, millis)
            }
            snapshot.days = restored
            prune()
        } catch is DecodingError {
            // A malformed archive is replaced on the next real playback.
        } catch {
            // A protected or inaccessible file must not be overwritten by a partial count.
            writable = false
        }
    }

    func add(milliseconds: Int64, on date: Date) {
        guard milliseconds > 0 else { return }
        refresh()
        let day = watchDay(date)
        guard window.contains(day) else { return }
        let previous = snapshot.days[day, default: 0]
        let delta = min(milliseconds, Self.maxDayMillis - previous)
        guard delta > 0 else { return }
        snapshot.days[day] = previous + delta
        pendingMillis += delta
        dirty = true
        if pendingMillis >= Self.saveInterval {
            flush()
        } else if delayedFlush == nil {
            // A pause can leave a short interval with no further playback callbacks.
            delayedFlush = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: UInt64(Self.saveInterval) * 1_000_000) }
                catch { return }
                self?.flush()
            }
        }
    }

    func refresh() {
        let current = watchDay(now())
        guard current != today else { return }
        today = current
        prune()
    }

    private var window: ClosedRange<Int> { (today - 729)...today }

    private func prune() {
        let kept = snapshot.days.filter { window.contains($0.key) }
        guard kept.count != snapshot.days.count else { return }
        snapshot.days = kept
        dirty = true
        flush()
    }

    func clear() {
        snapshot = WatchStatsSnapshot()
        writable = true
        dirty = true
        flush()
    }

    func flush() {
        delayedFlush?.cancel()
        delayedFlush = nil
        pendingMillis = 0
        guard dirty, writable else { return }
        dirty = false
        // All enqueues occur on the main actor. In particular, deletion follows every old
        // write, and a pending timer never holds a copy of the pre-clear snapshot.
        let days = snapshot.days
        Self.io.async { [weak self, file] in
            do {
                try WatchStatsArchive.write(days, to: file)
            } catch {
                Task { @MainActor [weak self] in
                    if self?.snapshot.days == days { self?.dirty = true }
                }
            }
        }
    }
}

private struct WatchStatsArchive: Decodable {
    let version: Int
    let days: [String: Value]

    /// A single malformed value should not invalidate all of the other dates.
    struct Value: Decodable {
        let millis: Int64?
        init(from decoder: Decoder) { millis = try? decoder.singleValueContainer().decode(Int64.self) }
    }

    static func read(_ file: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: file.path) else { return Self(version: 1, days: [:]) }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 64 * 1024 else { return Self(version: 1, days: [:]) }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    static func write(_ days: [Int: Int64], to file: URL) throws {
        let manager = FileManager.default
        if days.isEmpty {
            if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
            return
        }
        var directory = file.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        let rows = Dictionary(uniqueKeysWithValues: days.map { (String($0.key), $0.value) })
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "days": rows], options: .sortedKeys)
        try data.write(to: file, options: .atomic)
        var location = file
        try location.setResourceValues(values)
    }
}
