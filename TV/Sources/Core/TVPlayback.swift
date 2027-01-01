// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct Show: Sendable {
    let detail: DramaDetail
    var isPublicListing = false
    var primaryIssue: String? = nil
    var drama: Drama { detail.drama }
    var episodes: [Episode] { detail.episodes }
    var isDemo: Bool { drama.id == TestReel.id }
    // The declared count can include episodes that have not aired. It is a
    // refresh hint only, never authority to generate IDs or refuse a short list.
    var canRefreshCatalogue: Bool { !isDemo }
    var needsCatalogueRefresh: Bool {
        canRefreshCatalogue && (isPublicListing || detail.serializing == true || episodes.count < drama.episodeCount)
    }

    var catalogueHint: String {
        let count = episodes.count
        let total = drama.episodeCount > count ? "（标注共 \(drama.episodeCount) 集）" : ""
        if isPublicListing {
            let why = primaryIssue == "emptyBody" ? "主目录返回空响应" : "主目录暂不可用"
            return "\(why)，官网公开目录有 \(count) 集\(total)。"
        }
        if detail.serializing == true { return "连载中，当前有 \(count) 集\(total)。" }
        return "当前目录有 \(count) 集\(total)。"
    }

    // Same-size refreshes may replace upstream identifiers, titles or status.
    // Never splice two responses together or apply progress to a new identifier.
    func refreshing(with incoming: Show) -> (show: Show, notice: String) {
        guard incoming.drama.id == drama.id,
              !incoming.isPublicListing || isPublicListing,
              TVShowRecovery.covers(incoming.detail, previous: detail) else {
            return (self, "新目录未覆盖原有分集，已保留原目录的 \(episodes.count) 集。")
        }
        if incoming.isPublicListing { return (incoming, incoming.catalogueHint) }
        if incoming.needsCatalogueRefresh { return (incoming, "已刷新。" + incoming.catalogueHint) }
        let changed = isPublicListing || episodes != incoming.episodes ||
            detail.serializing != incoming.detail.serializing || drama.episodeCount != incoming.drama.episodeCount
        return (incoming, changed ? "目录已更新，当前有 \(incoming.episodes.count) 集。" :
            "已刷新，当前仍有 \(episodes.count) 集。")
    }

    /// Use upstream episode identifiers, including those of creator albums.
    /// A stale checkpoint must never be applied to an unrelated episode.
    func resume(_ entry: LibraryEntry?) -> PlayRoute? {
        guard !episodes.isEmpty else { return nil }
        guard let entry, entry.id == drama.id, let index = entry.resumeIndex(in: episodes) else {
            return PlayRoute(show: self, index: 0)
        }
        if !entry.episodeID.isEmpty, !episodes.contains(where: { $0.id == entry.episodeID }) {
            let replacement = episodes.firstIndex(where: { $0.index == entry.episodeIndex })
            return PlayRoute(show: self, index: replacement ?? 0)
        }
        if entry.completed {
            let next = episodes[index]
            let ended = next.id == entry.episodeID || (entry.episodeID.isEmpty && next.index == entry.episodeIndex)
            return PlayRoute(show: self, index: ended ? 0 : index)
        }
        return route(at: index, progress: entry)
    }

    func route(at index: Int, progress entry: LibraryEntry?) -> PlayRoute? {
        guard episodes.indices.contains(index) else { return nil }
        let episode = episodes[index]
        guard let entry, !entry.completed, entry.id == drama.id, entry.position.isFinite,
              entry.position > 0, entry.position < 86_400,
              entry.episodeID == episode.id || (entry.episodeID.isEmpty && entry.episodeIndex == episode.index)
        else { return PlayRoute(show: self, index: index) }
        return PlayRoute(show: self, index: index, position: entry.position)
    }
}

struct PlayRoute: Identifiable {
    let id = UUID()
    let show: Show
    let index: Int
    var position: Double = 0
    var episode: Episode { show.episodes[index] }
}

enum EpisodePages {
    static let size = 30
    static func pages(_ count: Int) -> [Range<Int>] {
        stride(from: 0, to: count, by: size).map { $0..<min(count, $0 + size) }
    }

    /// tvOS pop-up menus are flat. Keep at most 15 nearby choices in the player.
    static func nearby(index: Int, count: Int) -> Range<Int> {
        guard index >= 0 && index < count else { return 0..<0 }
        let start = max(0, min(index - 7, count - 15))
        return start..<min(count, start + 15)
    }
}

enum TestReel {
    static let id = "local-aspect-reel"
    static let card = Drama(id: id, title: "银幕测试", coverURL: "",
                            summary: "两段无声短片，用来试播横屏和竖屏画面。可测试快进、暂停、返回续播和自动连播。",
                            episodeCount: 2)
    static let detail = DramaDetail(drama: card, episodes: [
        Episode(id: "DemoWide", index: 1, title: "横屏 · 16∶9"),
        Episode(id: "DemoTall", index: 2, title: "竖屏 · 9∶16")
    ], tags: ["离线", "无声"])

    static var smokeID: String? {
        #if DEBUG
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("-Demo"), process.arguments.contains("-SmokePlayback"),
              let id = process.environment["HONGGUO_SMOKE_ID"], UUID(uuidString: id) != nil else { return nil }
        return id
        #else
        return nil
        #endif
    }
}

/// PlayerSession's tvOS local source only knows the two bundled fixtures.
struct DownloadLibrary {
    static let shared = DownloadLibrary()

    func local(_ drama: Drama, _ episode: Episode) -> (URL, String)? {
        guard drama.id == TestReel.id, TestReel.detail.episodes.contains(episode),
              let url = Bundle.main.url(forResource: episode.id, withExtension: "mp4") else { return nil }
        return (url, "本机短片")
    }
}
