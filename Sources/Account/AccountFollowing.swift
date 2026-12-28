// SPDX-License-Identifier: GPL-3.0-only
// Direct series membership and wire fields: jackotom/hongguo-drama e5b66cce.
// See Resources/ThirdPartyNotices.txt. A creator album is a different action.
import Combine
import CoreFoundation
import Foundation

@MainActor
final class AccountFollowing: ObservableObject {
    struct Status {
        var followed: Bool?
        var pending: Bool?
        var busy = false
        var message: String?
    }

    enum Request {
        case list(cursor: String)
        case update(body: Data)

        var path: String {
            switch self {
            case .list: return "/novel/articleapi/relation/get_user_action/v1/"
            case .update: return "/novel/articleapi/do_action/v1/"
            }
        }
        var origin: String {
            switch self {
            case .list: return "https://api5-normal-sinfonlineb.fqnovel.com"
            case .update: return "https://api5-normal-lq.fqnovel.com"
            }
        }
        var params: [String: String] {
            guard case .list(let cursor) = self else { return [:] }
            return ["action_channel": "9", "count": "20", "cursor_str": cursor]
        }
        var body: Data? {
            guard case .update(let body) = self else { return nil }
            return body
        }
        func configure(_ request: inout URLRequest, cookies: [String: String]) throws {
            guard let url = request.url, url.scheme == "https", url.host == URL(string: origin)?.host,
                  url.path(percentEncoded: true) == path, url.port == nil, url.user == nil, url.password == nil,
                  url.fragment == nil, request.httpBody == body, request.httpMethod == (body == nil ? "GET" : "POST"),
                  request.value(forHTTPHeaderField: "Content-Encoding") == nil else { throw Failure.invalid }
            if body == nil {
                request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            } else {
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            }
            let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
            request.setValue("\(timestamp)-\(Int.random(in: 100000000...999999999))", forHTTPHeaderField: "X-Reading-Request")
            request.setValue(cookies["passport_csrf_token"], forHTTPHeaderField: "X-TT-Passport-Csrf-Token")
            if let region = cookies["store-region"], region.range(of: "^[a-z]{2}(-[a-z0-9]{1,10})?$", options: .regularExpression) != nil {
                request.setValue(region, forHTTPHeaderField: "X-TT-Store-Region")
                if let source = cookies["store-region-src"], ["uid", "did"].contains(source) {
                    request.setValue(source, forHTTPHeaderField: "X-TT-Store-Region-Src")
                }
            }
        }
    }

    enum Failure: Error { case invalid, refused(Int) }
    typealias Object = [String: Any]
    typealias Send = (Request) async throws -> Object

    private var generation = UUID()
    @Published private var states = [String: Status]()
    var pending: [String: Bool] { states.compactMapValues(\.pending) }

    func status(_ id: String) -> Status { states[id] ?? Status() }
    func reset(pending: [String: Bool] = [:]) {
        generation = UUID()
        states = pending.mapValues { Status(pending: $0) }
    }

    private static func validID(_ id: String) -> Bool {
        (8...24).contains(id.utf8.count) && id.first != "0" && ProtocolJSON.identifier(id) != nil
    }

    static func supports(_ detail: DramaDetail) -> Bool {
        validID(detail.drama.id) && Int64(detail.drama.id) != nil &&
            !detail.episodes.isEmpty && !detail.episodes.contains(where: \.isAlbumEpisode)
    }

    func discardPending(_ id: String, persist: () throws -> Void) {
        guard !status(id).busy, let target = status(id).pending else { return }
        states[id]?.pending = nil
        do {
            try persist()
            states[id]?.message = "已停止核对，账号状态以官方为准"
        } catch {
            states[id]?.pending = target
            states[id]?.message = "待核对记录未清除，请稍后重试"
        }
    }

    private static func validate(_ reply: Object) throws {
        let data = reply["data"] as? Object
        guard reply["code"] != nil else { throw Failure.invalid }
        for raw in [reply["code"], reply["error_code"], data?["error_code"]].compactMap({ $0 }) {
            if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { throw Failure.invalid }
            guard let code = Int(ProtocolJSON.text(raw)) else { throw Failure.invalid }
            if code != 0 { throw Failure.refused(code) }
        }
    }

