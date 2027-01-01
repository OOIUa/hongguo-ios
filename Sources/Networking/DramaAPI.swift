// SPDX-License-Identifier: GPL-3.0-only
// Adapted from OOIUa/hongguo-android Client/WebSource/AppSource and their attributed upstreams.
import Foundation
import CoreFoundation
import CoreMedia
import VideoToolbox

final class ProtocolSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

actor DramaAPI {
    static let shared = DramaAPI(playbackIdentityFile: PlaybackIdentityStore.applicationFile)
    static let detailBatchSize = 20
    static let playbackBudget: TimeInterval = 20
    // A lookup and its child requests share a deadline even while this actor serves other episodes.
    @TaskLocal static var playbackDeadline: TimeInterval?
    private let session: URLSession
    private let delegate = ProtocolSessionDelegate()
    private let signer: ProtocolSigner
    private let upstreamVideoTab: UpstreamVideoTab
    private let deviceID: String
    private var nextRequestAt = Date.distantPast
    private var detailCache: [String: DramaDetail] = [:]
    private var detailExpiry: [String: Date] = [:]
    private var detailOrder: [String] = []
    private var seenByDiscovery: [String: [String]] = [:]
    private var searchCursors: [String: SearchCursor] = [:]
    private(set) var lastPlaybackTrace = ""
    private var registrationCooldown = PlaybackRegistration.Cooldown()
    private let playbackIdentityStore: PlaybackIdentityStore?
    private var loadedPlaybackIdentity = false
    private var successfulPlaybackIdentity: RegisteredIdentity?
    private var playbackIdentityGeneration = UUID()
    private var relatedCache: [String: [RelatedWork]] = [:]
    private var releaseCache: [String: String] = [:]
    private let suggestionWebID = UUID().uuidString.lowercased()
    private var filterCache: [String: [FilterGroup]] = [:]
    private var comicRankPager: ComicRankPager?
    private let hevcHardwareSupported: Bool?
    static let defaultHardwareHEVCSupport: @Sendable () -> Bool = { VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) }

    private struct SearchCursor { var upstreamOffset = 0; var passback = ""; var searchID = ""; var results = [Drama](); var hasMore = true; var fetchedAt = Date() }

    init(resourceDirectory: URL? = nil, configuration: URLSessionConfiguration = .ephemeral, playbackIdentityFile: URL? = nil, hevcHardwareSupported: Bool? = nil) {
        self.hevcHardwareSupported = hevcHardwareSupported
        let config = configuration.copy() as! URLSessionConfiguration
        config.httpCookieStorage = nil; config.urlCache = nil; config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false; config.timeoutIntervalForRequest = 18; config.timeoutIntervalForResource = 25
        config.httpMaximumConnectionsPerHost = 3
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        signer = resourceDirectory.map { ProtocolSigner(resourceDirectory: $0) } ?? .shared
        upstreamVideoTab = UpstreamVideoTab(resourceDirectory: resourceDirectory)
        playbackIdentityStore = playbackIdentityFile.map(PlaybackIdentityStore.init(file:))
        let bytes = HGCrypto.random(7)
        let value = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        deviceID = String(1_000_000_000_000_000 + value % 9_000_000_000_000_000)
    }

    func home(feed: String, offset: Int, recentIDs: [String] = []) async throws -> DramaPage {
        switch feed {
        case HomeChannel.comic.rawValue:
            return try await rank(offset: offset, recentIDs: recentIDs)
        case HomeChannel.liveAction.rawValue, "recommend", "hot":
            return try await browse(genre: "short_play", filters: ["sort":"hot_score"], offset: offset, homeFilters: recentIDs)
        default:
            throw HGError.message("无法读取此首页频道")
        }
    }

    func browse(genre: String, filters: [String: String], offset: Int, onlyToday: Bool = false, homeFilters: [String]? = nil) async throws -> DramaPage {
        try Task.checkCancellation()
        let genre = ["short_play", "comic_series", "ai_series"].contains(genre) ? genre : "short_play"
        let filterToday = onlyToday && genre == "short_play"
        let start = max(0, offset)
        let key = (homeFilters == nil ? "" : "home|") + genre + "|" + (filterToday ? "today=1|" : "") + filters.keys.sorted().map { "\($0)=\(filters[$0] ?? "")" }.joined(separator: "&")
        if start == 0 {
            if seenByDiscovery[key] == nil, seenByDiscovery.count >= 32, let oldest = seenByDiscovery.keys.first { seenByDiscovery.removeValue(forKey: oldest) }
            seenByDiscovery[key] = []
        }
        var seen = seenByDiscovery[key] ?? []
        var cursor = start, dramas = [Drama](), more = false
        let selected = selection(genre: genre, filters: filters)
        // A bounded continuation fills sparse pages without turning a single gesture into an unbounded crawl.
        for _ in 0..<(filterToday ? 4 : 3) {
            let body: [String: Any] = ["filter_ids":((homeFilters ?? []) + seen).suffix(180).joined(separator: ","), "req_scene":genre == "short_play" ? "default" : genre,
                "offset":cursor, "need_selector_panel":false, "limit":18 - dramas.count, "select_items":selected,
                "session_id":"", "req_type":"only_content", "client_req_type":3]
            let response = try await api(path: "/reading/distribution/category/landpage/v", body: body)
            let data = ProtocolJSON.dictionary(response["data"]), raw = ProtocolJSON.array(data["video_data"])
            guard !raw.isEmpty else { more = false; break }
            var known = Set(seen)
            var todayCount = 0
            for item in raw {
                let row = ProtocolJSON.dictionary(item)
                let isToday = Self.hasTodayTag(row)
                if isToday { todayCount += 1 }
                guard let drama = parseDrama(row), known.insert(drama.id).inserted else { continue }
                seen.append(drama.id)
                if filterToday && !isToday { continue }
                dramas.append(drama)
            }
            let declared = ProtocolJSON.integer(data["next_offset"])
            let next = declared > cursor ? declared : cursor + raw.count
            more = ProtocolJSON.bool(data["has_more"], default: true) && next > cursor && (!filterToday || todayCount > 0)
            cursor = next
            if !more || dramas.count >= 18 { break }
        }
        seenByDiscovery[key] = Array(seen.suffix(180))
        return DramaPage(dramas: dramas, hasMore: more && !dramas.isEmpty, nextOffset: cursor)
    }

    static func hasTodayTag(_ item: [String: Any]) -> Bool {
        for entry in ProtocolJSON.array(item["sub_title_list"]) {
            let row = ProtocolJSON.dictionary(entry)
            if ProtocolJSON.text(row["content"]).trimmingCharacters(in: .whitespacesAndNewlines) == "今日上新" {
                return true
            }
        }
        return false
    }

    func filters(genre: String) async throws -> [FilterGroup] {
        let genre = ["short_play", "comic_series", "ai_series"].contains(genre) ? genre : "short_play"
        if let cached = filterCache[genre] { return cached }
        let body: [String: Any] = ["filter_ids":"", "req_scene":genre == "short_play" ? "default" : genre, "offset":0, "limit":1,
            "need_selector_panel":true, "req_type":"default", "client_req_type":3, "select_items":selection(genre: genre, filters: [:]), "session_id":""]
        let response = try await api(path: "/reading/distribution/category/landpage/v", body: body)
        let rows = ProtocolJSON.array(ProtocolJSON.dictionary(response["data"])["selector_rows"])
        let groups: [FilterGroup] = rows.compactMap { value in
            let row = ProtocolJSON.dictionary(value), id = ProtocolJSON.text(row["type"])
            guard !id.isEmpty, id != "genre" else { return nil }
            let options: [FilterOption] = ProtocolJSON.array(row["items"]).compactMap { value in
                let item = ProtocolJSON.dictionary(value), id = ProtocolJSON.text(item["selector_item_id"]), name = ProtocolJSON.text(item["show_name"])
                return name.isEmpty ? nil : FilterOption(id: id, name: name)
            }
            return options.isEmpty ? nil : FilterGroup(id: id, name: ProtocolJSON.text(row["row_name"]), options: options)
        }
        if !groups.isEmpty { filterCache[genre] = groups }
        return groups
    }

    /// The expected release of an upcoming work. The related plan only says 预告 and how many reserved; searching the full
    /// title answers a reservation card (`subscribe_items`) with the official `sub_info` (such as 预计11月21日上线) and a
    /// `schedule_publish_time` in seconds (observed 2026-11-10, Android issue #3). Only a card with the same id counts.
    func upcomingRelease(id: String, title: String) async throws -> String {
        let query = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard ProtocolJSON.identifier(id) != nil, !query.isEmpty else { return "" }
        if let cached = releaseCache[id] { return cached }
        let response = try await api(path: "/reading/bookapi/search/tab/v", extra: [["query",query],["tab_name","feed"],["search_source","1"],
            ["offset","0"],["count","10"],["use_correct","true"]])
        guard let release = Self.upcomingRelease(response, id: id) else { return "" }
        let label = releaseLabel(release.text, publishAtMs: release.publishAtMs)
        if !label.isEmpty { releaseCache[id] = label }
        return label
    }

    /// Always refresh the public schedule. A passed estimate alone never means a work is playable.
    func checkDeviceReservation(_ saved: DeviceReservation) async -> DeviceReservation {
        var next = saved
        guard !saved.online, ProtocolJSON.identifier(saved.id) != nil else { return saved }
        next.checkedAt = Date()
        next.checkFailed = false
        do {
            let query = String(saved.drama.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            let search = try await api(path: "/reading/bookapi/search/tab/v", extra: [["query",query],["tab_name","feed"],
                ["search_source","1"],["offset","0"],["count","10"],["use_correct","true"]])
            try Task.checkCancellation()
            guard next.applySchedule(search), ProtocolJSON.identifier(next.drama.id) != nil else { return next }
            let data = try await catalogue(ids: [next.drama.id])
            next.applyCatalogue(data)
        } catch { next.checkFailed = true }
        return next
    }

    /// The reservation card with id `id` in a search response: its official text and its time in milliseconds (0 if absent).
    static func upcomingRelease(_ response: [String: Any], id: String) -> (text: String, publishAtMs: Int64)? {
        for tab in ProtocolJSON.array(response["search_tabs"]) {
            for cell in ProtocolJSON.array(ProtocolJSON.dictionary(tab)["data"]) {
                for value in ProtocolJSON.array(ProtocolJSON.dictionary(cell)["subscribe_items"]) {
                    let row = ProtocolJSON.dictionary(value)
                    let itemID = ProtocolJSON.text(row["item_id_str"]).isEmpty ? ProtocolJSON.text(row["item_id"]) : ProtocolJSON.text(row["item_id_str"])
                    guard itemID.trimmingCharacters(in: .whitespaces) == id else { continue }
                    let text = String(ProtocolJSON.text(row["sub_info"]).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
                    let stamp = publishMilliseconds(row["schedule_publish_time"])
                    return text.isEmpty && stamp == 0 ? nil : (text, stamp)
                }
            }
        }
        return nil
    }

    /// A platform publish time given in seconds or milliseconds, as milliseconds; 0 when absent.
    static func publishMilliseconds(_ value: Any?) -> Int64 {
        let raw = max(0, Int64(ProtocolJSON.text(value)) ?? Int64(ProtocolJSON.integer(value)))
        return raw > 0 && raw <= 9_999_999_999 ? raw * 1000 : raw
    }

    func search(query: String, offset: Int) async throws -> DramaPage {
        let keyword = String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)), start = max(0, offset)
        guard !keyword.isEmpty else { return DramaPage(dramas: [], hasMore: false, nextOffset: start) }
        searchCursors = searchCursors.filter { Date().timeIntervalSince($0.value.fetchedAt) <= 600 }
        if searchCursors[keyword] == nil, searchCursors.count >= 16, let oldest = searchCursors.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key { searchCursors.removeValue(forKey: oldest) }
        var cursor = searchCursors[keyword] ?? SearchCursor()
        if Date().timeIntervalSince(cursor.fetchedAt) > 600 { cursor = SearchCursor() }
        var known = Set(cursor.results.map(\.id))
        for _ in 0..<8 {
            if cursor.results.count >= start + 20 || !cursor.hasMore { break }
            var extra = [["query",keyword],["tab_name","feed"],["search_source","1"],["offset",String(cursor.upstreamOffset)],["count","10"],["use_correct","true"]]
            if !cursor.passback.isEmpty { extra.append(["passback",cursor.passback]) }
            if !cursor.searchID.isEmpty { extra.append(["search_id",cursor.searchID]) }
            let response: [String: Any]
            do {
                response = try await api(path: "/reading/bookapi/search/tab/v", extra: extra)
            } catch {
                try Task.checkCancellation()
                guard cursor.results.count > start else { throw error }
                break // Keep this page's results and retry the failed upstream page on the next request.
            }
            let tab = ProtocolJSON.dictionary(ProtocolJSON.array(response["search_tabs"]).first)
            let raw = ProtocolJSON.array(tab["data"])
            for value in raw { if let drama = parseSearch(ProtocolJSON.dictionary(value)), known.insert(drama.id).inserted { cursor.results.append(drama) } }
            let next = ProtocolJSON.integer(tab["next_offset"])
            let advance = next > cursor.upstreamOffset ? next : cursor.upstreamOffset + raw.count
            cursor.hasMore = ProtocolJSON.bool(tab["has_more"]) && !raw.isEmpty && advance > cursor.upstreamOffset
            cursor.upstreamOffset = advance
            let passback = ProtocolJSON.text(tab["passback"]), searchID = ProtocolJSON.text(tab["search_id"])
            if !passback.isEmpty { cursor.passback = passback }; if !searchID.isEmpty { cursor.searchID = searchID }
        }
        searchCursors[keyword] = cursor
        let page = Array(cursor.results.dropFirst(start).prefix(20))
        return DramaPage(dramas: page, hasMore: !page.isEmpty && (start + page.count < cursor.results.count || cursor.hasMore), nextOffset: start + page.count)
    }

    func detail(drama: Drama, minimumEpisodeIndex: Int = 0, retryEmpty: Bool = true,
                forceRefresh: Bool = false) async throws -> DramaDetail {
        guard ProtocolJSON.identifier(drama.id) != nil else { throw HGError.message("剧集编号无效") }
        // A manual refresh must bypass both lookups, including the one after await.
        func reuse() -> DramaDetail? {
            guard !forceRefresh, let cached = cachedDetail(drama.id),
                  cached.latestEpisodeIndex >= minimumEpisodeIndex else { return nil }
            #if os(tvOS)
            guard cached.drama.episodeCount >= drama.episodeCount else { return nil }
            TVDiagnostics.log("catalogue", "cache=hit episodes=\(cached.episodes.count)")
            #endif
            return cached
        }
        if let cached = reuse() { return cached }
        // TVShowRecovery shares one budget for transport errors and empty catalogues.
        // Other callers keep the previous retry policy for decoded empty lists.
        for attempt in 0..<(retryEmpty ? 3 : 1) {
            if attempt > 0 { try await Task.sleep(nanoseconds: 400_000_000) }
            let data = try await catalogue(ids: [drama.id])
            // A concurrent follow refresh may have populated the cache while we were waiting.
            if let cached = reuse() { return cached }
            let video = Self.catalogueVideo(drama.id, in: data)
            #if os(tvOS)
            guard !Self.albumUnavailable(video) else { throw HGError.message("本剧当前不可用。") }
            #endif
            guard let result = try await resolveDetail(drama, video: video), result.latestEpisodeIndex >= minimumEpisodeIndex else {
                if ProtocolJSON.text(video["content_type"]) == "1003" { throw HGError.message("暂未取得完整的合集分集列表") }
                continue
            }
            if let newer = cachedDetail(drama.id) {
                if newer.latestEpisodeIndex > result.latestEpisodeIndex { return newer }
                #if os(tvOS)
                if !TVShowRecovery.covers(result, previous: newer) {
                    TVDiagnostics.log("catalogue", "retained=\(newer.episodes.count) received=\(result.episodes.count)")
                    return newer
                }
                #endif
            }
            cacheDetail(result)
            return result
        }
        #if os(tvOS)
        throw TVNetworkIssue.emptyListing
        #else
        throw HGError.message("暂未取得分集列表")
        #endif
    }

    /// Pass only followDrama snapshots here. Their counts represent known playable episodes,
    /// unlike catalogue cards which can include episodes that have not aired yet.
    func refreshedDetails(_ dramas: [Drama]) async throws -> [String: DramaDetail] {
        try Task.checkCancellation()
        var seen = Set<String>()
        let valid = dramas.filter { ProtocolJSON.identifier($0.id) != nil && seen.insert($0.id).inserted }
        guard !valid.isEmpty else { return [:] }
        guard valid.count <= Self.detailBatchSize else { throw HGError.message("剧集数量超出单次查询上限") }
        let data = try await catalogue(ids: valid.map(\.id))
        var updated = [String: DramaDetail]()
        for drama in valid {
            try Task.checkCancellation()
            let video = Self.catalogueVideo(drama.id, in: data)
            guard let result = try await resolveDetail(drama, video: video), result.latestEpisodeIndex >= drama.episodeCount else { continue }
            if let old = cachedDetail(drama.id),
               old.episodes.count > result.episodes.count || old.latestEpisodeIndex > result.latestEpisodeIndex { continue }
            cacheDetail(result)
            updated[drama.id] = result
        }
        return updated
    }

    /// Home cards settle together. Reuse the catalogue already loaded for preview or detail,
    /// then fetch missing ratings in batches. A zero in this local cache means no published rating.
    func homeRatings(for cards: [Drama]) async throws -> [String: Double] {
        var result = [String: Double](), missing = [String](), seen = Set<String>()
        for card in cards where ProtocolJSON.identifier(card.id) != nil && seen.insert(card.id).inserted {
            if let cached = cachedDetail(card.id) { result[card.id] = cached.drama.score ?? 0 }
            else { missing.append(card.id) }
        }
        for start in stride(from: 0, to: missing.count, by: Self.detailBatchSize) {
            try Task.checkCancellation()
            let batch = Array(missing.dropFirst(start).prefix(Self.detailBatchSize))
            let data = try await catalogue(ids: batch)
            for id in batch {
                let video = Self.catalogueVideo(id, in: data)
                guard !video.isEmpty, Self.matchesSeries(video, id: id) else { continue }
                result[id] = Self.reviewRating(video) ?? 0
            }
        }
        return result
    }

    private func catalogue(ids: [String]) async throws -> [String: Any] {
        let biz: [String: Any] = ["detail_page_version":0, "disable_digg_stat":false,
            "image_shrink_datas_str":"W3siaW1hZ2VfdHlwZSI6MywiaW1hZ2Vfd2lkdGgiOjkwMCwic2hyaW5rX3R5cGUiOjN9LHsiaW1hZ2VfdHlwZSI6NCwiaW1hZ2Vfd2lkdGgiOjU0LCJzaHJpbmtfdHlwZSI6NH1d",
            "need_all_video_definition":false, "need_mp4_align":false, "screen_width_px":"900", "source":7, "use_os_player":false, "use_server_dns":false]
        let response = try await api(path: "/novel/player/multi_video_detail/v1",
            body: ["biz_param":biz, "dr_scene":"preload", "series_id":ids.joined(separator: ",")])
        return ProtocolJSON.dictionary(response["data"])
    }

    private static func catalogueVideo(_ id: String, in data: [String: Any]) -> [String: Any] {
        ProtocolJSON.dictionary(ProtocolJSON.dictionary(data[id])["video_data"])
    }

    // History and follows may carry only an ID. The catalogue identifies a creator album even
    // when its ordinary video_list is empty or contains a preview.
    private func resolveDetail(_ drama: Drama, video: [String: Any]) async throws -> DramaDetail? {
        guard ProtocolJSON.text(video["content_type"]) == "1003" else { return parseDetail(drama, video: video) }
        guard Self.matchesSeries(video, id: drama.id) else { return nil }
        let response = try await api(path: "/novel/player/album_detail/v1/",
            body: ["album_id": drama.id, "series_ids": [Int64](), "need_video_detail_info": true, "biz_param": ["video_platform": 3]])
        return parseCreatorAlbum(drama, data: ProtocolJSON.dictionary(response["data"]))
    }

    private func parseDetail(_ drama: Drama, video: [String: Any]) -> DramaDetail? {
        if let series = ProtocolJSON.identifier(video["series_id"]), series != drama.id { return nil }
        let intro = ProtocolJSON.text(video["series_intro"])
        var episodes = [Episode]()
        for value in ProtocolJSON.array(video["video_list"]) {
            let row = ProtocolJSON.dictionary(value)
            if let vid = row["vid"] as? NSNumber, CFGetTypeID(vid) == CFBooleanGetTypeID() { continue }
            guard let id = ProtocolJSON.identifier(row["vid"]) else { continue }
            let number = ProtocolJSON.integer(row["vid_index"])
            let index = number > 0 ? number : episodes.count + 1
            let rawTitle = ProtocolJSON.text(row["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty || (!intro.isEmpty && intro.contains(rawTitle)) ? "第\(index)集" : String(rawTitle.prefix(30))
            let comments = max(0, ProtocolJSON.int64(row["comment_count"]))
            episodes.append(Episode(id: id, index: index, title: title, commentCount: comments))
        }
        guard !episodes.isEmpty else { return nil }
        episodes.sort { $0.index < $1.index }
        var announced = max(episodes.count, ProtocolJSON.integer(video["episode_cnt"]))
        #if os(tvOS)
        announced = max(announced, drama.episodeCount, episodes.last?.index ?? 0)
        #endif
        let updated = Drama(
            id: drama.id,
            title: firstText(video["series_title"], drama.title),
            coverURL: cleanURL(firstText(video["series_cover"], drama.coverURL)),
            summary: intro.isEmpty ? drama.summary : intro,
            episodeCount: announced,
            firstEpisodeVID: episodes.first?.id ?? drama.firstEpisodeVID,
            commentCount: max(episodes.first?.commentCount ?? 0, drama.commentCount),
            score: Self.reviewRating(video) ?? drama.score,
            studio: firstText(video["copyright"], drama.studio)
        )
        let serializing = Self.serializing(video["series_status"])
        let update = ProtocolJSON.dictionary(video["update_info"])
        let frequency = stripHTML(update["show_update_frequency"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return DramaDetail(
            drama: updated,
            episodes: episodes,
            cast: castMembers(video),
            tags: Self.categoryTags(video),
            hotScore: max(0, ProtocolJSON.int64(video["hot_score"])),
            heatText: Self.heatText(from: video),
            favorites: max(0, ProtocolJSON.int64(video["followed_cnt"])),
            serializing: serializing,
            updateFrequency: serializing == true ? String(frequency.prefix(64)) : ""
        )
    }

    /// A running series can also have status=1. Only series_status describes publication.
    private static func serializing(_ raw: Any?) -> Bool? {
        if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        switch ProtocolJSON.text(raw).trimmingCharacters(in: .whitespacesAndNewlines) {
        case "0": return true
        case "1": return false
        default: return nil
        }
    }

    func rank(board: RankBoard, page: Int) async throws -> RankPage {
        guard (1...100).contains(page) else { throw HGError.message("榜单页码无效") }
        let data = try await fetch(url: WebsiteCatalog.rankURL(board, page: page), headers: ["User-Agent":WebsiteCatalog.userAgent, "Accept":"text/html,*/*"])
        return try WebsiteCatalog.parseRank(String(decoding: data, as: UTF8.self), board: board, page: page)
    }

    func upcomingRank(page: Int) async throws -> UpcomingRankPage {
        guard (1...100).contains(page) else { throw HGError.message("榜单页码无效") }
        let data = try await fetch(url: WebsiteCatalog.upcomingRankURL(page: page), headers: ["User-Agent":WebsiteCatalog.userAgent, "Accept":"text/html,*/*"])
        return try WebsiteCatalog.parseUpcomingRank(String(decoding: data, as: UTF8.self), page: page)
    }

    func suggestions(query: String) async throws -> [String] {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 80, let url = WebsiteCatalog.suggestionURL(query: clean, webID: suggestionWebID) else { return [] }
        return WebsiteCatalog.parseSuggestions(try await request(url: url, body: nil, headers: ["User-Agent":WebsiteCatalog.userAgent, "Accept":"application/json"]))
    }

    func related(id: String) async throws -> [RelatedWork] {
        guard ProtocolJSON.identifier(id) != nil else { throw HGError.message("作品编号无效") }
        if let cached = relatedCache[id] { return cached }
        var failure: Error = HGError.message("相关作品暂不可用")
        for host in RelatedWorks.hosts {
            try Task.checkCancellation()
            do {
                let device = RelatedWorks.device()
                let signed = try await signer.signedRequest(baseURL: "https://" + host + RelatedWorks.path, query: RelatedWorks.query(id: id, device: device), body: nil, device: device)
                var headers = signed.headers
                headers["User-Agent"] = "com.phoenix.read/72232 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3)"
                headers["Accept"] = "application/json; charset=utf-8,application/x-protobuf"
                headers["x-tt-request-tag"] = "t=0;n=0"; headers["sdk-version"] = "2"; headers["passport-sdk-version"] = "50561"; headers["x-xs-from-web"] = "0"
                let works = try RelatedWorks.parse(try await request(url: signed.url, body: nil, headers: headers), currentID: id)
                if relatedCache.count >= 8, let oldest = relatedCache.keys.first { relatedCache.removeValue(forKey: oldest) }
                relatedCache[id] = works
                return works
            } catch is CancellationError { throw CancellationError() }
            catch { failure = error }
        }
        throw failure
    }

    func track(episodeID: String, seriesID: String? = nil, quality: String = "", isAlbumEpisode: Bool = false) async throws -> VideoTrack {
        guard ProtocolJSON.identifier(episodeID) != nil else { throw HGError.message("分集编号无效") }
        let requestedQuality = PlaybackQuality.normalize(quality)
        if isAlbumEpisode {
            // Creator uploads use the child ID with type 1001. A drama-only lookup or public
            // share page may return a different item or just a preview of the collection.
            guard let seriesID, ProtocolJSON.identifier(seriesID) != nil, seriesID != episodeID else {
                throw HGError.message("合集分集编号无效")
            }
            return try await Self.withPlaybackBudget(Self.playbackBudget) {
                try await self.playbackTrack(routes: [],
                    identity: { try await self.freshPlaybackIdentity() },
                    preload: { try await self.readMobilePlayback(episodeID: episodeID, identity: $0, route: .preload, isAlbumEpisode: true) },
                    mobile: { try await self.readMobilePlayback(episodeID: episodeID, identity: $0, route: .player, isAlbumEpisode: true) },
                    single: { try await self.readSingleV5(episodeID: episodeID, identity: $0, isAlbumEpisode: true) },
                    read: { _, _ in .invalid },
                    use: { try await self.modelTrack($0, quality: requestedQuality) })
            }
        }
        // device_level=3 makes the server ship some episodes' 360P–720P as undecodable bytevc2, leaving only
        // 1080P; level 1 serves normal episodes the same ladder (synchronized from hongguoTV 0.1.12).
        let biz: [String: Any] = ["detail_page_version":0,"device_level":1,"disable_digg_stat":false,"need_all_video_definition":true,
            "need_mp4_align":false,"use_os_player":false,"use_server_dns":false,"video_platform":1024]
        let body = try ProtocolJSON.data(["biz_param":biz,"mixed_video_id_map":["1004":[episodeID]]])
        let publicEpisode: (@Sendable () async throws -> VideoTrack)? = seriesID.map { seriesID in
            { @Sendable [session] in try await PublicEpisodeSource.track(seriesID: seriesID, episodeID: episodeID, session: session) }
        }
        return try await Self.withPlaybackBudget(Self.playbackBudget) {
            try await self.playbackTrack(
                identity: { try await self.freshPlaybackIdentity() },
                singleTab: { identity in try await self.readSingleTabV5(episodeID: episodeID, identity: identity) },
                singleV5: { identity in try await self.readSingleV5(episodeID: episodeID, identity: identity) },
                preload: { identity in try await self.readMobilePlayback(episodeID: episodeID, identity: identity, route: .preload) },
                tabV5: { identity in try await self.readBatchTabV5(episodeID: episodeID, identity: identity) },
                mobile: { identity in try await self.readMobilePlayback(episodeID: episodeID, identity: identity, route: .player) },
                legacyMulti: { identity in try await self.readMobilePlayback(episodeID: episodeID, identity: identity, route: .legacy) },
                single: { identity in try await self.readSinglePlayback(episodeID: episodeID, identity: identity) },
                publicEpisode: publicEpisode,
                read: { route, identity in
                    try await self.readPlaybackRoute(route, episodeID: episodeID, body: body, identity: identity)
                },
                use: { model in
                    guard !model.isEmpty else { throw HGError.message("服务暂未返回当前分集片源") }
                    return try await self.modelTrack(model, quality: requestedQuality)
                })
        }
    }

    static func withPlaybackBudget<T: Sendable>(_ seconds: TimeInterval, timeoutError: Error = URLError(.timedOut),
            operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let now = ProcessInfo.processInfo.systemUptime
        let deadline = min(now + seconds, playbackDeadline ?? .infinity)
        guard deadline > now else { throw timeoutError }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await $playbackDeadline.withValue(deadline) { try await operation() }
            }
            // URLRequest.timeoutInterval measures inactivity. A slow response can keep delivering bytes.
            group.addTask {
                let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                try await Task.sleep(for: .seconds(remaining))
                throw timeoutError
            }
            defer { group.cancelAll() }
            let result = try await group.next()!
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw timeoutError }
            return result
        }
    }

    /// Picks a track from a playback model. Inline rows with neither a key nor a declared encryption state may use the
    /// model's fallback_api, whose answer must separately match id, full duration, quality and encryption
    /// (synchronized from hongguo-drama 5.5).
    func modelTrack(_ model: [String: Any], quality: String = "", readFallback: (@Sendable (String) async throws -> [String: Any])? = nil) async throws -> VideoTrack {
        let read: @Sendable (String) async throws -> [String: Any] = readFallback ?? { [self] in try await request(url: try await checkedFallback($0), body: nil, headers: ["User-Agent":PlaybackRegistration.userAgent]) }
        let address = fallbackURL(model["fallback_api"])
        let inlineRows = (model["video_list"] as? [Any])?.count ?? (model["video_list"] as? [String: Any])?.count ?? 0
        guard inlineRows > 0 else {
            return try await fallbackTrack(try fallbackInfo(try await read(address)), address: address, quality: quality, read: read)
        }
        do {
            return try selectTrack(model, requireEncryption: true, minimumPixels: 0, quality: quality)
        } catch let onlyByteVC2 as ByteVC2Only {
            // Inline rows are all ByteVC2: the fallback model, and its compatibility request, may still carry HEVC.
            guard !address.isEmpty else { throw onlyByteVC2 }
            let info = try fallbackInfo(try await read(address))
            try Self.confirmSameVideo(model, info)
            return try await fallbackTrack(info, address: address, quality: quality, read: read)
        } catch let incomplete as IncompleteEncryption {
            do {
                return try await verifiedFallback(model, address: address, incomplete: incomplete, quality: quality, read: read)
            } catch {
                try Self.checkPlaybackStop(error)
                // 2026-11-09 (Android issue #3, season 2 episodes 14, 18, …): the server leaves encrypt_info out entirely
                // for episodes whose media is plain hvc1. When no fallback confirms a source, those undeclared rows play as
                // plain; ProgressiveSource and MP4Processor.validate(requirePlain:) refuse an index with encv/enca/sinf/senc.
                // Rows that declare encryption but lack spade_a are still refused.
                if let plain = try? selectTrack(model, requireEncryption: true, minimumPixels: 0, quality: quality, acceptUndeclared: true) { return plain }
                throw error
            }
        }
    }

    /// A fallback for inline rows without encryption metadata must match the model's id, full duration and quality.
    private func verifiedFallback(_ model: [String: Any], address: String, incomplete: IncompleteEncryption, quality: String,
                                  read: @Sendable (String) async throws -> [String: Any]) async throws -> VideoTrack {
        let id = ProtocolJSON.text(model["video_id"]).trimmingCharacters(in: .whitespacesAndNewlines), duration = Double(ProtocolJSON.text(model["video_duration"])) ?? 0
        guard !id.isEmpty, duration > 0, incomplete.minimumPixels > 0, !address.isEmpty else { throw incomplete }
        let info = try fallbackInfo(try await read(address)), other = Double(ProtocolJSON.text(info["video_duration"])) ?? 0
        guard ProtocolJSON.text(info["video_id"]) == id, other > 0, abs(other - duration) <= 0.5 else {
            throw HGError.message("备用片源编号或完整时长无法确认，已停止取址")
        }
        return try selectTrack(info, requireEncryption: true, minimumPixels: incomplete.minimumPixels, quality: quality)
    }

    private func checkedFallback(_ address: String) throws -> URL { try checkedURL(address, domains: ["fqnovel.com","snssdk.com"]) }

    /// Codec parameters for the fallback address, tried in order. 2026-11-10 (Android issue #3, 《谁让这个文盲修仙的第六季》
    /// episode 58): the original address carries `codec_type=4` and every row is ByteVC2; `codec_type=1` answers h265 for
    /// every quality while the older `codec_type=0&force_codec=h264` still answers ByteVC2. The older pair stays second for
    /// episodes it used to serve HEVC for (hongguoTV 0.1.20, issue #56, `265472f`).
    static let compatibleCodecQueries: [[URLQueryItem]] = [
        [URLQueryItem(name: "codec_type", value: "1")],
        [URLQueryItem(name: "codec_type", value: "0"), URLQueryItem(name: "force_codec", value: "h264")],
    ]

    /// Selects from a fallback model. When every row is ByteVC2, reads the same address again with each compatibility
    /// codec parameter in turn. The parameter names do not guarantee a codec, so each answer is still filtered by its
    /// actual codec and must name the same video and full duration.
    private func fallbackTrack(_ info: [String: Any], address: String, quality: String, read: @Sendable (String) async throws -> [String: Any]) async throws -> VideoTrack {
        do {
            return try selectTrack(info, requireEncryption: false, minimumPixels: 0, quality: quality)
        } catch let onlyByteVC2 as ByteVC2Only {
            for query in Self.compatibleCodecQueries {
                guard let compatible = compatibleFallback(address, codec: query) else { break }
                do {
                    let other = try fallbackInfo(try await read(compatible))
                    try Self.confirmSameVideo(info, other)
                    return try selectTrack(other, requireEncryption: false, minimumPixels: 0, quality: quality)
                } catch {
                    try Self.checkPlaybackStop(error)
                }
            }
            throw onlyByteVC2
        }
    }

    func compatibleFallback(_ address: String, codec: [URLQueryItem] = DramaAPI.compatibleCodecQueries[0]) -> String? {
        // Keep the other parameters byte-for-byte: decoding and re-encoding could turn a signed "%2B" into "+".
        guard var parts = URLComponents(string: cleanURL(address)) else { return nil }
        var items = (parts.percentEncodedQueryItems ?? []).filter { $0.name != "codec_type" && $0.name != "force_codec" }
        items += codec
        parts.percentEncodedQueryItems = items
        return parts.string
    }

    /// A replacement model must not name another video or another full duration where both sides declare them.
    private static func confirmSameVideo(_ reference: [String: Any], _ other: [String: Any]) throws {
        let id = ProtocolJSON.text(reference["video_id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let otherID = ProtocolJSON.text(other["video_id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = Double(ProtocolJSON.text(reference["video_duration"])) ?? 0, otherDuration = Double(ProtocolJSON.text(other["video_duration"])) ?? 0
        if (!id.isEmpty && !otherID.isEmpty && id != otherID) || (duration > 0 && otherDuration > 0 && abs(duration - otherDuration) > 0.5) {
            throw HGError.message("备用片源编号或完整时长无法确认，已停止取址")
        }
    }

    /// Every offered row is ByteVC2, which AVPlayer cannot decode.
    private struct ByteVC2Only: LocalizedError {
        var errorDescription: String? { "本集仅提供播放器不支持的 ByteVC2 编码，当前无法播放，请在官方 App 观看" }
    }

    private func fallbackInfo(_ outer: [String: Any]) throws -> [String: Any] {
        let outerInfo = ProtocolJSON.dictionary(outer["video_info"])
        guard ProtocolJSON.integer(outer["Code"] ?? outer["code"]) == 0, ProtocolJSON.integer(outerInfo["Code"]) == 0 else { throw HGError.message("当前分集暂时无法播放") }
        return ProtocolJSON.dictionary(outerInfo["data"])
    }

    /// The selected inline rows lack encryption metadata; the caller may try the verified fallback.
    private struct IncompleteEncryption: LocalizedError {
        let minimumPixels: Int
        var errorDescription: String? { "当前分集的播放地址或解密信息暂时不可用" }
    }

    /// `acceptUndeclared`: rows whose encrypt_info carries no encrypt flag at all are taken as plain; the media index
    /// is checked separately before playback.
    /// `quality`: 空 / auto / best 时按「H.264 优先、清晰度优先」自动选流；指定如 480p / 720p / 1080p 时
    /// 优先精确或最接近目标短边像素，等距选更高清，同清晰度按 H.264 优先于 HEVC。
    private func selectTrack(_ info: [String: Any], requireEncryption: Bool, minimumPixels: Int, quality requestedQuality: String = "", acceptUndeclared: Bool = false) throws -> VideoTrack {
        let rawList = info["video_list"]
        let items = (rawList as? [Any] ?? Array(ProtocolJSON.dictionary(rawList).values)).map { ProtocolJSON.dictionary($0) }
        let normalizedQuality = requestedQuality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wantPx = (normalizedQuality.isEmpty || normalizedQuality == "auto" || normalizedQuality == "best") ? 0 : PlaybackQuality.pixels(of: normalizedQuality)
        let hevcSupported = hevcHardwareSupported ?? Self.defaultHardwareHEVCSupport()
        let hasH264 = items.contains { item in
            let meta = ProtocolJSON.dictionary(item["video_meta"])
            let codec = firstText(item["codec_type"], meta["codec_type"]).lowercased()
            return ["h264", "avc", "avc1"].contains(codec)
        }
        let compatible = items.compactMap { item -> (item: [String: Any], rank: Int, pixels: Int, shortSide: Int, qualityPixels: Int, quality: String)? in
            let meta = ProtocolJSON.dictionary(item["video_meta"]), codec = firstText(item["codec_type"],meta["codec_type"]).lowercased()
            let rank = ["h264","avc","avc1"].contains(codec) ? 0 : ["hevc","h265","hvc1","hev1","bytevc1"].contains(codec) ? 1 : 2
            guard rank < 2 else { return nil }
            let quality = firstText(item["quality_desc"],item["definition"],meta["definition"],item["height"],item["vheight"])
            let pairs: [(Int, Int)] = [
                (ProtocolJSON.integer(item["vwidth"]), ProtocolJSON.integer(item["vheight"])),
                (ProtocolJSON.integer(item["width"]), ProtocolJSON.integer(item["height"])),
                (ProtocolJSON.integer(meta["vwidth"]), ProtocolJSON.integer(meta["vheight"])),
                (ProtocolJSON.integer(meta["width"]), ProtocolJSON.integer(meta["height"])),
            ]
            let dimensions = pairs.first { $0.0 > 0 && $0.1 > 0 }
            let shortSide = dimensions.map { min($0.0, $0.1) } ?? 0
            let pixels = shortSide > 0 ? shortSide : PlaybackQuality.pixels(of: quality)
            let explicitDef = firstText(item["definition"], meta["definition"], item["quality_desc"])
            let parsedDef = explicitDef.range(of: "^[0-9]{2,5}p?$", options: [.regularExpression, .caseInsensitive]) != nil
                ? PlaybackQuality.pixels(of: explicitDef) : 0
            let qualityPixels = shortSide > 0 ? shortSide : parsedDef
            return (item, rank, pixels, shortSide, qualityPixels, quality)
        }.sorted { a, b in
            if wantPx > 0 {
                let aDist = a.qualityPixels > 0 ? abs(a.qualityPixels - wantPx) : Int.max
                let bDist = b.qualityPixels > 0 ? abs(b.qualityPixels - wantPx) : Int.max
                if aDist != bDist { return aDist < bDist }
                if a.qualityPixels != b.qualityPixels { return a.qualityPixels > b.qualityPixels }
                return a.rank < b.rank
            }
            // Auto quality (aligned with Android #79): highest resolution first, H.264 preferred on ties;
            // demote HEVC behind H.264 only when hardware HEVC decoding is unavailable.
            let aDemoted = hasH264 && a.rank == 1 && !hevcSupported
            let bDemoted = hasH264 && b.rank == 1 && !hevcSupported
            if aDemoted != bDemoted { return !aDemoted }
            if a.qualityPixels != b.qualityPixels { return a.qualityPixels > b.qualityPixels }
            if a.pixels != b.pixels { return a.pixels > b.pixels }
            return a.rank < b.rank
        }
        // Only the fallback compatibility requests have been seen to change the codec (see fallbackTrack).
        if compatible.isEmpty, items.contains(where: { ["bytevc2","bvc2"].contains(firstText($0["codec_type"],ProtocolJSON.dictionary($0["video_meta"])["codec_type"]).lowercased()) }) {
            throw ByteVC2Only()
        }
        let rows = compatible.filter { minimumPixels == 0 || $0.shortSide >= minimumPixels }
        var incomplete = false
        let seedText = ProtocolJSON.text(info["key_seed"]), seed = Self.base64(seedText)
        for row in rows {
            let encryptInfo = ProtocolJSON.dictionary(row.item["encrypt_info"]), spade = firstText(row.item["spade_a"],encryptInfo["spade_a"])
            if requireEncryption && spade.isEmpty && !["false","0"].contains(ProtocolJSON.text(encryptInfo["encrypt"]).lowercased())
                && !(acceptUndeclared && encryptInfo["encrypt"] == nil) {
                if encryptInfo["encrypt"] == nil { incomplete = true }
                continue
            }
            if !spade.isEmpty && (try? SpadeKey.decode(spade)) == nil { continue }
            let candidates = [row.item["main_url"],row.item["backup_url"]].compactMap { $0 as? String } + (row.item["backup_url_list"] as? [String] ?? [])
            let allowMirrors = seedText.isEmpty && spade.isEmpty &&
                ["false", "0"].contains(ProtocolJSON.text(encryptInfo["encrypt"]).lowercased())
            var urls: [URL] = []
            for candidate in candidates where !candidate.isEmpty {
                do {
                    let address = seedText.isEmpty ? cleanURL(candidate) : try decryptURL(candidate, seed: seed)
                    let url = try checkedURL(address, domains: ["qznovelvod.com","fqnovelvod.com","douyinvod.com"])
                    if urls.isEmpty || (url.fragment == nil && !urls.contains(url)) { urls.append(url) }
                    if !allowMirrors || urls.count == 3 { break }
                } catch { continue }
            }
            if let first = urls.first {
                return VideoTrack(url: first, spadeA: spade, encrypted: !spade.isEmpty,
                                  definition: row.quality, backupURLs: Array(urls.dropFirst()))
            }
        }
        if incomplete, let best = rows.first { throw IncompleteEncryption(minimumPixels: best.shortSide) }
        throw HGError.message("当前分集的播放地址或解密信息暂时不可用")
    }

    /// 演员表来自详情响应的 video_data.celebrities;没有名字的条目跳过,简介去掉内联标签。
    nonisolated func castMembers(_ video: [String: Any]) -> [CastMember] {
        ProtocolJSON.array(video["celebrities"]).compactMap { value -> CastMember? in
            let row = ProtocolJSON.dictionary(value)
            let nickname = ProtocolJSON.text(row["nickname"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !nickname.isEmpty else { return nil }
            return CastMember(celebrityID: ProtocolJSON.text(row["celebrity_id"]), nickname: nickname,
                roleName: ProtocolJSON.text(row["role_name"]).trimmingCharacters(in: .whitespacesAndNewlines),
                avatarURL: cleanURL(ProtocolJSON.text(row["avatar"])), intro: stripHTML(ProtocolJSON.text(row["intro"])))
        }
    }

    private func cachedDetail(_ id: String) -> DramaDetail? {
        guard let expiry = detailExpiry[id], expiry > Date() else { return nil }
        return detailCache[id]
    }

    private func cacheDetail(_ result: DramaDetail) {
        let id = result.drama.id
        detailOrder.removeAll { $0 == id }; detailOrder.append(id)
        var lifetime: TimeInterval = 6 * 3600
        #if os(tvOS)
        lifetime = TVShowRecovery.cacheLifetime(result)
        #endif
        detailCache[id] = result
        detailExpiry[id] = Date().addingTimeInterval(lifetime)
        while detailOrder.count > 80 { let oldest = detailOrder.removeFirst(); detailCache.removeValue(forKey: oldest); detailExpiry.removeValue(forKey: oldest) }
    }

    /// Register only when no proven playback identity is available. Account devices stay separate.
    func freshPlaybackIdentity() async throws -> RegisteredIdentity {
        try registrationCooldown.check()
        do { return try await PlaybackRegistration.register(session: session) }
        catch {
            try Task.checkCancellation()
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            registrationCooldown.record(error)
            throw error
        }
    }

    static let playbackHost = "api5-normal-sinfonlineb.fqnovel.com", playbackRetryHost = "api5-normal-hl.fqnovel.com"
    private static let tabVideoPath = "/reading/bookapi/video_tab/multi_video_model/v1/", postVideoPath = "/novel/player/multi_video_model/v1/"

    /// Keep one identity throughout a lookup, including empty responses and compatibility reads.
    func playbackTrack(routes: [PlaybackRoute] = DramaAPI.playbackRoutes, budget requestedBudget: TimeInterval = DramaAPI.playbackBudget,
                       now: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                       pause: @escaping @Sendable () async throws -> Void = { try await Task.sleep(nanoseconds: 300_000_000) },
                       identity newIdentity: @escaping @Sendable () async throws -> RegisteredIdentity,
                       singleTab: (@Sendable (RegisteredIdentity) async throws -> PlaybackRead)? = nil,
                       singleV5: (@Sendable (RegisteredIdentity) async throws -> PlaybackRead)? = nil,
                       preload: (@Sendable (RegisteredIdentity) async throws -> PlaybackRead)? = nil,
                       tabV5: (@Sendable (RegisteredIdentity) async throws -> PlaybackRead)? = nil,
                       mobile: (@Sendable (RegisteredIdentity) async throws -> PlaybackRead)? = nil,
                       legacyMulti: (@Sendable (RegisteredIdentity) async throws -> PlaybackRead)? = nil,
                       single: (@Sendable (RegisteredIdentity) async throws -> PlaybackRead)? = nil,
                       publicEpisode: (@Sendable () async throws -> VideoTrack)? = nil,
                       read: @escaping @Sendable (PlaybackRoute, RegisteredIdentity) async throws -> PlaybackRead,
                       use: @Sendable ([String: Any]) async throws -> VideoTrack) async throws -> VideoTrack {
        let started = now()
        try Task.checkCancellation()
        guard requestedBudget > 0 else { throw HGError.message("播放取流超时，请稍后重试") }
        let budget = min(requestedBudget, (Self.playbackDeadline ?? .infinity) - ProcessInfo.processInfo.systemUptime)
        guard budget > 0 else { throw URLError(.timedOut) }
        lastPlaybackTrace = ""
        if !loadedPlaybackIdentity {
            loadedPlaybackIdentity = true
            successfulPlaybackIdentity = playbackIdentityStore?.load()
        }
        let identityGeneration = playbackIdentityGeneration
        let identity: RegisteredIdentity
        if let cached = successfulPlaybackIdentity { identity = cached }
        else { identity = try await newIdentity() }
        var trace: [String] = []
        var hardFailure: Error?, transientFailure: URLError?, modelFailure: Error?
        var receivedEmpty = false, receivedInvalid = false
        func recordFailure(_ error: Error) {
            if let transport = error as? URLError, [.networkConnectionLost, .cannotConnectToHost, .timedOut].contains(transport.code) {
                transientFailure = transport
            } else {
                hardFailure = error
            }
        }
        var guestEligible: Bool { publicEpisode != nil && receivedEmpty && !receivedInvalid && hardFailure == nil && modelFailure == nil }
        // Once the website is eligible, leave up to six seconds of this same lookup for its two reads.
        // Keep the app readers in order. Once a reader returns empty, bound each subsequent attempt by the cutoff.
        func optionalRead<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
            guard guestEligible else { return try await operation() }
            let remaining = budget - (now() - started) - min(6, budget / 3)
            return try await Self.withPlaybackBudget(remaining, timeoutError: CompatibilityWindowEnded(), operation: operation)
        }
        defer { lastPlaybackTrace = trace.joined(separator: " ") }
        // Keep the single-episode readers first, then try preload once with the same identity.
        let readers = [("A", singleTab, 1), ("V", singleV5, singleTab == nil ? 2 : 1),
                       ("R", preload, 1), ("M", mobile, singleTab == nil ? 2 : 1), ("L", legacyMulti, 1),
                       ("T", tabV5, 1), ("S", single, mobile == nil ? 2 : 1)]
        for (label, reader, attempts) in readers {
            guard let reader else { continue }
            for attempt in 1...attempts {
                try Task.checkCancellation()
                guard now() - started < budget else { break }
                do {
                    switch try await optionalRead({ [identity] in try await reader(identity) }) {
                    case .empty:
                        receivedEmpty = true
                        trace.append(label + "=0B")
                        if attempt < attempts, now() - started < budget {
                            try await optionalRead(pause)
                            continue
                        }
                    case .invalid:
                        receivedInvalid = true
                        trace.append(label + "=invalid")
                    case .model(let value):
                        do {
                            let track = try await use(value)
                            try Task.checkCancellation()
                            rememberPlaybackIdentity(identity, generation: identityGeneration)
                            trace.append(label + "=ok")
                            return track
                        } catch {
                            try Self.checkPlaybackStop(error)
                            trace.append(label + "=unusable")
                            modelFailure = modelFailure ?? error
                        }
                    }
                } catch is CompatibilityWindowEnded { trace.append(label + "=budget")
                } catch let error as PlaybackRefusal {
                    forgetPlaybackIdentity(identity, generation: identityGeneration, after: error)
                    trace.append(label + (error.isBackoff ? "=backoff" : "=rejected"))
                    throw error
                } catch { try Self.checkPlaybackStop(error); trace.append(label + "=failed"); recordFailure(error) }
                break
            }
        }
        for route in routes {
            guard now() - started < budget else { break }
            try Task.checkCancellation()
            let label = (route.post ? "P:" : "G:") + (route.host == Self.playbackHost ? "b" : "hl")
            let model: [String: Any]
            do {
                switch try await optionalRead({ [identity] in try await read(route, identity) }) {
                case .empty: receivedEmpty = true; trace.append(label + "=0B"); continue
                case .invalid: receivedInvalid = true; trace.append(label + "=invalid"); continue
                case .model(let value): model = value
                }
            } catch is CompatibilityWindowEnded { break
            } catch is CancellationError { throw CancellationError()
            } catch let error as PlaybackRefusal {
                forgetPlaybackIdentity(identity, generation: identityGeneration, after: error)
                trace.append(label + (error.isBackoff ? "=backoff" : "=rejected"))
                throw error
            } catch let error as HGError {
                try Task.checkCancellation()
                if case .message(let text) = error, text == Self.rejectedPlayback {
                    forgetPlaybackIdentity(identity, generation: identityGeneration)
                    trace.append(label + "=rejected")
                    throw error
                }
                trace.append(label + "=failed"); hardFailure = error; continue
            } catch { try Self.checkPlaybackStop(error); trace.append(label + "=failed"); recordFailure(error); continue }
            do {
                let track = try await use(model)
                try Task.checkCancellation()
                rememberPlaybackIdentity(identity, generation: identityGeneration)
                trace.append(label + "=ok")
                return track
            } catch is CancellationError { throw CancellationError()
            } catch let error as PlaybackRefusal {
                forgetPlaybackIdentity(identity, generation: identityGeneration, after: error)
                throw error
            } catch {
                try Self.checkPlaybackStop(error)
                trace.append(label + "=unusable")
                if modelFailure == nil { modelFailure = error }
            }
        }
        try Task.checkCancellation()
        if now() - started >= budget { throw URLError(.timedOut) }
        if let modelFailure { throw modelFailure }
        if let hardFailure { throw hardFailure }
        guard guestEligible, let publicEpisode else {
            if let transientFailure { throw transientFailure }
            if receivedEmpty && !receivedInvalid { throw HGError.message("播放服务返回空响应，原因尚未确认，请稍后重试") }
            throw HGError.message("服务暂未返回当前分集片源")
        }
        do {
            let track = try await publicEpisode()
            try Task.checkCancellation()
            guard now() - started < budget else { throw URLError(.timedOut) }
            trace.append("W=ok")
            return track
        } catch {
            trace.append("W=failed")
            try Self.checkPlaybackStop(error)
            throw error
        }
    }

    private struct CompatibilityWindowEnded: Error {}

    private func rememberPlaybackIdentity(_ identity: RegisteredIdentity, generation: UUID) {
        guard generation == playbackIdentityGeneration, successfulPlaybackIdentity == nil else { return }
        successfulPlaybackIdentity = identity
        playbackIdentityStore?.save(identity)
    }

    private func forgetPlaybackIdentity(_ identity: RegisteredIdentity, generation: UUID, after refusal: PlaybackRefusal? = nil) {
        guard refusal?.isBackoff != true, generation == playbackIdentityGeneration, successfulPlaybackIdentity == identity else { return }
        successfulPlaybackIdentity = nil
        // An in-flight lookup can finish with a track after this identity has already been rejected.
        playbackIdentityGeneration = UUID()
        playbackIdentityStore?.remove(identity)
    }

    struct PlaybackRefusal: LocalizedError {
        var retryAt: Date? = nil
        let errorDescription: String?
        let isBackoff: Bool
        init(http: Int) {
            isBackoff = http == 429
            errorDescription = "播放服务拒绝请求（HTTP \(http)）"
        }
        init(code: Int) {
            isBackoff = false
            errorDescription = "播放服务拒绝请求（错误码 \(code)），请稍后重试"
        }
        init() {
            isBackoff = false
            errorDescription = "播放服务未授权播放当前分集"
        }
        init(retryAfterStatus: Int) {
            isBackoff = true
            errorDescription = "播放服务要求稍后重试（HTTP \(retryAfterStatus)）"
        }
    }

    static func checkPlaybackBusinessRejection(_ data: Data) throws {
        guard let reply = try? ProtocolJSON.object(data) else { return }
        try checkPlaybackBusinessRejection(reply)
        try checkPlaybackBusinessRejection(ProtocolJSON.dictionary(reply["data"]))
    }

    static func checkPlaybackBusinessRejection(_ reply: [String: Any]) throws {
        let code = ProtocolJSON.integer(reply["code"] ?? reply["Code"])
        if [1003, 101144, 110001, 110002].contains(code) { throw PlaybackRefusal(code: code) }
        for key in ["can_play", "has_permission"] {
            let flag = ProtocolJSON.text(reply[key]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if flag == "false" || flag == "0" { throw PlaybackRefusal() }
        }
    }

    /// One route's answer: a model, 0 bytes, or a body that is not a usable model response.
    enum PlaybackRead { case model([String: Any]), empty, invalid }
    private static let rejectedPlayback = "当前分集暂未提供播放信息"

    private func readPlaybackRoute(_ route: PlaybackRoute, episodeID: String, body: Data, identity: RegisteredIdentity) async throws -> PlaybackRead {
        let signed = try await signedPlaybackRequest(route: route, episodeID: episodeID, body: body, identity: identity)
        let data = try await fetch(url: signed.url, body: route.post ? body : nil, headers: signed.headers, timeout: 8,
                                   playback: true)
        guard !data.isEmpty else { return .empty }
        try Self.checkPlaybackBusinessRejection(data)
        if !route.post { return Self.tabVideoModel(data, episodeID: episodeID).map { .model($0) } ?? .invalid }
        guard let response = try? ProtocolJSON.object(data) else { return .invalid }
        guard ProtocolJSON.integer(response["code"] ?? response["Code"]) == 0 else { throw HGError.message(Self.rejectedPlayback) }
        return .model(ProtocolJSON.dictionary(ProtocolJSON.dictionary(ProtocolJSON.dictionary(response["data"])[episodeID])["video_model"]))
    }

    private func readSingleV5(episodeID: String, identity: RegisteredIdentity, isAlbumEpisode: Bool = false) async throws -> PlaybackRead {
        let (request, body) = try await Self.singleV5Request(episodeID: episodeID, identity: identity,
            signer: signer, now: Int64(Date().timeIntervalSince1970 * 1000), isAlbumEpisode: isAlbumEpisode)
        let data = try await fetch(url: request.url, body: body, headers: request.headers, timeout: 8, playback: true)
        if isAlbumEpisode {
            guard !data.isEmpty else { return .empty }
            return try Self.albumVideoModel(data, episodeID: episodeID, single: true).map { .model($0) } ?? .invalid
        }
        return try Self.singlePlaybackRead(data, episodeID: episodeID)
    }

    private func readSingleTabV5(episodeID: String, identity: RegisteredIdentity) async throws -> PlaybackRead {
        let device = Self.mobileDevice(identity)
        let signed = try await signer.signedPlaybackGetV5(baseURL: Self.singleTabURL,
            query: try Self.videoTabV5Query(identity, episodeID: episodeID, single: true), device: device,
            now: Int64(Date().timeIntervalSince1970 * 1000))
        var headers = signed.headers
        headers["User-Agent"] = Self.videoTabV5UserAgent
        headers["Accept"] = "application/json"
        let data = try await fetch(url: signed.url, body: nil, headers: headers, timeout: 8, playback: true)
        guard !data.isEmpty else { return .empty }
        return try Self.singleTabVideoModel(data, episodeID: episodeID).map { .model($0) } ?? .invalid
    }

    func readBatchTabV5(episodeID: String, identity: RegisteredIdentity) async throws -> PlaybackRead {
        let request = try await upstreamVideoTab.request(episodeID: episodeID, identity: identity)
        let data = try await fetch(url: request.url, headers: request.headers, timeout: 8,
                                   playback: true, retryTransientGET: false)
        guard !data.isEmpty else { return .empty }
        guard let model = try Self.indexedVideoModel(data, episodeID: episodeID) else { return .invalid }
        let list = model["video_list"]
        guard (list as? [Any])?.isEmpty == false || (list as? [String: Any])?.isEmpty == false else { return .invalid }
        return .model(model)
    }

    func readMobilePlayback(episodeID: String, identity: RegisteredIdentity, route: MultiModelRoute, isAlbumEpisode: Bool = false) async throws -> PlaybackRead {
        let (request, body) = try await Self.multiModelRequest(episodeID: episodeID, route: route, identity: identity,
            signer: signer, now: Int64(Date().timeIntervalSince1970 * 1000), isAlbumEpisode: isAlbumEpisode)
        let data = try await fetch(url: request.url, body: body, headers: request.headers, timeout: 8, playback: true)
        guard !data.isEmpty else { return .empty }
        return try Self.mobileVideoModel(data, episodeID: episodeID, route: route, isAlbumEpisode: isAlbumEpisode).map { .model($0) } ?? .invalid
    }

    // MARK: Single-episode endpoint (2026-11-11)
    // Synchronized from LiuWQ0809/hongguo-android commits 675f895, 10bda56 and 1765bfa (2026-11-11, GPL-3.0-only).

    static let singleVideoPath = "/novel/player/video_model/v1/"
    static let singleUserAgent = PlaybackRequestProfile.mobileUserAgent

    private func readSinglePlayback(episodeID: String, identity: RegisteredIdentity) async throws -> PlaybackRead {
        let body = try Self.singleBody(episodeID: episodeID)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let query = Self.singleQuery(identity, nowMs: now)
        guard let url = URL(string: "https://\(Self.playbackHost)\(Self.singleVideoPath)?\(query)") else { throw HGError.message("播放地址无效") }
        var headers = ["User-Agent":Self.singleUserAgent, "Accept":"application/json", "Content-Type":"application/json; charset=utf-8",
                       "x-xs-from-web":"0", "sdk-version":"2"]
        headers.merge(try PlayerSign.headers(query: query, body: body, nowMs: now, deviceID: identity.deviceID)) { $1 }
        let data = try await fetch(url: url, body: body, headers: headers, timeout: 8, playback: true)
        return try Self.singlePlaybackRead(data, episodeID: episodeID)
    }

    static func singlePlaybackRead(_ data: Data, episodeID: String) throws -> PlaybackRead {
        try Task.checkCancellation()
        guard !data.isEmpty else { return .empty }
        return try Self.singleTabVideoModel(data, episodeID: episodeID).map { .model($0) } ?? .invalid
    }

    static func singleBody(episodeID: String) throws -> Data {
        try ProtocolJSON.data(["video_id":episodeID, "content_type":1, "biz_param":["need_all_video_definition":true, "video_platform":3]])
    }

    /// The shared player profile with keys sorted; the signature covers exactly this query string.
    static func singleQuery(_ identity: RegisteredIdentity, nowMs: Int64) -> String {
        var q = deviceQuery(identity)
        q["_rticket"] = String(nowMs)
        return q.keys.sorted().map { "\(formEncode($0))=\(formEncode(q[$0]!))" }.joined(separator: "&")
    }

    /// Java URLEncoder plus the %20 / !'()~ rewrites the Android client applies, so both send the same bytes.
    private static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: ".-*_!'()~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Prefer the nested model. Only use the direct list if the nested field is missing or null.
    static func singleVideoModel(_ data: Data) -> [String: Any]? {
        guard let root = try? ProtocolJSON.object(data), ProtocolJSON.integer(root["code"] ?? root["Code"] ?? -1) == 0 else { return nil }
        return singleVideoModel(ProtocolJSON.dictionary(root["data"]))
    }

    static func singleVideoModel(_ entry: [String: Any]) -> [String: Any]? {
        var raw = entry["video_model"]
        if raw == nil || raw is NSNull {
            guard entry["video_list"] is [Any] || entry["video_list"] is [String: Any] else { return nil }
            return entry
        }
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let json = trimmed.hasPrefix("{") ? Data(trimmed.utf8) : Data(base64Encoded: trimmed)
            raw = json.flatMap { try? ProtocolJSON.object($0) }
        }
        let model = ProtocolJSON.dictionary(raw)
        return model.isEmpty ? nil : model
    }

    struct PlaybackRoute: Sendable, Equatable { let post: Bool; let host: String }
    static let playbackRoutes = [PlaybackRoute(post: false, host: playbackHost), PlaybackRoute(post: true, host: playbackHost),
                                 PlaybackRoute(post: true, host: playbackRetryHost)]

    /// The identity goes into both the query and the signature, and the signature covers the exact final query.
    private func signedPlaybackRequest(route: PlaybackRoute, episodeID: String, body: Data, identity: RegisteredIdentity) async throws -> SignedProtocolRequest {
        let device = Self.playbackDevice(identity)
        let extra = route.post ? [] : Self.tabVideoQuery(episodeID: episodeID)
        let signed = try await signer.signedRequest(baseURL: "https://\(route.host)\(route.post ? Self.postVideoPath : Self.tabVideoPath)",
            query: Self.playbackQuery(device) + extra, body: route.post ? body : nil, device: device)
        return SignedProtocolRequest(url: signed.url, headers: signed.headers.merging(Self.playbackHeaders(identity, post: route.post)) { $1 })
    }

    /// The official player's version, in the query and in the signature alike.
    static func playbackDevice(_ identity: RegisteredIdentity) -> [String: String] {
        deviceQuery(identity)
    }

    static func playbackQuery(_ device: [String: String]) -> [[String]] {
        let order = ["iid", "device_id", "ac", "channel", "aid", "app_name", "version_code", "version_name", "device_platform", "os", "ssmix", "device_type",
                     "device_brand", "language", "os_api", "os_version", "manifest_version_code", "resolution", "dpi", "update_version_code", "host_abi",
                     "dragon_device_type", "pv_player", "compliance_status", "need_personal_recommend", "player_so_load", "is_android_pad_screen", "cdid", "rom_version", "klink_egdi"]
        return order.compactMap { name in device[name].map { [name, $0] } }
    }

    /// Every GetVideoModelRequest field is required; a missing one is answered with 100103 PARAM_INVALID.
    static func tabVideoQuery(episodeID: String) -> [[String]] {
        [["video_id",episodeID],["video_id_type","0"],["device_level","1"],["need_all_video_definition","1"],["need_mp4_align","0"],
         ["use_os_player","0"],["video_platform","1024"],["source","0"],["from_video_id",""]]
    }

    static func playbackHeaders(_ identity: RegisteredIdentity, post: Bool) -> [String: String] {
        var headers = ["User-Agent":PlaybackRegistration.userAgent, "Accept":"application/json; charset=utf-8,application/x-protobuf", "sdk-version":"2", "x-xs-from-web":"0"]
        if post { headers["Content-Type"] = "application/json; charset=utf-8" }
        if !identity.appDeviceCookie.isEmpty { headers["Cookie"] = identity.appDeviceCookie }
        return headers
    }

    /// `data.video_model_data[id].video_model` (object or JSON string) with a non-empty `video_list`, else nil.
    static func tabVideoModel(_ data: Data, episodeID: String) -> [String: Any]? {
        guard let root = try? ProtocolJSON.object(data), ProtocolJSON.integer(root["code"] ?? root["Code"] ?? -1) == 0 else { return nil }
        let rows = ProtocolJSON.dictionary(ProtocolJSON.dictionary(root["data"])["video_model_data"])
        let model = ProtocolJSON.dictionary(ProtocolJSON.dictionary(rows[episodeID])["video_model"])
        return ProtocolJSON.array(model["video_list"]).isEmpty ? nil : model
    }

    private func rank(offset: Int, recentIDs: [String]) async throws -> DramaPage {
        if offset == 0 || comicRankPager == nil {
            comicRankPager = ComicRankPager { [weak self] ids in
                guard let self else { throw CancellationError() }
                return try await self.comicRankBatch(filterIDs: recentIDs + ids)
            }
        }
        guard let pager = comicRankPager else { throw CancellationError() }
        return try await pager.page(offset: max(0, offset))
    }

    private func comicRankBatch(filterIDs: [String]) async throws -> ComicRankBatch {
        let extra = [["cell_id","7470092475068071998"],["tab_type","26"],["client_req_type","2"],["client_template","2"],
            ["screen_width_px","1350"],["selected_items","comic_series_rank"],["sub_selected_items","comic_series_hot_rank"],
            ["session_uuid",UUID().uuidString.lowercased()],["filter_ids",filterIDs.suffix(200).joined(separator: ",")]]
        let response = try await api(path: "/reading/bookapi/bookmall/cell/change/v", extra: extra)
        let cell = ProtocolJSON.dictionary(ProtocolJSON.dictionary(response["data"])["cell_view"]), raw = ProtocolJSON.array(cell["cell_data"])
        let dramas = raw.compactMap { item -> Drama? in
            let row = ProtocolJSON.dictionary(item), value = row["video_data"]
            return parseDrama(ProtocolJSON.dictionary((value as? [Any])?.first ?? value))
        }
        return ComicRankBatch(dramas: dramas, hasMore: ProtocolJSON.bool(cell["has_more"]) && !raw.isEmpty)
    }

    private func api(path: String, body: [String: Any]? = nil, extra: [[String]] = []) async throws -> [String: Any] {
        try Task.checkCancellation()
        let base: [[String]] = [["aid","8662"],["app_name","novelread"],["version_code","72232"],["version_name","7.2.2.32"],
            ["channel","audit"],["device_platform","android"],["device_type","audit-windows"],["os_version","12"],
            ["update_version_code","72232"],["device_id",deviceID],["iid","0"]]
        let bytes = try body.map { try ProtocolJSON.data($0) }
        let signed = try await signer.signedRequest(baseURL: "https://api5-normal-sinfonlinea.fqnovel.com" + path,
            query: base + extra, body: bytes, device: ["device_id":deviceID,"version_name":"7.2.2.32"])
        var headers = signed.headers
        headers["User-Agent"] = "hongguo-web/1.0"; headers["x-tt-store-region"] = "cn-sh"; headers["x-tt-store-region-src"] = "uid"
        headers["passport-sdk-version"] = "5051452"; headers["sdk-version"] = "2"; headers["Accept"] = "application/json"
        headers["Content-Type"] = "application/json; charset=utf-8"
        let response = try await request(url: signed.url, body: bytes, headers: headers)
        let code = ProtocolJSON.integer(response["code"] ?? response["Code"])
        guard code == 0 else {
            if [1003,401].contains(code) { throw HGError.message("内容服务要求重新验证，请稍后重试") }
            if [110001,110002].contains(code) { throw HGError.message("内容服务暂时限制访问，请稍后重试") }
            throw HGError.message("内容服务暂不可用（\(code)）")
        }
        return response
    }

    private func request(url: URL, body: Data?, headers: [String: String]) async throws -> [String: Any] {
        let data = try await fetch(url: url, body: body, headers: headers)
        guard !data.isEmpty else { throw HGError.message("服务返回空响应，请稍后重试") }
        if Self.playbackDeadline != nil { try Self.checkPlaybackBusinessRejection(data) }
        do { return try ProtocolJSON.object(data) } catch { throw HGError.message("服务数据格式发生变化，请稍后重试") }
    }
    private func fetch(url: URL, body: Data? = nil, headers: [String: String], timeout: TimeInterval = 18,
                       playback: Bool = false, retryTransientGET: Bool = true) async throws -> Data {
        try Task.checkCancellation()
        let scheduled = max(Date(), nextRequestAt)
        let wait = scheduled.timeIntervalSinceNow
        if let deadline = Self.playbackDeadline, deadline - ProcessInfo.processInfo.systemUptime <= max(0, wait) {
            throw URLError(.timedOut)
        }
        nextRequestAt = scheduled.addingTimeInterval(0.26)
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        try Task.checkCancellation()
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = body == nil ? "GET" : "POST"; request.httpBody = body; request.httpShouldHandleCookies = false
        for (name,value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return try await Self.responseData(for: request, playback: playback, retryTransientGET: retryTransientGET) {
            #if os(tvOS)
            if !playback, Self.playbackDeadline == nil, TVCatalogueTransport.attempt > 0,
               $0.url?.path == "/novel/player/multi_video_detail/v1" {
                return try await TVCatalogueTransport.send($0, session: session)
            }
            #endif
            return try await session.data(for: $0)
        }
    }

    static func boundedRequest(_ request: URLRequest, until deadline: TimeInterval?) throws -> URLRequest {
        guard let deadline else { return request }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw URLError(.timedOut) }
        var bounded = request
        bounded.timeoutInterval = min(request.timeoutInterval, remaining)
        return bounded
    }

    static func checkPlaybackStop(_ error: Error) throws {
        try Task.checkCancellation()
        if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
        if error is PlaybackRefusal { throw error }
    }

    static func checkPlaybackHTTP(_ http: HTTPURLResponse) throws {
        if [401, 403, 429].contains(http.statusCode) { throw PlaybackRefusal(http: http.statusCode) }
        if let retryAfter = http.value(forHTTPHeaderField: "Retry-After"),
           !retryAfter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PlaybackRefusal(retryAfterStatus: http.statusCode)
        }
    }

    static func responseData(for request: URLRequest, playback: Bool, retryTransientGET: Bool = true,
                             send: (URLRequest) async throws -> (Data, URLResponse)) async throws -> Data {
        try Task.checkCancellation()
        let episodeDeadline = playbackDeadline
        let deadline = min(episodeDeadline ?? .infinity, ProcessInfo.processInfo.systemUptime + request.timeoutInterval)
        func attempt(until limit: TimeInterval?) async throws -> (Data, URLResponse) {
            let attempt = try boundedRequest(request, until: limit)
            do {
                return try await send(attempt)
            } catch {
                if playback || episodeDeadline != nil { try checkPlaybackStop(error) }
                throw error
            }
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await attempt(until: episodeDeadline)
        } catch let error as URLError where playback && retryTransientGET && request.httpMethod == "GET" &&
            (error.code == .cannotConnectToHost || error.code == .networkConnectionLost) {
            try Task.checkCancellation()
            (data, response) = try await attempt(until: deadline)
        }
        try Task.checkCancellation()
        #if os(tvOS)
        // Only the read-only catalogue participates in TV detail recovery. A 2xx with no
        // body previously escaped before the decoded-empty catalogue loop could run.
        if !playback, playbackDeadline == nil, request.url?.path == "/novel/player/multi_video_detail/v1",
           let http = response as? HTTPURLResponse {
            TVDiagnostics.log("catalogue", "http=\(http.statusCode) bytes=\(data.count)")
            try TVNetworkIssue.checkResponse(http, empty: data.isEmpty)
        }
        #endif
        if playback || playbackDeadline != nil, let http = response as? HTTPURLResponse {
            try checkPlaybackHTTP(http)
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw HGError.message("服务连接失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)）")
        }
        guard data.count <= 8 * 1024 * 1024 else { throw HGError.message("服务返回的数据过大") }
        return data
    }

    private func selection(genre: String, filters: [String: String]) -> [String: [String]] {
        var selected: [String: [String]] = ["genre":[genre],"category_dim_theme":[],"category_dim_role":[],"category_dim_epoch":[],
            "sort":["online_time"],"gender":[],"creation_status":[],"online_time":[]]
        let aliases = ["theme":"category_dim_theme","setting":"category_dim_role","background":"category_dim_epoch","status":"creation_status","days":"online_time"]
        for (key,value) in filters where !value.isEmpty { selected[aliases[key] ?? key] = value.split(separator: ",").map(String.init) }
        return selected
    }
    private func parseDrama(_ row: [String: Any]) -> Drama? {
        guard let id = ProtocolJSON.identifier(row["series_id"] ?? row["book_id"]) else { return nil }
        let title = stripHTML(firstText(row["title"],row["series_title"],row["book_name"]))
        guard !title.isEmpty else { return nil }
        let vid = ProtocolJSON.integer(row["content_type"]) == 1003 ? "" : ProtocolJSON.identifier(row["vid"]) ?? ""
        let commentCount = max(0, ProtocolJSON.int64(row["comment_count"]))
        return Drama(id: id, title: title, coverURL: cleanURL(firstText(row["cover"],row["series_cover"],row["thumb_url"])),
            summary: stripHTML(firstText(row["video_desc"],row["series_intro"],row["abstract"])),
            episodeCount: ProtocolJSON.integer(row["episode_cnt"] ?? row["episode_count"]),
            firstEpisodeVID: vid,
            commentCount: commentCount, studio: ProtocolJSON.text(row["copyright"]))
    }
    private func parseSearch(_ cell: [String: Any]) -> Drama? {
        let vd = ProtocolJSON.dictionary(cell["video_detail"]), value = cell["video_data"]
        let vdata = ProtocolJSON.dictionary((value as? [Any])?.first ?? value), inner = ProtocolJSON.dictionary(vdata["video_detail"])
        if ProtocolJSON.text(vdata["content_type"]) == "1003" {
            let id = firstText(cell["book_id"], cell["search_result_id"], cell["series_id"])
            guard Self.matchesSeries(vdata, id: id) else { return nil }
            return creatorAlbumCard(id: id, album: ProtocolJSON.dictionary(vdata["album_info"]))
        }
        let count = max(ProtocolJSON.integer(vd["episode_cnt"]),ProtocolJSON.integer(vdata["episode_cnt"]),ProtocolJSON.integer(inner["episode_cnt"]))
        guard count > 0 else { return nil }
        let highlight = ProtocolJSON.dictionary(ProtocolJSON.dictionary(cell["search_high_light"])["title"])
        #if os(tvOS)
        let cover = TVArtwork.searchCover([vdata, inner, vd, cell])
        #else
        let cover = firstText(vdata["cover"],inner["series_cover"])
        #endif
        return parseDrama(["series_id":firstText(cell["book_id"],cell["search_result_id"],cell["series_id"]),
            "title":firstText(highlight["text"],vd["series_title"],vdata["title"],inner["series_title"]),"episode_cnt":count,
            "cover":cover,"series_intro":firstText(inner["series_intro"],vd["series_intro"]),
            "copyright":firstText(vdata["copyright"],inner["copyright"]),"vid":firstText(vdata["vid"],inner["vid"])])
    }
    private func firstText(_ values: Any?...) -> String { values.map { ProtocolJSON.text($0) }.first { !$0.isEmpty } ?? "" }
    static func reviewRating(_ video: [String: Any]) -> Double? {
        for item in ProtocolJSON.array(video["secondary_infos"]) {
            let info = ProtocolJSON.dictionary(item)
            guard ProtocolJSON.integer(info["data_type"]) == 4,
                  let value = info["content"] as? String, value.hasSuffix("分") else { continue }
            if let rating = SeriesMetricFormat.rating(value) { return rating }
        }
        return nil
    }

    static func categoryTags(_ video: [String: Any]) -> [String] {
        var tags = [String]()
        func add(_ raw: Any?) {
            guard let text = raw as? String else { return }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.count <= 30, !tags.contains(value), tags.count < 12 else { return }
            tags.append(value)
        }
        var schema = video["category_schema"]
        if let text = schema as? String, text.utf8.count <= 65_536 {
            schema = try? JSONSerialization.jsonObject(with: Data(text.utf8))
        }
        for item in ProtocolJSON.array(schema) { add(ProtocolJSON.dictionary(item)["name"]) }
        for item in ProtocolJSON.array(video["secondary_infos"]) {
            let info = ProtocolJSON.dictionary(item)
            if ProtocolJSON.integer(info["data_type"]) == 3 { add(info["content"]) }
        }
        for item in ProtocolJSON.array(video["cover_tag_info_list"]) {
            let tag = ProtocolJSON.dictionary(item)
            add(item as? String ?? (tag["text"] ?? tag["content"] ?? tag["name"]) as? String)
        }
        return tags
    }

    /// 官方详情把热度文案放在 `series_sub_title_list`，例如「红果热度值8480万」。
    static func heatText(from video: [String: Any]) -> String {
        for item in ProtocolJSON.array(video["series_sub_title_list"]) {
            guard let raw = item as? String else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("热度") { return trimmed }
        }
        return ""
    }
    nonisolated private func stripHTML(_ text: String) -> String { text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression) }
    nonisolated private func cleanURL(_ value: String) -> String { value.replacingOccurrences(of: "\\/", with: "/").replacingOccurrences(of: "\\u002F", with: "/").replacingOccurrences(of: "\\u0026", with: "&").replacingOccurrences(of: "&amp;", with: "&") }
    private static func base64(_ value: String) -> Data? {
        guard !value.isEmpty else { return nil }
        let input = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: input + String(repeating: "=", count: (4 - input.count % 4) % 4))
    }
    private func checkedURL(_ value: String, domains: [String]) throws -> URL {
        guard let url = URL(string: cleanURL(value)), url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased(), domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else {
            throw HGError.message("服务返回的地址不受支持")
        }
        return url
    }
    private func fallbackURL(_ value: Any?) -> String {
        if let text = value as? String { return firstText(ProtocolJSON.dictionary(text)["fallback_api"],text) }
        if let array = value as? [Any] { return ProtocolJSON.text(array.first) }
        return ProtocolJSON.text(ProtocolJSON.dictionary(value)["fallback_api"])
    }
    private func decryptURL(_ value: String, seed: Data?) throws -> String {
        guard let seed, let raw = Self.base64(value), raw.count >= 20 else { throw HGError.message("片源地址格式无效") }
        let bytes = [UInt8](raw)
        guard bytes[0] == 0xa8, bytes[2] == 1, bytes[3] == 0 else { throw HGError.message("片源地址格式无效") }
        let length = ((raw.count - 4) / 16) * 16, derived = HGCrypto.sha512(HGCrypto.sha512(seed) + PlaybackRegistration.salt)
        var plaintext = try HGCrypto.aesCBCDecrypt(raw.subdata(in: 4..<(4 + length)), key: Data(derived.prefix(16)), iv: Data(derived.dropFirst(16).prefix(16)), padding: false)
        if let last = plaintext.last, last >= 1 && last <= 16, Int(last) <= plaintext.count { plaintext.removeLast(Int(last)) }
        while plaintext.last == 0 { plaintext.removeLast() }
        guard let address = String(data: plaintext, encoding: .utf8) else { throw HGError.message("片源地址解密失败") }
        return address
    }
}

