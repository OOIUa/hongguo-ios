// SPDX-License-Identifier: GPL-3.0-only
import Foundation

func friendlyError(_ error: Error) -> String { error.localizedDescription }

@main @MainActor
struct CatalogLoaderSelfTest {
    static func drama(_ id: String) -> Drama {
        Drama(id: id, title: id, coverURL: "", summary: "", episodeCount: 4)
    }

    static func wait(until ready: () -> Bool) async {
        for _ in 0..<500 {
            if ready() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        preconditionFailure("A catalog request did not complete")
    }

    static func checkChannelSwitching() async {
        let catalogs = HomeCatalogs()
        let first = drama("1"), second = drama("2"), third = drama("3")
        let live = HomeFeedScope(channel: .liveAction, owner: nil, historyKey: "anonymous")
        let comic = HomeFeedScope(channel: .comic, owner: nil, historyKey: "anonymous")
        var starts = [HomeChannel: Int]()
        func visit(_ channel: HomeChannel, scope: HomeFeedScope?, cards: [Drama]) {
            catalogs.select(channel)
            guard catalogs.current.needsInitialPage else { return }
            starts[channel, default: 0] += 1
            catalogs.current.load(reset: true, scope: scope) { offset in
                precondition(offset == 0)
                return DramaPage(dramas: cards, hasMore: true, nextOffset: 41)
            }
        }
        visit(.recommendation, scope: nil, cards: [first, second])
        await wait { !catalogs.current.isLoading }
        let guess = catalogs.current
        let guessID = guess.listID
        guess.immersiveID = second.id
        guess.classicOffset = 171
        var pending: CheckedContinuation<DramaPage, Never>?
        guess.load { offset in
            precondition(offset == 41)
            return await withCheckedContinuation { pending = $0 }
        }
        await wait { pending != nil }
        visit(.liveAction, scope: live, cards: [third])
        await wait { !catalogs.current.isLoading }
        let liveLoader = catalogs.current
        liveLoader.classicOffset = 27
        visit(.recommendation, scope: nil, cards: [])
        precondition(catalogs.current === guess && guess.listID == guessID && guess.isLoading && guess.dramas == [first, second])
        visit(.comic, scope: comic, cards: [second, third])
        await wait { !catalogs.current.isLoading }
        pending?.resume(returning: DramaPage(dramas: [third], hasMore: true, nextOffset: 82))
        await wait { !guess.isLoading }
        precondition(catalogs.current.dramas == [second, third])
        visit(.liveAction, scope: live, cards: [])
        precondition(catalogs.current === liveLoader && liveLoader.classicOffset == 27)
        visit(.recommendation, scope: nil, cards: [])
        precondition(guess.dramas == [first, second, third] && guess.immersiveID == second.id && guess.classicOffset == 171)
        precondition(starts == [.recommendation: 1, .liveAction: 1, .comic: 1])
        guess.load { offset in
            precondition(offset == 82)
            return DramaPage(dramas: [], hasMore: false, nextOffset: 82)
        }
        await wait { !guess.isLoading }
        guess.load(reset: true) { offset in
            precondition(offset == 0)
            return DramaPage(dramas: [third], hasMore: false, nextOffset: 1)
        }
        await wait { !guess.isLoading }
        precondition(guess.listID != guessID && guess.dramas == [third] && guess.immersiveID == nil && guess.classicOffset == 0)

        catalogs.discard(.liveAction)
        catalogs.discard(.recommendation)
        precondition(catalogs.current !== guess && catalogs.current.needsInitialPage)
        catalogs.current.beginStartup()
        catalogs.select(.liveAction)
        precondition(catalogs.current !== liveLoader && catalogs.current.needsInitialPage)
        catalogs.select(.recommendation)
        precondition(catalogs.current.needsInitialPage, "A cancelled login wait blocked the next visit")
        print("PASS home channel round trips, background pagination, positions, refresh and owner changes")
    }

    static func main() async {
        await checkChannelSwitching()
        let loader = CatalogLoader()
        let first = drama("first"), second = drama("second"), third = drama("third")
        let failIfRequested: (Int) async throws -> DramaPage = { _ in
            preconditionFailure("Unexpected page request")
        }
        loader.beginStartup()
        loader.load(fetch: failIfRequested)
        loader.showStartupDelay()
        precondition(loader.isLoading && !loader.hasLoaded && !loader.hasMore && loader.error != nil)
        loader.hydrateStartupCache([first, second])
        loader.hydrateStartupCache([third])
        precondition(loader.dramas == [first] && loader.isLoading && !loader.hasLoaded && !loader.hasMore && loader.error == nil)
        loader.itemAppeared(first) { preconditionFailure("Cached card started pagination") }
        loader.load(fetch: failIfRequested)
        var failed = false
        loader.loadBehindStartupCache(onComplete: { failed = $0 == nil }) {
            throw URLError(.timedOut)
        }
        loader.loadBehindStartupCache { preconditionFailure("Duplicate initial request") }
        await wait { !loader.isLoading }
        precondition(failed && loader.hasLoaded && loader.error != nil && !loader.hasMore && loader.dramas == [first])
        loader.itemAppeared(first) { preconditionFailure("Retried automatically") }

        // The same owner retries at zero without losing the card currently playing.
        loader.load { offset in
            precondition(offset == 0)
            return DramaPage(dramas: [first, second, second], hasMore: true, nextOffset: 20)
        }
        precondition(loader.isLoading && loader.dramas == [first] && loader.error == nil)
        await wait { !loader.isLoading }
        precondition(loader.dramas == [first, second] && loader.hasMore)
        loader.loadBehindStartupCache { preconditionFailure("Replaced a completed page") }
        loader.itemAppeared(second) {
            loader.load { offset in
                precondition(offset == 20)
                throw URLError(.notConnectedToInternet)
            }
        }
        await wait { !loader.isLoading }
        precondition(loader.error != nil && loader.dramas == [first, second])
        loader.itemAppeared(second) { preconditionFailure("Repeated a failed page") }
        loader.load { offset in
            precondition(offset == 20)
            return DramaPage(dramas: [first, second], hasMore: true, nextOffset: 40)
        }
        await wait { !loader.isLoading }
        precondition(!loader.hasMore && loader.dramas == [first, second])
        loader.load(fetch: failIfRequested)

        let cached = CatalogLoader()
        cached.hydrateStartupCache([first])
        var requests = 0
        cached.loadBehindStartupCache {
            requests += 1
            return DramaPage(dramas: [requests == 1 ? first : second], hasMore: true, nextOffset: requests)
        }
        await wait { !cached.isLoading }
        precondition(requests == 2 && cached.dramas == [first, second] && cached.hasMore)
        cached.load { offset in
            precondition(offset == 2)
            return DramaPage(dramas: [third], hasMore: true, nextOffset: offset)
        }
        await wait { !cached.isLoading }
        precondition(!cached.hasMore && cached.dramas == [first, second, third])

        // A server that repeats the first card indefinitely must stop after one follow-up.
        let duplicate = CatalogLoader()
        duplicate.hydrateStartupCache([first])
        var repeats = 0
        duplicate.loadBehindStartupCache {
            repeats += 1
            precondition(repeats <= 2)
            return DramaPage(dramas: [first], hasMore: true, nextOffset: repeats)
        }
        await wait { !duplicate.isLoading }
        precondition(repeats == 2 && !duplicate.hasMore && duplicate.dramas == [first])
        duplicate.load(reset: true) { _ in DramaPage(dramas: [], hasMore: true, nextOffset: 5) }
        await wait { !duplicate.isLoading }
        precondition(duplicate.dramas.isEmpty && duplicate.hasLoaded && !duplicate.hasMore)
        duplicate.load(fetch: failIfRequested)

        let refresh = CatalogLoader()
        let live = HomeFeedScope(channel: .liveAction, owner: nil, historyKey: "anonymous")
        let comic = HomeFeedScope(channel: .comic, owner: nil, historyKey: "anonymous")
        let account = HomeFeedScope(channel: .comic, owner: UUID(), historyKey: "account:a")
        refresh.load(reset: true, scope: live) { _ in DramaPage(dramas: [first, second], hasMore: true, nextOffset: 5) }
        await wait { !refresh.isLoading }
        let originalID = refresh.listID
        refresh.immersiveID = second.id
        refresh.classicOffset = 120
        refresh.load(reset: true, scope: live) { offset in
            precondition(offset == 0)
            throw URLError(.timedOut)
        }
        precondition(refresh.dramas == [first, second], "Refreshing a channel erased the visible cards")
        await wait { !refresh.isLoading }
        precondition(refresh.dramas == [first, second] && refresh.canRetryChannel && !refresh.hasMore)
        precondition(refresh.listID == originalID && refresh.immersiveID == second.id && refresh.classicOffset == 120)
        refresh.itemAppeared(second) { preconditionFailure("Retried a failed refresh automatically") }
        refresh.load(scope: live) { offset in
            precondition(offset == 0)
            return DramaPage(dramas: [], hasMore: true, nextOffset: 7)
        }
        await wait { !refresh.isLoading }
        precondition(refresh.dramas == [first, second] && refresh.canRetryChannel && !refresh.hasMore)
        refresh.load(scope: live) { offset in
            precondition(offset == 0)
            return DramaPage(dramas: [first, first, third], hasMore: true, nextOffset: 11)
        }
        await wait { !refresh.isLoading }
        precondition(refresh.dramas == [first, third] && refresh.hasMore && refresh.error == nil)
        precondition(refresh.listID != originalID && refresh.immersiveID == nil && refresh.classicOffset == 0)
        refresh.load(scope: live) { offset in
            precondition(offset == 11)
            throw URLError(.timedOut)
        }
        await wait { !refresh.isLoading }
        precondition(refresh.hasMore && !refresh.canRetryChannel)
        refresh.load(scope: live) { offset in
            precondition(offset == 11)
            return DramaPage(dramas: [third, second], hasMore: false, nextOffset: 12)
        }
        await wait { !refresh.isLoading }
        precondition(refresh.dramas == [first, third, second])
        refresh.load(reset: true, scope: comic) { _ in DramaPage(dramas: [], hasMore: false, nextOffset: 0) }
        precondition(refresh.dramas.isEmpty)
        await wait { !refresh.isLoading }
        precondition(refresh.canRetryChannel && refresh.hasLoaded)
        refresh.load(scope: comic) { _ in DramaPage(dramas: [second], hasMore: false, nextOffset: 1) }
        await wait { !refresh.isLoading }
        precondition(refresh.dramas == [second] && !refresh.canRetryChannel)
        var stale: CheckedContinuation<DramaPage, Never>?
        refresh.load(reset: true, scope: comic, onSuccess: { _ in preconditionFailure("Published stale cards") }) { _ in
            await withCheckedContinuation { stale = $0 }
        }
        await wait { stale != nil }
        refresh.load(reset: true, scope: account) { _ in DramaPage(dramas: [third], hasMore: false, nextOffset: 1) }
        precondition(refresh.dramas.isEmpty)
        stale?.resume(returning: DramaPage(dramas: [first], hasMore: true, nextOffset: 3))
        await wait { !refresh.isLoading }
        precondition(refresh.dramas == [third] && refresh.homeScope == account)
        refresh.load(reset: true) { _ in DramaPage(dramas: [second], hasMore: false, nextOffset: 1) }
        precondition(refresh.dramas.isEmpty && refresh.homeScope == nil)
        await wait { !refresh.isLoading }
        print("PASS channel refresh retention, replacement, explicit retry and account isolation")

        // Simulate an old owner completing after the user switched feeds.
        let changed = CatalogLoader()
        changed.hydrateStartupCache([first])
        var pending: CheckedContinuation<DramaPage, Never>?
        changed.loadBehindStartupCache(onComplete: { _ in preconditionFailure("Published stale page") }) {
            await withCheckedContinuation { pending = $0 }
        }
        await wait { pending != nil }
        changed.load(reset: true) { _ in DramaPage(dramas: [third], hasMore: false, nextOffset: 1) }
        precondition(changed.dramas.isEmpty)
        pending?.resume(returning: DramaPage(dramas: [second], hasMore: true, nextOffset: 1))
        await wait { !changed.isLoading }
        precondition(changed.dramas == [third] && changed.error == nil)
        print("Catalog startup, retry, pagination and cancellation passed")
    }
}
