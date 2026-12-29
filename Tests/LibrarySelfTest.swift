// SPDX-License-Identifier: GPL-3.0-only
// Offline tests use isolated temporary directories and synthetic identities/content only.
import Foundation
import Combine
import zlib

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}
private func expect(_ condition: @autoclosure () -> Bool, _ description: String) throws {
    if !condition() { throw TestFailure(description: description) }
}
private func fixtureDrama(_ number: Int) -> Drama {
    Drama(id: "18446744073709\(String(format: "%06d", number))", title: "合成剧集 \(number)",
          coverURL: "https://example.invalid/cover-\(number)", summary: "离线测试简介", episodeCount: 12)
}
private func fixtureEpisode(_ number: Int = 1) -> Episode {
    Episode(id: "18446744073700\(String(format: "%06d", number))", index: number, title: "第 \(number) 集")
}
private func catalogue(_ number: Int, _ playable: Int, serializing: Bool? = true) -> DramaDetail {
    DramaDetail(drama: fixtureDrama(number), episodes: (0..<playable).map { fixtureEpisode($0 + 1) },
                serializing: serializing, updateFrequency: "每日更新")
}
private func watched(_ number: Int, _ episode: Int, completed: Bool = false) -> LibraryEntry {
    LibraryEntry(drama: fixtureDrama(number), episodeID: fixtureEpisode(episode).id, episodeIndex: episode,
                 position: 0, updatedAt: Date(), completed: completed)
}

