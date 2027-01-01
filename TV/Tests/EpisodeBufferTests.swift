// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Deterministic file fetches. The test controls completion order, including
/// a source that finishes writing its file despite having been cancelled.
@MainActor private final class BufferSource {
    typealias Key = EpisodeBuffer.Key
    typealias File = EpisodeBuffer.File
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var calls: [Key] = []
    var waiting: [Int: CheckedContinuation<Void, Never>] = [:]
    var cancelled: Set<Int> = []
    var pins: Set<URL> = []
    var changes = 0

    func start(_ buffer: EpisodeBuffer, fail: Bool = false) {
        buffer.startNext(fetch: { [self] key in
            let id = calls.count
            calls.append(key)
            await withCheckedContinuation { waiting[id] = $0 }
            if Task.isCancelled { cancelled.insert(id) }
            if fail { throw URLError(.timedOut) }
            let url = root.appendingPathComponent("file-\(id).mp4")
            try Data(key.episode.utf8).write(to: url)
            TVCoreTests.expect(pins.insert(url).inserted, "duplicate pin")
            return File(url: url, definition: key.quality, downloaded: false)
        }, changed: { [self] in changes += 1 })
    }

    func release(_ file: File) {
        TVCoreTests.expect(pins.remove(file.url) != nil, "released an unowned file")
    }

    func wait(_ reason: String, until done: () -> Bool) async throws {
        for _ in 0..<2000 {
            if done() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        fatalError("Timed out waiting for " + reason)
    }

    func begin(_ key: Key, in buffer: EpisodeBuffer, fail: Bool = false) async throws -> Int {
        let id = calls.count
        // Extra playback ticks during a fetch must not schedule parallel work.
        for _ in 0..<5 { start(buffer, fail: fail) }
        try await wait("fetch") { self.waiting[id] != nil }
        TVCoreTests.expect(calls[id] == key && calls.count == id + 1, "unexpected or concurrent fetch")
        return id
    }

    func finish(_ id: Int) async throws {
        let before = changes
        waiting.removeValue(forKey: id)?.resume()
        try await wait("file completion") { self.changes > before }
    }

    func fill(_ key: Key, in buffer: EpisodeBuffer) async throws {
        let id = try await begin(key, in: buffer)
        try await finish(id)
    }
}

extension TVCoreTests {
    @MainActor static func episodeBufferTests() async throws {
        typealias Key = EpisodeBuffer.Key
        let source = BufferSource()
        try FileManager.default.createDirectory(at: source.root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: source.root) }
        let buffer = EpisodeBuffer(release: source.release)
        let keys = (2...7).map { Key(series: "demo", episode: String($0), quality: "720p", album: false) }
        let (a, b, c, d) = (keys[0], keys[1], keys[2], keys[3])
        expect(EpisodePreloadDepth.maximum == 5, "allow up to five future episodes")
        expect([Int.min, 0, 1, 2, 4, 5, 6, Int.max].map(EpisodePreloadDepth.clamp)
               == [1, 1, 1, 2, 4, 5, 5, 5], "clamp saved depths, including invalid and legacy values")
        let firstFive = Array(keys.prefix(5))
        buffer.retain([a, a] + keys)
        expect(buffer.keys == firstFive, "duplicates must not displace a distinct episode")
        for key in firstFive { try await source.fill(key, in: buffer) }
        expect(buffer.count == 5 && source.pins.count == 5, "five complete pinned files")
        for key in firstFive {
            expect(buffer.hasFile(key), "readiness check is non-consuming")
            source.start(buffer)
            guard let file = buffer.take(key) else { fatalError("missing promoted episode") }
            let data = try Data(contentsOf: file.url)
            expect(data == Data(key.episode.utf8) && file.definition == key.quality, "promote the correct file")
            expect(!buffer.hasFile(key) && buffer.take(key) == nil && source.pins.contains(file.url),
                   "ownership transfers exactly once")
            source.release(file)
        }
        expect(source.calls == firstFive && source.pins.isEmpty, "promotions never refetch")

