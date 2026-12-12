import Foundation

/// Feed playback and the full player can successively own the same AVQueuePlayer.
/// A binding token keeps delayed events from the old screen out of the new interval.
@MainActor
final class WatchTimeTracker {
    static let shared = WatchTimeTracker(store: .shared)

    private let store: WatchStatsStore
    private let elapsedMillis: () -> Int64
    private let now: () -> Date
    private let calendar: Calendar
    private var owner: UUID?
    private var startedAt: Int64?
    private var checkpointTask: Task<Void, Never>?
    private var needsFlush = false

    init(store: WatchStatsStore,
         elapsedMillis: @escaping () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) },
         now: @escaping () -> Date = Date.init, calendar: Calendar = .autoupdatingCurrent) {
        self.store = store
        self.elapsedMillis = elapsedMillis
        self.now = now
        self.calendar = calendar
    }

    func bind() -> UUID {
        close(owner)
        let token = UUID()
        owner = token
        return token
    }

    func update(_ token: UUID?, playing: Bool, seeking: Bool = false, visible: Bool = true, pictureInPicture: Bool = false) {
        guard let token, owner == token else { return }
        let watching = playing && !seeking && (visible || pictureInPicture)
        if watching, startedAt == nil {
            startedAt = elapsedMillis()
            checkpointTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard let self, self.owner == token, !Task.isCancelled else { return }
                    self.checkpoint()
                }
            }
        } else if !watching, startedAt != nil {
            checkpointTask?.cancel()
            checkpointTask = nil
            checkpoint()
            startedAt = nil
        }
        if !visible && !pictureInPicture && needsFlush {
            needsFlush = false
            store.flush()
        }
    }

    func close(_ token: UUID?) {
        guard let token, owner == token else { return }
        update(token, playing: false, visible: false)
        owner = nil
    }

    func clear() {
        if startedAt != nil { startedAt = elapsedMillis() }
        needsFlush = false
        store.clear()
    }

    private func checkpoint() {
        guard let start = startedAt else { return }
        let current = elapsedMillis()
        startedAt = current
        let duration = current - start
        guard duration > 0 else { return }
        needsFlush = true

        // Use local time only to divide the measured duration at calendar day boundaries.
        // Clock edits, timezone changes and playback rates never change the elapsed total.
        let end = Int64((now().timeIntervalSince1970 * 1_000).rounded())
        var cursor = end - duration
        while cursor < end {
            let date = Date(timeIntervalSince1970: Double(cursor) / 1_000)
            let midnight = calendar.dateInterval(of: .day, for: date)?.end
            let boundary = midnight.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) } ?? end
            let next = boundary > cursor ? min(boundary, end) : end
            store.add(milliseconds: next - cursor, on: date)
            cursor = next
        }
    }
}
