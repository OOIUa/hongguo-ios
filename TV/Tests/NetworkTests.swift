// SPDX-License-Identifier: GPL-3.0-only
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension TVCoreTests {
    static func networkTests() async throws {
        let sample = URL(string: "https://example.invalid/c")!
        let ok = HTTPURLResponse(url: sample, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let later = HTTPURLResponse(url: sample, statusCode: 503, httpVersion: nil, headerFields: ["Retry-After": "60"])!
        try TVNetworkIssue.checkResponse(ok, empty: false)
        do { try TVNetworkIssue.checkResponse(later, empty: true); fatalError("retry-after ignored") }
        catch TVNetworkIssue.retryLater {}
        var attempts = 0, guest = 0
        var transportAttempts = [Int]()
        let recovered = try await TVShowRecovery.resolve(full: {
            attempts += 1
            transportAttempts.append(TVCatalogueTransport.attempt)
            if attempts == 1 { try TVNetworkIssue.checkResponse(ok, empty: true) }
            if attempts == 2 { throw URLError(.networkConnectionLost) }
            return show.detail
        }, publicListing: { guest += 1; return show.detail }, wait: { _ in })
        expect(attempts == 3 && guest == 0 && !recovered.isPublicListing, "empty 200 then socket loss then recovery")
        expect(transportAttempts == [1, 2, 3] && TVCatalogueTransport.attempt == 0, "per-request attempt scope")
        for failure: Error in [TVNetworkIssue.http(401), TVNetworkIssue.http(403), TVNetworkIssue.http(429),
                               TVNetworkIssue.retryLater, HGError.message("拒绝"), URLError(.cancelled),
                               URLError(.notConnectedToInternet), CancellationError()] {
            attempts = 0
            do {
                _ = try await TVShowRecovery.resolve(full: {
                    attempts += 1
                    throw failure
                }, publicListing: { guest += 1; return show.detail }, wait: { _ in })
                fatalError("replayed a non-recoverable error")
            } catch {
                expect(attempts == 1 && guest == 0, "no retry or secondary request")
            }
        }
        print("PASS  Empty HTTP 200, socket loss, recovery, offline, cancellation and refusal boundaries")

        func html(id: String, login: Bool = false, count: Int = 3) throws -> String {
            let page: [String: Any] = [
                "isSuccess": true, "series_id": id, "req": ["pcLoginRequired": login, "pcAuthenticatedPlayback": false],
                "seriesDetail": ["series_id": id, "series_name": "夜航", "episode_cnt": 200,
                                 "accessible_episode_cnt": count, "vid_list": ["a", "b", "c", "d"]],
                "accessibleEpisodeTargets": ["a": "7000000000000000023", "b": "bad", "c": "7000000000000000025",
                                             "d": "7000000000000000026"]
            ]
            let data = try ProtocolJSON.data(["loaderData": ["player_(series_id)/page": page]])
            return "_ROUTER_DATA = " + String(decoding: data, as: UTF8.self)
        }
        let valid = try html(id: card.id)
        for other in [try html(id: "999"), try html(id: card.id, login: true), try html(id: card.id, count: 0), ""] {
            expect((try? TVPublicCatalog.parseListing(other, for: card)) == nil, "reject mismatched or nonpublic listings")
        }
        attempts = 0
        let partial = try await TVShowRecovery.resolve(full: {
            attempts += 1
            if attempts == 2 { throw TVNetworkIssue.emptyListing }
            throw TVNetworkIssue.emptyBody
        }, publicListing: {
            guest += 1
            return try TVPublicCatalog.parseListing(valid, for: card)
        }, wait: { _ in })
        expect(attempts == 3 && guest == 1 && partial.isPublicListing && partial.primaryIssue == "emptyBody", "bounded recovery")
        expect(partial.episodes.map(\.index) == [1, 3] && partial.drama.episodeCount == 200, "only declared open entries, no renumbering")
        expect(partial.episodes.last?.id == "7000000000000000025", "opaque key mapped explicitly")
        do {
            _ = try await TVShowRecovery.resolve(full: { throw TVNetworkIssue.emptyListing },
                                                 publicListing: { throw TVNetworkIssue.noPublicEpisodes }, wait: { _ in })
            fatalError("unexpected fallback success")
        } catch TVNetworkIssue.bothFailed("emptyListing", "noPublicEpisodes") {}
        print("PASS  Public list, partial range, wrong series, login requirement and no duplicate full-list retry")

        // The same series can have a five-entry public preview or a short successful
        // main catalogue. Neither should be mistaken for a confirmed series end.
        let keys = (1...80).map { "slot-\($0)" }
        let values = (1...80).map { String(700_000_000 + $0) }
        let series: [String: Any] = ["series_id": card.id, "vid_list": keys, "episode_cnt": 80,
                                     "accessible_episode_cnt": 5]
        let listing: [String: Any] = [
            "series_id": card.id, "isSuccess": true, "seriesDetail": series,
            "accessibleEpisodeTargets": Dictionary(uniqueKeysWithValues: zip(keys, values)),
            "req": ["pcLoginRequired": false, "pcAuthenticatedPlayback": false]
        ]
        let fixture = try ProtocolJSON.data(["loaderData": ["player_(series_id)/page": listing]])
        var seriesCard = card
        seriesCard.episodeCount = 80
        let preview = try TVPublicCatalog.parseListing("_ROUTER_DATA = " + String(decoding: fixture, as: UTF8.self), for: seriesCard)
        attempts = 0
        let limited = try await TVShowRecovery.resolve(full: {
            attempts += 1
            try TVNetworkIssue.checkResponse(ok, empty: true)
            return show.detail
        }, publicListing: { preview }, wait: { _ in })
        expect(attempts == 3 && limited.isPublicListing && limited.needsCatalogueRefresh &&
               limited.episodes.map(\.id) == Array(values.prefix(5)), "empty body to 5/80 public fallback")
        expect(Show(detail: preview).needsCatalogueRefresh, "5/80 from the main catalogue can be refreshed")
        var five = seriesCard
        five.episodeCount = 5
        let completeFive = DramaDetail(drama: five, episodes: preview.episodes)
        expect(!Show(detail: completeFive).needsCatalogueRefresh, "real five-episode series")
        expect(Show(detail: completeFive, isPublicListing: true).needsCatalogueRefresh, "public fallback with unknown total")
        let entry = LibraryEntry(drama: seriesCard, episodeID: values[4], episodeIndex: 5, position: 0,
                                 updatedAt: Date(), completed: true)
        let restored = Show(detail: DramaDetail(drama: seriesCard, episodes: values.enumerated().map {
            Episode(id: $0.element, index: $0.offset + 1, title: "分集")
        }))
        expect(!restored.needsCatalogueRefresh && restored.resume(entry)?.episode.index == 6, "5 to 80 resumes at 6")
        attempts = 0
        do {
            _ = try await TVShowRecovery.resolve(full: { attempts += 1; throw TVNetworkIssue.emptyBody },
                                                 publicListing: nil, wait: { _ in })
            fatalError("an explicit reload must not replace an existing list with a preview")
        } catch TVNetworkIssue.emptyBody { expect(attempts == 3, "bounded manual retry") }
        print("PASS  TV directory 5/80 preview, partial menu, 5/5 final, manual refresh and resume at 6")

        // Explicit refresh stays available when total metadata was omitted.
        var ongoing = completeFive
        ongoing.serializing = true
        var finished = completeFive
        finished.serializing = false
        expect(Show(detail: completeFive).canRefreshCatalogue, "present 5/5 refresh even when the total is unknown")
        expect(Show(detail: ongoing).needsCatalogueRefresh && !Show(detail: finished).needsCatalogueRefresh,
               "distinguish ongoing and completed")
        expect(!Show(detail: TestReel.detail).canRefreshCatalogue, "skip offline reel")
        expect(TVShowRecovery.cacheLifetime(ongoing) == 60 && TVShowRecovery.cacheLifetime(preview) == 60 &&
               TVShowRecovery.cacheLifetime(completeFive) == 300 &&
               TVShowRecovery.cacheLifetime(finished) == 21600, "short TTL for unconfirmed totals")
        let original = Show(detail: completeFive)
        var replacement = completeFive.episodes
        replacement[4] = Episode(id: "new5", index: 5, title: "new")
        let changed = Show(detail: DramaDetail(drama: five, episodes: replacement))
        let equalCount = original.refreshing(with: changed).show
        expect(equalCount.episodes.last?.id == "new5" && equalCount.resume(entry)?.position == 0,
               "take same-count correction without stale time")
        expect(limited.refreshing(with: original).show.isPublicListing == false, "public to primary upgrade")
        expect(original.refreshing(with: limited).show.isPublicListing == false, "no downgrade to public")
        let hole = Array(replacement.prefix(4)) + [Episode(id: "new6", index: 6, title: "new")]
        let sparse = Show(detail: DramaDetail(drama: seriesCard, episodes: hole))
        expect(original.refreshing(with: sparse).show.episodes == original.episodes, "protect previous indices")
        expect(restored.refreshing(with: limited).show.episodes.count == 80, "retain larger primary")
        expect(limited.refreshing(with: restored).show.resume(entry)?.episode.index == 6, "manual refresh resumes at six")
        expect(Browse.unique([five, seriesCard]).first?.episodeCount == 80, "keep stronger card count")

        attempts = 0
        let verified = try await TVShowRecovery.resolve(full: {
            attempts += 1
            expect(TVCatalogueTransport.manual, "manual refresh scope")
            return attempts == 1 ? preview : restored.detail
        }, publicListing: nil, refreshing: true, wait: { _ in })
        expect(attempts == 2 && verified.episodes.count == 80 && !TVCatalogueTransport.manual,
               "known incomplete primary gets one bounded recheck")
        attempts = 0
        let preserved = try await TVShowRecovery.resolve(full: {
            attempts += 1
            if attempts == 1 { return preview }
            throw TVNetworkIssue.emptyBody
        }, publicListing: nil, refreshing: true, wait: { _ in })
        expect(attempts == 2 && preserved.episodes.count == 5, "recheck cannot erase a usable response")
        attempts = 0
        _ = try await TVShowRecovery.resolve(full: {
            attempts += 1
            return ongoing
        }, publicListing: nil, refreshing: true, wait: { _ in })
        expect(attempts == 1, "no automatic recheck of a running series")
        attempts = 0
        do {
            _ = try await TVShowRecovery.resolve(full: {
                attempts += 1
                if attempts == 1 { return preview }
                throw TVNetworkIssue.http(429)
            }, publicListing: { fatalError("no public call on a refusal") }, refreshing: true, wait: { _ in })
            fatalError("refusal ignored")
        } catch TVNetworkIssue.http(429) { expect(attempts == 2, "rate limit stops immediately") }
        attempts = 0
        let publicSix = DramaDetail(drama: seriesCard, episodes: Array(restored.episodes.prefix(6)))
        let refreshedPublic = try await TVShowRecovery.resolve(full: {
            attempts += 1
            throw TVNetworkIssue.emptyBody
        }, publicListing: { publicSix }, refreshing: true, wait: { _ in })
        let grown = limited.refreshing(with: refreshedPublic)
        expect(attempts == 3 && grown.show.episodes.count == 6 && grown.show.isPublicListing &&
               grown.notice.contains("空响应"), "public can grow but remains identified as a fallback")
        print("PASS  Same-size replacement, incomplete recheck, publication status, no downgrade and 5 to 6 public refresh")

        let signed = "https://cdn.invalid/path.image?value=a%2Fb%3D&key=AB+1"
        let cover = TVArtwork.searchCover([["cover": "file:///not-allowed"], ["series_cover": ["url_list": ["", signed]]]])
        expect(cover == signed, "preserve valid query bytes")
        expect(TVArtwork.url(" //cdn.invalid/img?x=1&amp;y=2 ")?.absoluteString == "https://cdn.invalid/img?x=1&y=2", "URL cleanup")
        expect(TVArtwork.url("https://user:pass@cdn.invalid/a") == nil, "no embedded credentials")
        let known = Drama(id: card.id, title: "旧标题", coverURL: cover, summary: "", episodeCount: 100)
        let merged = Browse.unique([card, known])
        expect(merged.count == 1 && merged[0].title == card.title && merged[0].coverURL == cover, "retain known cover")
        let metadata: [String: Any] = ["isSuccess": true, "seriesDetail": ["series_id": card.id, "series_cover": sample.absoluteString]]
        let encoded = try ProtocolJSON.data(["loaderData": ["detail_page": metadata]])
        let details = "_ROUTER_DATA = " + String(decoding: encoded, as: UTF8.self)
        expect(TVPublicCatalog.detailCover(details, id: "999") == nil, "cover series mismatch")
        attempts = 0
        let alternate = try await TVArtwork.load(card: known, allowLookup: true, download: { url in
            attempts += 1
            if attempts == 1 { throw URLError(.networkConnectionLost) }
            if url != sample { throw TVNetworkIssue.invalidImage }
            return url
        }, lookup: { TVPublicCatalog.detailCover(details, id: $0) })
        expect(attempts == 3 && alternate == sample, "retry broken connection, replace undecodable cover")
        let missing = try await TVArtwork.load(card: card, allowLookup: true, download: { $0 }, lookup: { _ in sample })
        expect(missing == sample, "missing cover lookup")
        for failure in [TVNetworkIssue.retryLater, .http(429), .http(401)] {
            do {
                let _: URL = try await TVArtwork.load(card: known, allowLookup: true, download: { _ in throw failure },
                                                      lookup: { _ in fatalError("unexpected lookup") })
                fatalError("unexpected cover")
            } catch let error as TVNetworkIssue { expect(error == failure, "preserve failure") }
        }
        print("PASS  Nested URLs, query preservation, missing/stale covers, decode recovery and lookup boundaries")
    }
}