        // Episode 1 has episodes 2–6 ready. Jump to 5 and advance to 6.
        // Preserve overlapping files and never pin six future episodes.
        let window = (2...11).map { Key(series: "demo", episode: String($0), quality: "720p", album: false) }
        let beforeWindow = source.calls.count
        buffer.retain(window)
        for key in firstFive { try await source.fill(key, in: buffer) }
        guard let fifth = buffer.take(window[3]) else { fatalError("jump to episode five") }
        buffer.retain(Array(window.dropFirst(4)))
        expect(buffer.count == 1 && buffer.hasFile(window[4]) && source.pins.count == 2,
               "direct jump retains only the promoted file and episode six")
        for key in window[5...8] { try await source.fill(key, in: buffer) }
        guard let sixth = buffer.take(window[4]) else { fatalError("advance to episode six") }
        source.release(fifth)
        buffer.retain(Array(window.suffix(5)))
        try await source.fill(window[9], in: buffer)
        expect(buffer.count == 5 && source.pins.count == 6 && Array(source.calls.dropFirst(beforeWindow)) == window,
               "5 to 6 refills just episode eleven and counts the playing pin separately")
        buffer.retain(Array(window[5...6]))
        expect(buffer.count == 2 && source.pins.count == 3 && buffer.hasFile(window[5]) && buffer.hasFile(window[6]),
               "reducing depth from five to two releases the three most distant files")
        buffer.clear()
        expect(source.pins == [sixth.url], "disabling does not release the playing file")
        source.release(sixth)

        buffer.retain([a, a, b])
        expect(buffer.keys == [a, b], "deduplicate targets")
        try await source.fill(a, in: buffer)
        let rolling = try await source.begin(b, in: buffer)
        guard let playing = buffer.take(a) else { fatalError("first handoff") }
        buffer.retain([b, c])
        source.start(buffer)
        try await source.finish(rolling)
        expect(source.cancelled.isEmpty && buffer.count == 1, "rolling window keeps overlapping fetches alive")
        try await source.fill(c, in: buffer)
        guard let jumped = buffer.take(c) else { fatalError("jump directly to the second future episode") }
        buffer.retain([d])
        expect(source.pins == [playing.url, jumped.url], "jump evicts only skipped files")
        source.release(playing)
        source.release(jumped)

        for replacement in [Key(series: d.series, episode: d.episode, quality: "1080p", album: false),
                            Key(series: "other", episode: d.episode, quality: d.quality, album: false),
                            Key(series: d.series, episode: d.episode, quality: d.quality, album: true)] {
            buffer.retain([d])
            try await source.fill(d, in: buffer)
            buffer.retain([replacement])
            expect(buffer.take(d) == nil && source.pins.isEmpty, "quality, series and album invalidate stale files")
        }

        buffer.retain([a, b])
        try await source.fill(a, in: buffer)
        let stale = try await source.begin(b, in: buffer)
        buffer.clear() // Account changed, even though the same episode is selected.
        expect(source.pins.isEmpty && buffer.keys.isEmpty, "account reset releases ready files")
        buffer.retain([b])
        let current = try await source.begin(b, in: buffer)
        let changes = source.changes
        source.waiting.removeValue(forKey: stale)?.resume()
        try await source.wait("late cancellation") { source.cancelled.contains(stale) && source.pins.isEmpty }
        expect(buffer.count == 0 && source.changes == changes, "old account cannot publish a late result")
        try await source.finish(current)
        expect(buffer.count == 1, "new account's same-key request survived")
        buffer.clear()
        expect(buffer.count == 0 && source.pins.isEmpty, "disabling preload releases every pin")

        buffer.retain([a, b])
        try await source.fill(a, in: buffer)
        let suspended = try await source.begin(b, in: buffer, fail: true)
        buffer.suspend()
        source.waiting.removeValue(forKey: suspended)?.resume()
        try await source.wait("suspended download") { source.cancelled.contains(suspended) }
        expect(!buffer.blocked && buffer.hasFile(a) && !buffer.hasFile(b), "suspending preserves complete files")
        let partial = try await source.begin(b, in: buffer)
        expect(buffer.take(b) == nil && buffer.keys == [a], "never promote a partial download")
        source.waiting.removeValue(forKey: partial)?.resume()
        try await source.wait("partial download released") { source.cancelled.contains(partial) && source.pins.count == 1 }
        buffer.clear()

        buffer.retain([a, b])
        let failed = try await source.begin(a, in: buffer, fail: true)
        try await source.finish(failed)
        expect(buffer.blocked && buffer.count == 0, "failures cannot publish a file")
        for _ in 0..<10 { source.start(buffer) }
        try await Task.sleep(nanoseconds: 5_000_000)
        expect(source.calls.count == failed + 1, "periodic ticks cannot retry a failed slot")
        buffer.retain([b])
        expect(!buffer.blocked, "advance past failed episode")
        try await source.fill(b, in: buffer)
        buffer.clear()
        var ephemeral: EpisodeBuffer? = EpisodeBuffer(release: source.release)
        ephemeral?.retain([a])
        try await source.fill(a, in: ephemeral!)
        ephemeral = nil
        try await source.wait("buffer deinit") { source.pins.isEmpty }
        expect(source.waiting.isEmpty && source.pins.isEmpty, "all tasks finished and pins balanced")
        print("PASS  Five-file window, 5 to 6 handoff, shrinking, deduplication, jumps, cancellation and pin ownership")
    }
}
