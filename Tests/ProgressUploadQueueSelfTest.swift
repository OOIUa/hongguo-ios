// SPDX-License-Identifier: GPL-3.0-only
import Foundation

@main @MainActor
struct ProgressUploadQueueSelfTest {
    private static func row(_ position: Int64, id: String = "11", revision: UUID? = UUID()) -> CloudProgressUpload {
        CloudProgressUpload(drama: Drama(id: id, title: "测试", coverURL: "", summary: "", episodeCount: 4),
                            episode: Episode(id: "22", index: 1, title: ""),
                            positionMS: position, durationMS: 60_000, observedAtMS: position, revision: revision)
    }

    private static func until(_ done: () -> Bool) async throws {
        for _ in 0..<500 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        fatalError("Queue did not reach the expected state")
    }

    static func main() async throws {
        var time: TimeInterval = 100
        var delays: [TimeInterval] = []
        var timer: CheckedContinuation<Void, Never>?
        let queue = ProgressUploadQueue(uptime: { time }, sleep: { delay in
            precondition(timer == nil)
            delays.append(delay)
            await withCheckedContinuation { timer = $0 }
        })
        func advance() {
            time += delays.last!
            timer!.resume()
            timer = nil
        }
        var sent = [Int64]()
        var failures = 0
        var successes = 0
        var onSend: ProgressUploadQueue.Send?
        func schedule(force: Bool = false, manual: Bool = false) {
            queue.schedule(force: force, manual: manual) { entry in
                sent.append(entry.positionMS)
                try await onSend?(entry)
            } completion: { result in
                switch result {
                case .success: successes += 1
                case .failure: failures += 1
                }
            }
        }

        // The last pause arrives while the original position is still in flight.
        queue.observe(row(10_000))
        onSend = { _ in
            onSend = nil
            queue.observe(row(15_000))
            schedule(force: true)
            throw URLError(.notConnectedToInternet)
        }
        schedule()
        try await until { timer != nil }
        precondition(failures == 1 && sent == [10_000] && delays == [15])
        precondition(queue.pending["11"]?.positionMS == 15_000)
        for _ in 0..<3 {
            precondition(!queue.observe(row(15_000)))
            schedule(force: true)
        }
        advance()
        try await until { successes == 1 }
        precondition(queue.pending.isEmpty && sent == [10_000, 15_000] && delays == [15])
        precondition(!queue.observe(row(15_000)))
        print("PASS failed upload, final pause, repeated lifecycle events and cooldown")

        // A failure with no new observations stays dormant. Manual retry bypasses the timer.
        onSend = { _ in throw URLError(.timedOut) }
        queue.observe(row(20_000))
        schedule(force: true)
        try await until { failures == 2 }
        try await Task.sleep(for: .milliseconds(10))
        precondition(sent.last == 20_000 && timer == nil && queue.pending.count == 1)
        queue.observe(row(21_000))
        schedule(force: true)
        try await until { timer != nil }
        onSend = nil
        schedule(force: true, manual: true)
        try await until { successes == 2 }
        advance()
        try await Task.sleep(for: .milliseconds(10))
        precondition(sent == [10_000, 15_000, 20_000, 21_000] && queue.pending.isEmpty)
        print("PASS no failure loop and no duplicate send after manual retry")

        // A restored entry with no revision must not erase the next live observation.
        let restored = try JSONDecoder().decode(CloudProgressUpload.self,
                                                 from: JSONEncoder().encode(row(22_000, revision: nil)))
        queue.restore([restored])
        onSend = { _ in
            onSend = nil
            queue.observe(row(23_000))
            schedule()
        }
        schedule()
        try await until { timer != nil }
        precondition(queue.pending["11"]?.positionMS == 23_000)
        advance()
        try await until { successes == 4 }
        precondition(sent.suffix(2) == [22_000, 23_000] && queue.pending.isEmpty)
        print("PASS legacy snapshot, late acknowledgement and newer progress")

        // A stale rejected series cannot starve the series currently playing.
        queue.restore([row(10_000, id: "13"), row(30_000)])
        onSend = { entry in
            if entry.drama.id == "13" { throw URLError(.badServerResponse) }
        }
        schedule()
        try await until { failures == 3 }
        precondition(sent.suffix(2) == [30_000, 10_000] && queue.pending.keys.sorted() == ["13"])

        // Account change during the upload invalidates its callback and leaves the new user intact.
        onSend = { _ in queue.restore([row(31_000)]) }
        schedule(force: true, manual: true)
        try await until { queue.pending["11"]?.positionMS == 31_000 }
        precondition(successes == 5 && failures == 3)
        print("PASS newest-first order, failure retention and account isolation")
    }
}
