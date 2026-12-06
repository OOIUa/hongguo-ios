// SPDX-License-Identifier: GPL-3.0-only
import Foundation

func checkEpisodeComments() throws {
    let seriesID = "7000000000000000001"
    let episodeID = "7000000000000000002"
    let otherID = "7000000000000000003"
    let firstCursor = #"{"session_id":"offline","offset":20}"#
    let nextCursor = #"{"session_id":"offline","offset":40}"#

    let initial = try ProtocolJSON.object(EpisodeCommentProtocol.listBody(seriesID: seriesID, episodeID: episodeID, cursor: nil))
    let continuation = try ProtocolJSON.object(EpisodeCommentProtocol.listBody(seriesID: seriesID, episodeID: episodeID, cursor: firstCursor))
    precondition(initial["cursor"] as? String == "" && continuation["cursor"] as? String == firstCursor)
    precondition(initial["group_id"] as? String == episodeID && initial["group_type"] as? Int == 30)
    precondition(initial["comment_type"] as? Int == 4 && initial["comment_source"] as? Int == 4)
    precondition(initial["server_channel"] as? Int == 18 && initial["count"] as? Int == 20)
    precondition((initial["business_param"] as? [String: Any])?["book_id"] as? String == seriesID)

    let send = try ProtocolJSON.object(EpisodeCommentProtocol.sendBody(seriesID: seriesID, episodeID: episodeID, text: "  这一集真好看  "))
    let business = send["business_param"] as? [String: Any]
    precondition(send["group_id"] as? String == episodeID && send["group_type"] as? Int == 30)
    precondition(send["data_type"] as? Int == 4 && send["commit_source"] as? Int == 3)
    precondition(business?["book_id"] as? String == seriesID && business?["offset"] as? Int == 0)
    precondition((send["rich_text"] as? [Any])?.isEmpty == true && (send["image_data"] as? [Any])?.isEmpty == true)
    precondition(send["text"] as? String == "这一集真好看" && send["cursor"] == nil && send["comment_type"] == nil)
    for invalid in [" \n\t ", String(repeating: "字", count: EpisodeCommentProtocol.maximumTextLength + 1)] {
        rejectsEpisodeComment("Invalid comment text reached the write request") {
            try EpisodeCommentProtocol.sendBody(seriesID: seriesID, episodeID: episodeID, text: invalid)
        }
    }

    func comment(id: Any = UInt64.max, book: Any = seriesID, episode: Any = episodeID, status: Int = 1,
                 user: [String: Any] = ["base_info": ["user_name": "测试用户"]]) -> [String: Any] {
        ["comment_id": id, "common": ["group_id": episode, "status": status, "content": ["text": "离线评论"],
            "user_info": user, "create_timestamp": 1_700_000_000],
         "expand": ["book_id": book], "stat": ["digg_count": 3]]
    }
    func reply(_ rows: [[String: Any]], cursor: String = nextCursor, more: Bool = true) throws -> [String: Any] {
        try ProtocolJSON.object(ProtocolJSON.data(["code": 0, "data": [
            "common_list_info": ["total": 42, "has_more": more, "cursor": cursor],
            "data_list": rows.map { ["comment": $0] },
        ]]))
    }

    let page = try EpisodeCommentProtocol.page(reply([comment(), comment(), comment(id: "9000000000000000001", status: 2)]),
                                                seriesID: seriesID, episodeID: episodeID, cursor: firstCursor)
    precondition(page.comments.map(\.id) == [String(UInt64.max)], "Only unique visible rows belong in the episode list")
    precondition(page.comments.first?.text == "离线评论" && page.comments.first?.likes == 3)
    precondition(page.comments.first?.avatarURL == nil, "A comment without an avatar keeps the placeholder")
    precondition(page.nextCursor == nextCursor, "Preserve the exact server cursor")

    for unsetBook: Any in ["0", 0, "", NSNull()] {
        let matchingEpisode = comment(book: unsetBook, episode: UInt64(episodeID)!)
        let result = try EpisodeCommentProtocol.page(reply([matchingEpisode]), seriesID: seriesID, episodeID: episodeID, cursor: firstCursor)
        precondition(result.comments.map(\.id) == [String(UInt64.max)], "An unset book ID does not invalidate a matching episode")
    }

    var foreignFallback = comment(book: "0", episode: NSNull())
    foreignFallback["group_id"] = otherID
    rejectsEpisodeComment("An unset group ID must not hide a conflicting fallback") {
        try EpisodeCommentProtocol.page(reply([foreignFallback]), seriesID: seriesID, episodeID: episodeID, cursor: firstCursor)
    }

    var foreignBookFallback = comment(book: "0", episode: NSNull())
    foreignBookFallback["book_id"] = otherID
    rejectsEpisodeComment("An unset book ID must not hide a conflicting fallback") {
        try EpisodeCommentProtocol.page(reply([foreignBookFallback]), seriesID: seriesID, episodeID: episodeID, cursor: firstCursor)
    }

    let avatarCases: [(fields: [String: Any], expected: String?)] = [
        (["expand_user_avatar": ["url_list": ["javascript:alert(1)", "http://p3.example/expanded.webp"]],
          "user_avatar": "https://p3.example/standard.webp"], "https://p3.example/expanded.webp"),
        (["user_avatar": "//p3.example/standard.webp"], "https://p3.example/standard.webp"),
        (["avatar": ["url_list": ["https://p3.example/avatar.webp"]]], "https://p3.example/avatar.webp"),
        (["avatar_thumb": ["url_list": ["https://p3.example/thumb.webp"]]], "https://p3.example/thumb.webp"),
        (["expand_user_avatar": "file:///tmp/avatar.webp", "user_avatar": "https://user@p3.example/avatar.webp",
          "avatar": ["url_list": ["https://p3.example/bad avatar.webp"]]], nil),
    ]
    for (fields, expected) in avatarCases {
        let author = "测试用户·小果🍎"
        let base = fields.merging(["user_name": author]) { _, name in name }
        let result = try EpisodeCommentProtocol.page(reply([comment(user: ["base_info": base])]),
                                                      seriesID: seriesID, episodeID: episodeID, cursor: firstCursor)
        precondition(result.comments.first?.avatarURL == expected, "Only valid avatar URLs are selected in source order")
        precondition(result.comments.first?.author == author, "Avatar parsing must preserve the displayed author")
    }
    for wrongContext in [comment(book: otherID, episode: NSNull()), comment(episode: otherID)] {
        rejectsEpisodeComment("A different series or episode was accepted into the current thread") {
            try EpisodeCommentProtocol.page(reply([wrongContext]), seriesID: seriesID, episodeID: episodeID, cursor: firstCursor)
        }
    }
    let exactID = "9000000000000000011"
    let aliasID = "9000000000000000012"
    let unscopedID = "9000000000000000013"
    let alias = comment(id: aliasID, book: otherID, episode: UInt64(episodeID)!)
    let unspecified = comment(id: unscopedID, episode: NSNull())
    let otherEpisode = comment(id: "9000000000000000014", episode: otherID)
    let mixed = try EpisodeCommentProtocol.page(reply([unspecified, comment(id: exactID), otherEpisode, alias, alias]),
                                                 seriesID: seriesID, episodeID: episodeID, cursor: firstCursor)
    precondition(mixed.comments.map(\.id) == [exactID, aliasID], "A mixed page keeps unique rows proven to belong to the episode")
    precondition(mixed.nextCursor == nextCursor, "Filtering comments must preserve the server cursor")

    let hidden = comment(id: "9000000000000000015", episode: otherID, status: 2)
    let unrenderable = comment(id: "invalid", episode: otherID)
    let clean = try EpisodeCommentProtocol.page(reply([hidden, unspecified, unrenderable, alias]),
                                                 seriesID: seriesID, episodeID: episodeID, cursor: firstCursor)
    precondition(clean.comments.map(\.id) == [unscopedID, aliasID], "Non-displayable rows must not make a clean page look mixed")

    var conflictingGroup = comment()
    conflictingGroup["group_id"] = otherID
    rejectsEpisodeComment("A matching primary group must not hide an explicit foreign group on a list row") {
        try EpisodeCommentProtocol.page(reply([conflictingGroup]), seriesID: seriesID, episodeID: episodeID, cursor: firstCursor)
    }
    for stalled in [firstCursor, #"{"offset":20,"session_id":"offline"}"#, #"{"session_id":"offline","offset":10}"#] {
        rejectsEpisodeComment("A nonadvancing cursor can cause an infinite request loop") {
            try EpisodeCommentProtocol.page(reply([], cursor: stalled), seriesID: seriesID, episodeID: episodeID, cursor: firstCursor)
        }
    }
    let terminal = try EpisodeCommentProtocol.page(reply([], cursor: firstCursor, more: false),
                                                    seriesID: seriesID, episodeID: episodeID, cursor: firstCursor)
    precondition(terminal.comments.isEmpty && terminal.nextCursor == nil)

    let ownComment = comment(id: "9000000000000000002", user: ["user_name": "测试用户", "user_avatar": "https://p3.example/posted.webp"])
    let posted = try EpisodeCommentProtocol.postedComment(["code": 0, "data": ["comment_info": ownComment]],
                                                         seriesID: seriesID, episodeID: episodeID)
    precondition(posted?.id == "9000000000000000002", "Use the real acknowledgement ID")
    precondition(posted?.avatarURL == "https://p3.example/posted.webp" && posted?.author == "测试用户")
    let acceptedWithoutRow = try EpisodeCommentProtocol.postedComment(["code": 0, "data": [:]], seriesID: seriesID, episodeID: episodeID)
    precondition(acceptedWithoutRow == nil, "A successful acknowledgement can omit its row")
    let mismatchedAcknowledgement = try? EpisodeCommentProtocol.postedComment(
        ["code": 0, "data": ["comment_info": comment(episode: otherID)]], seriesID: seriesID, episodeID: episodeID)
    precondition(mismatchedAcknowledgement == nil, "A server row for another episode must never be inserted")
    let aliasAcknowledgement = try EpisodeCommentProtocol.postedComment(["code": 0, "data": ["comment_info": alias]],
                                                                      seriesID: seriesID, episodeID: episodeID)
    precondition(aliasAcknowledgement == nil, "The send acknowledgement still checks the series")
    let malformedAcknowledgements: [[String: Any]] = [
        ["data": ["comment_info": comment()]],
        ["code": "unknown"],
        ["code": false],
    ]
    for invalid in malformedAcknowledgements {
        do {
            _ = try EpisodeCommentProtocol.postedComment(invalid, seriesID: seriesID, episodeID: episodeID)
            preconditionFailure("A malformed result must leave the write unconfirmed")
        } catch EpisodeCommentError.sendUnconfirmed {}
    }
    do {
        _ = try EpisodeCommentProtocol.postedComment(["code": 103006], seriesID: seriesID, episodeID: episodeID)
        preconditionFailure("The server rejected the account session")
    } catch EpisodeCommentError.loginExpired {}
    do {
        _ = try EpisodeCommentProtocol.postedComment(["code": 0, "BaseResp": ["StatusCode": 1]],
                                                     seriesID: seriesID, episodeID: episodeID)
        preconditionFailure("Gateway rejection must override the business status")
    } catch EpisodeCommentError.rejected(1) {}
    print("PASS episode comments: read and write bodies, episode isolation, cursor progression, avatars and send acknowledgements")
}

private func rejectsEpisodeComment<T>(_ reason: String, _ operation: () throws -> T) {
    do {
        _ = try operation()
        preconditionFailure(reason)
    } catch {}
}
