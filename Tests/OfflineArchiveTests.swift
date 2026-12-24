// SPDX-License-Identifier: GPL-3.0-only
import Foundation

@main struct OfflineArchiveTests {
    private static let drama = Drama(id: "7000000000000000011", title: "本机存储测试", coverURL: "", summary: "仅用于测试", episodeCount: 2)
    private static let episode = Episode(id: "8000000000000000022", index: 1, title: "第 1 集", isAlbumEpisode: true)
    private static let other = Episode(id: "8000000000000000033", index: 2, title: "第 2 集")
    private static let video = Data(repeating: 0x55, count: 4096)

    static func main() throws {
        let args = CommandLine.arguments
        precondition(args.count == 3)
        let directory = URL(fileURLWithPath: args[2], isDirectory: true)
        let archive = OfflineArchive(root: directory.appendingPathComponent("archive", isDirectory: true))
        let source = directory.appendingPathComponent("fixture.mp4")
        if args[1] == "write" {
            let empty = try archive.list()
            precondition(empty.isEmpty)
            try video.write(to: source)
            let entry = try archive.store(source, drama: drama, episode: episode, definition: "720p")
            precondition(entry.id == SavedEpisode.key(drama.id, episode.id) && archive.exists(entry))
            precondition(entry.bytes == Int64(video.count) && entry.definition == "720p")
            try FileManager.default.removeItem(at: source)
            precondition(archive.exists(entry), "The downloaded episode must be independent of its source cache")
            print("PASS offline archive: store a separate copy and preserve it after source removal")
            return
        }
        precondition(args[1] == "restart")
        let loaded = try archive.list()
        precondition(loaded.count == 1 && loaded[0].drama == drama && loaded[0].episode == episode)
        precondition(loaded[0].episode.isAlbumEpisode, "Offline restore lost creator upload type")
        let saved = try Data(contentsOf: archive.movie(loaded[0]))
        precondition(saved == video && loaded[0].definition == "720p")
        let replacement = Data(repeating: 0x77, count: 8192)
        try replacement.write(to: source)
        let entry = try archive.store(source, drama: drama, episode: episode, definition: "1080p")
        let updated = try archive.list()
        precondition(updated.count == 1 && updated[0].id == loaded[0].id && updated[0].definition == "1080p")
        precondition(entry.bytes == Int64(replacement.count) && archive.exists(entry))
        let sibling = try archive.store(source, drama: drama, episode: other, definition: "1080p")
        let fm = FileManager.default
        try Data().write(to: source)
        do {
            _ = try archive.store(source, drama: drama, episode: episode, definition: "broken")
            preconditionFailure("An empty file must not replace a playable episode")
        } catch is CocoaError {}
        let unchanged = try Data(contentsOf: archive.movie(entry))
        precondition(unchanged == replacement)
        let folders = try fm.contentsOfDirectory(atPath: archive.root.path)
        precondition(Set(folders) == Set([entry.id, sibling.id]), "Abandoned staging directories")
        print("PASS offline archive: cross-process restore, replacement, failed replacement and staging cleanup")

        try fm.removeItem(at: archive.movie(sibling))
        let missing = try archive.list()
        precondition(!archive.exists(sibling) && missing.map(\.id) == [entry.id])
        try archive.remove(sibling)
        try archive.remove(sibling)
        precondition(archive.exists(entry), "Deleting a missing episode must not delete a different episode")
        try video.write(to: archive.movie(entry))
        let truncated = try archive.list()
        precondition(!archive.exists(entry) && truncated.isEmpty)
        try archive.remove(entry)
        let final = try fm.contentsOfDirectory(atPath: archive.root.path)
        precondition(final.isEmpty)
        print("PASS offline archive: missing and truncated files, repeated removal and sibling isolation")
    }
}
