// SPDX-License-Identifier: GPL-3.0-only
// Fixtures are synthetic. No third-party accounts or online services are needed.
import Foundation

@main
struct TVCoreTests {
    static let card = Drama(id: "7000000000000000011", title: "夜航", coverURL: "",
                            summary: "远方来信", episodeCount: 200)
    static let list = (1...200).map { Episode(id: "asset-\($0)", index: $0, title: "第 \($0) 集") }
    static let show = Show(detail: DramaDetail(drama: card, episodes: list))

    static func row(_ n: Int, seconds: Double = 21.25, completed: Bool = false) -> LibraryEntry {
        LibraryEntry(drama: card, episodeID: list[n - 1].id, episodeIndex: n, position: seconds,
                     updatedAt: Date(timeIntervalSince1970: Double(n)), completed: completed)
    }

    static func expect(_ condition: Bool, _ reason: String, line: UInt = #line) {
        guard condition else { fatalError("CoreTests.swift \(line) • \(reason)") }
    }

    static func main() async throws {
        try await networkTests()
        playbackTests()
        upscaleTests()
        enhancementSpeedTests()
        enhancementThermalTests()
        enhancementStatusTests()
        tilePlanTests()
        await enhancementQueueTests()
        try await episodeBufferTests()
        expect(show.resume(nil)?.index == 0, "cold start")
        expect(Show(detail: DramaDetail(drama: card, episodes: [])).resume(nil) == nil, "empty")
        expect(show.route(at: -1, progress: nil) == nil && show.route(at: 200, progress: nil) == nil, "range")
        let selected = show.route(at: 199, progress: row(2))
        expect(selected?.episode.id == "asset-200" && selected?.position == 0, "last episode")
        let partial = Show(detail: DramaDetail(drama: card, episodes: Array(list.prefix(3))))
        expect(partial.route(at: 3, progress: nil) == nil, "the catalogue determines the available range")
        print("PASS  Empty, partial and 200-episode catalogues")

        expect(show.resume(row(30, completed: true))?.episode.index == 31, "advance to next page")
        expect(show.resume(row(200, completed: true))?.episode.index == 1, "replay after finale")
        expect(show.resume(row(117))?.position == 21.25, "fractional checkpoint")
        expect(show.route(at: 29, progress: row(30, completed: true))?.position == 0, "replay")
        var old = row(17)
        old.episodeID = ""
        expect(show.resume(old)?.position == 21.25, "legacy index")
        old.episodeID = "replaced"
        expect(show.resume(old)?.position == 0, "do not apply stale position")
        old.completed = true
        expect(show.resume(old)?.episode.index == 17, "do not mark a replacement as watched")
        old.drama = TestReel.card
        expect(show.resume(old)?.index == 0, "wrong series")
        for value in [Double.infinity, -.infinity, .nan, -5, 1e20] {
            expect(show.resume(row(180, seconds: value))?.position == 0, "invalid time")
        }
        print("PASS  Resume, completion, stale checkpoints, replay and invalid times")

        for count in [0, 1, 14, 15, 16, 29, 30, 31, 59, 60, 61, 200, 2000] {
            let pages = EpisodePages.pages(count)
            expect(pages.flatMap { Array($0) } == Array(0..<count), "ordered partition")
            for i in 0..<count {
                expect(pages[i / EpisodePages.size].contains(i), "resume page")
                let nearby = EpisodePages.nearby(index: i, count: count)
                expect(nearby.contains(i) && nearby.count == min(15, count) &&
                       nearby.lowerBound >= 0 && nearby.upperBound <= count, "transport choices")
            }
        }
        print("PASS  Paged focus and native transport menu limits")

        let id = card.id
        for value in [id, " https://hongguoduanju.com/detail?series_id=\(id) ",
                      "https://hongguoduanju.com/player/\(id)/3"] {
            expect(Browse.seriesID(value) == id, "normal series link")
        }
        for value in ["https://other.invalid/player/\(id)", "https://name@hongguoduanju.com/player/\(id)",
                      "https://hongguoduanju.com:8080/player/\(id)", "http://hongguoduanju.com/player/\(id)",
                      "0000000000000000000", "123", id + "abc"] {
            expect(Browse.seriesID(value) == nil, "invalid link")
        }
        expect(Browse.local("来信", in: [card, card, TestReel.card]) == [card], "deduplicated search")
        expect(Browse.clock(61.9) == "1:01" && Browse.clock(.nan) == "0:00", "clock")
        print("PASS  Local search, 19-digit IDs, link validation and formatting")

        for board in RankBoard.allCases {
            let data: [String: Any] = [
                "isSuccess": true, "pagination": ["pageNum": 3, "totalPages": 7],
                "rankList": [["seriesId": id, "title": "夜航", "episodeCount": 200, "scoreText": "9.1分"],
                             ["seriesId": id, "title": "重复"]]
            ]
            let body = try ProtocolJSON.data(["loaderData": [board.loader: ["content": data]]])
            let html = "<script>window._ROUTER_DATA = \(String(decoding: body, as: UTF8.self))</script>"
            let result = try WebsiteCatalog.parseRank(html, board: board, page: 3)
            expect(result.entries.count == 1 && result.entries.first?.drama.id == id, "rank read")
            expect(result.entries.first?.drama.score == 9.1 && result.totalPages == 7, "rank metadata")
            expect((try? WebsiteCatalog.parseRank(html, board: board, page: 4)) == nil, "wrong page")
        }
        print("PASS  All four rank boards with upstream page parser")

        let merged = AccountRules.mergingHistory([row(2), row(101), row(30)], mergePlayed: true)
        expect(merged.count == 1 && merged[0].episodeIndex == 101, "newest wins")
        expect(merged[0].hasPlayed(list[1]) && !merged[0].hasPlayed(list[2]), "played episodes")
        let decoded = try JSONDecoder().decode(LibraryEntry.self, from: JSONEncoder().encode(merged[0]))
        expect(show.resume(decoded)?.episode.index == 101 && decoded.hasPlayed(list[29]), "checkpoint round trip")
        print("PASS  Account history merge, watched badges and persistence")
        expect(PlaybackSpeed.normalize(0) == 1 && PlaybackSpeed.normalize(1.5) == 1.5, "default rate")
        expect(PlaybackQuality.normalize("720P") == "720p" && PlaybackQuality.normalize("4K") == "", "quality")
        expect(PlaybackQuality.fallbackNotice(requested: "1080p", actualDefinition: "720p") != nil, "fallback")
        print("PASS  Shared playback speed and quality preferences")

        let demo = Show(detail: TestReel.detail)
        expect(demo.isDemo && demo.episodes.map(\.id) == ["DemoWide", "DemoTall"], "bundled clips")
        expect(DownloadLibrary.shared.local(card, TestReel.detail.episodes[0]) == nil, "demo isolation")
        expect(DownloadLibrary.shared.local(TestReel.card, Episode(id: "../other", index: 1, title: "")) == nil, "unlisted asset")
        expect(TestReel.smokeID == nil, "test build never enables smoke mode")
        print("PASS  Offline test isolation")
    }
}
