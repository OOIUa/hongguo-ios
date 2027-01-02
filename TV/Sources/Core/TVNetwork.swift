// SPDX-License-Identifier: GPL-3.0-only
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Keep empty success responses distinct from denials, rate limits and parse errors.
enum TVNetworkIssue: LocalizedError, Equatable {
    case emptyBody, emptyListing, retryLater, invalidListing, noPublicEpisodes, invalidImage
    case http(Int), bothFailed(String, String)

    var code: String {
        switch self {
        case .emptyBody: return "emptyBody"
        case .emptyListing: return "emptyListing"
        case .retryLater: return "retryLater"
        case .invalidListing: return "invalidListing"
        case .noPublicEpisodes: return "noPublicEpisodes"
        case .invalidImage: return "invalidImage"
        case .bothFailed(let primary, let secondary): return primary + "_" + secondary
        case .http(let status): return "http\(status)"
        }
    }

    var errorDescription: String? {
        switch self {
        case .emptyBody: return "剧集目录返回了空响应，暂时无法载入分集。"
        case .emptyListing: return "剧集目录暂时没有可用分集。"
        case .retryLater: return "服务要求稍后再试。"
        case .invalidListing: return "官网未返回匹配的剧集目录。"
        case .noPublicEpisodes: return "官网暂无公开分集。"
        case .invalidImage: return "封面格式不可用。"
        case .bothFailed(let primary, let secondary):
            let first = primary == "emptyBody" ? "剧集目录返回了空响应" : "剧集目录暂不可用"
            let second = secondary == "noPublicEpisodes" ? "官网暂无公开分集" : "官网目录也未能加载"
            return first + "，" + second + "。请稍后重试。"
        case .http(let status): return "服务连接失败（HTTP \(status)）。"
        }
    }

    static func transient(_ error: Error) -> Bool {
        if let url = error as? URLError {
            return [.networkConnectionLost, .cannotConnectToHost, .timedOut].contains(url.code)
        }
        guard let issue = error as? Self else { return false }
        switch issue {
        case .emptyBody, .http(502), .http(503), .http(504): return true
        default: return false
        }
    }

    static func checkResponse(_ response: HTTPURLResponse, empty: Bool) throws {
        guard response.value(forHTTPHeaderField: "Retry-After") == nil else { throw Self.retryLater }
        guard (200...299).contains(response.statusCode) else { throw Self.http(response.statusCode) }
        guard !empty else { throw Self.emptyBody }
    }
}

enum TVDiagnostics {
    static func code(_ error: Error) -> String {
        if let known = error as? TVNetworkIssue { return known.code }
        if let url = error as? URLError { return "url\(url.errorCode)" }
        return error is CancellationError ? "cancelled" : "serviceError"
    }

    /// Only fixed stage names, counters and numeric status codes. Never log request URLs or bodies.
    static func log(_ stage: String, _ message: String) {
        #if DEBUG
        print("[HongguoTV][\(stage)] \(message)")
        #endif
    }
}

enum TVShowRecovery {
    static func covers(_ incoming: DramaDetail, previous: DramaDetail) -> Bool {
        guard incoming.drama.id == previous.drama.id,
              incoming.episodes.count >= previous.episodes.count else { return false }
        let updated = Set(incoming.episodes.map(\.index))
        return updated.isSuperset(of: previous.episodes.map(\.index))
    }

    // A link opened by ID can have no declared total. A successful response
    // with five rows can look like 5/5. Only confirmed complete lists get 6 h.
    static func cacheLifetime(_ detail: DramaDetail) -> TimeInterval {
        guard detail.episodes.count >= detail.drama.episodeCount,
              detail.serializing != true else { return 60 }
        return detail.serializing == false ? 6 * 3600 : 300
    }

    /// Retry only a read of the selected series. Mixed empty bodies and decoded empty lists
    /// count towards the same limit. Other calls to DramaAPI do not enter this policy.
    static func resolve(full: () async throws -> DramaDetail, publicListing: (() async throws -> DramaDetail)?,
                        refreshing: Bool = false,
                        wait: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) async throws -> Show {
        let started = ProcessInfo.processInfo.systemUptime
        var partial: Show?
        for attempt in 1...3 {
            try Task.checkCancellation()
            do {
                let detail = try await TVCatalogueTransport.$attempt.withValue(attempt) {
                    try await TVCatalogueTransport.$manual.withValue(refreshing) {
                        try await full()
                    }
                }
                try Task.checkCancellation()
                guard !detail.episodes.isEmpty else { throw TVNetworkIssue.emptyListing }
                TVDiagnostics.log("catalogue", "attempt=\(attempt) episodes=\(detail.episodes.count) announced=\(detail.drama.episodeCount)")
                let result = Show(detail: detail)
                if let partial {
                    return covers(detail, previous: partial.detail) ? result : partial
                }
                // Recheck an explicitly incomplete manual result once inside
                // the same three-request budget. Never poll ongoing releases.
                if refreshing, detail.serializing != true, detail.episodes.count < detail.drama.episodeCount,
                   attempt < 3, ProcessInfo.processInfo.systemUptime - started < 6 {
                    partial = result
                    TVDiagnostics.log("catalogue", "partial=1 recheck=1")
                    try await wait(400_000_000)
                    continue
                }
                return result
            } catch {
                try Task.checkCancellation()
                TVDiagnostics.log("catalogue", "attempt=\(attempt) error=\(TVDiagnostics.code(error))")
                guard TVNetworkIssue.transient(error) || error as? TVNetworkIssue == .emptyListing else { throw error }
                if let partial { return partial }
                if attempt < 3, ProcessInfo.processInfo.systemUptime - started < 6 {
                    try await wait(UInt64(attempt) * 400_000_000)
                    continue
                }
                guard let publicListing else { throw error }
                let primaryError = error
                do {
                    let detail = try await publicListing()
                    try Task.checkCancellation()
                    TVDiagnostics.log("public-list", "episodes=\(detail.episodes.count) announced=\(detail.drama.episodeCount) primary=\(TVDiagnostics.code(primaryError))")
                    return Show(detail: detail, isPublicListing: true, primaryIssue: TVDiagnostics.code(primaryError))
                } catch {
                    try Task.checkCancellation()
                    TVDiagnostics.log("public-list", "error=\(TVDiagnostics.code(error))")
                    if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                    throw TVNetworkIssue.bothFailed(TVDiagnostics.code(primaryError), TVDiagnostics.code(error))
                }
            }
        }
        throw TVNetworkIssue.emptyListing
    }
}