    /// A complete scan is required to prove absence. An album's children are not direct follows.
    private static func contains(_ id: String, send: Send) async throws -> Bool {
        var cursor = "0", cursors: Set<String> = ["0"], seen = Set<String>(), albums = Set<String>()
        for _ in 0..<10 {
            try Task.checkCancellation()
            let reply = try await send(.list(cursor: cursor))
            try validate(reply)
            guard let data = reply["data"] as? Object, let rows = data["mix_data"] as? [Object], rows.count <= 200,
                  let info = data["comment_list_info"] as? Object,
                  let more = info["has_more"] as? NSNumber, CFGetTypeID(more) == CFBooleanGetTypeID() else {
                throw Failure.invalid
            }
            for row in rows {
                if let album = row["album"] as? Object, row["video"] == nil {
                    guard let key = album["album_id"] as? String, validID(key), albums.insert(key).inserted,
                          album["album_video_list"] is [Object] else { throw Failure.invalid }
                } else {
                    guard row["album"] == nil, let video = row["video"] as? Object,
                          let key = video["video_id"] as? String, validID(key), seen.insert(key).inserted else {
                        throw Failure.invalid
                    }
                }
            }
            if seen.contains(id) { return true }
            guard more.boolValue else { return false }
            guard !rows.isEmpty, let next = info["cursor"] as? String, !next.isEmpty, next.utf8.count <= 2048,
                  next.rangeOfCharacter(from: .controlCharacters) == nil,
                  cursors.insert(next).inserted else { throw Failure.invalid }
            cursor = next
        }
        throw Failure.invalid
    }

    private static func update(_ id: String, add: Bool) throws -> Request {
        let context = ["enter_from": "MainFragmentActivity", "previous_page": "", "page_list": "MainFragmentActivity"]
        let business: Object = ["book_id": 0, "has_aigc_content": false, "modify_count": 0, "shark_param": context]
        return .update(body: try ProtocolJSON.data(["action_type": add ? 34 : 35, "object_type": 10,
                                                    "object_id": id, "business_param": business]))
    }

    /// Return a local list change only after confirming an explicit intent. Opening a
    /// detail never modifies a follow, and a pending intent may only trigger reads.
    func sync(_ detail: DramaDetail, target: Bool?, persist: () throws -> Void, send: Send) async -> Bool? {
        let id = detail.drama.id, ticket = generation
        guard Self.supports(detail), !status(id).busy else { return nil }
        let pending = status(id).pending
        states[id, default: Status()].busy = true
        states[id]?.message = nil
        defer { if ticket == generation { states[id]?.busy = false } }
        do {
            func request(_ request: Request) async throws -> Object {
                try Task.checkCancellation()
                guard generation == ticket else { throw CancellationError() }
                let reply = try await send(request)
                guard generation == ticket else { throw CancellationError() }
                try Task.checkCancellation()
                return reply
            }
            let before = try await Self.contains(id, send: request)
            guard generation == ticket else { return nil }
            states[id]?.followed = before
            if let pending {
                guard pending == before else {
                    states[id]?.message = pending ? "账号仍未确认追更" : "账号仍未确认取消追更"
                    return nil
                }
                states[id]?.pending = nil
                try? persist()
                return before
            }
            guard let target else { return nil }
            if target == before { return target }
            let write = try Self.update(id, add: target)
            // Persist before POST so a lost response or app restart cannot replay the action.
            states[id]?.pending = target
            do { try persist() }
            catch {
                states[id]?.pending = nil
                states[id]?.message = "本机记录保存失败，未提交追更操作"
                return nil
            }
            do {
                let reply = try await request(write)
                try Self.validate(reply)
            } catch Failure.refused(let code) {
                guard ticket == generation else { return nil }
                states[id]?.pending = nil
                try? persist()
                states[id]?.message = "账号追更操作被拒绝（错误码 \(code)）"
                return nil
            } catch {
                // An interrupted POST may have taken effect. Only read back, never replay.
            }
            let after = try await Self.contains(id, send: request)
            guard generation == ticket else { return nil }
            guard after == target else { throw Failure.invalid }
            states[id]?.followed = after
            states[id]?.pending = nil
            try? persist()
            return after
        } catch {
            guard ticket == generation else { return nil }
            if states[id]?.pending != nil {
                states[id]?.message = "账号追更结果待核对"
            } else if !(error is CancellationError) {
                states[id]?.followed = nil
                states[id]?.message = "暂时无法读取账号追更"
            }
            return nil
        }
    }
}
