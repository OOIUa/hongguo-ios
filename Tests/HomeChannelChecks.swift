// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum HomeChannelChecks {
    static func run() async throws {
        try await checkProtocol()
        try await checkHistory()
        try await checkCatalogue()
        try await checkChannelRefresh()
        print("PASS home feeds: channel requests and cursors, group and series dedupe, visible impressions, cross-launch history, catalogue fallback")
    }

    private static func checkProtocol() async throws {
        let response = try ProtocolJSON.object(Data(#"""
            {"code":0,"data":{"tab_item":[
              {"tab_type":16,"cell_data":{"video_data":{"series_id":"10","series_title":"推荐"}}},
              {"tab_type":39,"session_id":"live","bookstore_id":"19","cell_data":{"cell_id":"18","cell_data":{"video_data":{"series_id":"11","video_detail":{"series_title":"真人剧"}}}}},
              {"tab_type":36,"session_id":"comic","bookstore_id":"29","cell_data":[
                {"cell_id":"100","cell_name":"榜单"},
                {"cell_id":"28","video_data":[{"series_id":"12","series_title":"漫剧","cell_extra_data":{"rec_filter_info":{"rec_group_id":"222"}}}]}]}
            ]}}
            """#.utf8))
        var constrained = GuessCursor()
        constrained.channel = .comic
        constrained.pendingRecFilterInfo = [#"{"rec_group_id":12}"#]
        var attempts = 0
        _ = try await GuessFeed.batch(account: nil, cursor: constrained) { request in
            attempts += 1
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            let records = query.first { $0.name == "rec_filter_info_list" }
            if attempts == 1 {
                precondition(records != nil)
                throw GuessHTTPStatusError(statusCode: 414)
            }
            precondition(records == nil)
            return response
        }
        precondition(attempts == 2)
        let entries: [(HomeChannel,String,String)] = [(.recommendation,"16","10"),(.liveAction,"39","11"),(.comic,"36","12")]
        for (channel, code, expectedID) in entries {
            var cursor = GuessCursor()
            cursor.channel = channel
            let page = try await GuessFeed.batch(account: nil, cursor: cursor) { request in
                let url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                precondition(url.queryItems?.first { $0.name == "tab_type" }?.value == code)
                return response
            }
            precondition(page.dramas.map(\.id) == [expectedID] && page.cursor.channel == channel)
            switch channel {
            case .recommendation:
                precondition(page.cursor.flow == nil && page.impressionsBySeriesID[expectedID]?.groupID == "10")
            case .liveAction:
                precondition(page.cursor.flow?.cellID == "18" && page.impressionsBySeriesID.isEmpty)
                precondition(page.cursor.pendingRecFilterInfo.isEmpty)
            case .comic:
                precondition(page.cursor.flow?.cellID == "28" && page.cursor.flow?.planID == "29")
                precondition(page.impressionsBySeriesID[expectedID]?.groupID == "222")
                precondition(page.cursor.pendingRecFilterInfo.count == 1)
                let continuation: [String: Any] = ["code": 0, "data": ["session_id":"comic", "next_offset":6,
                    "cell_view":["tab_type":36, "video_data":["series_id":"13","series_title":"第二部"]]]]
                let next = try await GuessFeed.batch(account: nil, cursor: page.cursor) { request in
                    let url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                    precondition(url.path == GuessFeed.cellPath)
                    precondition(url.queryItems?.first { $0.name == "tab_type" }?.value == code)
                    return continuation
                }
                precondition(next.dramas.map(\.id) == ["13"] && next.cursor.offset == 6)
                precondition((try? GuessFeed.parseCell(continuation, channel: .liveAction)) == nil)
            }
        }
    }

    private static func drama(_ id: String) -> Drama {
        Drama(id: id, title: id, coverURL: "", summary: "", episodeCount: 1)
    }

    private static func checkHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = RecommendationHistory(directory: root)
        let owner = UUID()
        let first = GuessPager(owner: owner, channel: .liveAction, history: history, historyKey: "a") { cursor in
            precondition(cursor.channel == .liveAction)
            return GuessBatch(dramas: [drama("1"), drama("2")], session: "", cursor: cursor,
                              impressionsBySeriesID: ["1": GuessImpression(groupID:"10", recommendInfo:""),
                                                      "2": GuessImpression(groupID:"20", recommendInfo:"")],
                              filterRecords: [#"{"rec_group_id":10}"#])
        }
        _ = try await first.next()
        let notVisibleYet = await first.recentImpressionGIDs
        precondition(notVisibleYet.isEmpty)
        await first.visible(["1","1","4"])
        let refresh = GuessPager(owner: owner, channel: .liveAction, previous: first, history: history, historyKey: "a", pullRefresh: true) { cursor in
            precondition(cursor.filterIDs == ["10","20"] && cursor.recentImprGIDs == ["10"])
            precondition(cursor.pendingRecFilterInfo == [#"{"rec_group_id":10}"#])
            // Reject the same ID under a new group, and a second ID in a previously seen group.
            return GuessBatch(dramas: [drama("1"), drama("3"), drama("4")], session: "", cursor: cursor,
                              impressionsBySeriesID: ["1": GuessImpression(groupID:"11", recommendInfo:""),
                                                      "3": GuessImpression(groupID:"20", recommendInfo:""),
                                                      "4": GuessImpression(groupID:"40", recommendInfo:"")])
        }
        let afterRefresh = try await refresh.next()
        precondition(afterRefresh.dramas.map(\.id) == ["4"])
        await refresh.visible(["1","3","4"])
        let visible = await refresh.recentImpressionGIDs
        precondition(visible == ["10","40"])
        let comic = GuessPager(owner: owner, channel: .comic, previous: refresh, history: history, historyKey: "a") { cursor in
            precondition(cursor.channel == .comic && cursor.filterIDs.isEmpty && cursor.recentImprGIDs.isEmpty)
            return GuessBatch(dramas: [drama("1")], session: "", cursor: cursor)
        }
        let comicPage = try await comic.next()
        precondition(comicPage.dramas.map(\.id) == ["1"])
        let reopened = RecommendationHistory(directory: root)
        let live = await reopened.recent(for: "a", channel: .liveAction)
        let animation = await reopened.recent(for: "a", channel: .comic)
        let guess = await reopened.recent(for: "a")
        let other = await reopened.recent(for: "b", channel: .liveAction)
        precondition(live == ["1","2","4"] && animation == ["1"] && guess.isEmpty && other.isEmpty)
        let relaunch = GuessPager(owner: UUID(), channel: .liveAction, history: reopened, historyKey: "a") { cursor in
            precondition(cursor.filterIDs.isEmpty && cursor.recentImprGIDs.isEmpty)
            return GuessBatch(dramas: [drama("2"),drama("5")], session: "", cursor: cursor)
        }
        let afterLaunch = try await relaunch.next()
        precondition(afterLaunch.dramas.map(\.id) == ["5"])
    }

    private static func checkCatalogue() async throws {
        let primary = GuessPager(owner: nil, channel: .comic, catalogue: { offset, hints in
            if offset == 0 {
                precondition(hints == ["1"])
                return DramaPage(dramas:[drama("1"),drama("2")], hasMore:true, nextOffset:2)
            }
            precondition(offset == 2)
            return DramaPage(dramas:[drama("2")], hasMore:false, nextOffset:3)
        }, fetch: { cursor in
            if cursor.offset > 0 { throw HGError.message("Feed unavailable") }
            var next = cursor; next.offset = 6
            return GuessBatch(dramas: [drama("1")], session: "", cursor: next)
        })
        let first = try await primary.next()
        let second = try await primary.next()
        let end = try await primary.next()
        precondition(first.dramas.map(\.id) == ["1"] && second.dramas.map(\.id) == ["2"])
        precondition(second.nextOffset > first.nextOffset && !end.hasMore && end.dramas.isEmpty)
        let redrawn = GuessPager(owner: nil, channel: .comic, previous: primary, catalogue: { _, _ in
            DramaPage(dramas:[drama("1"),drama("3")], hasMore:false, nextOffset:2)
        }, fetch: { cursor in GuessBatch(dramas:[drama("1")], session:"", cursor:cursor) })
        let fresh = try await redrawn.next()
        precondition(fresh.dramas.map(\.id) == ["3"], "Catalogue freshness beats recycled recommendation cards")
    }

    private static func checkChannelRefresh() async throws {
        for channel in [HomeChannel.liveAction, .comic] {
            // An empty catalogue must not trap every retry in that catalogue.
            let retry = GuessPager(owner: nil, channel: channel, fallbackOldestOnEmpty: true, catalogue: { _, _ in
                DramaPage(dramas: [], hasMore: false, nextOffset: 0)
            }, fetch: { cursor in
                var next = cursor
                next.offset += 1
                next.session = "continuation"
                return GuessBatch(dramas: cursor.offset >= 3 ? [drama("8")] : [], session: next.session, cursor: next)
            })
            let empty = try await retry.next()
            precondition(empty.dramas.isEmpty && !empty.hasMore)
            let recovered = try await retry.next()
            precondition(recovered.dramas.map(\.id) == ["8"], "Empty catalogue swallowed the primary cursor")

            let previous = GuessPager(owner: nil, channel: channel) { cursor in
                GuessBatch(dramas: [drama("1"), drama("2")], session: "", cursor: cursor,
                           impressionsBySeriesID: ["1": GuessImpression(groupID: "100", recommendInfo: "")])
            }
            _ = try await previous.next()
            let recycled = GuessPager(owner: nil, channel: channel, previous: previous, pullRefresh: true,
                                      fallbackOldestOnEmpty: true, catalogue: { _, _ in
                throw URLError(.timedOut)
            }, fetch: { cursor in
                GuessBatch(dramas: [drama("2"), drama("1"), drama("2")], session: "", cursor: cursor)
            })
            let replacement = try await recycled.next()
            precondition(replacement.dramas.map(\.id) == ["1", "2"])
            precondition(!replacement.hasMore)
            let grouped = GuessPager(owner: nil, channel: channel, previous: previous, pullRefresh: true,
                                     fallbackOldestOnEmpty: true, catalogue: { _, _ in
                DramaPage(dramas: [], hasMore: false, nextOffset: 0)
            }, fetch: { cursor in
                GuessBatch(dramas: [drama("3")], session: "", cursor: cursor,
                           impressionsBySeriesID: ["3": GuessImpression(groupID: "100", recommendInfo: "")])
            })
            let sameGroup = try await grouped.next()
            precondition(sameGroup.dramas.map(\.id) == ["3"], "Group-only duplicates must not empty the first page")

            let rolling = GuessPager(owner: nil, channel: channel, fallbackOldestOnEmpty: true, catalogue: { _, _ in
                DramaPage(dramas: [], hasMore: false, nextOffset: 0)
            }, fetch: { cursor in
                GuessBatch(dramas: (1...9).map { drama(String($0)) }, session: "", cursor: cursor)
            })
            _ = try await rolling.next()
            let more = try await rolling.next()
            precondition(more.dramas.isEmpty && !more.hasMore, "Never recycle while scrolling")
            let limited = GuessPager(owner: nil, channel: channel, previous: rolling, pullRefresh: true,
                                     fallbackOldestOnEmpty: true, catalogue: { _, _ in
                DramaPage(dramas: [], hasMore: false, nextOffset: 0)
            }, fetch: { cursor in
                GuessBatch(dramas: (1...9).reversed().map { drama(String($0)) }, session: "", cursor: cursor)
            })
            let oldest = try await limited.next()
            precondition(oldest.dramas.map(\.id) == ["1", "2", "3", "4", "5", "6"])
        }
        print("PASS live-action and comic empty-page recovery, stale candidates and group-only repeats")
    }
}
