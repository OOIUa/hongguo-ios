// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// The separate preloadNext preference turns preloading off.
enum EpisodePreloadDepth {
    static let maximum = 5
    static func clamp(_ value: Int) -> Int { min(max(value, 1), maximum) }
}

/// One in-flight file and up to five ready files. Playback owns a file after
/// take(), otherwise this buffer releases its pin on eviction or cancellation.
@MainActor
final class EpisodeBuffer {
    struct Key: Hashable, Sendable {
        let series: String
        let episode: String
        let quality: String
        let album: Bool
    }

    struct File: Sendable {
        let url: URL
        let definition: String
        let downloaded: Bool
    }

    typealias Fetch = @MainActor (Key) async throws -> File
    typealias Release = @MainActor (File) -> Void
    private let release: Release
    private var pending: (key: Key, id: UUID, task: Task<Void, Never>)?
    private var files: [Key: File] = [:]
    private var failed: Key?
    private(set) var keys: [Key] = []
    var count: Int { files.count }
    func hasFile(_ key: Key) -> Bool { files[key] != nil }
    func file(for key: Key) -> File? { files[key] }
    var blocked: Bool { failed != nil }

    init(release: @escaping Release) { self.release = release }

    /// Narrowing or rolling the window preserves overlapping work, even if
    /// the current playback item (and its playID) changed in the meantime.
    func retain(_ targets: [Key]) {
        var unique = Set<Key>()
        keys.removeAll(keepingCapacity: true)
        for target in targets where unique.insert(target).inserted {
            keys.append(target)
            if keys.count == EpisodePreloadDepth.maximum { break }
        }
        if let pending, !unique.contains(pending.key) { suspend() }
        if let failed, !unique.contains(failed) { self.failed = nil }
        for (key, file) in files where !unique.contains(key) {
            files.removeValue(forKey: key)
            release(file)
        }
    }

    func take(_ key: Key) -> File? {
        if pending?.key == key { suspend() }
        keys.removeAll { $0 == key }
        if failed == key { failed = nil }
        return files.removeValue(forKey: key)
    }

    func suspend() {
        pending?.task.cancel()
        pending = nil
    }

    func clear() { retain([]) }

    /// The caller rechecks account, current-item headroom and playback state
    /// before each file. Never retry a failed slot on every half-second tick.
    func startNext(fetch: @escaping Fetch, changed: @escaping @MainActor () -> Void) {
        guard pending == nil, failed == nil,
              let key = keys.first(where: { files[$0] == nil }) else { return }
        let id = UUID()
        let task = Task(priority: .utility) { @MainActor [weak self, release] in
            do {
                try Task.checkCancellation()
                let file = try await fetch(key)
                guard !Task.isCancelled, let self, self.pending?.id == id else {
                    release(file)
                    return
                }
                self.pending = nil
                self.files[key] = file
                changed()
            } catch {
                guard let self, self.pending?.id == id else { return }
                self.pending = nil
                self.failed = key
                changed()
            }
        }
        pending = (key, id, task)
    }

    deinit {
        pending?.task.cancel()
        let unused = Array(files.values)
        if !unused.isEmpty {
            Task { @MainActor [release] in unused.forEach(release) }
        }
    }
}
