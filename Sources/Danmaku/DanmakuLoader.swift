// SPDX-License-Identifier: GPL-3.0-only
// Ported from hongguo-android 0.7.32 (PR #13), danmaku/DanmakuLoader.kt.
import Foundation

/// Buffers official comments for one episode ahead of the playback position. Call loadUpTo from a
/// background task as playback advances (it is cheap and re-entrant); read visible comments with
/// read(fromMs:toMs:lateFromMs:previousCount:) from the UI. Failures back off silently — comments are a decoration and
/// must never interrupt playback.
final class DanmakuLoader: @unchecked Sendable {
    private let repository: DanmakuRepository
    private let seriesID: String
    private let vid: String
    private let leadMs: Int64
    private let clock: @Sendable () -> TimeInterval
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private let onFailure: @Sendable (Error) -> Void
    private let lock = NSLock()
    private var buffer = DanmakuBuffer()
    private var loading = false
    private var frontier: Int64 = 0
    private var exhausted = false
    private var failures = 0
    private var retryAfter: TimeInterval = 0
    /// Set from the host whenever the episode duration becomes known.
    private var duration: Int64
    var durationMs: Int64 {
        get { lock.withLock { duration } }
        set { lock.withLock { duration = newValue } }
    }

    init(repository: DanmakuRepository, seriesID: String, vid: String, durationMs: Int64,
         leadMs: Int64 = 60_000, clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         onFailure: @escaping @Sendable (Error) -> Void = { _ in }) {
        self.repository = repository
        self.seriesID = seriesID
        self.vid = vid
        self.duration = durationMs
        self.leadMs = leadMs
        self.clock = clock
        self.sleeper = sleeper
        self.onFailure = onFailure
    }

    /// Fetch windows until buffered past positionMs + lead. No-op while another load runs.
    func loadUpTo(_ positionMs: Int64) async {
        let shouldLoad = lock.withLock {
            guard duration > 0, !loading else { return false }
            loading = true
            return true
        }
        guard shouldLoad else { return }
        defer { lock.withLock { loading = false } }
        while true {
            let start = lock.withLock { () -> Int64? in
                if exhausted || clock() < retryAfter { return nil }
                if frontier >= duration { exhausted = true; return nil }
                if positionMs > frontier {
                    // A forward seek skips windows that will never be watched.
                    frontier = positionMs / DanmakuRepository.windowMs * DanmakuRepository.windowMs
                    if frontier > positionMs + leadMs { return nil }
                } else if frontier > positionMs + leadMs { return nil }
                return frontier
            }
            guard let start else { return }
            let window: DanmakuWindow
            do {
                window = try await repository.window(seriesID: seriesID, vid: vid, durationMs: durationMs, startMs: start)
            } catch {
                lock.withLock {
                    failures += 1
                    // Back off instead of retrying in a tight loop: the first request can trip
                    // risk control and a retry a second later usually goes through. Ten consecutive
                    // failures mean something is really wrong, so stop instead of hammering the API.
                    retryAfter = clock() + Self.backoffSeconds(failures)
                    if failures >= Self.maxFailures { exhausted = true }
                }
                onFailure(error)
                return
            }
            lock.withLock {
                failures = 0
                buffer.append(window.comments)
                frontier = window.nextStartMs > start ? window.nextStartMs : start + DanmakuRepository.windowMs
                if frontier >= duration { exhausted = true }
            }
        }
    }

    /// Reads a frame interval plus newly downloaded comments that should still be on screen.
    func read(fromMs: Int64, toMs: Int64, lateFromMs: Int64, previousCount: Int, mergeDuplicates: Bool) -> DanmakuFrame {
        lock.withLock {
            buffer.read(fromMs: fromMs, toMs: toMs, lateFromMs: lateFromMs, previousCount: previousCount,
                        mergeDuplicates: mergeDuplicates)
        }
    }

