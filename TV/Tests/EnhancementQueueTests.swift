// SPDX-License-Identifier: GPL-3.0-only
import Foundation

private final class EnhancedFile: Sendable {
    let job: Int
    init(job: Int) { self.job = job }
}

/// Separate task start from completion, allowing cancelled jobs to finish late.
@MainActor private final class EnhancementProbe {
    weak var queue: EnhancementQueue<EnhancedFile>?
    var requests: [EnhancementRequest] = []
    var limit = 1
    var calls: [EnhancementRequest] = []
    var pending: [Int: CheckedContinuation<Bool, Never>] = [:]
    var cancelled: Set<Int> = []
    var changes = 0
    weak var discarded: EnhancedFile?

    func tick() {
        queue?.update(requests, limit: limit, run: { [self] request in
            let id = calls.count
            calls.append(request)
            let success = await withCheckedContinuation { pending[id] = $0 }
            if Task.isCancelled { cancelled.insert(id) }
            guard success else { throw URLError(.cannotDecodeContentData) }
            let result = EnhancedFile(job: id)
            if Task.isCancelled { discarded = result }
            return result
        }, changed: { [self] in
            changes += 1
            tick() // Reentrant scheduling, just like a player rechecking its budget.
        })
    }

    func wait(_ reason: String, until done: () -> Bool) async {
        for _ in 0..<2000 {
            if done() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        fatalError("Timed out waiting for " + reason)
    }

    func finish(_ id: Int, success: Bool = true, stale: Bool = false) async {
        let before = changes
        guard let completion = pending.removeValue(forKey: id) else { fatalError("No such job") }
        completion.resume(returning: success)
        if stale {
            await wait("cancelled job cleanup") { cancelled.contains(id) && discarded == nil }
            TVCoreTests.expect(changes == before, "stale job cannot notify the player")
        } else {
            await wait("completion") { changes == before + 1 }
        }
    }
}

extension TVCoreTests {
    @MainActor static func enhancementQueueTests() async {
        func request(_ id: String, file: String? = nil, mode: EnhancementMode = .ai) -> EnhancementRequest {
            let key = EpisodeBuffer.Key(series: "test", episode: id, quality: "auto", album: false)
            return EnhancementRequest(key: key, url: URL(fileURLWithPath: "/fixtures/" + (file ?? id) + ".mp4"), mode: mode)
        }
        let a = request("1"), b = request("2"), c = request("3")
        let queue = EnhancementQueue<EnhancedFile>()
        let worker = EnhancementProbe()
        worker.queue = queue
        worker.requests = [a, a, b, c]
        for _ in 0..<10 { worker.tick() }
        await worker.wait("first job") { worker.calls.count == 1 }
        expect(worker.calls == [a] && queue.runningCount == 1, "serial priority and duplicate suppression")
        await worker.finish(0)
        await worker.wait("second job") { worker.calls.count == 2 }
        await worker.finish(1, success: false)
        await worker.wait("skip failed job") { worker.calls.count == 3 }
        await worker.finish(2)
        for _ in 0..<10 { worker.tick() }
        expect(worker.calls == [a, b, c] && queue.runningCount == 0, "never retry failed jobs on player ticks")
        expect(queue.readyCount == 2 && queue.failedCount == 1 && queue.value(for: b) == nil, "isolate failures")
        worker.limit = 0
        worker.tick()
        worker.discarded = queue.value(for: a)
        expect(worker.discarded?.job == 0, "zero budget keeps finished results")
        queue.retain([b.key, c.key])
        expect(worker.discarded == nil && queue.value(for: c)?.job == 2 && queue.failedCount == 1, "release only evicted results")
        queue.clear()
        expect(queue.readyCount == 0 && queue.failedCount == 0, "clear resets results and failures")

        worker.limit = 99
        worker.tick()
        await worker.wait("paired jobs") { worker.calls.count == 5 }
        let pair = worker.calls[3...4]
        expect(Set(pair) == [a, b] && queue.runningCount == 2, "at most two distinct files at once")
        let oldA = pair.firstIndex(of: a)!, keptB = pair.firstIndex(of: b)!
        worker.requests = [b, c]
        queue.retain([b.key, c.key])
        expect(queue.runningCount == 1, "roll retains overlapping work")
        worker.tick()
        await worker.wait("refill second slot") { worker.calls.count == 6 }
        expect(worker.calls[5] == c, "avoid duplicating a retained job")
        await worker.finish(oldA, stale: true)
        worker.limit = 1
        worker.tick()
        expect(queue.runningCount == 1, "lower budget preserves first slot")
        await worker.finish(keptB)
        await worker.wait("replacement for second slot") { worker.calls.count == 7 }
        await worker.finish(5, success: false, stale: true)
        expect(queue.failedCount == 0 && queue.runningCount == 1, "late failure cannot poison same-key replacement")
        worker.limit = 0
        worker.tick()
        expect(queue.runningCount == 0 && queue.value(for: b)?.job == keptB, "suspend keeps successful jobs")
        worker.limit = 1
        worker.tick()
        await worker.wait("resumed work") { worker.calls.count == 8 }
        await worker.finish(7)
        await worker.finish(6, stale: true)
        expect(queue.value(for: c)?.job == 7, "late success cannot replace a newer output")

        let otherFile = request("3", file: "replacement")
        let otherMode = request("3", file: "replacement", mode: .clear)
        worker.requests = [otherFile]
        worker.tick()
        await worker.wait("new local file") { worker.calls.count == 9 }
        expect(queue.readyCount == 0, "URL change discards previous enhancement")
        worker.requests = [otherMode]
        worker.tick()
        await worker.wait("mode change") { worker.calls.count == 10 }
        await worker.finish(8, stale: true)
        await worker.finish(9)
        expect(queue.value(for: otherFile) == nil && queue.value(for: otherMode)?.job == 9, "mode-specific output")
        queue.clear()
        var temporary: EnhancementQueue<EnhancedFile>? = EnhancementQueue()
        worker.queue = temporary
        worker.tick()
        await worker.wait("pending teardown") { worker.calls.count == 11 }
        temporary = nil
        expect(worker.queue == nil, "job must not retain the queue")
        await worker.finish(10, stale: true)
        expect(worker.pending.isEmpty, "all jobs accounted for")
        let five = EnhancementProbe()
        five.queue = queue
        five.requests = (2...6).map { request(String($0)) }
        five.limit = 5
        five.tick()
        for id in 0..<5 {
            await five.wait("five-episode window") { five.pending[id] != nil }
            expect(queue.runningCount <= 2 && five.pending.count <= 2,
                   "preload depth cannot raise the encoder budget")
            await five.finish(id)
        }
        expect(queue.readyCount == 5 && Set(five.calls) == Set(five.requests), "process each file once")
        queue.retain(five.requests.prefix(2).map { $0.key })
        expect(queue.readyCount == 2, "evict enhanced files outside the smaller preload window")
        queue.clear()
        print("PASS  Enhancement order, dual budget, failure isolation, cancellation, rolling reuse and stale cleanup")
    }
}
