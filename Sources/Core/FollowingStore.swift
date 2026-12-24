// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit
import Combine

enum LibraryChannel: String, CaseIterable, Identifiable {
    case overview, following, favorites, history
    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: return "概览"
        case .following: return "追更"
        case .favorites: return "收藏"
        case .history: return "历史"
        }
    }

    static func order(_ raw: String) -> [Self] {
        let fields = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count == allCases.count else { return allCases }
        let items = fields.compactMap { Self(rawValue: String($0)) }
        guard items.count == allCases.count, Set(items).count == allCases.count else { return allCases }
        return items
    }
}

struct FollowingEntry: Codable, Identifiable, Equatable, Sendable {
    var id: String { drama.id }
    var drama: Drama
    var baseline: Int
    var updatedAt: Date
    var serializing: Bool?
    var updateFrequency: String
    var newEpisodeCount: Int { max(0, drama.episodeCount - baseline) }

    init?(_ detail: DramaDetail) {
        guard detail.serializing == true, !detail.episodes.isEmpty, !detail.drama.id.isEmpty else { return nil }
        drama = detail.followDrama
        baseline = drama.episodeCount
        updatedAt = Date()
        serializing = true
        updateFrequency = detail.updateFrequency
    }

    func isCaughtUp(_ history: LibraryEntry?) -> Bool {
        guard let history, history.id == id else { return false }
        return history.completed && history.episodeIndex >= drama.episodeCount
    }

    func resumeLabel(_ history: LibraryEntry?) -> String {
        guard let history, history.id == id, history.episodeIndex > 0 else { return "看第 1 集" }
        if isCaughtUp(history) { return "回看第 \(drama.episodeCount) 集" }
        return history.completed ? "看第 \(history.episodeIndex + 1) 集" : "续看第 \(history.episodeIndex) 集"
    }

    mutating func update(_ detail: DramaDetail) {
        // Ignore partial catalogues so recovery cannot announce the same episodes twice.
        guard detail.drama.id == id, !detail.episodes.isEmpty,
              detail.latestEpisodeIndex >= drama.episodeCount else { return }
        let latest = detail.followDrama
        if latest.episodeCount > drama.episodeCount { updatedAt = Date() }
        drama = Drama(id: id, title: latest.title.isEmpty || latest.title == id ? drama.title : latest.title,
                      coverURL: latest.coverURL.isEmpty ? drama.coverURL : latest.coverURL,
                      summary: latest.summary.isEmpty ? drama.summary : latest.summary,
                      episodeCount: latest.episodeCount, firstEpisodeVID: latest.firstEpisodeVID,
                      commentCount: latest.commentCount, score: latest.score ?? drama.score,
                      studio: latest.studio.isEmpty ? drama.studio : latest.studio)
        serializing = detail.serializing ?? serializing
        if serializing == false { updateFrequency = "" }
        else if !detail.updateFrequency.isEmpty { updateFrequency = detail.updateFrequency }
    }
}

struct LibraryOverviewItems {
    let watching: [LibraryEntry]
    let updates: [FollowingEntry]
    let released: [Drama]
    let favorites: [LibraryEntry]

    init(history: [LibraryEntry], following: [FollowingEntry], favorites: [LibraryEntry], released: [Drama] = [], columns: Int) {
        let byID = Dictionary(uniqueKeysWithValues: following.map { ($0.id, $0) })
        var shown = Set<String>()
        var recent: [LibraryEntry] = []
        for entry in history {
            if recent.count >= columns { break }
            if entry.completed {
                if let follow = byID[entry.id] {
                    if follow.isCaughtUp(entry) || follow.newEpisodeCount > 0 { continue }
                } else if entry.episodeIndex >= entry.drama.episodeCount { continue }
            }
            if shown.insert(entry.id).inserted { recent.append(entry) }
        }
        watching = recent
        updates = Array(following.lazy.filter { $0.newEpisodeCount > 0 && !shown.contains($0.id) }.prefix(2))
        shown.formUnion(updates.map(\.id))
        var newlyAvailable: [Drama] = []
        for drama in released {
            if newlyAvailable.count >= columns { break }
            if shown.insert(drama.id).inserted { newlyAvailable.append(drama) }
        }
        self.released = newlyAvailable
        self.favorites = Array(favorites.lazy.filter { !shown.contains($0.id) }.prefix(columns))
    }
}

/// Each account and the guest keep an independent local list, separate from cloud favorites.
@MainActor
final class FollowingStore: ObservableObject {
    @Published private(set) var entries: [FollowingEntry] = []
    @Published private(set) var storageError: String?
    private(set) var owner: String?
    private var locked = false
    private let directory: URL
    private var fileURL: URL {
        let key = owner.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() } ?? "guest"
        return directory.appendingPathComponent("following-\(key).json")
    }

    init(directory: URL? = nil, owner: String? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hongguo", isDirectory: true)
        self.owner = owner
        reload()
    }

    func selectOwner(_ next: String?) {
        guard owner != next else { return }
        owner = next
        reload()
    }

    func reload() {
        do {
            let data = try Data(contentsOf: fileURL)
            let raw = try JSONDecoder().decode([FollowingEntry].self, from: data)
            guard raw.allSatisfy({ !$0.id.isEmpty && $0.baseline >= 0 && $0.baseline <= $0.drama.episodeCount }),
                  Set(raw.map(\.id)).count == raw.count else { throw HGError.message("无效的追更记录") }
            entries = raw
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            entries = []
        } catch {
            entries = []
            locked = true
            storageError = "追更记录读取失败，原文件已保留，请重新读取。"
            return
        }
        locked = false
        storageError = nil
    }

    func toggle(_ detail: DramaDetail) {
        let id = detail.drama.id
        if entries.contains(where: { $0.id == id }) { remove([id]) }
        else if let entry = FollowingEntry(detail) { save([entry] + entries) }
    }

    func remove(_ ids: Set<String>) {
        save(entries.filter { !ids.contains($0.id) })
    }

    func restore(_ removed: [FollowingEntry], owner: String?) {
        guard owner == self.owner else { return }
        var ids = Set(entries.map(\.id))
        save(entries + removed.filter { ids.insert($0.id).inserted })
    }

    func merge(_ details: [String: DramaDetail], history: [LibraryEntry]) {
        guard !entries.isEmpty else { return }
        let progress = Dictionary(history.map { ($0.id, $0.episodeIndex) }, uniquingKeysWith: max)
        var next = entries
        for index in next.indices {
            let id = next[index].id
            if let detail = details[id] { next[index].update(detail) }
            if let seen = progress[id], seen > next[index].baseline {
                next[index].baseline = min(seen, next[index].drama.episodeCount)
            }
        }
        save(next)
    }

    // Publish only successful writes. A failed write leaves the previous list available for retry.
    private func save(_ next: [FollowingEntry]) {
        guard !locked, next != entries else { return }
        let ordered = next.sorted { $0.updatedAt > $1.updatedAt }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(ordered).write(to: fileURL, options: .atomic)
            entries = ordered
            storageError = nil
        } catch {
            storageError = "追更更改未保存，请检查剩余空间后重试。"
        }
    }
}
