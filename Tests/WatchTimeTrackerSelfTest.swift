import Foundation

// test-player-session.sh links this in-memory sink in place of the device store.
// Running the host AVFoundation suite must never read or change personal statistics.
@MainActor final class WatchStatsStore {
    static let shared = WatchStatsStore()
    var entries: [(milliseconds: Int64, date: Date)] = []
    var total: Int64 { entries.reduce(0) { $0 + $1.milliseconds } }
    var flushes = 0
    func add(milliseconds: Int64, on date: Date) { entries.append((milliseconds, date)) }
    func flush() { flushes += 1 }
    func clear() { entries.removeAll() }
}

@MainActor enum WatchTimeTrackerSelfTest {
    static func verify() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        var wall = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 23, minute: 59, second: 58))!
        var uptime: Int64 = 0
        let store = WatchStatsStore()
        let tracker = WatchTimeTracker(store: store, elapsedMillis: { uptime }, now: { wall }, calendar: calendar)
        func advance(_ ms: Int64) {
            uptime += ms
            wall.addTimeInterval(Double(ms) / 1_000)
        }
        let preview = tracker.bind()
        tracker.update(preview, playing: true)
        advance(5_000)
        let full = tracker.bind()
        precondition(store.entries.map(\.milliseconds) == [2_000, 3_000])
        precondition(store.entries.map { calendar.component(.year, from: $0.date) } == [2026, 2027])
        tracker.update(full, playing: true)
        advance(700)
        tracker.close(preview)
        tracker.update(preview, playing: true)
        tracker.update(full, playing: true)
        advance(300)
        tracker.update(full, playing: false)
        precondition(store.total == 6_000)
        advance(10_000)
        tracker.update(full, playing: true, seeking: true)
        advance(1_250)
        tracker.update(full, playing: true, visible: false)
        advance(10_000)
        tracker.update(full, playing: true, visible: false, pictureInPicture: true)
        advance(1_100)
        tracker.update(full, playing: true, visible: false)
        precondition(store.total == 7_100)
        tracker.update(full, playing: true)
        advance(250)
        tracker.clear()
        precondition(store.total == 0)
        wall.addTimeInterval(-3_600)
        advance(450)
        tracker.close(full)
        let flushes = store.flushes
        tracker.close(full)
        precondition(store.flushes == flushes && store.total == 450)
        print("PASS monotonic watch time, midnight, handoff, stale events, drag, background, PiP and clearing")
    }
}
