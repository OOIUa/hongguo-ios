import Foundation

@main
struct AccountRulesSelfTest {
    @MainActor static func main() async throws {
        func check(_ value: @autoclosure () -> Bool, _ name: String) throws {
            guard value() else { throw HGError.message("FAIL " + name) }
        }
        func shelf(_ json: String) throws -> [String] { try AccountRules.favoriteList(ProtocolJSON.object(Data(json.utf8))).ids }
        let lightShelf = try shelf(#"{"code":0,"data":{"max_bookshelf_cnt":10000,"video_shelf_info":[{"series_id":7702763145030290457,"collect_time":1762000000},{"series_id":"7702000000000000002","collect_time":1763000000},{"series_id":"bad"},{"series_id":"7702000000000000002","collect_time":1}]}}"#)
        try check(lightShelf == ["7702000000000000002","7702763145030290457"], "light-shelf-newest-first")
        let albumID = "7716889263073135641"
        let mixedShelf = try shelf(#"{"data":{"video_shelf_info":[{"series_id":0,"book_id_str":"7716889263073135641","collect_time":2},{"series_id":"701","collect_time":1}]}}"#)
        try check(mixedShelf == [albumID, "701"], "album-on-mixed-shelf-must-not-be-mistaken-for-removed")
        let nullShelf = try shelf(#"{"code":0,"data":{"video_shelf_info":null}}"#)
        try check(nullShelf.isEmpty, "light-shelf-null-is-empty")
        try check((try? shelf(#"{"code":0,"data":null}"#)) == nil, "light-shelf-null-data-rejected")
        try check((try? shelf(#"{"code":0,"data":{"video_shelf_info":[{"series_id":"bad"}]}}"#)) == nil, "light-shelf-bad-rows-rejected")
        try check(AccountRules.reserveRefusal(code: 101144).contains("风控") && AccountRules.reserveRefusal(code: 4).contains("错误码 4"), "reserve-refusal-text")
        let reservationID = "7702763145030290457"
        let modifiedAt: Int64 = 1_798_000_000_123
        for add in [true, false] {
            let write = try AccountRules.favoriteWrite(id: reservationID, add: add, modifiedAt: modifiedAt)
            let body = try ProtocolJSON.object(write.body)
            let entries = body["update_bookshelf_video_list"] as? [[String: Any]]
            let entry = entries?.first ?? [:]
            try check(write.path == "/reading/bookapi/bookshelf/video/update/v" && write.gzip, "favorite-post-gzip")
            try check(body["is_cancelled"] as? Bool == false && entries?.count == 1 &&
                      entry["book_id"] as? String == reservationID && entry["book_type"] as? Int == 2 &&
                      entry["modify_time"] as? Int64 == modifiedAt &&
                      entry["video_shelf_operate_type"] as? Int == (add ? 0 : 1), "favorite-write-fields")
            if add {
                let context = body["shark_extra"] as? [String: String]
                try check(entry["group_name"] == nil && context?["enter_from"] == "RootView" &&
                          context?["is_active_behavior"] == "true", "favorite-add-context")
            } else {
                try check(entry["group_name"] as? String == "" && body["shark_extra"] == nil, "favorite-remove-no-context")
            }
        }
        let ids = (1...200).map { String($0) } + [reservationID]
        let window = AccountRules.favoriteWindow(ids, checking: reservationID)
        try check(window.count == 200 && window.contains(reservationID), "favorite-check-beyond-200")
        try check(AccountRules.favoriteWindow(ids, checking: nil) == Array(ids.prefix(200)), "favorite-normal-window")
        for add in [true, false] {
            let original = AccountRules.FavoriteShelf(ids: add ? [] : [reservationID])
            let expected = AccountRules.FavoriteShelf(ids: add ? [reservationID] : [])
            var posts = 0, reads = 0
            let result = try await AccountRules.updateFavorite(id: reservationID, add: add) {
                reads += 1
                return reads < 3 ? original : expected
            } submit: { write in
                posts += 1
                try check(write.gzip && write.path == "/reading/bookapi/bookshelf/video/update/v", "verified-favorite-route")
            }
            try check(result.ids == expected.ids && posts == 1 && reads == 3, "stale-read-never-reposts")
            _ = try await AccountRules.updateFavorite(id: reservationID, add: add, read: { expected }, submit: { _ in posts += 1 })
            try check(posts == 1, "consistent-shelf-skips-post")
        }
        enum MockFailure: Error { case refused101144, lostResponse }
        // Synthetic shelf types exercise round-tripping, not a claim about any specific album's type.
        let childID = "7716889256920091672"
        let video: [String: Any] = ["series_id": childID, "content_type": 1003, "album_info": ["album_id_str": albumID]]
        let albumRow: [String: Any] = ["book_id": albumID, "book_type": "7", "video_data": video]
        let plain: [String: Any] = ["series_id": reservationID, "book_type": 2]
        func readShelf(_ rows: [[String: Any]], legacy: Bool = false) throws -> AccountRules.FavoriteShelf {
            try AccountRules.favoriteList(["data": ["video_shelf_info": rows]], legacy: legacy)
        }
        for legacy in [true, false] {
            let rows: [[String: Any]] = (1...200).map { ["series_id": String($0)] } + [albumRow]
            let before = try readShelf(rows, legacy: legacy)
            try check(before.ids.last == albumID && !before.ids.contains(childID), "parent-id-not-preview")
            var posts = 0, reads = 0
            let result = try await AccountRules.updateFavorite(id: albumID, add: false) {
                reads += 1
                return reads == 1 ? before : try readShelf(Array(rows.dropLast()), legacy: legacy)
            } submit: { write in
                posts += 1
                let body = try ProtocolJSON.object(write.body)
                let entries = body["update_bookshelf_video_list"] as? [[String: Any]]
                let entry = entries?.first
                try check(write.gzip && write.path == "/reading/bookapi/bookshelf/video/update/v" &&
                          entries?.count == 1 && entry?["book_id"] as? String == albumID &&
                          entry?["book_type"] as? Int == 7 && entry?["video_shelf_operate_type"] as? Int == 1 &&
                          entry?["group_name"] as? String == "", "remove-album-with-fresh-shelf-type")
            }
            try check(posts == 1 && reads == 2 && result.ids == Array(before.ids.dropLast()), "remove-only-album-past-200")
        }
        let nestedAlbum = try readShelf([["video_data": video]], legacy: true)
        try check(nestedAlbum.ids == [albumID] && nestedAlbum.legacy[albumID] == nil, "legacy-untitled-album-survives")
        let mixed = try readShelf([plain, ["series_id": 0, "book_id_str": albumID]])
        var mixedReads = 0, mixedPosts = 0
        let removed = try await AccountRules.updateFavorite(id: albumID, add: false) {
            mixedReads += 1
            return mixedReads == 1 ? mixed : try readShelf([plain])
        } submit: { write in
            mixedPosts += 1
            let body = try ProtocolJSON.object(write.body)
            let entry = (body["update_bookshelf_video_list"] as? [[String: Any]])?.first
            try check(entry?["book_id"] as? String == albumID && entry?["book_type"] as? Int == 2,
                      "album-without-explicit-type-preserves-video-write")
        }
        try check(removed.ids == [reservationID] && mixedReads == 2 && mixedPosts == 1, "mixed-shelf-removes-only-the-album")
        var child = video
        child["content_type"] = 1001
        let singleUpload = try readShelf([["series_id": childID, "video_data": child]], legacy: true)
        try check(singleUpload.ids == [childID], "individual-upload-never-targets-parent")
        let partial = try AccountRules.favoriteList(["data": ["has_more": true, "video_shelf_info": [plain]] as [String: Any]])
        try check((try? partial.contains(albumID)) == nil && (try? partial.contains(reservationID)) == true &&
                  partial.displayIDs(previous: [albumID, reservationID], checking: nil) == [reservationID, albumID],
                  "partial-shelf-retains-unconfirmed-album")
        for rows in [[albumRow, ["series_id": albumID, "book_type": 2]],
                     [plain, ["series_id": true]], [["book_id": albumID, "book_type": true]],
                     [["book_id": childID, "video_data": video]],
                     [["book_id_str": albumID, "book_id": childID]]] {
            let unsafe = try readShelf(rows)
            for add in [false, true] {
                var posts = 0
                do {
                    _ = try await AccountRules.updateFavorite(id: albumID, add: add, read: { unsafe }) { _ in posts += 1 }
                    throw MockFailure.lostResponse
                } catch is HGError {
                    try check(posts == 0, "ambiguous-or-incomplete-shelf-never-writes")
                }
            }
        }
        print("PASS album cancellation: parent ID, shelf type, child isolation, partial and conflicting responses")
        for failure in [MockFailure.refused101144, .lostResponse] {
            var posts = 0
            do {
                _ = try await AccountRules.updateFavorite(id: reservationID, add: true, read: { .init() }) { _ in
                    posts += 1
                    throw failure
                }
                throw HGError.message("Unexpected favorite success")
            } catch let actual as MockFailure {
                try check(posts == 1 && actual == failure, "refusal-or-network-loss-never-reposts")
            }
        }
        print("PASS favorite preflight, one POST, delayed readback, 101144, network loss and long shelves")
        let calendar = AccountRules.ReservationSource.calendar(tags: ["真人剧", "都市", "甜宠"])
        let cardDrama = Drama(id: reservationID, title: "待播", coverURL: "", summary: "", episodeCount: 0)
        func cancellation(_ source: AccountRules.ReservationSource, itemID: String = reservationID,
                          online: Bool = false, itemType: Int? = nil) throws -> AccountRules.WriteRequest {
            let item = CloudReservation(drama: cardDrama, online: online, publishText: "", itemID: itemID, itemType: itemType)
            guard let target = CloudReservation.cancellationTarget(cardDrama.id, cached: [], fresh: [item]) else {
                throw HGError.message("FAIL reservation-target")
            }
            return try AccountRules.reservationWrite(id: cardDrama.id, source: source, cancelling: target)
        }
        let reserve = try AccountRules.reservationWrite(id: reservationID, source: calendar)
        let cancel = try cancellation(calendar, itemType: 1)
        for (write, operation) in [(reserve, 1), (cancel, 2)] {
            // ProtocolJSON.object deliberately quotes long integers, so inspect the outbound JSON directly.
            let body = try JSONSerialization.jsonObject(with: write.body) as? [String: Any] ?? [:]
            let context = body["shark_param"] as? [String: String]
            try check(write.path == "/reading/bookapi/search/uncover_subscribe/v" && write.gzip, "calendar-reservation-post-gzip")
            try check(Set(body.keys) == ["item_id", "item_type", "op_type", "wish_list_all_del", "shark_param"] &&
                      body["item_id"] as? Int64 == Int64(reservationID) && body["item_type"] as? Int == 1 &&
                      body["op_type"] as? Int == operation && body["wish_list_all_del"] as? Int == 0 &&
                      context?["enter_from"] == "NewDramaCalendarView", "calendar-reservation-numeric-id-and-operation")
        }
        let unconfirmedTags = [[], ["都市", "甜宠"], ["都市", "真人剧"], ["漫剧"], ["AI剧"], ["真人剧", "AI 剧"],
                               ["真人剧", "动画"], ["真人剧", "合集"]]
        for tags in unconfirmedTags {
            try check(AccountRules.ReservationSource.calendar(tags: tags) == .standard, "other-calendar-types")
        }
        let related = try AccountRules.reservationWrite(id: reservationID, source: .standard)
        let relatedBody = try ProtocolJSON.object(related.body)
        try check(related.path == "/reading/bookapi/search/uncover_subscribe/v1/" && related.gzip &&
                  relatedBody["item_type"] as? Int == 3 && relatedBody["subscribe_source"] as? Int == 0, "related-work-unchanged")
        for write in try [cancellation(.standard), cancellation(calendar, online: true), cancellation(calendar, itemType: 14),
                          cancellation(calendar, itemID: "opaque-item"), cancellation(calendar, itemID: "123")] {
            try check(write.path == AccountRules.reservationDeletePath && !write.gzip, "reservation-list-delete-for-other-targets")
        }
        for invalid in ["0", "-1", "opaque-item", "00123", "9223372036854775808"] {
            try check((try? AccountRules.reservationWrite(id: invalid, source: calendar)) == nil, "calendar-reservation-invalid-id")
        }
        let rawReservation = try ProtocolJSON.object(Data(#"{"item_id":7702763145030290457}"#.utf8))
        try check(AccountRules.reservationItemID(in: rawReservation) == reservationID, "reservation-preserves-large-list-id")
        let preciseRow = try ProtocolJSON.object(Data(#"{"item_id":7702763145030290000,"item_id_str":"7702763145030290457"}"#.utf8))
        try check(AccountRules.reservationItemID(in: preciseRow) == reservationID, "reservation-prefers-exact-string-id")
        try check(AccountRules.reservationItemID(in: ["item_id_str": "  item-Aa01  "]) == "item-Aa01", "reservation-string-id-only")
        for invalid in ["", "  ", "null", "0", "invalid id", 123, true, NSNull()] as [Any] {
            try check(AccountRules.reservationItemID(in: ["item_id_str": invalid, "item_id": 701]) == "701",
                      "reservation-invalid-string-id-falls-back")
        }
        try check(AccountRules.reservationItemID(in: ["item_id_str": "0", "item_id": true]) == nil, "reservation-no-valid-id")
        try check(AccountRules.reservationItemID("item-Aa01") == "item-Aa01", "reservation-preserves-opaque-list-id")
        try check(AccountRules.reservationItemID(NSNumber(value: true)) == nil, "reservation-rejects-bool-id")
        try check(AccountRules.reservationDeletePath == "/reading/user/subscribe/delete/v0/", "reservation-delete-endpoint")
        let deletion = try ProtocolJSON.object(AccountRules.reservationDeleteBody(itemID: reservationID, online: true))
        try check(Set(deletion.keys) == ["item_id", "all_select", "not_del_item_id", "is_online", "tab_type"] &&
                  deletion["item_id"] as? [String] == [reservationID] && deletion["not_del_item_id"] as? [String] == [] &&
                  deletion["all_select"] as? Bool == false && deletion["is_online"] as? Bool == true &&
                  deletion["tab_type"] as? Int == 13, "reservation-delete-exact-body")
        try check((try? AccountRules.reservationDeleteBody(itemID: "0", online: false)) == nil, "reservation-delete-rejects-invalid-id")
        try check((try? AccountRules.reservationDeleteRejected(["data": ["del_fail_list": [0]]])) == true,
                  "reservation-delete-per-item-refusal")
        try check((try? AccountRules.reservationDeleteRejected(["data": ["del_fail_list": []]])) == false &&
                  (try? AccountRules.reservationDeleteRejected(["data": ["del_fail_list": NSNull()]])) == false,
                  "reservation-delete-empty-refusal-list")
        try check((try? AccountRules.reservationDeleteRejected(["data": ["del_fail_list": "bad"]])) == nil,
                  "reservation-delete-malformed-refusal-list")
        let onlineDrama = Drama(id: "701", title: "待播测试剧", coverURL: "", summary: "", episodeCount: 12)
        let legacy = CloudReservation(drama: onlineDrama, online: true, publishText: "", publishAt: nil)
        let legacyData = try JSONEncoder().encode(legacy)
        let restored = try JSONDecoder().decode(CloudReservation.self, from: legacyData)
        try check(restored.itemID == nil && restored.matches("701") && restored.canOpen, "reservation-legacy-cache-remains-readable")
        let migrated = CloudReservation(drama: onlineDrama, online: true, publishText: "", publishAt: nil, itemID: reservationID)
        try check(migrated.matches("701") && migrated.matches("reservation:" + reservationID) && !migrated.matches("702"),
                  "reservation-matches-display-and-raw-id-after-online-transition")
        let placeholder = CloudReservation(drama: Drama(id: "reservation:" + reservationID, title: "预约作品", coverURL: "", summary: "", episodeCount: 0),
                                           online: true, publishText: "", publishAt: nil, itemID: reservationID)
        try check(placeholder.matches(reservationID) && !placeholder.canOpen, "reservation-placeholder-cannot-open-as-playable-series")
        let previous = CloudReservation(drama: onlineDrama, online: false, publishText: "", publishAt: nil, itemID: reservationID)
        let next = CloudReservation(drama: Drama(id: "702", title: "线上作品", coverURL: "", summary: "", episodeCount: 1),
                                    online: true, publishText: "", publishAt: nil, itemID: reservationID)
        let target = CloudReservation.cancellationTarget(previous.id, cached: [previous], fresh: [next])
        try check(target?.itemID == reservationID && target?.online == true, "reservation-deletes-from-fresh-online-category")
        let conflicting = CloudReservation(drama: onlineDrama, online: false, publishText: "", publishAt: nil, itemID: "703")
        try check(CloudReservation.cancellationTarget(previous.id, cached: [previous], fresh: [conflicting, next]) == nil,
                  "reservation-rejects-ambiguous-write-target")
        func nextReservationPage(_ raw: [String: Any], count: Int, added: Bool = true) throws -> Int? {
            try AccountRules.nextReservationOffset(raw, offset: 20, rowCount: count, pageSize: 20, addedRows: added)
        }
        let shortContinuation = try nextReservationPage(["has_more": true, "next_offset": 32], count: 12)
        let explicitEnd = try nextReservationPage(["has_more": false], count: 20)
        let legacyContinuation = try nextReservationPage([:], count: 20)
        let legacyEnd = try nextReservationPage([:], count: 8)
        try check(shortContinuation == 32 && explicitEnd == nil && legacyContinuation == 40 && legacyEnd == nil,
                  "reservation-pagination-continues-and-stops-on-confirmed-pages")
        do {
            _ = try nextReservationPage(["has_more": true, "next_offset": 20], count: 20)
            throw HGError.message("FAIL reservation-invalid-cursor-accepted")
        } catch let error as HGError {
            try check(error.localizedDescription.contains("未读取完整"), "reservation-nonadvancing-cursor-is-incomplete")
        }
        try check(AccountRules.favoriteRefusal(code: 101144).contains("风控") && AccountRules.favoriteRefusal(code: 4).contains("错误码 4"), "favorite-refusal-text")
        try check(AccountRules.needsMetadata(Drama(id: "701", title: "剧集 701", coverURL: "", summary: "", episodeCount: 0)), "placeholder-needs-metadata")
        try check(!AccountRules.needsMetadata(Drama(id: "701", title: "真剧名", coverURL: "https://p.example/a.jpg", summary: "", episodeCount: 10)), "complete-drama-no-metadata-needed")
        try check(AccountRules.businessID(true) == nil, "boolean-is-not-identity")
        try check(AccountRules.businessID(NSNumber(value: true)) == nil, "boxed-boolean-is-not-identity")
        try check(AccountRules.businessID(123.5) == nil, "float-is-not-identity")
        try check(AccountRules.businessID(["id":"123"]) == nil, "object-is-not-identity")
        try check(AccountRules.businessID("00000123") == "00000123", "leading-zero-preserved")
        try check(AccountRules.businessID("Aa+_-中123") == "Aa+_-中123", "opaque-case-preserved")
        try check(AccountRules.businessID("123\n") == nil, "control-rejected")
        try check(AccountRules.businessID(" ") == nil, "blank-rejected")
        try check(AccountRules.businessID("null") == nil, "sentinel-rejected")
        try check(!AccountRules.websiteAuthenticated(["message":"success","data":["has_login":false,"user_id":"123"]]), "anonymous-flag-veto")
        try check(!AccountRules.websiteAuthenticated(["message":"success","data":["has_login":"0","user_info":["user_id":"123"]]]), "nested-identity-anonymous-veto")
        try check(AccountRules.websiteAuthenticated(["message":"success","data":["has_login":true]]), "explicit-website-login")
        try check(AccountRules.websiteAuthenticated(["message":"success","data":["user_info":["uid_str":"000123"]]]), "nested-website-identity")
        try check(!AccountRules.websiteAuthenticated(["message":"success","data":["code":0,"device_id":"123"]]), "device-is-not-account")
        try check(!AccountRules.websiteAuthenticated(["message":"error","data":["has_login":true]]), "error-is-not-login")
        try check(AccountRules.domainMatches(cookieDomain:".hongguoduanju.com",targetHost:"hongguoduanju.com"), "domain-cookie")
        try check(!AccountRules.domainMatches(cookieDomain:"login.hongguoduanju.com",targetHost:"hongguoduanju.com"), "subdomain-cookie-stays-subdomain")
        try check(!AccountRules.domainMatches(cookieDomain:"evilhongguoduanju.com",targetHost:"hongguoduanju.com"), "suffix-confusion-rejected")
        try check(!AccountRules.domainMatches(cookieDomain:"hongguoduanju.com.evil.example",targetHost:"hongguoduanju.com"), "lookalike-host-rejected")
        try check(AccountRules.avatarURL(["avatar_url":"https://p3.example/a.jpeg"]) == "https://p3.example/a.jpeg", "avatar-plain")
        try check(AccountRules.avatarURL(["user":["avatar_thumb":["url_list":["", "http://p6.example/t.webp"]]]]) == "https://p6.example/t.webp", "avatar-url-list-upgraded")
        try check(AccountRules.avatarURL(["user_info":["avatar":"//p9.example/x.png"]]) == "https://p9.example/x.png", "avatar-scheme-relative")
        try check(AccountRules.avatarURL(["avatar_url":"javascript:alert(1)", "avatar":"file:///etc/passwd"]) == nil, "avatar-unsafe-scheme")
        try check(AccountRules.avatarURL(["avatar_url":"https://user@p3.example/a.jpeg"]) == nil, "avatar-userinfo-rejected")
        try check(AccountRules.avatarURL(["avatar_url":"https://p3.example/a b.jpeg"]) == nil && AccountRules.avatarURL(["avatar_url":true]) == nil, "avatar-malformed")
        try check(AccountRules.avatarURL(["user_name":"红果用户"]) == nil, "avatar-missing")
        try check(AccountRules.displayName(["user":["screen_name":"  果果  "]]) == "果果", "name-trimmed")
        try check(AccountRules.displayName(["name":"a\u{0}b", "user_info":["nickname":"备用"]]) == "备用", "name-control-skipped")
        try check(AccountRules.displayName(["screen_name":"", "name":123]) == nil, "name-missing")
        let liked = AccountRules.likes(["data":["mixed_data_list":[
            ["video_data":["series_id":"701","title":"甲","cover":"https:\\/\\/p\\/1.jpg","episode_cnt":80,"user_digg_timestamp_ms":2000]],
            ["video_data":["series_id":"702","title":"乙","create_time":3]],
            ["video_data":["series_id":"bad","title":"无效"]], ["other":1]]]])
        try check(liked.map(\.id) == ["702","701"] && liked[1].episodeCount == 80 && liked[1].coverURL == "https://p/1.jpg", "likes-parsed")
        let records = try AccountRules.readHistory(["data":["data_list":[
            ["book_id":"701","vid":"801","vid_index":3,"series_title":"甲","current_play_position":5000,"read_timestamp_ms":1700000000000,"episode_cnt":80],
            ["book_id":"701","vid":"800","vid_index":2,"series_title":"甲","read_timestamp_ms":1600000000000],
            ["series_id":"702","item_id":"802","vid_index":1,"last_watch_time":1700000001],
            ["book_id":"703","vid":"803","is_delete":true], ["book_id":"bad","vid":"804"]]]])
        try check(records.map(\.id) == ["702","701"] && records[1].episodeID == "801" && records[1].episodeIndex == 3 && records[1].position == 5, "read-history-newest-per-work")
        try check(records[0].updatedAt.timeIntervalSince1970 == 1700000001 && records[0].drama.title == "剧集", "read-history-seconds-and-fallback-title")
        try check((try? AccountRules.readHistory([:])) == nil, "read-history-format-rejected")
        let accountStats = AccountRules.stats(["data":["follow_user_num":1,"fans_num":2,"recv_digg_num":3]])
        try check(accountStats.follows == 1 && accountStats.fans == 2 && accountStats.likes == 3, "stats-parsed")
        try check(AccountRules.stats(["data":[:]]).follows == nil, "stats-missing")
        print("PASS account rules, favorite writes, reservation card and list writes, pagination")
    }
}