extension DramaAPI {
    private static func albumIdentifier(_ row: [String: Any], _ key: String) -> String? {
        let exact = ProtocolJSON.text(row[key + "_str"]), raw = ProtocolJSON.text(row[key])
        guard exact.isEmpty || raw.isEmpty || exact == raw else { return nil }
        if let number = row[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        if let number = row[key + "_str"] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        return ProtocolJSON.identifier(exact.isEmpty ? raw : exact)
    }

    static func albumUnavailable(_ row: [String: Any]) -> Bool {
        ProtocolJSON.bool(row["disable_play"]) || ProtocolJSON.bool(row["is_private"])
    }

    static func matchesSeries(_ row: [String: Any], id: String) -> Bool {
        !albumUnavailable(row) && ((row["series_id"] == nil && row["series_id_str"] == nil) || albumIdentifier(row, "series_id") == id)
    }

    // Search includes just the first preview. Do not advertise it as a complete episode list.
    private func creatorAlbumCard(id: String, album: [String: Any]) -> Drama? {
        let count = ProtocolJSON.integer(album["episode_cnt"])
        let title = stripHTML(ProtocolJSON.text(album["title"])).trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.albumIdentifier(album, "album_id") == id, !Self.albumUnavailable(album),
              !title.isEmpty, count > 0 else { return nil }
        let author = ProtocolJSON.dictionary(ProtocolJSON.dictionary(album["ugc_user_info"])["base_info"])
        return Drama(id: id, title: title, coverURL: cleanURL(ProtocolJSON.text(album["cover"])),
            summary: stripHTML(ProtocolJSON.text(album["intro"])), episodeCount: count,
            studio: ProtocolJSON.text(author["user_name"]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func parseCreatorAlbum(_ drama: Drama, data: [String: Any]) -> DramaDetail? {
        let album = ProtocolJSON.dictionary(data["album_data"])
        let rows = ProtocolJSON.array(album["video_detail_list"])
        guard !ProtocolJSON.bool(data["has_more"]), !ProtocolJSON.bool(album["has_more"]),
              var card = creatorAlbumCard(id: drama.id, album: album), card.episodeCount == rows.count else { return nil }
        var ids = Set<String>(), indices = Set<Int>(), episodes = [Episode]()
        for value in rows {
            let row = ProtocolJSON.dictionary(value), videos = ProtocolJSON.array(row["video_list"])
            guard ProtocolJSON.text(row["content_type"]) == "1001", !Self.albumUnavailable(row),
                  let id = Self.albumIdentifier(row, "series_id"), id != drama.id, ids.insert(id).inserted,
                  videos.count == 1 else { return nil }
            let video = ProtocolJSON.dictionary(videos.first)
            let index = ProtocolJSON.integer(video["vid_index"]), vid = ProtocolJSON.text(video["vid"])
            // The album usually leaves vid blank. Individual 1001 details use the child series ID.
            guard !Self.albumUnavailable(video), vid.isEmpty || vid == id, index > 0, index <= rows.count,
                  indices.insert(index).inserted else { return nil }
            let title = ProtocolJSON.text(row["series_title"]).trimmingCharacters(in: .whitespacesAndNewlines)
            episodes.append(Episode(id: id, index: index, title: title.isEmpty ? "第\(index)集" : String(title.prefix(30)),
                commentCount: ProtocolJSON.int64(video["comment_count"]), isAlbumEpisode: true))
        }
        episodes.sort { $0.index < $1.index }
        // Leave the untyped first-episode shortcut empty for collections.
        if card.studio.isEmpty { card.studio = drama.studio }
        return DramaDetail(drama: card, episodes: episodes, favorites: max(0, ProtocolJSON.int64(album["followed_cnt"])),
            serializing: Self.serializing(album["series_status"]))
    }
}
