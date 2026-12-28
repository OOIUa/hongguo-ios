// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// The optional revision keeps snapshots written before revision tracking readable.
struct CloudProgressUpload: Codable {
    let drama: Drama
    let episode: Episode
    let positionMS: Int64
    let durationMS: Int64
    let observedAtMS: Int64
    let revision: UUID?

    func samePosition(as other: Self) -> Bool {
        drama.id == other.drama.id && episode.id == other.episode.id &&
        episode.index == other.episode.index && positionMS == other.positionMS && durationMS == other.durationMS
    }
}

/// Serializes one verified account's playback writes. Only new observations, a later
/// lifecycle event or the explicit retry button may restart a failed batch.
@MainActor
final class ProgressUploadQueue {
    typealias Send = @MainActor (CloudProgressUpload) async throws -> Void
    typealias Completion = @MainActor (Result<Void, Error>) -> Void

    private(set) var pending = [String: CloudProgressUpload]()
    private var lastConfirmed: CloudProgressUpload?
    private var task: Task<Void, Never>?
    private var waiting = false
    private var expediteNext = false
    private var failed = false
    private var nextUploadAt: TimeInterval = 0
    private let uptime: () -> TimeInterval
    private let sleep: (TimeInterval) async throws -> Void

    init(uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.uptime = uptime
        self.sleep = sleep
    }

    func restore(_ entries: [CloudProgressUpload]) {
        cancel(clear: true)
        for entry in entries { pending[entry.drama.id] = entry }
    }

    /// Pause, audio interruption and teardown can report the same position in quick succession.
    @discardableResult func observe(_ entry: CloudProgressUpload) -> Bool {
        let id = entry.drama.id
        if let previous = pending[id] {
            if previous.samePosition(as: entry) { return false }
        } else if uptime() < nextUploadAt, lastConfirmed?.samePosition(as: entry) == true {
            return false
        }
        pending[id] = entry
        if pending.count > 200, let oldest = pending.values.min(by: { $0.observedAtMS < $1.observedAtMS }) {
            pending.removeValue(forKey: oldest.drama.id)
        }
        return true
    }

    func cancel(clear: Bool) {
        task?.cancel()
        task = nil
        waiting = false
        expediteNext = false
        if clear {
            pending.removeAll()
            lastConfirmed = nil
            failed = false
            nextUploadAt = 0
        }
    }

    func schedule(force: Bool, manual: Bool = false, send: @escaping Send, completion: @escaping Completion) {
        guard !pending.isEmpty else { return }
        // Pausing may expedite a normal periodic upload but must respect failure backoff.
        let immediate = manual || (force && !failed)
        if let task {
            if !waiting {
                expediteNext = expediteNext || force
                return
            }
            guard immediate else { return }
            task.cancel()
        }
        let delay = immediate ? 0 : max(0, nextUploadAt - uptime())
        waiting = delay > 0
        task = Task { [weak self] in
            guard let self else { return }
            if delay > 0 { try? await self.sleep(delay) }
            guard !Task.isCancelled else { return }
            self.waiting = false
            let batch = self.pending
            defer {
                if !Task.isCancelled {
                    self.task = nil
                    let expedite = self.expediteNext
                    self.expediteNext = false
                    // A final pause may have arrived during a failed request. Send that
                    // new revision after cooldown, never retry an unchanged failure in a loop.
                    if self.pending.contains(where: { batch[$0.key]?.revision != $0.value.revision }) {
                        self.schedule(force: expedite, send: send, completion: completion)
                    }
                }
            }
            for entry in batch.values.sorted(by: { $0.observedAtMS > $1.observedAtMS }) {
                guard !Task.isCancelled else { return }
                let id = entry.drama.id
                guard let current = self.pending[id], current.revision == entry.revision else { continue }
                let result: Result<Void, Error>
                do { try await send(entry); result = .success(()) }
                catch { result = .failure(error) }
                guard !Task.isCancelled else { return }
                self.nextUploadAt = self.uptime() + 15
                switch result {
                case .success:
                    self.failed = false
                    self.lastConfirmed = entry
                    if self.pending[id]?.revision == entry.revision { self.pending.removeValue(forKey: id) }
                    completion(result)
                case .failure:
                    self.failed = true
                    completion(result)
                    return
                }
            }
        }
    }
}
