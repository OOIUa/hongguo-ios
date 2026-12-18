// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit

/// The library is separate from the disposable player cache. Each folder is published in one rename.
struct SavedEpisode: Identifiable, Codable, Sendable {
    let drama: Drama
    let episode: Episode
    let definition: String
    let bytes: Int64
    let saved: Date
    var id: String { Self.key(drama.id, episode.id) }

    static func key(_ series: String, _ episode: String) -> String {
        SHA256.hash(data: Data((series + "\u{0}" + episode).utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct OfflineArchive: Sendable {
    let root: URL
    static let library = OfflineArchive(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DownloadedEpisodes-v1", isDirectory: true))

    private func directory(_ entry: SavedEpisode) -> URL { root.appendingPathComponent(entry.id, isDirectory: true) }
    func movie(_ entry: SavedEpisode) -> URL { directory(entry).appendingPathComponent("episode.mp4") }

    func exists(_ entry: SavedEpisode) -> Bool {
        guard entry.bytes > 0, let values = try? movie(entry).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true && Int64(values.fileSize ?? 0) == entry.bytes
    }

    func list() throws -> [SavedEpisode] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        let contents = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey])
        return contents.compactMap { folder -> SavedEpisode? in
            guard (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let data = try? Data(contentsOf: folder.appendingPathComponent("info.json")),
                  let entry = try? JSONDecoder().decode(SavedEpisode.self, from: data),
                  folder.lastPathComponent == entry.id, exists(entry) else { return nil }
            return entry
        }.sorted { $0.saved > $1.saved }
    }

    func store(_ source: URL, drama: Drama, episode: Episode, definition: String) throws -> SavedEpisode {
        let fm = FileManager.default
        var parent = root
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try parent.setResourceValues(flags)
        let tmp = parent.appendingPathComponent(UUID().uuidString + ".part", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: tmp) }
        let video = tmp.appendingPathComponent("episode.mp4")
        try Task.checkCancellation()
        try fm.copyItem(at: source, to: video)
        let bytes = try video.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let entry = SavedEpisode(drama: drama, episode: episode, definition: definition, bytes: Int64(bytes), saved: Date())
        try JSONEncoder().encode(entry).write(to: tmp.appendingPathComponent("info.json"), options: .atomic)
        try Task.checkCancellation()
        let target = directory(entry)
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: target)
        }
        return entry
    }

    func remove(_ entry: SavedEpisode) throws {
        let url = directory(entry)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}