/// A guest request never inherits a URL, cookies, credentials or redirects from a card or a login session.
final class TVNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum TVPublicCatalog {
    static func session(connections: Int) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = connections
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config, delegate: TVNoRedirect(), delegateQueue: nil)
    }

    private static let website = session(connections: 2)

    static func page(id: String, player: Bool) async throws -> String {
        guard ProtocolJSON.identifier(id) != nil else { throw TVNetworkIssue.invalidListing }
        let path = player ? "/player/\(id)" : "/detail?series_id=\(id)"
        guard let url = URL(string: WebsiteCatalog.base + path) else { throw TVNetworkIssue.invalidListing }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue(WebsiteCatalog.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        let (data, response) = try await website.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw TVNetworkIssue.invalidListing }
        try TVNetworkIssue.checkResponse(http, empty: data.isEmpty)
        guard data.count <= 4 * 1024 * 1024 else { throw TVNetworkIssue.invalidListing }
        return String(decoding: data, as: UTF8.self)
    }

    static func detailCover(_ html: String, id: String) -> URL? {
        guard let page = WebsiteCatalog.inlineLoader(html, select: { $0["detail_page"] as? [String: Any] }),
              page["isSuccess"] as? Bool == true,
              let series = page["seriesDetail"] as? [String: Any],
              ProtocolJSON.identifier(series["series_id"]) == id else { return nil }
        return TVArtwork.url(series["series_cover"])
    }

    /// Preserve page order. The site can use opaque keys and explicitly map just its open episodes
    /// to numeric IDs. Never construct IDs from episode counts or include entries beyond the open range.
    static func parseListing(_ html: String, for card: Drama) throws -> DramaDetail {
        guard let page = WebsiteCatalog.inlineLoader(html, select: { $0["player_(series_id)/page"] as? [String: Any] }),
              page["isSuccess"] as? Bool == true, ProtocolJSON.identifier(page["series_id"]) == card.id,
              let series = page["seriesDetail"] as? [String: Any],
              ProtocolJSON.identifier(series["series_id"]) == card.id else { throw TVNetworkIssue.invalidListing }
        let req = ProtocolJSON.dictionary(page["req"])
        let open = ProtocolJSON.integer(series["accessible_episode_cnt"])
        guard req["pcLoginRequired"] as? Bool == false, req["pcAuthenticatedPlayback"] as? Bool == false,
              open > 0 else { throw TVNetworkIssue.noPublicEpisodes }
        let targets = ProtocolJSON.dictionary(page["accessibleEpisodeTargets"])
        let ids = ProtocolJSON.array(series["vid_list"])
        var seen = Set<String>()
        var episodes = [Episode]()
        for (index, value) in ids.prefix(min(open, 2000)).enumerated() {
            let key = ProtocolJSON.text(value)
            guard !key.isEmpty, key.count <= 128, !(value is Bool) else { continue }
            let target: Any? = targets.isEmpty ? value : targets[key]
            guard !(target is Bool), let id = ProtocolJSON.identifier(target), seen.insert(id).inserted else { continue }
            episodes.append(Episode(id: id, index: index + 1, title: "第 \(index + 1) 集"))
        }
        guard !episodes.isEmpty else { throw TVNetworkIssue.noPublicEpisodes }
        let name = ProtocolJSON.text(series["series_name"])
        let intro = ProtocolJSON.text(series["series_intro"])
        let drama = Drama(id: card.id, title: name.isEmpty ? card.title : name,
                          coverURL: TVArtwork.url(series["series_cover"])?.absoluteString ?? card.coverURL,
                          summary: intro.isEmpty ? card.summary : intro,
                          episodeCount: max(card.episodeCount, ProtocolJSON.integer(series["episode_cnt"]), episodes.last?.index ?? 0),
                          firstEpisodeVID: episodes.first?.index == 1 ? episodes.first?.id ?? "" : "",
                          commentCount: card.commentCount, score: card.score, studio: card.studio)
        return DramaDetail(drama: drama, episodes: episodes, tags: Array((series["tags"] as? [String] ?? []).prefix(6)))
    }
}