    private static let maxFailures = 10
    /// 1 s, 4 s, then 15 s for every further consecutive failure.
    static func backoffSeconds(_ failures: Int) -> TimeInterval {
        switch failures { case ...1: return 1; case 2: return 4; default: return 15 }
    }
}

/// The suffix belongs to the presentation only. Filters and like badges use the original comment.
struct DanmakuDisplay {
    let source: Danmaku
    let repetitions: Int
    var text: String {
        guard repetitions > 1 else { return source.text }
        return source.text.trimmingCharacters(in: .whitespacesAndNewlines) + " ×\(repetitions)"
    }
}

struct DanmakuFrame {
    let comments: [DanmakuDisplay]
    let count: Int
    let replaceVisible: Bool
}

/// Rows are sorted by playback time. Their insertion index distinguishes a late arrival from one
/// the renderer already saw, even when the two rows have the same time.
struct DanmakuBuffer {
    private struct Row {
        let comment: Danmaku
        let insertion: Int
        // Zero identifies a continuation that should only be shown in unmerged mode.
        var repetitions = 1
        var changedAt: Int
    }
    private var rows: [Row] = []
    private var seen = Set<String>()
    private var groupHeads: [String: Int] = [:]

    mutating func append(_ comments: [Danmaku]) {
        let oldCount = rows.count
        var needsSort = false
        for comment in comments {
            let key = comment.id.isEmpty ? "anonymous:\(comment.offsetMs):\(comment.text)" : "id:\(comment.id)"
            guard seen.insert(key).inserted else { continue }
            if let last = rows.last, last.comment.offsetMs > comment.offsetMs { needsSort = true }
            rows.append(Row(comment: comment, insertion: rows.count, changedAt: rows.count))
        }
        guard rows.count > oldCount else { return }
        if needsSort {
            rows.sort { ($0.comment.offsetMs, $0.insertion) < ($1.comment.offsetMs, $1.insertion) }
            groupHeads.removeAll(keepingCapacity: true)
        }
        // Group across page boundaries on arrival, never in the display-link loop. All official
        // comments supported here scroll; the first one determines the anchor and the like badge.
        for index in (needsSort ? 0 : oldCount)..<rows.count {
            let comment = rows[index].comment
            let key = comment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            rows[index].changedAt = oldCount
            if let head = groupHeads[key], comment.offsetMs - rows[head].comment.offsetMs <= 3_000 {
                rows[head].repetitions += 1
                rows[head].changedAt = oldCount
                rows[index].repetitions = 0
            } else {
                groupHeads[key] = index
                rows[index].repetitions = 1
            }
        }
    }

    func read(fromMs: Int64, toMs: Int64, lateFromMs: Int64, previousCount: Int, mergeDuplicates: Bool = true) -> DanmakuFrame {
        let start = rows.count == previousCount ? fromMs : min(fromMs, lateFromMs)
        guard start < toMs, !rows.isEmpty else { return DanmakuFrame(comments: [], count: rows.count, replaceVisible: false) }
        var lower = 0, upper = rows.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if rows[middle].comment.offsetMs < start { lower = middle + 1 }
            else { upper = middle }
        }
        // A late page can grow or move a group already on screen. Replace that visible interval
        // at its original playback anchors instead of emitting another copy of its first comment.
        let replace = mergeDuplicates && previousCount > 0 && previousCount != rows.count &&
            rows[lower...].prefix(while: { $0.comment.offsetMs < fromMs }).contains { $0.changedAt >= previousCount }
        var visible: [DanmakuDisplay] = []
        for row in rows[lower...] {
            guard row.comment.offsetMs < toMs else { break }
            if mergeDuplicates && row.repetitions == 0 { continue }
            if replace || row.comment.offsetMs >= fromMs || row.insertion >= previousCount {
                visible.append(DanmakuDisplay(source: row.comment, repetitions: mergeDuplicates ? row.repetitions : 1))
            }
        }
        return DanmakuFrame(comments: visible, count: rows.count, replaceVisible: replace)
    }
}
