// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// A result is valid only for the exact source file and enhancement mode.
struct EnhancementRequest: Hashable, Sendable {
    let key: EpisodeBuffer.Key
    let url: URL
    let mode: EnhancementMode
}

/// The player supplies the current priority order and rechecks load and
/// thermal limits in changed() before scheduling the next file.
@MainActor
final class EnhancementQueue<Output: Sendable> {
    private var jobs: [EnhancementRequest: (id: UUID, task: Task<Void, Never>)] = [:]
    private var ready: [EnhancementRequest: Output] = [:]
    private var failed: Set<EnhancementRequest> = []

    var readyCount: Int { ready.count }
    var runningCount: Int { jobs.count }
    var failedCount: Int { failed.count }

    func value(for request: EnhancementRequest) -> Output? { ready[request] }

    func update(_ ordered: [EnhancementRequest], limit: Int,
                run: @escaping @MainActor (EnhancementRequest) async throws -> Output,
                changed: @escaping @MainActor () -> Void) {
        guard limit > 0 else { suspend(); return }
        let window = Set(ordered)
        retainResults { window.contains($0) }
        var slots: [EnhancementRequest] = []
        for request in ordered {
            guard slots.count < min(2, limit) else { break }
            if ready[request] == nil, !failed.contains(request), !slots.contains(request) {
                slots.append(request)
            }
        }
        cancelJobs { !slots.contains($0) }
        for request in slots where jobs[request] == nil {
            let id = UUID()
            let task = Task(priority: .utility) { @MainActor [weak self] in
                let output: Output?
                do {
                    try Task.checkCancellation()
                    output = try await run(request)
                } catch {
                    output = nil
                }
                // A cancelled writer can finish after a replacement for the
                // same URL has started. Only the replacement can publish.
                guard let self, self.jobs[request]?.id == id else { return }
                self.jobs[request] = nil
                if let output, !Task.isCancelled { self.ready[request] = output }
                else { self.failed.insert(request) }
                changed()
            }
            jobs[request] = (id, task)
        }
    }

    /// Roll forward before the next set of file URLs is known.
    func retain(_ keys: [EpisodeBuffer.Key]) {
        let window = Set(keys)
        cancelJobs { !window.contains($0.key) }
        retainResults { window.contains($0.key) }
    }

    func suspend() { cancelJobs { _ in true } }
    func clear() { retain([]) }

    private func retainResults(_ keep: (EnhancementRequest) -> Bool) {
        for request in ready.keys where !keep(request) { ready.removeValue(forKey: request) }
        for request in failed where !keep(request) { failed.remove(request) }
    }

    private func cancelJobs(_ cancel: (EnhancementRequest) -> Bool) {
        for request in jobs.keys where cancel(request) { jobs.removeValue(forKey: request)?.task.cancel() }
    }

    deinit { for job in jobs.values { job.task.cancel() } }
}
