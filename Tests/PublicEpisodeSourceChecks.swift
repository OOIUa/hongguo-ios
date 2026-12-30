// SPDX-License-Identifier: GPL-3.0-only
import Foundation

func checkPublicEpisodes() throws {
    try checkCommunityCatalog()
    let series = "7000000000000000001", first = "7000000000000000002", locked = "7000000000000000003"
    func page(vid: String = first, login: Bool = false, metadataID: String = first, seo: Bool = true) throws -> String {
        var loader: [String: Any] = [
            "isSuccess": true, "series_id": series, "vid": vid,
            "req": ["pcLoginRequired": login, "pcAuthenticatedPlayback": false],
            "seriesDetail": ["series_id": series, "accessible_episode_cnt": 1, "vid_list": [first, locked]],
            "publicVideoSeo": ["available": true, "seriesId": series, "itemId": metadataID,
                               "durationSeconds": 125.14, "width": 360, "height": 640]
        ]
        if !seo { loader.removeValue(forKey: "publicVideoSeo") }
        let bytes = try ProtocolJSON.data(["loaderData": ["player_(series_id)/(vid)/page": loader]])
        return "<script>_ROUTER_DATA = " + String(decoding: bytes, as: UTF8.self) + ";</script>"
    }
    func rejected<T>(_ reason: String, _ operation: () throws -> T) {
        do { _ = try operation(); preconditionFailure(reason) }
        catch { precondition(error is PublicEpisodeSource.Failure, reason) }
    }

    let info = try PublicEpisodeSource.episodeInfo(html: page(), seriesID: series, episodeID: first)
    precondition(info.duration == .declared(125.14) && info.definition.contains("360"))
    let unlisted = try PublicEpisodeSource.episodeInfo(html: page(seo: false), seriesID: series, episodeID: first)
    precondition(unlisted.duration == .unlisted)
    rejected("Page redirected to a different episode") {
        try PublicEpisodeSource.episodeInfo(html: page(), seriesID: series, episodeID: locked)
    }
    rejected("Series metadata advertises an inaccessible episode") {
        try PublicEpisodeSource.episodeInfo(html: page(vid: locked, metadataID: locked), seriesID: series, episodeID: locked)
    }
    rejected("Sign-in required") { try PublicEpisodeSource.episodeInfo(html: page(login: true), seriesID: series, episodeID: first) }
    rejected("Preview metadata is for a different episode") {
        try PublicEpisodeSource.episodeInfo(html: page(metadataID: locked), seriesID: series, episodeID: first)
    }

    let media = "https://v3-hgweb.qznovelvod.com/example.mp4"
    func read(_ url: String, expiry: Int = 1010, code: Int = 0) throws -> VideoTrack {
        let bytes = try ProtocolJSON.data(["base_resp": ["StatusCode": code], "main_url": url, "url_expire": expiry])
        return try PublicEpisodeSource.track(response: bytes, info: info, now: Date(timeIntervalSince1970: 1000))
    }
    let track = try read(media)
    precondition(track.url.absoluteString == media && track.expectedDuration == info.duration && !track.encrypted)
    rejected("Stale media URL") { try read(media, expiry: 995) }
    rejected("Nonzero guest status") { try read(media, code: 1) }
    for invalid in ["https://qznovelvod.com.example/video.mp4", "http://v3.qznovelvod.com/video.mp4",
                    "https://name@fqnovelvod.com/video.mp4", "https://127.0.0.1/video.mp4"] {
        rejected("Unexpected media origin") { try read(invalid) }
    }
}

private func checkCommunityCatalog() throws {
    func actor(_ id: String, _ name: String) -> [String: Any] {
        ["user_info": ["user_id": id, "base_info": ["user_name": name, "user_avatar": "http://example.com/actor.jpg"]]]
    }
    let people = [actor("", "无编号"), actor("999", "林夏"), actor("999", "林夏")]
    let selected: [String: Any] = [
        "is_selected": true, "selector_item_id": "ranklist_celebrity",
        "sub_cell_selector": ["outer_row": ["items": [["is_selected": true, "selector_item_id": ActorBoard.starlight.rawValue]]]]
    ]
    let view: [String: Any] = ["cell_selector": ["outer_row": ["items": [selected]]], "cell_data": [["ugc_user_data": people]]]
    let response: [String: Any] = ["code": 0, "data": ["cell_view": view, "has_more": true, "next_offset": 40]]
    let cursor = ActorRankCursor(offset: 20, sessionID: "previous")
    let actors = try CommunityCatalog.actorPage(response, board: .starlight, cursor: cursor)
    precondition(actors.actors.count == 1 && actors.actors[0].rank == 22 && actors.actors[0].avatar?.scheme == "https")
    precondition(actors.next == ActorRankCursor(offset: 40, sessionID: "previous"))
    let wrongBoard = try? CommunityCatalog.actorPage(response, board: .drama, cursor: cursor)
    precondition(wrongBoard == nil)
    let emptyBoard = try CommunityCatalog.actorPage(["code": 0, "data": ["cell_view": [:], "has_more": false, "next_offset": 0]],
                                                    board: .starlight, cursor: nil)
    precondition(emptyBoard.actors.isEmpty && emptyBoard.next == nil)
    let refusal = try? CommunityCatalog.actorPage(["code": 403, "data": [:]], board: .drama, cursor: nil)
    precondition(refusal == nil)

    try checkSeriesReviews()
    print("PASS catalog: actor boards, rank cursors, public series reviews, scores, pagination and service errors")
}

