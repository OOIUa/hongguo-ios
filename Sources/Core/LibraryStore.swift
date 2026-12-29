// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Combine
import CryptoKit

@MainActor
final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()
    @Published private(set) var favorites: [LibraryEntry] = []
    @Published private(set) var history: [LibraryEntry] = []
    /// A nil drama ID means the user cleared all visible history for this owner.
    let historyRemoved = PassthroughSubject<(owner: String?, dramaID: String?), Never>()
    @Published private(set) var storageError: String?
    @Published private(set) var storageLocked = false
    private let fileURL: URL
    private static let maxSnapshotSize = 4 * 1024 * 1024
    private var lastWrite = Date.distantPast
    private var accountStore: (id: String, store: LibraryStore)?
    private var accountChanges: AnyCancellable?
    private var hiddenThrough: [String: Date] = [:]
    private var clearedThrough: Date?

    private struct HistoryInputs: Equatable {
        let guest: [LibraryEntry]
        let account: [LibraryEntry]
        let cloud: [LibraryEntry]
        let hiddenThrough: [String: Date]
        let clearedThrough: Date?
    }
    private var visibleHistoryCache: (inputs: HistoryInputs, entries: [LibraryEntry])?

    private struct Snapshot: Codable {
        var version: Int = 1
        var favorites: [LibraryEntry]
        var history: [LibraryEntry]
        var hiddenThrough: [String: Date]?
        var clearedThrough: Date?
    }

    init(directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hongguo", isDirectory: true)
        fileURL = root.appendingPathComponent("library-v1.json")
        reload()
    }

    /// Retry after a temporary storage failure. Failed loads never authorize replacing the original file.
    func reload() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let data = try Data(contentsOf: fileURL)
                guard data.count <= Self.maxSnapshotSize else { throw HGError.message("本机片单文件过大") }
                let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
                favorites = normalized(snapshot.favorites)
                history = normalized(snapshot.history)
                hiddenThrough = snapshot.hiddenThrough ?? [:]
                clearedThrough = snapshot.clearedThrough
            }
            storageLocked = false; storageError = nil
        } catch {
            storageLocked = true
            storageError = "本机片单读取失败，原文件已保留，已暂停写入。请稍后重新读取。"
        }
    }

    func isFavorite(_ drama: Drama) -> Bool { favorites.contains { $0.id == drama.id } }

    /// Login-specific playback stays on this device even when cloud progress reporting is disabled.
    func historyStore(for owner: String?) -> LibraryStore {
        guard let owner, !owner.isEmpty else { return self }
        if let accountStore, accountStore.id == owner { return accountStore.store }
        let key = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
        let store = LibraryStore(directory: fileURL.deletingLastPathComponent().appendingPathComponent("history-" + key))
        accountStore = (owner, store)
        accountChanges = store.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        return store
    }

    func visibleHistory(owner: String?, cloud: [LibraryEntry]) -> [LibraryEntry] {
        guard let owner else { return history }
        let scoped = historyStore(for: owner)
        let inputs = HistoryInputs(guest: history, account: scoped.history, cloud: cloud,
                                   hiddenThrough: scoped.hiddenThrough, clearedThrough: scoped.clearedThrough)
        if let cached = scoped.visibleHistoryCache, cached.inputs == inputs { return cached.entries }
        let other = (history + cloud).compactMap { entry -> LibraryEntry? in
            let cutoff = max(scoped.clearedThrough ?? .distantPast, scoped.hiddenThrough[entry.id] ?? .distantPast)
            guard entry.updatedAt > cutoff else { return nil }
            // No individual timestamps for older guest plays. Do not bring them back after a scoped deletion.
            var visible = entry
            if cutoff != .distantPast { visible.previousEpisodeIDs = nil }
            return visible
        }
        // Stable sorting gives the scoped observation priority on ties. Each source retains its own storage limit.
        let entries = AccountRules.mergingHistory(scoped.history + other, limit: scoped.history.count + other.count, mergePlayed: true)
        scoped.visibleHistoryCache = (inputs, entries)
        return entries
    }

    func removeFromVisibleHistory(_ entry: LibraryEntry, owner: String?) {
        let scoped = historyStore(for: owner)
        guard !scoped.storageLocked else { return }
        if owner != nil {
            scoped.hiddenThrough[entry.id] = max(scoped.hiddenThrough[entry.id] ?? .distantPast, max(entry.updatedAt, Date()))
        }
        scoped.removeHistory(id: entry.id)
        historyRemoved.send((owner, entry.id))
    }

    func visibleFavorites(cloud: [Drama], progress: [LibraryEntry]) -> [LibraryEntry] {
        let watched = Dictionary(uniqueKeysWithValues: progress.map { ($0.id, $0) })
        var result = favorites.map { watched[$0.id] ?? $0 }
        var indices = Dictionary(uniqueKeysWithValues: result.indices.map { (result[$0].id, $0) })
        for drama in cloud {
            let index = indices[drama.id] ?? result.count
            if index == result.count {
                indices[drama.id] = index
                result.append(watched[drama.id] ?? LibraryEntry(drama: drama, episodeID: "", episodeIndex: 0, position: 0, updatedAt: .distantPast))
            }
            // Keep the playback checkpoint, but don't let its older count mask a refreshed shelf.
            if drama.episodeCount > 0 { result[index].drama.episodeCount = drama.episodeCount }
        }
        return result
    }

    func clearVisibleHistory(_ visible: [LibraryEntry], owner: String?) {
        let scoped = historyStore(for: owner)
        guard !scoped.storageLocked else { return }
        if owner != nil {
            let cutoff = max(Date(), scoped.clearedThrough ?? .distantPast)
            scoped.clearedThrough = cutoff
            scoped.hiddenThrough = scoped.hiddenThrough.filter { $0.value > cutoff }
            for entry in visible where entry.updatedAt > cutoff {
                scoped.hiddenThrough[entry.id] = max(entry.updatedAt, scoped.hiddenThrough[entry.id] ?? .distantPast)
            }
        }
        scoped.clearHistory()
        historyRemoved.send((owner, nil))
    }

    func toggleFavorite(_ drama: Drama) {
        guard !storageLocked else { return }
        if isFavorite(drama) { favorites.removeAll { $0.id == drama.id } }
        else {
            let old = progress(for: drama.id)
            favorites.insert(LibraryEntry(drama: drama, episodeID: old?.episodeID ?? "", episodeIndex: old?.episodeIndex ?? 1,
                                          position: old?.position ?? 0, updatedAt: Date(), completed: old?.completed ?? false), at: 0)
            favorites = normalized(favorites)
        }
        save()
    }

    /// Called only after the playback view confirms a rendered frame.
    func record(drama: Drama, episode: Episode, position: Double) {
        guard !storageLocked else { return }
        guard !drama.id.isEmpty, !episode.id.isEmpty, position.isFinite else { return }
        let entry = LibraryEntry(drama: drama, episodeID: episode.id, episodeIndex: episode.index,
                                 position: max(0, position), updatedAt: Date())
        var watched = entry
        if let prior = history.first(where: { $0.id == drama.id }) { watched.includePlays(from: prior) }
        history.removeAll { $0.id == drama.id }
        history.insert(watched, at: 0)
        history = normalized(history)
        if let index = favorites.firstIndex(where: { $0.id == drama.id }) { favorites[index] = entry }
        if Date().timeIntervalSince(lastWrite) >= 2 { save() }
    }

    func progress(for dramaID: String) -> LibraryEntry? {
        history.first { $0.id == dramaID } ?? favorites.first { $0.id == dramaID }
    }
    func updatePosition(dramaID: String, episodeID: String, position: Double, completed: Bool = false) {
        guard !storageLocked else { return }
        guard position.isFinite, position >= 0 else { return }
        let observedAt = Date()
        func update(_ entries: inout [LibraryEntry]) {
            guard let index = entries.firstIndex(where: { $0.id == dramaID && $0.episodeID == episodeID }),
                  !entries[index].completed, completed || entries[index].position != position else { return }
            entries[index].position = position
            entries[index].completed = completed
            entries[index].updatedAt = observedAt
        }
        update(&history)
        update(&favorites)
        if Date().timeIntervalSince(lastWrite) >= 2 { save() }
    }
    func removeHistory(id: String) { guard !storageLocked else { return }; history.removeAll { $0.id == id }; save() }
    func removeFavorite(id: String) { guard !storageLocked else { return }; favorites.removeAll { $0.id == id }; save() }
    func clearHistory() { guard !storageLocked else { return }; history.removeAll(); save() }
    func clearFavorites() { guard !storageLocked else { return }; favorites.removeAll(); save() }
    func flush() {
        save()
        accountStore?.store.flush()
    }

    private func normalized(_ values: [LibraryEntry]) -> [LibraryEntry] {
        var seen = Set<String>()
        return Array(values.sorted { $0.updatedAt > $1.updatedAt }.filter {
            !$0.id.isEmpty && $0.id.count <= 128 && $0.position.isFinite && $0.position >= 0 && seen.insert($0.id).inserted
        }.prefix(200))
    }

    private func save() {
        guard !storageLocked else { return }
        do {
            var snapshot = Snapshot(favorites: favorites, history: history,
                hiddenThrough: hiddenThrough.isEmpty ? nil : hiddenThrough, clearedThrough: clearedThrough)
            var data = try JSONEncoder().encode(snapshot)
            // Preserve checkpoints and favorites ahead of optional marks when approaching the reader's limit.
            while data.count > Self.maxSnapshotSize && snapshot.history.contains(where: { $0.previousEpisodeIDs != nil }) {
                for index in snapshot.history.indices {
                    guard let ids = snapshot.history[index].previousEpisodeIDs else { continue }
                    snapshot.history[index].previousEpisodeIDs = ids.count > 1 ? Array(ids.prefix(ids.count / 2)) : nil
                }
                data = try JSONEncoder().encode(snapshot)
            }
            guard data.count <= Self.maxSnapshotSize else { throw HGError.message("本机片单文件过大") }
            try data.write(to: fileURL, options: .atomic)
            if history != snapshot.history { history = snapshot.history }
            lastWrite = Date()
            storageError = nil
        } catch { storageError = "本机记录暂未保存，请检查剩余存储空间。" }
    }
}
