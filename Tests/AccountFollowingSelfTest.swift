// SPDX-License-Identifier: GPL-3.0-only
import Foundation

@main
struct AccountFollowingSelfTest {
    typealias Object = [String: Any]

    @MainActor static func main() async throws {
        let id = "7702763145030290457"
        let detail = DramaDetail(drama: Drama(id: id, title: "连载剧", coverURL: "", summary: "", episodeCount: 3),
                                 episodes: [Episode(id: "1234", index: 1, title: "第一集")], serializing: true)
        for candidate in ["1234567", "01234567", "9223372036854775808", "99999999999999999999", "1234567a", "9223372036854775807"] {
            let drama = Drama(id: candidate, title: "", coverURL: "", summary: "", episodeCount: 3)
            let allowed = AccountFollowing.supports(DramaDetail(drama: drama, episodes: detail.episodes))
            precondition(allowed == (candidate == "9223372036854775807"))
        }
        let cloud = AccountFollowing()
        func page(_ rows: [Object], next: String? = nil) -> Object {
            let info: Object = ["has_more": next != nil, "cursor": next ?? ""]
            return ["code": 0, "data": ["mix_data": rows, "comment_list_info": info] as Object]
        }
        let direct: Object = ["video": ["video_id": id]]
        let album: Object = ["album": ["album_id": "12345678901", "album_video_list": [["expand": ["series_id": id]]]] as Object]
        var saved: [String: Bool] = [:]
        func save() { saved = cloud.pending }

        for target in [true, false] {
            var posts = 0, reads = 0
            let confirmed = await cloud.sync(detail, target: target, persist: save) { request in
                var wire = URLRequest(url: URL(string: request.origin + request.path + "?test=1")!)
                wire.httpMethod = request.body == nil ? "GET" : "POST"
                wire.httpBody = request.body
                try request.configure(&wire, cookies: ["store-region": "cn", "store-region-src": "did"])
                let type = request.body == nil ? "application/x-www-form-urlencoded; charset=UTF-8" : "application/json; charset=utf-8"
                precondition(wire.value(forHTTPHeaderField: "Content-Type") == type && wire.value(forHTTPHeaderField: "Content-Encoding") == nil)
                precondition(wire.value(forHTTPHeaderField: "X-TT-Store-Region") == "cn")
                wire.url = URL(string: "https://example.org" + request.path)
                precondition((try? request.configure(&wire, cookies: [:])) == nil)
                if let bytes = request.body {
                    posts += 1
                    precondition(saved[id] == target && cloud.status(id).busy)
                    precondition(request.origin + request.path == "https://api5-normal-lq.fqnovel.com/novel/articleapi/do_action/v1/")
                    let body = try ProtocolJSON.object(bytes)
                    precondition(body["object_id"] as? String == id && body["object_type"] as? Int == 10)
                    precondition(body["action_type"] as? Int == (target ? 34 : 35))
                    let business = body["business_param"] as? Object
                    precondition(business?["has_aigc_content"] as? Bool == false && business?["book_id"] as? Int == 0)
                    return ["code": 0]
                }
                precondition(request.origin + request.path == "https://api5-normal-sinfonlineb.fqnovel.com/novel/articleapi/relation/get_user_action/v1/")
                let cursor = reads.isMultiple(of: 2) ? "0" : "next+/="
                precondition(request.params == ["action_channel": "9", "count": "20", "cursor_str": cursor])
                reads += 1
                if cursor == "0" { return page([album], next: "next+/=") }
                return page((posts == 1) == target ? [direct] : [])
            }
            precondition(confirmed == target && posts == 1 && reads == 4 && saved.isEmpty)
            precondition(cloud.status(id).followed == target && !cloud.status(id).busy)
            let unchanged = await cloud.sync(detail, target: target, persist: save) { request in
                precondition(request.body == nil)
                return page(target ? [direct] : [])
            }
            precondition(unchanged == target)
        }
        print("PASS account follow/unfollow, exact IDs, pagination, album isolation, already-matching state")

        for broken in [page([album], next: "0"), page([], next: "x"), page([direct, direct]), page([[:]]),
                       ["code": 0, "data": ["mix_data": [], "comment_list_info": ["has_more": 0]] as Object],
                       ["code": 0, "data": ["error_code": 1] as Object]] {
            let change = await cloud.sync(detail, target: true, persist: save) { request in
                precondition(request.body == nil)
                return broken
            }
            precondition(change == nil && cloud.status(id).followed == nil && saved.isEmpty)
        }
        let albumDetail = DramaDetail(drama: detail.drama, episodes: [Episode(id: id, index: 1, title: "", isAlbumEpisode: true)])
        let noAction = await cloud.sync(albumDetail, target: true, persist: save) { _ in fatalError("Album submitted as series") }
        precondition(noAction == nil)
        let noDisk = await cloud.sync(detail, target: true, persist: { throw CocoaError(.fileWriteOutOfSpace) }) { request in
            precondition(request.body == nil)
            return page([])
        }
        precondition(noDisk == nil && cloud.pending.isEmpty)

        var posts = 0
        let refused = await cloud.sync(detail, target: true, persist: save) { request in
            if request.body == nil { return page([]) }
            posts += 1
            return ["code": 0, "data": ["error_code": 101144]]
        }
        precondition(refused == nil && saved.isEmpty && posts == 1 && cloud.status(id).message?.contains("101144") == true)
        let stale = await cloud.sync(detail, target: true, persist: save) { request in
            if request.body == nil { return page([]) }
            posts += 1
            return ["code": 0]
        }
        precondition(stale == nil && saved[id] == true && posts == 2)
        cloud.reset(pending: saved)
        let delayed = await cloud.sync(detail, target: nil, persist: save) { request in
            precondition(request.body == nil)
            return page([])
        }
        precondition(delayed == nil && saved[id] == true && cloud.pending == saved)
        let verified = await cloud.sync(detail, target: true, persist: save) { request in
            precondition(request.body == nil)
            return page([direct])
        }
        precondition(verified == true && saved.isEmpty)
        let lost = await cloud.sync(detail, target: false, persist: save) { request in
            if request.body == nil { return page(posts == 2 ? [direct] : []) }
            posts += 1
            throw URLError(.timedOut)
        }
        precondition(lost == false && saved.isEmpty && posts == 3)
        cloud.reset(pending: [id: false])
        cloud.discardPending(id) { throw CocoaError(.fileWriteOutOfSpace) }
        precondition(cloud.pending[id] == false)
        cloud.discardPending(id, persist: save)
        precondition(cloud.pending.isEmpty && saved.isEmpty)
        print("PASS invalid reads, storage failure, server refusal, lost response and durable read-only reconciliation")

        let passive = await cloud.sync(detail, target: nil, persist: save) { request in
            precondition(request.body == nil)
            return page([direct])
        }
        precondition(passive == nil && cloud.status(id).followed == true)
        let switched = await cloud.sync(detail, target: true, persist: save) { request in
            precondition(request.body == nil)
            let second = await cloud.sync(detail, target: true, persist: save) { _ in fatalError("Duplicate request") }
            precondition(second == nil)
            cloud.reset()
            return page([])
        }
        precondition(switched == nil && cloud.status(id).followed == nil && cloud.pending.isEmpty)
        print("PASS passive reads never change local follows, concurrent clicks and account changes")
    }
}