@main struct LibrarySelfTest {
    @MainActor static func main() async {
        do {
            if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--read-persistence" {
                try checkChildPersistence(directory: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
                return
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("hongguo-library-selftest-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try persistenceAndRealProgress(root.appendingPathComponent("persistence"))
            try listIndependenceAndLateCallbacks(root.appendingPathComponent("independence"))
            try completionAndAccounts(root.appendingPathComponent("scoped"))
            try playedEpisodeMarks(root.appendingPathComponent("played"))
            print("PASS: Episode marks survive skips, replays, restart and cloud merges without reviving deleted or cross-account plays.")
            print("PASS: Completed-episode resume, finale replay, legacy history decoding, account isolation, local-only removal and merged favorites.")
            try followingProgress(root.appendingPathComponent("following"))
            try followingPersistence(root.appendingPathComponent("following-scoped"))
            try overviewAndChannels()
            print("PASS: Follow eligibility, playable updates and progress, per-account undo, corruption recovery, overview previews and channel order.")
            try boundedLists(root.appendingPathComponent("bounded"))
            try boundedEpisodeMarks(root.appendingPathComponent("bounded-marks"))
            try corruptFiles(root.appendingPathComponent("corrupt"))
            try cryptoVectorsAndRoundTrips()
            try await cacheStorageChecks(root.appendingPathComponent("cache-storage"))
            print("PASS: LibraryStore record/update and cross-process persistence; deleted/cleared history and favorites stay deleted after stale position callbacks; independent lists; 200-item bounds; corrupt files remain intact without crash; NIST AES-CTR/CBC vectors; CBC and gzip round trips; CacheStorage measurement/cleanup/symlink safety.")
        } catch {
            print("FAIL: \(error)")
            exit(1)
        }
    }

    @MainActor private static func persistenceAndRealProgress(_ root: URL) throws {
        let store = LibraryStore(directory: root), drama = fixtureDrama(1), episode = fixtureEpisode(3)
        try expect(store.favorites.isEmpty && store.history.isEmpty && store.storageError == nil, "New library should be empty")
        store.toggleFavorite(drama)
        try expect(store.isFavorite(drama) && store.history.isEmpty, "Favoriting must not invent playback history")
        store.record(drama: drama, episode: episode, position: 1.5)
        store.updatePosition(dramaID: drama.id, episodeID: episode.id, position: 47.25)
        store.flush()
        try expect(store.history.count == 1 && store.favorites.count == 1, "Record updates both existing favorite and history")
        try expect(store.history[0].position == 47.25 && store.favorites[0].position == 47.25, "Latest real playback position must reach both lists")
        try expect(store.history[0].episodeID == episode.id && store.history[0].episodeIndex == 3, "Episode ID/index must be exact")
        let restarted = LibraryStore(directory: root)
        try expect(restarted.storageError == nil, "Reload should succeed")
        try expect(restarted.favorites == store.favorites && restarted.history == store.history, "Recreated store must preserve complete records and large string IDs")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--read-persistence", root.path]
        try child.run(); child.waitUntilExit()
        try expect(child.terminationStatus == 0, "Separate process could not read persisted library")
        // A delayed update from a former episode must not change the newly selected episode.
        let next = fixtureEpisode(4)
        store.record(drama: drama, episode: next, position: 9)
        store.updatePosition(dramaID: drama.id, episodeID: episode.id, position: 999)
        try expect(store.history[0].episodeID == next.id && store.history[0].position == 9, "Stale previous-episode position callback changed active history")
        try expect(store.favorites[0].episodeID == next.id && store.favorites[0].position == 9, "Stale previous-episode callback changed favorite progress")
        store.updatePosition(dramaID: drama.id, episodeID: next.id, position: .nan)
        store.updatePosition(dramaID: drama.id, episodeID: next.id, position: .infinity)
        store.updatePosition(dramaID: drama.id, episodeID: next.id, position: -1)
        try expect(store.history[0].position == 9, "Non-finite and negative positions must be rejected")
        store.flush()
    }

    @MainActor private static func checkChildPersistence(directory: URL) throws {
        let store = LibraryStore(directory: directory), drama = fixtureDrama(1), episode = fixtureEpisode(3)
        try expect(store.storageError == nil && store.history.count == 1 && store.favorites.count == 1, "Child must load both lists")
        try expect(store.history[0].drama == drama && store.history[0].episodeID == episode.id && store.history[0].position == 47.25,
                   "Child must preserve IDs, metadata, episode and latest playback position")
        try expect(store.favorites[0] == store.history[0], "Favorite and history must carry matching persisted progress")
    }

    @MainActor private static func listIndependenceAndLateCallbacks(_ root: URL) throws {
        let store = LibraryStore(directory: root), a = fixtureDrama(10), b = fixtureDrama(11), episode = fixtureEpisode(2)
        store.toggleFavorite(a); store.record(drama: a, episode: episode, position: 10)
        store.removeHistory(id: a.id)
        store.updatePosition(dramaID: a.id, episodeID: episode.id, position: 20)
        try expect(store.history.isEmpty, "Removed history must not be resurrected by a late position callback")
        try expect(store.isFavorite(a) && store.favorites[0].position == 20, "History deletion must preserve independent favorite progress")
        store.record(drama: a, episode: episode, position: 30); store.removeFavorite(id: a.id)
        store.updatePosition(dramaID: a.id, episodeID: episode.id, position: 40)
        try expect(store.favorites.isEmpty && store.history[0].position == 40, "Removed favorite must stay removed while history advances")
        store.toggleFavorite(a); store.toggleFavorite(b); store.record(drama: b, episode: episode, position: 50)
        store.clearHistory()
        store.updatePosition(dramaID: a.id, episodeID: episode.id, position: 60)
        store.updatePosition(dramaID: b.id, episodeID: episode.id, position: 70)
        try expect(store.history.isEmpty && store.favorites.count == 2, "Clear history must not clear favorites or permit stale insertion")
        store.record(drama: a, episode: episode, position: 80)
        store.clearFavorites()
        store.updatePosition(dramaID: a.id, episodeID: episode.id, position: 90)
        try expect(store.favorites.isEmpty && store.history.count == 1 && store.history[0].position == 90,
                   "Clear favorites must preserve independent history and reject stale favorite insertion")
        store.clearHistory()
        store.updatePosition(dramaID: a.id, episodeID: episode.id, position: 100)
        store.updatePosition(dramaID: b.id, episodeID: episode.id, position: 110)
        store.flush()
        let restarted = LibraryStore(directory: root)
        try expect(restarted.history.isEmpty && restarted.favorites.isEmpty, "Cleared lists must remain empty after callbacks, flush and restart")
        try expect(restarted.progress(for: a.id) == nil, "Removed entry must not be available through progress fallback")
    }

    @MainActor private static func playedEpisodeMarks(_ root: URL) throws {
        let store = LibraryStore(directory: root)
        let drama = fixtureDrama(32)
        let first = fixtureEpisode(1), third = fixtureEpisode(3), eighth = fixtureEpisode(8)
        store.toggleFavorite(drama)
        store.record(drama: drama, episode: third, position: 0)
        store.record(drama: drama, episode: eighth, position: 0)
        store.record(drama: drama, episode: third, position: 10)
        store.updatePosition(dramaID: drama.id, episodeID: third.id, position: 20)
        store.flush()
        let reopened = LibraryStore(directory: root)
        let row = reopened.history[0]
        try expect(row.hasPlayed(third) && row.hasPlayed(eighth) && !row.hasPlayed(first), "Do not mark skipped episodes")
        try expect(row.previousEpisodeIDs == [eighth.id] && row.episodeID == third.id && row.position == 20, "Stable replay and resume checkpoint")
        try expect(!row.hasPlayed(Episode(id: "replacement", index: 8, title: "")), "Match stable episode IDs even after reordering")
        try expect(reopened.favorites.first?.previousEpisodeIDs == nil, "Favorites should not duplicate local play sets")
        let account = reopened.historyStore(for: "alice")
        var notified = false
        let observation = reopened.objectWillChange.sink { notified = true }
        _ = reopened.visibleHistory(owner: "alice", cloud: [])
        account.record(drama: drama, episode: first, position: 1)
        observation.cancel()
        try expect(notified && reopened.visibleHistory(owner: "alice", cloud: []).first?.hasPlayed(first) == true,
                   "Open pickers must see scoped plays without reopening the history page")
        var remote = watched(32, 11)
        remote.updatedAt = Date().addingTimeInterval(60)
        let merged = reopened.visibleHistory(owner: "alice", cloud: [remote])[0]
        try expect(merged.episodeIndex == 11 && merged.hasPlayed(first) && merged.hasPlayed(third) && merged.hasPlayed(eighth),
                   "Resuming a cloud checkpoint should keep visible local marks")
        try expect(reopened.visibleHistory(owner: "bob", cloud: []) == [row], "Another account's plays are private")
        reopened.removeFromVisibleHistory(merged, owner: "alice")
        try expect(reopened.visibleHistory(owner: "alice", cloud: [remote]).isEmpty, "Cloud refresh resurrected deleted marks")
        reopened.historyStore(for: "alice").record(drama: drama, episode: fixtureEpisode(4), position: 1)
        let fresh = reopened.visibleHistory(owner: "alice", cloud: [remote]).first
        try expect(fresh?.episodeIndex == 4 && fresh?.previousEpisodeIDs == nil, "Deleted local marks returned")
        reopened.clearHistory()
        reopened.record(drama: drama, episode: first, position: 1)
        try expect(reopened.history[0].previousEpisodeIDs == nil, "Cleared marks returned via favorite")
    }

    @MainActor private static func completionAndAccounts(_ root: URL) throws {
        let library = LibraryStore(directory: root)
        let drama = fixtureDrama(21), secondDrama = fixtureDrama(22)
        let episodes = (1...12).map(fixtureEpisode)
        let episode = episodes[2]
        library.record(drama: drama, episode: episode, position: 45)
        let guest = library.history[0]
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(guest)) as! [String: Any]
        legacy.removeValue(forKey: "completed")
        let decoded = try JSONDecoder().decode(LibraryEntry.self, from: JSONSerialization.data(withJSONObject: legacy))
        try expect(!decoded.completed && decoded.resumeIndex(in: episodes) == 2, "Existing history must keep its episode")

        let account = library.historyStore(for: "A")
        account.record(drama: drama, episode: episode, position: 30)
        account.updatePosition(dramaID: drama.id, episodeID: episode.id, position: 0, completed: true)
        account.updatePosition(dramaID: drama.id, episodeID: episode.id, position: 49)
        account.flush()
        let completed = account.history[0]
        try expect(completed.completed && completed.position == 0 && completed.resumeIndex(in: episodes) == 3, "Re-open a completed episode at its successor")
        try expect(library.visibleHistory(owner: "A", cloud: [guest]) == [completed], "Account, guest and cloud copies should merge")
        try expect(library.visibleHistory(owner: "B", cloud: []) == [guest], "Account A progress leaked into B")
        try expect(library.visibleHistory(owner: nil, cloud: [completed]) == [guest], "Guest saw account progress")
        library.removeFromVisibleHistory(completed, owner: "A")
        let restart = LibraryStore(directory: root)
        try expect(restart.visibleHistory(owner: "A", cloud: [guest]).isEmpty, "A refreshed cloud snapshot resurrected removed history")
        try expect(restart.visibleHistory(owner: "B", cloud: [guest]) == [guest], "Removing from A affected B")
        let reopened = restart.historyStore(for: "A")
        reopened.record(drama: drama, episode: episodes[11], position: 15)
        reopened.updatePosition(dramaID: drama.id, episodeID: episodes[11].id, position: 0, completed: true)
        reopened.flush()
        let latest = restart.visibleHistory(owner: "A", cloud: [guest])
        try expect(latest.count == 1 && latest[0].seriesCompleted && latest[0].resumeIndex(in: episodes) == 11, "Rewatching a removed series must allow completion of the finale")
        var future = guest
        future.updatedAt = Date().addingTimeInterval(600)
        restart.clearVisibleHistory([future], owner: "A")
        try expect(restart.visibleHistory(owner: "A", cloud: [future]).isEmpty, "A future dated deleted item reappeared")
        future.updatedAt = future.updatedAt.addingTimeInterval(1)
        try expect(restart.visibleHistory(owner: "A", cloud: [future]) == [future], "A newer observation should become visible")
        restart.toggleFavorite(drama)
        let favorites = restart.visibleFavorites(cloud: [drama, secondDrama], progress: [completed])
        try expect(favorites.map(\.id) == [drama.id, secondDrama.id] && favorites[0].completed, "Favorite sources should deduplicate and use watch progress")
        let published = Drama(id: drama.id, title: drama.title, coverURL: drama.coverURL, summary: "", episodeCount: 8)
        var rich = drama
        rich.firstEpisodeVID = "8001"; rich.commentCount = 27; rich.score = 9.2; rich.studio = "合成工作室"
        let progress = LibraryEntry(drama: rich, episodeID: episode.id, episodeIndex: 3, position: 12, updatedAt: completed.updatedAt)
        let adjusted = restart.visibleFavorites(cloud: [secondDrama, published], progress: [progress])
        try expect(adjusted.map(\.id) == [drama.id, secondDrama.id] && adjusted[0].drama.episodeCount == 8,
                   "Published count must correct both the duplicate local card and stale history")
        try expect(adjusted[0].episodeID == episode.id && adjusted[0].episodeIndex == 3 && adjusted[0].position == 12 &&
                   adjusted[0].updatedAt == progress.updatedAt && adjusted[0].drama.firstEpisodeVID == rich.firstEpisodeVID &&
                   adjusted[0].drama.commentCount == rich.commentCount && adjusted[0].drama.score == rich.score && adjusted[0].drama.studio == rich.studio,
                   "Correcting a count must preserve the checkpoint and playback metadata")
        try expect(restart.favorites.first?.drama == drama, "Account metadata must not overwrite guest favorites")
        restart.removeFavorite(id: drama.id)
        let remote = restart.visibleFavorites(cloud: [published], progress: [completed]).first
        try expect(remote?.drama.episodeCount == 8 && remote?.completed == true, "Cloud-only favorite must retain progress and published count")
        let unknown = Drama(id: drama.id, title: drama.title, coverURL: "", summary: "", episodeCount: 0)
        try expect(restart.visibleFavorites(cloud: [unknown], progress: [progress]) == [progress], "Unknown cloud count must not erase a known count")
        try expect(restart.visibleFavorites(cloud: [drama], progress: []).first?.id == drama.id, "Removing a local favorite must preserve the account copy")
    }

    @MainActor private static func followingProgress(_ root: URL) throws {
        let store = FollowingStore(directory: root), id = fixtureDrama(1).id
        for detail in [catalogue(1, 3, serializing: false), catalogue(1, 3, serializing: nil), catalogue(1, 0)] {
            store.toggle(detail)
            try expect(store.entries.isEmpty, "Only a confirmed running series with playable episodes can be followed")
        }
        store.toggle(catalogue(1, 3))
        guard let added = store.entries.first else { throw TestFailure(description: "Could not follow a running series") }
        try expect(added.baseline == 3 && added.drama.episodeCount == 3 && added.newEpisodeCount == 0,
                   "Announced episodes and existing backlog must not count as updates")
        try expect(added.resumeLabel(nil) == "看第 1 集" && added.updateFrequency == "每日更新", "Missing initial follow metadata")

        let fresh = DramaDetail(drama: fixtureDrama(1), episodes: [1, 5, 3].map(fixtureEpisode))
        store.merge([id: fresh], history: [])
        let updated = store.entries[0]
        try expect(updated.newEpisodeCount == 2 && updated.baseline == 3 && updated.drama.episodeCount == 5,
                   "Use the latest playable index, not the advertised total or page size")
        try expect(updated.serializing == true && updated.updateFrequency == added.updateFrequency,
                   "A partial metadata response must retain known schedule information")
        store.merge([id: catalogue(1, 2, serializing: false)], history: [watched(2, 8)])
        try expect(store.entries == [updated], "A shorter catalogue or unrelated history changed a followed series")
        let fourth = watched(1, 4, completed: true), last = watched(1, 5)
        store.merge([:], history: [fourth, watched(1, 2)])
        try expect(store.entries[0].newEpisodeCount == 1 && updated.resumeLabel(fourth) == "看第 5 集", "Wrong next episode or unread count")
        store.merge([:], history: [last])
        let opened = store.entries[0]
        try expect(opened.newEpisodeCount == 0 && !opened.isCaughtUp(last) && opened.resumeLabel(last) == "续看第 5 集",
                   "Starting the latest episode reads its update but does not finish it")
        store.merge([id: catalogue(1, 5, serializing: false)], history: [fourth])
        let ended = store.entries[0], finale = watched(1, 5, completed: true)
        try expect(ended.baseline == 5 && ended.serializing == false && ended.updateFrequency.isEmpty, "Rewatch rolled back progress or retained a stale schedule")
        try expect(ended.isCaughtUp(finale) && ended.resumeLabel(finale) == "回看第 5 集", "Finished finale must be replayable")
        try expect(FollowingStore(directory: root).entries == [ended], "Follow progress did not survive restart")
    }

    @MainActor private static func followingPersistence(_ root: URL) throws {
        let store = FollowingStore(directory: root)
        store.toggle(catalogue(1, 3))
        let guest = store.entries
        store.selectOwner("A")
        try expect(store.entries.isEmpty, "Guest follows leaked into account A")
        store.toggle(catalogue(2, 4))
        store.toggle(catalogue(3, 5))
        let removed = store.entries
        try expect(removed.count == 2, "Both account follows must be saved")
        store.remove(Set(removed.map(\.id)))
        try expect(FollowingStore(directory: root, owner: "A").entries.isEmpty, "Batch removal did not persist")
        store.selectOwner("B")
        store.restore(removed, owner: "A")
        try expect(store.entries.isEmpty, "Undo crossed an account switch")
        store.selectOwner("A")
        store.restore(removed, owner: "A")
        store.restore(removed, owner: "A")
        try expect(FollowingStore(directory: root, owner: "A").entries == removed, "Undo must preserve order without duplicates")
        try expect(FollowingStore(directory: root, owner: "B").entries.isEmpty, "Account B inherited account A's follows")
        store.selectOwner(nil)
        try expect(store.entries == guest, "Account edits changed the guest list")

        let url = root.appendingPathComponent("following-guest.json"), valid = try Data(contentsOf: url)
        for damaged in [Data("{".utf8), try JSONEncoder().encode(guest + guest)] {
            try damaged.write(to: url)
            store.reload()
            store.toggle(catalogue(4, 5))
            let preserved = try Data(contentsOf: url)
            try expect(store.storageError != nil && preserved == damaged, "Unreadable or duplicate follow records were overwritten")
        }
        try valid.write(to: url)
        store.reload()
        try expect(store.storageError == nil && store.entries == guest, "A repaired follow file must reload")
        store.toggle(catalogue(1, 3))
        try expect(FollowingStore(directory: root).entries.isEmpty, "Writes remained locked after recovery")
    }

    private static func overviewAndChannels() throws {
        let history = [watched(1, 3), watched(2, 3, completed: true), watched(3, 12, completed: true), watched(4, 3, completed: true)]
        let following = [1, 2, 5, 6].compactMap { number -> FollowingEntry? in
            var entry = FollowingEntry(catalogue(number, 3))
            entry?.update(catalogue(number, 5))
            return entry
        }
        let items = LibraryOverviewItems(history: history, following: following, favorites: (1...8).map { watched($0, 1) }, columns: 2)
        try expect(items.watching.map(\.id) == [1, 4].map { fixtureDrama($0).id }, "Resume unfinished episodes and skip finished series")
        try expect(items.updates.map(\.id) == [2, 5].map { fixtureDrama($0).id }, "Show at most two updates not already in progress")
        try expect(items.favorites.map(\.id) == [3, 6].map { fixtureDrama($0).id }, "Fill favorite slots after cross-section deduplication")
        let withReservations = LibraryOverviewItems(history: history, following: following,
            favorites: (1...8).map { watched($0, 1) }, released: [1, 2, 3, 3, 4, 5, 6, 7].map { fixtureDrama($0) }, columns: 2)
        try expect(withReservations.released.map(\.id) == [3, 6].map { fixtureDrama($0).id },
                   "One row of released reservations, skipping duplicates and visible watch/update cards")
        try expect(withReservations.favorites.map(\.id) == [7, 8].map { fixtureDrama($0).id },
                   "Only displayed reservations should displace a favorite")
        let hidden = LibraryOverviewItems(history: history, following: following, favorites: [],
                                          released: [1, 2].map { fixtureDrama($0) }, columns: 2)
        try expect(hidden.released.isEmpty, "Hide the reservation row when no new card remains")
        let onlyReservations = LibraryOverviewItems(history: [], following: [], favorites: [], released: [fixtureDrama(3)], columns: 3)
        try expect(onlyReservations.released.count == 1, "Reservations can be the only section on the overview")

        try expect(LibraryChannel.allCases == [.overview, .following, .favorites, .history], "Unexpected default channel order")
        let custom: [LibraryChannel] = [.history, .favorites, .overview, .following]
        let saved = custom.map(\.rawValue).joined(separator: ",")
        try expect(LibraryChannel.order(saved) == custom, "Saved channel order must round-trip")
        for invalid in ["", "history,following", "history,history,overview,following", "history,unknown,overview,following",
                        saved + ",unknown", "history,,favorites,overview,following"] {
            try expect(LibraryChannel.order(invalid) == LibraryChannel.allCases, "Invalid channel order accepted: \(invalid)")
        }
    }

    @MainActor private static func boundedLists(_ root: URL) throws {
        let store = LibraryStore(directory: root), episode = fixtureEpisode()
        for i in 0..<215 {
            let drama = fixtureDrama(1000 + i)
            store.toggleFavorite(drama)
            store.record(drama: drama, episode: episode, position: Double(i))
        }
        store.flush()
        try expect(store.favorites.count == 200 && store.history.count == 200, "Both lists must cap at 200")
        try expect(!store.favorites.contains { $0.id == fixtureDrama(1000).id } && !store.history.contains { $0.id == fixtureDrama(1000).id }, "Oldest records must be evicted")
        try expect(store.history.first?.id == fixtureDrama(1214).id && store.favorites.first?.id == fixtureDrama(1214).id, "Newest records must survive eviction")
        let newest = fixtureDrama(1214)
        store.record(drama: newest, episode: fixtureEpisode(5), position: 123)
        try expect(store.history.filter { $0.id == newest.id }.count == 1, "Recording an existing series must not duplicate it")
        store.toggleFavorite(newest); store.toggleFavorite(newest); store.flush()
        try expect(store.favorites.filter { $0.id == newest.id }.count == 1 && store.favorites.count == 200, "Favorite toggles must remain unique and bounded")
        let restarted = LibraryStore(directory: root)
        try expect(restarted.favorites.count == 200 && restarted.history.count == 200 && restarted.progress(for: newest.id)?.position == 123,
                   "Restart must preserve bounded normalized lists and most recent progress")
    }

    @MainActor private static func boundedEpisodeMarks(_ root: URL) throws {
        let store = LibraryStore(directory: root)
        let drama = fixtureDrama(33)
        for index in 1...100 {
            store.record(drama: drama, episode: fixtureEpisode(index), position: 0)
        }
        let full = Drama(id: drama.id, title: drama.title, coverURL: "",
                         summary: String(repeating: "a", count: 4 * 1024 * 1024 - 2000), episodeCount: 200)
        store.record(drama: full, episode: fixtureEpisode(101), position: 42)
        store.flush()
        let reopened = LibraryStore(directory: root)
        let row = reopened.history.first
        try expect(reopened.storageError == nil && row?.episodeIndex == 101 && row?.position == 42,
                   "The latest checkpoint must fit the reader's size limit")
        try expect(row?.hasPlayed(fixtureEpisode(100)) == true && row?.hasPlayed(fixtureEpisode(1)) == false,
                   "When space runs out trim only older marks")
    }

    @MainActor private static func corruptFiles(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("library-v1.json")
        for bytes in [Data("{broken-json".utf8), Data("{\"version\":1,\"favorites\":null,\"history\":[]}".utf8), Data(repeating: 65, count: 4 * 1024 * 1024 + 1)] {
            try bytes.write(to: url)
            let store = LibraryStore(directory: root)
            try expect(store.favorites.isEmpty && store.history.isEmpty && store.storageError != nil, "Corrupt or oversized library should fail closed without a crash")
            let preserved = try Data(contentsOf: url)
            try expect(preserved == bytes, "Original corrupt file must remain available for recovery")
            store.flush()
            store.toggleFavorite(fixtureDrama(5000))
            store.record(drama: fixtureDrama(5000), episode: fixtureEpisode(), position: 10)
            store.clearHistory(); store.clearFavorites(); store.flush()
            let afterFlush = try Data(contentsOf: url)
            try expect(afterFlush == bytes, "Flush or later mutations overwrote an unreadable library")
            try expect(store.storageLocked && store.storageError != nil && store.favorites.isEmpty && store.history.isEmpty,
                       "Failed loads must keep writes locked and the recovery warning visible")
        }
        // Exercise normalization of duplicate IDs and invalid negative positions on load.
        let valid = LibraryEntry(drama: fixtureDrama(4000), episodeID: fixtureEpisode().id, episodeIndex: 1, position: 3, updatedAt: Date(timeIntervalSince1970: 30))
        var duplicate = valid; duplicate.position = 1; duplicate.updatedAt = Date(timeIntervalSince1970: 10)
        var negative = LibraryEntry(drama: fixtureDrama(4001), episodeID: fixtureEpisode().id, episodeIndex: 1, position: -1, updatedAt: Date())
        negative.position = -1
        struct Snapshot: Encodable { let version = 1; let favorites: [LibraryEntry]; let history: [LibraryEntry] }
        try JSONEncoder().encode(Snapshot(favorites: [duplicate, negative, valid], history: [duplicate, valid])).write(to: url)
        let normalized = LibraryStore(directory: root)
        try expect(normalized.storageError == nil && normalized.favorites.count == 1 && normalized.history.count == 1 && normalized.history[0].position == 3,
                   "Persisted duplicate/invalid entries must normalize to the latest valid record")
        try Data("{temporarily-unreadable".utf8).write(to: url)
        normalized.reload()
        try expect(normalized.storageLocked && normalized.history.count == 1, "Reload failure must preserve the last valid in-memory library")
        try JSONEncoder().encode(Snapshot(favorites: [valid], history: [valid])).write(to: url)
        normalized.reload()
        try expect(!normalized.storageLocked && normalized.storageError == nil && normalized.history.count == 1, "Successful retry must restore writes")
        normalized.updatePosition(dramaID: valid.id, episodeID: valid.episodeID, position: 12)
        normalized.flush()
        try expect(LibraryStore(directory: root).history.first?.position == 12, "Recovered library did not resume persistence")
    }

    private static func cryptoVectorsAndRoundTrips() throws {
        // NIST SP 800-38A, F.5.1 AES-128 CTR (all four blocks).
        let key = Data(hex: "2b7e151628aed2a6abf7158809cf4f3c")!
        let iv = Data(hex: "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")!
        let plain = Data(hex: "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710")!
        let expected = Data(hex: "874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff5ae4df3edbd5d35e5b4f09020db03eab1e031dda2fbe03d1792170a0f3009cee")!
        let cipher = try HGCrypto.aesCTR(plain, key: key, iv: iv)
        try expect(cipher == expected, "AES-CTR must match all four NIST blocks")
        let restored = try HGCrypto.aesCTR(cipher, key: key, iv: iv)
        try expect(restored == plain, "CTR decrypt must restore plaintext")
        // NIST SP 800-38A F.2.1 first AES-128 CBC block, with padding explicitly disabled.
        let cbcIV = Data(hex: "000102030405060708090a0b0c0d0e0f")!
        let cbc = try HGCrypto.aesCBCEncrypt(Data(plain.prefix(16)), key: key, iv: cbcIV, padding: false)
        try expect(cbc.hexString == "7649abac8119b246cee98e9b12e9197d", "AES-CBC must match NIST")
        for length in [0, 1, 15, 16, 17, 257] {
            let input = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 * 37) })
            let encrypted = try HGCrypto.aesCBCEncrypt(input, key: key, iv: cbcIV)
            let decrypted = try HGCrypto.aesCBCDecrypt(encrypted, key: key, iv: cbcIV)
            try expect(decrypted == input && encrypted.count % 16 == 0 && !encrypted.isEmpty, "CBC PKCS7 round trip failed at length \(length)")
        }
        do { _ = try HGCrypto.aesCTR(plain, key: Data(repeating: 0, count: 15), iv: iv); throw TestFailure(description: "Invalid CTR key was accepted") }
        catch is HGError { }
        for input in [Data(), Data("红果离线 gzip 回归测试".utf8), Data(repeating: 42, count: 100_000)] {
            let compressed = try HGCrypto.gzip(input)
            try expect(Array(compressed.prefix(2)) == [0x1f, 0x8b], "gzip header missing")
            let uncompressed = try gunzip(compressed)
            try expect(uncompressed == input, "gzip round trip changed payload")
        }
    }

    private static func gunzip(_ input: Data) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw TestFailure(description: "Test gzip decoder initialization failed")
        }
        defer { inflateEnd(&stream) }
        return try input.withUnsafeBytes { bytes in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: bytes.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            var output = Data(), buffer = [UInt8](repeating: 0, count: 16 * 1024)
            var status: Int32 = Z_OK
            repeat {
                status = buffer.withUnsafeMutableBytes { chunk in
                    stream.next_out = chunk.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunk.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                guard status == Z_OK || status == Z_STREAM_END else { throw TestFailure(description: "Test gzip decoder rejected compressed payload") }
                output.append(contentsOf: buffer.prefix(buffer.count - Int(stream.avail_out)))
                guard output.count <= 1024 * 1024 else { throw TestFailure(description: "Test gzip fixture unexpectedly exceeded limit") }
            } while status != Z_STREAM_END
            return output
        }
    }

    private static func cacheStorageChecks(_ root: URL) async throws {
        try expect(CacheStorage.formatBytes(-10) == "0 B", "Negative bytes must clamp to 0 B")
        try expect(CacheStorage.formatBytes(0) == "0 B", "0 bytes formatting")
        try expect(CacheStorage.formatBytes(512) == "512 B", "Sub-KB formatting")
        try expect(CacheStorage.formatBytes(4096) == "4 KB", "KB formatting")
        try expect(CacheStorage.formatBytes(1_572_864) == "1.5 MB", "MB formatting")
        try expect(CacheStorage.formatBytes(2_147_483_648) == "2.00 GB", "GB formatting")

        let fm = FileManager.default
        let updatesDir = root.appendingPathComponent("updates", isDirectory: true)
        let nestedDir = updatesDir.appendingPathComponent("nested", isDirectory: true)
        let externalDir = root.appendingPathComponent("external", isDirectory: true)
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let ipaFile = updatesDir.appendingPathComponent("Hongguo-unsigned.ipa")
        let nestedFile = nestedDir.appendingPathComponent("part.bin")
        let externalSentinel = externalDir.appendingPathComponent("sentinel.txt")
        let symlink = updatesDir.appendingPathComponent("escape-link")
        try Data(repeating: 1, count: 1200).write(to: ipaFile)
        try Data(repeating: 2, count: 800).write(to: nestedFile)
        try Data("keep-me".utf8).write(to: externalSentinel)
        try fm.createSymbolicLink(at: symlink, withDestinationURL: externalDir)

        try expect(CacheStorage.directorySize(at: updatesDir) == 2000, "directorySize must sum nested files and ignore symlinks")

        var mediaBytes: Int64 = 5000
        var imageBytes: Int64 = 3000

        let initial = await CacheStorage.measure(
            measureMedia: { mediaBytes },
            measureImage: { imageBytes },
            updatesDirectory: updatesDir
        )
        try expect(initial == CacheSnapshot(mediaBytes: 5000, imageBytes: 3000, updatesBytes: 2000) && initial.totalBytes == 10000,
                   "Initial CacheSnapshot mismatch")

        // Downloading guard: clearing updates while allowUpdatesCleanup == false must preserve updatesDir.
        let skipped = try await CacheStorage.clear(
            .updates,
            allowUpdatesCleanup: false,
            clearMedia: { mediaBytes = 0 },
            clearImage: { imageBytes = 0 },
            updatesDirectory: updatesDir,
            measureMedia: { mediaBytes },
            measureImage: { imageBytes }
        )
        try expect(skipped.updatesBytes == 2000 && fm.fileExists(atPath: ipaFile.path),
                   "Updates cleanup must be skipped when downloading")

        // clearAll with allowUpdatesCleanup == false must clear media and image while skipping updates.
        let partialAll = try await CacheStorage.clearAll(
            allowUpdatesCleanup: false,
            clearMedia: { mediaBytes = 0 },
            clearImage: { imageBytes = 0 },
            updatesDirectory: updatesDir,
            measureMedia: { mediaBytes },
            measureImage: { imageBytes }
        )
        try expect(partialAll == CacheSnapshot(mediaBytes: 0, imageBytes: 0, updatesBytes: 2000),
                   "clearAll(allowUpdatesCleanup: false) must leave updates untouched")

        // Clearing updates when allowed must remove children and symlink without touching external target.
        let finalSnapshot = try await CacheStorage.clear(
            .updates,
            allowUpdatesCleanup: true,
            clearMedia: { mediaBytes = 0 },
            clearImage: { imageBytes = 0 },
            updatesDirectory: updatesDir,
            measureMedia: { mediaBytes },
            measureImage: { imageBytes }
        )
        try expect(finalSnapshot.totalBytes == 0, "All categories must report 0 after updates cleanup")
        try expect(fm.fileExists(atPath: updatesDir.path), "Cache root directory itself must remain")
        try expect(fm.fileExists(atPath: externalSentinel.path), "Symlink target outside cache dir must never be deleted")
    }
}