private func checkSeriesReviews() throws {
    let seriesID = "7719494300257504318"
    let request = try CommunityCatalog.reviewRequest(seriesID: seriesID, offset: 20)
    let expected = "https://hongguoduanju.com/api/pc/comments?series_id=\(seriesID)&group_id=\(seriesID)&scope=series&offset=20&count=20"
    precondition(request.url?.absoluteString == expected && request.httpMethod == "GET")
    precondition(request.value(forHTTPHeaderField: "User-Agent") == WebsiteCatalog.userAgent)
    precondition(request.value(forHTTPHeaderField: "Referer") == WebsiteCatalog.base + "/")
    precondition(request.value(forHTTPHeaderField: "Accept") == "application/json")
    precondition(!request.httpShouldHandleCookies && request.value(forHTTPHeaderField: "Cookie") == nil)
    precondition((try? CommunityCatalog.reviewRequest(seriesID: "bad", offset: 0)) == nil)
    precondition((try? CommunityCatalog.reviewRequest(seriesID: seriesID, offset: -1)) == nil)

    let review: [String: Any] = ["id": "7777777777777777777", "content": " 好看 ", "user_name": "林夏",
                                 "rating": 9, "digg_count": "2", "create_time": "1700000000"]
    var other = review
    other["id"] = "7777777777777777778"
    other["group_id"] = "7222222"
    let imageOnly = ["id": "123103", "content": "  "]
    let data: [String: Any] = ["items": [review, review, other, imageOnly], "total_count": "1479",
                               "rating_count": "5061", "comment_cnt": "266", "book_info": ["score": "8.2"],
                               "has_more": true, "next_offset": 20]
    func page(_ payload: [String: Any], offset: Int = 0) throws -> SeriesReviewPage {
        try CommunityCatalog.reviewPage(["isSuccess": true, "data": payload], seriesID: seriesID, offset: offset)
    }
    let first = try page(data)
    precondition(first.reviews.count == 1 && first.total == 1479 && first.nextOffset == 20)
    let item = first.reviews[0]
    precondition(item.id == "7777777777777777777" && item.author == "林夏" && item.text == "好看" && item.likes == 2)
    precondition(item.date?.timeIntervalSince1970 == 1_700_000_000 && item.score == 9)
    let noRating = try page(["items": [["id": "123104", "content": "不错"]], "rating_count": "1234", "has_more": false])
    precondition(noRating.total == nil && noRating.reviews.count == 1 && noRating.reviews[0].score == nil)
    let empty = try page(["total_count": 0, "has_more": false, "items": []])
    precondition(empty.total == 0 && empty.nextOffset == nil && empty.reviews.isEmpty)
    let filtered = try page(["items": [imageOnly, imageOnly], "has_more": true], offset: 20)
    precondition(filtered.reviews.isEmpty && filtered.nextOffset == 22)
    let nullCursor = try page(["items": [review, review], "has_more": true, "next_offset": NSNull()], offset: 20)
    precondition(nullCursor.reviews.count == 1 && nullCursor.nextOffset == 22)
    let stale = try page(data, offset: 20)
    precondition(stale.nextOffset == nil)
    let invalid = try page(["items": [review], "total_count": false, "has_more": true, "next_offset": "oops"])
    precondition(invalid.total == nil && invalid.nextOffset == nil)
    let oversized = try page(["items": [review], "total_count": "-1", "has_more": true, "next_offset": 1_000_001])
    precondition(oversized.total == nil && oversized.nextOffset == nil)
    precondition((try? page(["items": [review], "series_id": "7222222", "has_more": false])) == nil)
    precondition((try? page(["items": [review], "scope": "episode", "has_more": false])) == nil)
    precondition((try? page(["items": "not a list", "total_count": 0, "has_more": false])) == nil)
    precondition((try? page(["comment_cnt": "266", "comment": [review], "has_more": false])) == nil)
    precondition((try? CommunityCatalog.reviewPage(["isSuccess": false, "data": data], seriesID: seriesID, offset: 0)) == nil)

    precondition((try? page(["items": [review]])) == nil)
    precondition((try? page(["items": Array(repeating: review, count: 51), "has_more": true])) == nil)
    for badFlag: Any in [NSNumber(value: 1), NSNumber(value: 0), "true", NSNull()] {
        precondition((try? CommunityCatalog.reviewPage(["isSuccess": badFlag, "data": data], seriesID: seriesID, offset: 0)) == nil)
        precondition((try? page(["items": [review], "has_more": badFlag])) == nil)
    }

    // The public series rating comes from the card or the same series' catalogue, never a user's rating.
    let ranked = Drama(id: seriesID, title: "同名剧", coverURL: "", summary: "", episodeCount: 341, score: 9)
    var unranked = ranked
    unranked.score = nil
    var catalogue = ranked
    catalogue.score = 8.9
    let detail = DramaDetail(drama: catalogue, episodes: [])
    let otherDrama = Drama(id: "7222222", title: ranked.title, coverURL: "", summary: "", episodeCount: 341)
    precondition(SeriesMetricFormat.displayRating(for: ranked, detail: nil, fromRanking: true) == 9)
    precondition(SeriesMetricFormat.displayRating(for: ranked, detail: detail, fromRanking: true) == 9)
    precondition(SeriesMetricFormat.displayRating(for: ranked, detail: detail, fromRanking: false) == 8.9)
    precondition(SeriesMetricFormat.displayRating(for: unranked, detail: detail, fromRanking: true) == 8.9)
    precondition(SeriesMetricFormat.displayRating(for: unranked, detail: nil, fromRanking: false) == nil)
    precondition(SeriesMetricFormat.displayRating(for: otherDrama, detail: detail, fromRanking: false) == nil)
}
