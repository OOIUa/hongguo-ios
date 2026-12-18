// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Only recent series IDs, short-lived recommendation checkpoints, lightweight unviewed home cards and hashed owner
/// keys are stored; no cookies, profiles or server credentials.
actor RecommendationHistory {
    static let shared = RecommendationHistory()
    static let limit = 540
    static let homeCacheLimit = 12
    static let checkpointTTL: TimeInterval = 10 * 60
    static let homeCacheTTL: TimeInterval = 24 * 60 * 60
    private static let maxTokenLength = 4096
    private static let maxFilterRecords = 64
    private static let maxFilterBytes = 16 * 1024

    private struct Record: Codable {
        var ids: [String]
        var updatedAt: Date
        var checkpoint: GuessCheckpoint?
    }
    private struct HomeCacheRecord: Codable {
        var dramas: [Drama]
        var updatedAt: Date
    }

    private var records: [String: Record] = [:]
    private var homeCache: [String: HomeCacheRecord] = [:]
    private let file: URL
    private let homeCacheFile: URL
    private let now: @Sendable () -> Date
    private var writable = true
    private var homeCacheWritable = true

    init(directory: URL? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hongguo", isDirectory: true)
        file = root.appendingPathComponent("recommendations-v1.json")
        homeCacheFile = root.appendingPathComponent("home-cache-v1.json")
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                let bytes = try Data(contentsOf: file)
                guard bytes.count <= 2 * 1024 * 1024 else { throw HGError.message("推荐记录过大") }
                records = try JSONDecoder().decode([String: Record].self, from: bytes)
            } catch { writable = false } // An unreadable cache must not overwrite its original file.
        }
        if FileManager.default.fileExists(atPath: homeCacheFile.path) {
            do {
                let bytes = try Data(contentsOf: homeCacheFile)
                guard bytes.count <= 512 * 1024 else { throw HGError.message("首页缓存过大") }
                homeCache = try JSONDecoder().decode([String: HomeCacheRecord].self, from: bytes)
            } catch { homeCacheWritable = false }
        }
    }

    func recent(for owner: String, channel: HomeChannel = .recommendation) -> [String] {
        Self.normalized(records[key(owner, channel: channel)]?.ids ?? [])
    }

    func recentCheckpoint(for owner: String) -> GuessCheckpoint? {
        guard let record = records[key(owner)], let checkpoint = Self.validated(record.checkpoint) else { return nil }
        let elapsed = now().timeIntervalSince(record.updatedAt)
        guard elapsed >= 0, elapsed < Self.checkpointTTL else { return nil }
        return checkpoint
    }

    func remember(_ ids: [String], checkpoint: GuessCheckpoint? = nil, for owner: String, channel: HomeChannel = .recommendation) {
        guard !Task.isCancelled else { return }
        let ownerKey = key(owner, channel: channel)
        records[ownerKey] = Record(
            ids: Self.normalized((records[ownerKey]?.ids ?? []) + ids),
            updatedAt: now(),
            checkpoint: channel == .recommendation ? Self.validated(checkpoint) : nil
        )
        // Old unprefixed hashes remain the recommendation channel. One busy channel cannot
        // evict the other channels' owner records or continuation checkpoints.
        let owners = records.filter { channel == .recommendation ? !$0.key.contains(":") : $0.key.hasPrefix(channel.rawValue + ":") }
        for victim in owners.sorted(by: { $0.value.updatedAt > $1.value.updatedAt }).dropFirst(8) {
            records.removeValue(forKey: victim.key)
        }
        guard writable else { return }
        writeAtomically(records, to: file)
    }

    func recentHomeDramas(for owner: String) -> [Drama] {
        guard let record = homeCache[key(owner)] else { return [] }
        let elapsed = now().timeIntervalSince(record.updatedAt)
        guard elapsed >= 0, elapsed < Self.homeCacheTTL else { return [] }
        return Self.normalizedDramas(record.dramas)
    }

    func rememberHomeDramas(_ dramas: [Drama], for owner: String) {
        let cleaned = Self.normalizedDramas(dramas)
        guard !cleaned.isEmpty else { return }
        let ownerKey = key(owner)
        homeCache[ownerKey] = HomeCacheRecord(dramas: cleaned, updatedAt: now())
        if homeCache.count > 8 {
            let keep = Set(homeCache.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(8).map(\.key))
            homeCache = homeCache.filter { keep.contains($0.key) }
        }
        guard homeCacheWritable else { return }
        writeAtomically(homeCache, to: homeCacheFile)
    }

    private func writeAtomically<T: Encodable>(_ value: T, to destination: URL) {
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(to: destination, options: .atomic)
            var location = destination; var values = URLResourceValues(); values.isExcludedFromBackup = true
            try? location.setResourceValues(values)
        } catch { } // Recommendations still work when optional cache files cannot be saved.
    }

    private func key(_ owner: String, channel: HomeChannel = .recommendation) -> String {
        let digest = HGCrypto.sha256(Data(owner.utf8)).hexString
        return channel == .recommendation ? digest : channel.rawValue + ":" + digest
    }

    static func normalized(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return Array(ids.reversed().filter { ProtocolJSON.identifier($0) != nil && seen.insert($0).inserted }
            .prefix(limit).reversed())
    }

    private static func normalizedDramas(_ dramas: [Drama]) -> [Drama] {
        var seen = Set<String>()
        var result = [Drama]()
        for drama in dramas {
            guard ProtocolJSON.identifier(drama.id) != nil,
                  !drama.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(drama.id).inserted else { continue }
            let vid = ProtocolJSON.identifier(drama.firstEpisodeVID) ?? ""
            result.append(Drama(id: drama.id, title: drama.title, coverURL: drama.coverURL,
                                summary: drama.summary, episodeCount: max(0, drama.episodeCount),
                                firstEpisodeVID: vid))
            if result.count >= homeCacheLimit { break }
        }
        return result
    }

    private static func validated(_ checkpoint: GuessCheckpoint?) -> GuessCheckpoint? {
        guard let checkpoint else { return nil }
        let control: (String) -> Bool = { $0.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } }
        let flowID: (String) -> Bool = {
            !$0.isEmpty && $0.count <= 30 && $0.first != "0" && $0.utf8.allSatisfy { (48...57).contains($0) }
        }
        let hex64: (String) -> Bool = {
            $0.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard !checkpoint.session.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              checkpoint.session.count <= maxTokenLength, !control(checkpoint.session),
              (0...GuessFeed.maxOffset).contains(checkpoint.offset),
              flowID(checkpoint.flow.cellID), flowID(checkpoint.flow.planID),
              checkpoint.flow.versionTag.count <= maxTokenLength, !control(checkpoint.flow.versionTag),
              checkpoint.deviceKey.isEmpty || hex64(checkpoint.deviceKey),
              checkpoint.pendingRecFilterInfo.count <= maxFilterRecords else { return nil }
        var filterBytes = 0
        for raw in checkpoint.pendingRecFilterInfo {
            let bytes = raw.utf8.count
            guard bytes <= maxFilterBytes - filterBytes else { return nil }
            filterBytes += bytes
            guard let data = raw.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return nil }
        }
        return checkpoint
    }
}
