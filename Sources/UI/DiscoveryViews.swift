import SwiftUI
import UIKit

private struct CatalogColumns<Controls: View, Results: View>: View {
    let spacing: CGFloat
    var home: CatalogLoader?
    @ViewBuilder var controls: Controls
    @ViewBuilder var results: Results

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 640 || (geometry.size.width >= 600 && geometry.size.width > geometry.size.height)
            HStack(alignment: .top, spacing: 0) {
                if wide {
                    ScrollView {
                        VStack(alignment: .leading, spacing: spacing) { controls }
                            .padding(.horizontal, 16).padding(.vertical, 12)
                    }.frame(width: min(340, geometry.size.width * 0.44))
                    Divider()
                }
                let body = VStack(alignment: .leading, spacing: spacing) {
                    if !wide { controls }
                    results
                }
                .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 24)
                if let home {
                    // An anchor on the entire content moves by its excess height
                    // relative to the viewport. Keep the offset in points across
                    // pagination, even when the saved channel grew offscreen.
                    let key = home.listID
                    let offset = home.classicOffset
                    ScrollViewReader { proxy in
                        ScrollView {
                            body.id(key)
                                .onGeometryChange(for: CGFloat.self) { -$0.frame(in: .named(key)).minY } action: {
                                    if home.listID == key { home.classicOffset = max(0, $0) }
                                }
                                .background {
                                    GeometryReader { content in
                                        Color.clear.onAppear {
                                            let range = content.size.height - geometry.size.height
                                            guard offset > 0, range > 0 else { return }
                                            proxy.scrollTo(key, anchor: UnitPoint(x: 0.5, y: min(1, offset / range)))
                                        }
                                    }
                                }
                        }.coordinateSpace(name: key)
                    }.id(key)
                } else {
                    ScrollView { body }
                }
            }
        }
    }
}

extension View {
    /// Measure actual visibility, including the horizontal rankings. Lazy grids can create offscreen cells.
    @ViewBuilder func homeCardVisibility(_ id: String, viewport: CGRect?, update: ((String, CGPoint?) -> Void)?) -> some View {
        if let viewport, let update {
            self.onGeometryChange(for: CGPoint?.self) { geometry in
                let frame = geometry.frame(in: .global)
                return !frame.intersection(viewport).isEmpty ? frame.origin : nil
            } action: { update(id, $0) }
            .onDisappear { update(id, nil) }
        } else { self }
    }
}

private extension AppModel {
    func watchedEntry(for drama: Drama) -> LibraryEntry? {
        guard let entry = progress(for: drama.id),
              !entry.episodeID.isEmpty || entry.episodeIndex > 1 || entry.position > 0 || entry.completed else { return nil }
        return entry
    }
}

/// Include positions so scrolling with the same cards on screen restarts the delay.
private struct HomeExposureEffect: ViewModifier {
    let pager: GuessPager?
    let ids: [String]
    var positions: [String: CGPoint] = [:]
    var cards: [Drama] = []
    @State private var scores = [String: Double]()
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("hasChosenTheme") private var hasChosenTheme = false
    @ObservedObject private var account = AccountService.shared

    private struct Target: Equatable {
        let pager: ObjectIdentifier
        let ids: [String]
        let positions: [String: CGPoint]
    }

    private var target: Target? {
        guard let pager, !ids.isEmpty, scenePhase == .active, hasChosenTheme,
              model.tabSelection.index == 0, model.playback == nil,
              model.openingDramaID == nil, model.openError == nil,
              account.guessOwner == pager.owner, account.guessHistoryKey == pager.historyKey else { return nil }
        return Target(pager: ObjectIdentifier(pager), ids: ids, positions: positions)
    }

    func body(content: Content) -> some View {
        let current = target
        return content.environment(\.homeScores, scores).task(id: current) {
            guard let current, let pager else { return }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled, current == target else { return }
            await pager.visible(current.ids)
            // Immersive playback already has its own detail. Classic grids share one batch after scrolling stops.
            guard !cards.isEmpty else { return }
            let visible = Set(current.ids)
            let missing = cards.filter { visible.contains($0.id) && $0.score == nil && scores[$0.id] == nil }
            guard !missing.isEmpty, let ratings = try? await DramaAPI.shared.homeRatings(for: missing),
                  !Task.isCancelled, current == target else { return }
            if scores.count > 200 { scores = scores.filter { visible.contains($0.key) } }
            scores.merge(ratings) { _, new in new }
        }
    }
}

private struct RecommendationPreloadEffect: ViewModifier {
    let candidate: Drama?
    var recent: RecentFeedPreviews?
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var account = AccountService.shared
    @Environment(\.scenePhase) private var scenePhase

    private struct Target: Equatable {
        let card: Drama
        let owner: String?
        let quality: String
        let resume: LibraryEntry?
    }

    private var target: Target? {
        guard let candidate, model.preloadRecommend, scenePhase == .active, model.tabSelection.index == 0,
              model.playback == nil, model.openingDramaID == nil else { return nil }
        return Target(card: candidate, owner: account.historyOwner, quality: model.playbackQuality,
                      resume: model.watchedEntry(for: candidate))
    }

    func body(content: Content) -> some View {
        let target = target
        return content.task(id: target) {
            guard let target else { return }
            // Avoid starting a lookup for every card passed during a fling.
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, model.preloadRecommend, model.tabSelection.index == 0,
                  account.historyOwner == target.owner, model.playbackQuality == target.quality,
                  model.playback == nil else { return }
            await model.recommendationPreloads.request(target.card, owner: target.owner, quality: target.quality,
                                                 resume: target.resume, recent: recent)
        }
    }
}

private extension HomeChannel {
    /// Reserve the selected title's width so the other buttons stay put as this title grows.
    func label(selected: Bool, selectedSize: CGFloat) -> some View {
        Text(title)
            .font(.system(size: selectedSize, weight: selected ? .bold : .medium))
            .fixedSize()
            .scaleEffect(selected ? 1 : 15 / selectedSize, anchor: .bottom)
    }
}

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var account = AccountService.shared
    @StateObject private var catalogs = HomeCatalogs()
    private var loader: CatalogLoader { catalogs.current }
    private var feed: HomeChannel { catalogs.channel }
    @State private var pagers = [HomeChannel: GuessPager]()
    @State private var loadedRecommendationOwners = Set<String>()
    @State private var homeViewport = CGRect.zero
    @State private var visibleCards = [String: CGPoint]()
    @State private var lastViewedGuessID: String?
    @State private var startupTask: Task<Void, Never>?
    @Namespace private var homeTabNamespace
    private var recentHistory: [LibraryEntry] { library.visibleHistory(owner: account.historyOwner, cloud: account.history) }
    private var gridDramas: [Drama] {
        let featuredCount = model.theme == .warm ? 1 : model.theme == .cards ? min(5, max(0, loader.dramas.count - 1)) : 0
        return Array(loader.dramas.dropFirst(featuredCount))
    }

    private var lastVisible: Int? { loader.dramas.lastIndex { visibleCards[$0.id] != nil } }
    private var nextClassicCard: Drama? {
        guard let lastVisible, loader.dramas.indices.contains(lastVisible + 1) else { return nil }
        return loader.dramas[lastVisible + 1]
    }

    private var visibilityChanged: (String, CGPoint?) -> Void {
        let source = loader
        return { id, position in
            guard source === loader else { return }
            visibleCards[id] = position
        }
    }

    private func prefetchClassic() {
        guard let lastVisible else { return }
        loader.itemAppeared(loader.dramas[lastVisible]) { load() }
    }

    var body: some View {
        Group {
            if model.appearance == .immersive {
                ImmersiveFeed(catalogs: catalogs, selectChannel: selectChannel, pager: pagers[feed],
                              load: { load(reset: $0) }, onViewed: { onGuessViewed($0) }).toolbar(.hidden, for: .navigationBar)
            } else {
                classicHome.appBackground(model.appearance).tabRoot(model.appearance)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { homeViewport = $0 }
                    .onChange(of: lastVisible) { _ in prefetchClassic() }
                    .onChange(of: loader.isLoading) { if !$0 { prefetchClassic() } }
                    .modifier(RecommendationPreloadEffect(candidate: nextClassicCard))
                    .modifier(HomeExposureEffect(pager: pagers[feed],
                        ids: loader.dramas.compactMap { visibleCards[$0.id] != nil ? $0.id : nil },
                        positions: visibleCards, cards: loader.dramas))
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard loader.needsInitialPage else { return }
            if feed == .recommendation { startInitialGuessLoad() }
            else { load(reset: true) }
        }
        .onChange(of: account.historyOwner) { _ in model.recommendationPreloads.clear() }
        .onChange(of: account.guessOwner) { _ in accountDidChange() }
        .onChange(of: account.guessHistoryKey) { _ in accountDidChange() }
    }

    private func selectChannel(_ channel: HomeChannel) {
        guard channel != feed else { return }
        startupTask?.cancel()
        visibleCards.removeAll()
        model.recommendationPreloads.clear()
        catalogs.select(channel)
        if loader.needsInitialPage { load(reset: true) }
    }

    private func accountDidChange() {
        let stale = pagers.filter { $0.value.owner != account.guessOwner || $0.value.historyKey != account.guessHistoryKey }
        if stale[.recommendation] != nil { lastViewedGuessID = nil }
        for channel in stale.keys {
            catalogs.discard(channel)
            pagers.removeValue(forKey: channel)
        }
        if stale[feed] != nil { load(reset: true) }
    }

    private var refreshButton: some View {
        Button { load(reset: true) } label: { HeaderIcon(symbol: "arrow.clockwise") }.buttonStyle(.plain).accessibilityLabel("刷新首页")
    }

    private var classicHome: some View {
        CatalogColumns(spacing: 22, home: loader) {
            HStack(spacing: 10) {
                Image("BrandLogo").resizable().scaledToFit().frame(width: 40, height: 40).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) { Text("有个果").font(.title2.bold()).foregroundStyle(model.appearance.ink); Text("好故事，随时接着看").font(.caption).foregroundStyle(model.appearance.muted) }
                Spacer()
                refreshButton
            }
            SearchEntry()
            if let first = loader.dramas.first, model.appearance == .warm {
                featured(first).homeCardVisibility(first.id, viewport: homeViewport, update: visibilityChanged)
            }
            if !recentHistory.isEmpty { continueWatching }
        } results: {
            feedSelector
            if model.appearance == .cards && !loader.dramas.isEmpty {
                ranking
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: model.appearance == .warm ? 104 : 145), spacing: 12)], alignment: .leading, spacing: 20) {
                ForEach(gridDramas) { drama in
                    NavigationLink { DetailView(drama: drama) } label: { DramaPoster(drama: drama) }
                        .buttonStyle(.plain).accessibilityIdentifier("home.grid.\(drama.id)")
                        .homeCardVisibility(drama.id, viewport: homeViewport, update: visibilityChanged)
                }
            }
            if loader.dramas.isEmpty && !loader.isLoading && loader.error == nil { EmptyStateView(symbol: "sparkles.tv", title: "这一页暂时没有剧集", message: "可以刷新，或切换上方的内容类型。") }
            LoadMoreView(loader: loader) { load(reset: loader.dramas.isEmpty) }
        }.refreshable { load(reset: true) }
    }

    private var feedSelector: some View {
        ScrollViewReader { proxy in
            feedSelectorScroll.onAppear {
                proxy.scrollTo(feed, anchor: .trailing)
            }
        }
    }

    private var feedSelectorScroll: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 20) {
                ForEach(HomeChannel.allCases, id: \.self) { channel in
                    let selected = feed == channel
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            selectChannel(channel)
                        }
                    } label: {
                        VStack(spacing: 5) {
                            channel.label(selected: selected, selectedSize: 16.5)
                                .foregroundStyle(selected ? model.appearance.ink : model.appearance.muted)
                            ZStack {
                                Capsule().fill(Color.clear).frame(width: 28, height: 2.5)
                                if selected {
                                    Capsule()
                                        .fill(model.appearance.accent)
                                        .frame(width: 28, height: 2.5)
                                        .matchedGeometryEffect(id: "classicHomeTabIndicator", in: homeTabNamespace)
                                }
                            }
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("home.channel.\(channel.rawValue)")
                    .id(channel)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func featured(_ drama: Drama) -> some View {
        NavigationLink { DetailView(drama: drama) } label: {
            ZStack(alignment: .bottomLeading) {
                AsyncImage(url: URL(string: drama.coverURL)) { image in image.resizable().scaledToFill() } placeholder: { model.appearance.soft }
                    .frame(height: 210).frame(maxWidth: .infinity).clipped()
                LinearGradient(colors: [.clear, .black.opacity(0.86)], startPoint: .top, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("今日推荐").font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.85))
                        SeriesScoreBadge(drama: drama)
                    }
                    Text(drama.title).font(.title3.bold()).foregroundStyle(.white).lineLimit(2)
                    HStack { Text(drama.episodeCount > 0 ? "全 \(drama.episodeCount) 集" : "精彩短剧").font(.caption).foregroundStyle(.white.opacity(0.8)); Spacer(); Button { model.play(drama) } label: { Label("立即播放", systemImage: "play.fill").font(.caption.bold()).padding(.horizontal, 13).padding(.vertical, 10).background(.white, in: Capsule()).foregroundStyle(Color(hex: 0xA9341F)) }.buttonStyle(.plain) }
                }.padding(18)
            }.frame(height: 210).clipShape(RoundedRectangle(cornerRadius: 20))
                // The scaled poster extends past its crop. Keep taps on the channels below it.
                .contentShape(RoundedRectangle(cornerRadius: 20))
        }.buttonStyle(.plain).accessibilityIdentifier("home.featured.\(drama.id)")
    }

    private var continueWatching: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { SectionHeading(title: "继续观看", subtitle: account.historyOwner == nil ? "本机" : ""); NavigationLink("全部") { PlayHistoryView() }.font(.caption).foregroundStyle(model.appearance.muted) }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Array(recentHistory.prefix(8))) { entry in
                        Button { model.play(entry.drama, resume: entry) } label: {
                            HStack(spacing: 11) {
                                PosterView(drama: entry.drama, ratio: 0.8).frame(width: 57)
                                VStack(alignment: .leading, spacing: 7) { Text(entry.drama.title).font(.subheadline.weight(.semibold)).foregroundStyle(model.appearance.ink).lineLimit(2); Text(entry.progressLabel ?? "").font(.caption).foregroundStyle(model.appearance.muted); Label(entry.seriesCompleted ? "重看末集" : "接着看", systemImage: "play.fill").font(.caption.weight(.semibold)).foregroundStyle(model.appearance.accent) }.frame(maxWidth: .infinity, alignment: .leading)
                            }.padding(12).frame(width: 264).background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 16))
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var ranking: some View {
        let topDramas = Array(loader.dramas.prefix(5))
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 6) {
                Image(systemName: feed == .recommendation ? "sparkles" : "list.number")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(model.appearance.accent)
                SectionHeading(title: feed == .recommendation ? "为你推荐" : feed.title, subtitle: feed == .recommendation ? "猜你喜欢" : "")
            }
            EditorialRankPosterStrip(dramas: topDramas, cardWidth: 104, showEpisodeBadge: true, identifierPrefix: "home.ranking",
                                     homeViewport: homeViewport, onVisibility: visibilityChanged)
        }
    }

    private func startInitialGuessLoad() {
        startupTask?.cancel()
        let selected = feed
        loader.beginStartup()
        startupTask = Task {
            // A slow login must not start an anonymous feed that immediately gets replaced.
            if !(await account.waitForInitialVerificationIfNeeded(timeout: 4)) {
                guard !Task.isCancelled, feed == selected else { return }
                loader.showStartupDelay()
                await account.waitForInitialVerificationIfNeeded(timeout: nil)
            }
            guard !Task.isCancelled, feed == selected else { return }
            let owner = account.guessOwner
            let historyKey = account.guessHistoryKey
            guard selected == .recommendation else { load(reset: true); return }
            let cached = await RecommendationHistory.shared.recentHomeDramas(for: historyKey)
            guard !Task.isCancelled, feed == selected else { return }
            guard account.guessOwner == owner, account.guessHistoryKey == historyKey else {
                startInitialGuessLoad()
                return
            }
            guard !cached.isEmpty else { load(reset: true); return }
            loader.hydrateStartupCache(cached)
            let pager = makeGuessPager(channel: selected, owner: owner, historyKey: historyKey)
            pagers[selected] = pager
            loader.loadBehindStartupCache(onComplete: { combined in
                if let combined { persistUnviewedHomeCache(historyKey: historyKey, dramas: combined) }
            }) {
                try await pager.next()
            }
        }
    }

    private func makeGuessPager(channel: HomeChannel, owner: UUID?, historyKey: String) -> GuessPager {
        let previous = pagers[channel]
        let firstLoad = channel == .recommendation && loadedRecommendationOwners.insert(historyKey).inserted
        return GuessPager(owner: owner, channel: channel, previous: previous,
            history: .shared, historyKey: historyKey, restoreCheckpoint: firstLoad,
            pullRefresh: previous != nil, fallbackOldestOnEmpty: true,
            onImpressions: { impressions in
                Task { @MainActor in
                    guard AccountService.shared.guessOwner == owner else { return }
                    await AccountService.shared.reportRecommendationImpressions(owner: owner, impressions: impressions)
                }
            },
            catalogue: { offset, hints in
                try await DramaAPI.shared.home(feed: channel.rawValue, offset: offset, recentIDs: hints)
            },
            fetch: { cursor in try await AccountService.shared.guessBatch(owner: owner, cursor: cursor) },
            direct: { cursor in try await AccountService.shared.guessBatch(owner: owner, cursor: cursor, direct: true) }
        )
    }

    private func onGuessViewed(_ dramaID: String) {
        guard feed == .recommendation, !dramaID.isEmpty, dramaID != lastViewedGuessID,
              let pager = pagers[feed], pager.owner == account.guessOwner,
              pager.historyKey == account.guessHistoryKey,
              loader.dramas.contains(where: { $0.id == dramaID }) else { return }
        lastViewedGuessID = dramaID
        guard loader.dramas.count > 1 else { return }
        persistUnviewedHomeCache(historyKey: pager.historyKey, dramas: loader.dramas)
    }

    private func persistUnviewedHomeCache(historyKey: String, dramas: [Drama]) {
        guard !dramas.isEmpty else { return }
        let toCache: [Drama]
        if let viewedID = lastViewedGuessID, let idx = dramas.firstIndex(where: { $0.id == viewedID }), idx < dramas.count - 1 {
            toCache = Array(dramas[(idx + 1)...].prefix(RecommendationHistory.homeCacheLimit))
        } else {
            toCache = Array(dramas.prefix(RecommendationHistory.homeCacheLimit))
        }
        guard !toCache.isEmpty else { return }
        Task { await RecommendationHistory.shared.rememberHomeDramas(toCache, for: historyKey) }
    }

    private func load(reset: Bool = false) {
        let selected = feed
        if reset {
            model.recommendationPreloads.clear()
            if selected == .recommendation { lastViewedGuessID = nil }
            startupTask?.cancel()
            if account.awaitingInitialVerification {
                startInitialGuessLoad()
                return
            }
        }
        let owner = account.guessOwner
        let historyKey = account.guessHistoryKey
        let scope = selected == .recommendation ? nil : HomeFeedScope(channel: selected, owner: owner, historyKey: historyKey)
        let sameChannel = scope != nil && scope == loader.homeScope
        let restart = reset || loader.homeScope != scope || pagers[selected]?.owner != owner || pagers[selected]?.historyKey != historyKey
        if restart {
            if !sameChannel { visibleCards.removeAll() }
            // The pager from an empty first page still owns the continuation for retry.
            if !sameChannel || !loader.canRetryChannel || pagers[selected] == nil {
                pagers[selected] = makeGuessPager(channel: selected, owner: owner, historyKey: historyKey)
            }
        }
        guard let pager = pagers[selected] else { return }
        loader.load(reset: restart, scope: scope, onSuccess: { dramas in
            if selected == .recommendation { persistUnviewedHomeCache(historyKey: historyKey, dramas: dramas) }
        }) { _ in try await pager.next() }
    }
}

/// 沉浸暗场首页：一屏一部，上下滑动切换（对齐 Android ImmersiveHome）。
private struct ImmersiveFeed: View {
    private struct PreviewDiscussion {
        var id = UUID()
        let drama: Drama
        let episodeID: String?
        var episode: Episode?
        var error: String?
    }

    // onChange can run a closure from the previous render. Resolve both the
    // visible channel and the preview's card from the same live selection.
    @ObservedObject var catalogs: HomeCatalogs
    private var loader: CatalogLoader { catalogs.current }
    private var feed: HomeChannel { catalogs.channel }
    let selectChannel: (HomeChannel) -> Void
    let pager: GuessPager?
    let load: (Bool) -> Void
    let onViewed: (String) -> Void
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var displayedFeed = HomeChannel.preferred
    private var current: String? { loader.immersiveID ?? loader.dramas.first?.id }
    private var pageSelection: Binding<String?> {
        // A disappearing scroll view can still publish its old position.
        let list = loader
        let listID = list.listID
        return Binding(get: { list.immersiveID ?? list.dramas.first?.id }, set: { id in
            guard let id, catalogs.current === list, list.listID == listID else { return }
            if list.immersiveID != id { list.immersiveID = id }
        })
    }
    @State private var isPaging = false
    @GestureState private var dragging = false
    @State private var legacyDetail: Drama?
    @State private var discussion: PreviewDiscussion?
    @Namespace private var immersiveTabNamespace
    @StateObject private var preview = FeedPreview(library: .shared)
    @ObservedObject private var account = AccountService.shared
    @State private var visible = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let topBarControlHeight: CGFloat = 44
    private static let topBarTopPadding: CGFloat = 2

    var body: some View {
        GeometryReader { outer in
            let insets = outer.safeAreaInsets
            let layout = EpisodeCommentsLayout(in: outer, visible: discussion != nil)
            ZStack(alignment: .top) {
                Color.black
                if loader.dramas.isEmpty {
                    placeholder.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let size = CGSize(width: outer.size.width + insets.leading + insets.trailing,
                                      height: outer.size.height + insets.top + insets.bottom)
                    // Keep the pager's snap distance unchanged. Only the picture gives way to comments.
                    // A fixed-height child in a centered safe-area frame can expose the
                    // following card by half the home indicator inset after rotation.
                    Color.black.overlay(alignment: .topLeading) {
                        pages(size: size, insets: insets, stage: layout.stage)
                            .id(loader.listID)
                            .frame(width: size.width, height: size.height)
                            .allowsHitTesting(discussion == nil)
                            .accessibilityHidden(discussion != nil)
                            .accessibilityIdentifier("immersive_feed")
                    }
                    .clipped()
                    if discussion == nil, isLast || loader.canRetryChannel, let banner {
                        endBanner(banner).padding(.top, insets.top + 64)
                    }
                }
            }
            .ignoresSafeArea(.container)
            .frame(width: outer.size.width, height: outer.size.height)
            .overlay(alignment: .topLeading) {
                if discussion != nil {
                    // Tapping the preview closes comments without toggling playback (#86).
                    Button(action: closeComments) { Color.clear.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .frame(width: layout.stage.width, height: layout.stage.height)
                        .accessibilityLabel("关闭评论")
                        .accessibilityIdentifier("immersive.commentVideo")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let discussion {
                    commentsDrawer(discussion, side: layout.side)
                        .frame(width: layout.drawer.width, height: layout.drawer.height)
                        .transition(layout.transition)
                        .task(id: discussion.id) { await loadCommentsEpisode(discussion) }
                }
            }
            .overlay(alignment: .top) {
                // Keep interactive controls in the safe area above the full-screen pager.
                if discussion == nil {
                    topBar
                        .opacity(preview.holding ? 0.14 : 1)
                        .animation(.easeOut(duration: 0.2), value: preview.holding)
                }
            }
        }
        .toolbar(discussion == nil ? .automatic : .hidden, for: .tabBar)
        .modifier(RecommendationPreloadEffect(candidate: nextRecommendation, recent: preview.recent))
        .modifier(HomeExposureEffect(pager: pager, ids: settledCards))
        .task(id: nearbyIDs) { await preview.frames.warm(nearbyIDs) }
        .onChange(of: loader.isLoading) { if !$0 { prefetch() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            preview.recent.clearMedia()
        }
        .onChange(of: current) { id in
            if let discussion {
                guard let id else { return }
                if discussion.drama.id != id { closeComments() }
            }
            prefetch()
            settlePreview()
        }
        .onChange(of: isPaging || dragging) { moving in
            if !moving { settlePreview() }
        }
        .onChange(of: currentHistory) { _ in
            if visible && !preview.rendered && !preview.failed && !isPaging && !dragging { syncPreview() }
        }
        .onChange(of: loader.listID) { _ in
            closeComments()
            if displayedFeed == feed { preview.resetFeed() }
            displayedFeed = feed
            isPaging = false
            if let current { onViewed(current) }
            prefetch()
            syncPreview()
        }
        .onChange(of: account.historyOwner) { _ in closeComments(); preview.resetFeed(); syncPreview() }
        .onChange(of: model.playbackQuality) { _ in preview.resetFeed(); syncPreview() }
        .onAppear { displayedFeed = feed; visible = true; model.feedOnScreen = true; syncPreview(); prefetch() }
        .onDisappear {
            discussion = nil; visible = false; model.feedOnScreen = false
            model.refreshSystemAppearance(); syncPreview()
        }
        .onChange(of: model.playback?.id) { playbackID in
            if playbackID != nil {
                closeComments()
                if model.playback?.feedHandoff == nil { preview.stop() }
                else { syncPreview() }
            } else if visible {
                // The cover binding can clear before the feed's onAppear.
                syncPreview()
            }
        }
        .onChange(of: scenePhase) { phase in
            syncPreview(phase: phase)
            if phase == .background { preview.frames.clear(); preview.recent.clearMedia() }
        }
        .onReceive(preview.seasonEnded) { finale in
            guard canContinuePreview(finale.drama) else { return }
            preview.prepareNextSeason(after: finale, app: model) { next in
                guard canContinuePreview(finale.drama) else { return }
                preview.leavePage()
                model.play(next)
            }
        }
        .onReceive(preview.autoAdvance) { event in
            guard canContinuePreview(event.detail.drama) else { return }
            model.play(event.detail, resume: event.completed, recordsLocalHistory: true, feedPreview: preview)
        }
        .navigationDestination(isPresented: Binding(get: { legacyDetail != nil }, set: { if !$0 { legacyDetail = nil } })) {
            if let legacyDetail { DetailView(drama: legacyDetail) }
        }
    }

    @ViewBuilder private func pages(size: CGSize, insets: EdgeInsets, stage: CGSize) -> some View {
        if #available(iOS 17, *) {
            let pager = ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(Array(loader.dramas.enumerated()), id: \.element.id) { index, drama in
                        page(drama, index: index, size: size, insets: insets, stage: stage).id(drama.id)
                    }
                }.scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollIndicators(.hidden)
            .scrollDisabled(discussion != nil)
            // Keep the current page whole when the device folds or unfolds.
            .scrollPosition(id: pageSelection, anchor: .top)
            // A new ScrollView can initially report its first cell before the
            // scrollPosition binding has moved it to the saved card.
            let saved = loader.immersiveID
            ScrollViewReader { proxy in
                Group {
                    if #available(iOS 18, *) {
                        pager.onScrollPhaseChange { _, phase in isPaging = phase != .idle }
                    } else {
                        pager.simultaneousGesture(DragGesture().updating($dragging) { _, dragging, _ in dragging = true })
                    }
                }
                .onAppear {
                    guard let saved, saved != loader.dramas.first?.id else { return }
                    withAnimation(nil) { proxy.scrollTo(saved, anchor: .top) }
                }
            }
        } else {
            LegacyImmersivePager(dramas: loader.dramas, current: pageSelection, isPaging: $isPaging, pagingLocked: discussion != nil) { index, drama in
                page(drama, index: index, size: size, insets: insets, stage: stage,
                     openDetail: { legacyDetail = drama })
                    .environmentObject(model)
                    .environmentObject(library)
                    .environment(\.colorScheme, colorScheme)
                    .ignoresSafeArea()
            }
        }
    }

    private func page(_ drama: Drama, index: Int, size: CGSize, insets: EdgeInsets, stage: CGSize,
                      openDetail: (() -> Void)? = nil) -> some View {
        let commentsOpen = discussion?.drama.id == drama.id
        // Keep the preview above the tab bar and centered inside the visible area on a split display.
        let picture = commentsOpen ? stage : CGSize(width: max(0, size.width - insets.leading - insets.trailing),
                                                   height: max(0, size.height - insets.bottom))
        let gestureTopInset = insets.top + Self.topBarControlHeight + Self.topBarTopPadding
        return ImmersivePage(drama: drama, index: index, insets: insets, roomy: size.height >= 640, wide: size.width >= 600,
                             preview: preview, frames: preview.frames, preloadEnabled: true,
                             gestureTopInset: gestureTopInset, openDetail: openDetail, commentsOpen: commentsOpen, pictureSize: picture,
                             isCurrent: { isCurrentPage(drama) }, openComments: { showComments(drama) })
            .frame(width: size.width, height: size.height)
            .clipped()
    }

    private func showComments(_ drama: Drama) {
        guard discussion == nil, isCurrentPage(drama) else { return }
        preview.endHold()
        let episodeID = preview.dramaID == drama.id ? preview.episodeID : nil
        let episode = preview.detail?.episodes.first { $0.id == episodeID }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            discussion = PreviewDiscussion(drama: drama, episodeID: episodeID, episode: episode)
        }
    }

    private func closeComments() {
        guard discussion != nil else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { discussion = nil }
    }

    private func canContinuePreview(_ drama: Drama) -> Bool {
        model.autoNext && model.openingDramaID == nil && discussion == nil && !isPaging && !dragging
            && isCurrentPage(drama)
    }

    private func isCurrentPage(_ drama: Drama) -> Bool {
        visible && scenePhase == .active && model.playback == nil
            && model.theme == .immersive && model.tabSelection.index == 0
            && loader.dramas.indices.contains(index) && loader.dramas[index].id == drama.id
    }

    private func loadCommentsEpisode(_ request: PreviewDiscussion) async {
        guard request.episode == nil, isCurrentPage(request.drama) else { return }
        do {
            let detail = try await DramaAPI.shared.detail(drama: request.drama)
            try Task.checkCancellation()
            guard discussion?.id == request.id, isCurrentPage(request.drama) else { return }
            let episode = request.episodeID.flatMap { id in detail.episodes.first { $0.id == id } }
                ?? model.progress(for: request.drama.id)?.resumeIndex(in: detail.episodes).map { detail.episodes[$0] }
                ?? detail.episodes.first
            guard detail.drama.id == request.drama.id, let episode else {
                throw HGError.message("暂时没有可查看评论的试播分集。")
            }
            discussion?.episode = episode
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, discussion?.id == request.id, isCurrentPage(request.drama) else { return }
            discussion?.error = friendlyError(error)
        }
    }

    @ViewBuilder private func commentsDrawer(_ request: PreviewDiscussion, side: Bool) -> some View {
        if let episode = request.episode {
            EpisodeCommentsPanel(seriesID: request.drama.id, episodeID: episode.id, episodeNumber: episode.index,
                                 side: side, onClose: closeComments)
        } else {
            EpisodeCommentsDrawer(side: side, canRefresh: request.error != nil, onRefresh: retryCommentsEpisode, onClose: closeComments) {
                Group {
                    if let error = request.error {
                        EpisodeCommentsLoadFailure(message: error, onRetry: retryCommentsEpisode)
                    } else {
                        ProgressView("正在获取试播分集…")
                    }
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func retryCommentsEpisode() {
        discussion?.error = nil
        discussion?.id = UUID()
    }

    private var currentHistory: FeedWatchPoint? {
        guard !preview.rendered, loader.dramas.indices.contains(index) else { return nil }
        return model.watchedEntry(for: loader.dramas[index]).map(FeedWatchPoint.init)
    }

    private var settledCards: [String] {
        guard visible, !isPaging, !dragging, discussion == nil, legacyDetail == nil,
              let current, loader.dramas.indices.contains(index), loader.dramas[index].id == current else { return [] }
        return [current]
    }

    private func settlePreview() {
        guard !isPaging, !dragging, let current else { return }
        onViewed(current)
        syncPreview()
    }

    private func syncPreview(phase: ScenePhase? = nil) {
        // The iOS 16 onChange closure can still capture the previous phase when cached cards load at launch.
        guard (phase ?? scenePhase) == .active, model.theme == .immersive else { preview.stop(); return }
        if model.playback != nil {
            preview.suspendForFullPlayer()
        } else if !visible || model.tabSelection.index != 0 {
            preview.leavePage()
            model.recommendationPreloads.clear()
        } else if loader.dramas.indices.contains(index) {
            let drama = loader.dramas[index]
            preview.play(drama, resume: model.watchedEntry(for: drama),
                         recommendations: model.recommendationPreloads)
        } else {
            preview.waitForChannel()
        }
    }

    private var index: Int { current.flatMap { id in loader.dramas.firstIndex { $0.id == id } } ?? 0 }
    private var isLast: Bool { index >= loader.dramas.count - 1 }

    private var nextRecommendation: Drama? {
        guard visible, !isPaging, !dragging, discussion == nil,
              preview.rendered, !preview.failed, loader.dramas.indices.contains(index + 1),
              loader.dramas[index].id == preview.dramaID else { return nil }
        return loader.dramas[index + 1]
    }

    private var nearbyIDs: [String] {
        guard visible, scenePhase == .active, model.playback == nil else { return [] }
        let center = index
        return [center, center - 1, center + 1, center - 2, center + 2].compactMap {
            loader.dramas.indices.contains($0) ? loader.dramas[$0].id : nil
        }
    }

    private func prefetch() {
        guard visible, model.playback == nil, model.tabSelection.index == 0 else { return }
        let index = self.index
        loader.preloadCovers(after: index)
        if index >= loader.dramas.count - 3 && loader.hasMore && loader.error == nil && !loader.isLoading { load(false) }
    }

    private var topBar: some View {
        HStack(spacing: 0) {
            Button { load(true) } label: { topBarIcon("arrow.clockwise") }
                .accessibilityLabel("刷新首页")
            ViewThatFits(in: .horizontal) {
                channelButtons.fixedSize(horizontal: true, vertical: false)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        channelButtons
                    }
                    .onAppear { proxy.scrollTo(feed, anchor: .trailing) }
                }
            }
            .frame(maxWidth: .infinity)
            if !loader.dramas.isEmpty {
                PlaybackSoundButton(identifier: "immersive.sound", icon: topBarIcon)
            }
            NavigationLink { SearchView() } label: { topBarIcon("magnifyingglass") }
                .accessibilityLabel("搜索")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.top, Self.topBarTopPadding)
    }

    private var channelButtons: some View {
        HStack(spacing: 12) {
            ForEach(HomeChannel.allCases, id: \.self) { channel in
                let selected = feed == channel
                Button {
                    guard !selected else { return }
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                        selectChannel(channel)
                    }
                } label: {
                    VStack(spacing: 4) {
                        channel.label(selected: selected, selectedSize: 17)
                            .foregroundStyle(.white.opacity(selected ? 1 : 0.72))
                            .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
                        ZStack {
                            Capsule().fill(Color.clear).frame(width: 18, height: 3)
                            if selected {
                                Capsule()
                                    .fill(Color(hex: 0xFF805F))
                                    .frame(width: 18, height: 3)
                                    .matchedGeometryEffect(id: "immersiveTabIndicator", in: immersiveTabNamespace)
                            }
                        }
                    }
                    .frame(minWidth: Self.topBarControlHeight, minHeight: Self.topBarControlHeight)
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("home.channel.\(channel.rawValue)")
                .id(channel)
            }
        }
    }

    private func topBarIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .semibold))
            .frame(width: Self.topBarControlHeight, height: Self.topBarControlHeight)
            .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
            .contentShape(Rectangle())
    }

    @ViewBuilder private var placeholder: some View {
        if loader.isLoading || !loader.hasLoaded {
            HStack(spacing: 12) {
                ProgressView().tint(.white)
                Text(loader.error ?? "正在加载\(feed.title)…").font(.subheadline).foregroundStyle(.white.opacity(0.8))
            }.padding(24)
        } else {
            VStack(spacing: 12) {
                Text(loader.error ?? "这一组暂时没有剧集").font(.subheadline).foregroundStyle(.white).multilineTextAlignment(.center)
                Button("重新加载") { load(true) }.buttonStyle(.bordered).tint(.white)
            }.padding(24)
        }
    }

    private var banner: (String, String?, () -> Void)? {
        if loader.isLoading { return (loader.error ?? "正在加载更多…", nil, {}) }
        if let error = loader.error { return (error, "重试", { load(false) }) }
        if !loader.hasMore { return ("已经看到最后一部了", "刷新", { load(true) }) }
        return nil
    }

    private func endBanner(_ banner: (String, String?, () -> Void)) -> some View {
        HStack(spacing: 4) {
            Text(banner.0).font(.footnote).foregroundStyle(.white).lineLimit(2).padding(.vertical, 8)
            if let action = banner.1 { Button(action, action: banner.2).font(.footnote.weight(.semibold)).foregroundStyle(Color(hex: 0xFFC56B)) }
        }.padding(.leading, 16).padding(.trailing, banner.1 == nil ? 16 : 8).frame(minHeight: 40)
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 20)).padding(.horizontal, 24)
    }
}

/// UIKit supplies vertical paging on iOS 16. Only the current and adjacent cards are hosted.
private struct LegacyImmersivePager<Page: View>: UIViewControllerRepresentable {
    let dramas: [Drama]
    @Binding var current: String?
    @Binding var isPaging: Bool
    let pagingLocked: Bool
    let page: (Int, Drama) -> Page

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .vertical, options: nil)
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        controller.view.backgroundColor = .black
        updatePagingLock(in: controller)
        context.coordinator.showCurrentPage(in: controller)
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        updatePagingLock(in: controller)
        context.coordinator.showCurrentPage(in: controller)
    }

    private func updatePagingLock(in controller: UIPageViewController) {
        for case let scroll as UIScrollView in controller.view.subviews { scroll.isScrollEnabled = !pagingLocked }
    }

    @MainActor final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: LegacyImmersivePager
        private var swipingFrom: String?
        private var firstDramaAtSwipe: String?

        init(_ parent: LegacyImmersivePager) { self.parent = parent }

        func showCurrentPage(in controller: UIPageViewController) {
            guard swipingFrom == nil, !parent.dramas.isEmpty else { return }
            let index = parent.dramas.firstIndex { $0.id == parent.current } ?? 0
            let drama = parent.dramas[index]
            if let visible = controller.viewControllers?.first as? HostingPage, visible.dramaID == drama.id {
                visible.rootView = parent.page(index, drama)
                let nextID = parent.dramas.dropFirst(index + 1).first?.id
                if visible.nextDramaID != nextID {
                    // The data source may have already reported the end before more recommendations loaded.
                    visible.nextDramaID = nextID
                    controller.setViewControllers([visible], direction: .forward, animated: false)
                }
            } else {
                controller.setViewControllers([hostingPage(at: index)], direction: .forward, animated: false)
            }
        }

        func pageViewController(_ controller: UIPageViewController, viewControllerBefore page: UIViewController) -> UIViewController? {
            adjacentPage(to: page, step: -1)
        }

        func pageViewController(_ controller: UIPageViewController, viewControllerAfter page: UIViewController) -> UIViewController? {
            adjacentPage(to: page, step: 1)
        }

        func pageViewController(_ controller: UIPageViewController, willTransitionTo pending: [UIViewController]) {
            parent.isPaging = true
            swipingFrom = parent.current ?? parent.dramas.first?.id
            firstDramaAtSwipe = parent.dramas.first?.id
            if let page = pending.first as? HostingPage, let index = index(of: page) {
                page.rootView = parent.page(index, parent.dramas[index])
            }
        }

        func pageViewController(_ controller: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            parent.isPaging = false
            let feedUnchanged = firstDramaAtSwipe == parent.dramas.first?.id
            let expectedPage = parent.current ?? parent.dramas.first?.id
            let previousPageID = (previousViewControllers.first as? HostingPage)?.dramaID
            let selectionUnchanged = swipingFrom == expectedPage && previousPageID == expectedPage
            swipingFrom = nil
            firstDramaAtSwipe = nil
            if completed, feedUnchanged, selectionUnchanged,
               let page = controller.viewControllers?.first as? HostingPage, index(of: page) != nil {
                parent.current = page.dramaID
            } else {
                showCurrentPage(in: controller)
            }
        }

        private func index(of page: HostingPage) -> Int? {
            parent.dramas.firstIndex { $0.id == page.dramaID }
        }

        private func adjacentPage(to page: UIViewController, step: Int) -> UIViewController? {
            guard let page = page as? HostingPage, let index = index(of: page),
                  parent.dramas.indices.contains(index + step) else { return nil }
            return hostingPage(at: index + step)
        }

        private func hostingPage(at index: Int) -> HostingPage {
            let drama = parent.dramas[index]
            return HostingPage(dramaID: drama.id, nextDramaID: parent.dramas.dropFirst(index + 1).first?.id,
                               rootView: parent.page(index, drama))
        }
    }

    private final class HostingPage: UIHostingController<Page> {
        let dramaID: String
        var nextDramaID: String?

        init(dramaID: String, nextDramaID: String?, rootView: Page) {
            self.dramaID = dramaID
            self.nextDramaID = nextDramaID
            super.init(rootView: rootView)
        }

        @MainActor required dynamic init?(coder aDecoder: NSCoder) { nil }
    }
}

private struct ImmersivePage: View {
    let drama: Drama
    let index: Int
    let insets: EdgeInsets
    let roomy: Bool
    let wide: Bool
    @ObservedObject var preview: FeedPreview
    @ObservedObject var frames: RecentFeedFrames
    let preloadEnabled: Bool
    let gestureTopInset: CGFloat
    let openDetail: (() -> Void)?
    let commentsOpen: Bool
    let pictureSize: CGSize
    let isCurrent: () -> Bool
    let openComments: () -> Void
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var account = AccountService.shared
    @State private var summaryExpanded = false
    @State private var initialFavorite: Bool?

    private var picture: some View {
        Color.black.overlay {
            if !active || !preview.rendered {
                if preloadEnabled, let still = frames.find(drama, history: watchedEntry,
                                                             playingEpisodeID: active ? preview.episodeID : nil,
                                                             owner: account.historyOwner, quality: model.playbackQuality) {
                    let size = still.presentationSize
                    let mode = model.feedAspectMode.aspectMode(video: size, viewport: pictureSize, commentsOpen: commentsOpen)
                    Image(decorative: still.image, scale: 1).resizable()
                        .aspectRatio(size.width / size.height, contentMode: mode == .zoom ? .fill : .fit)
                } else {
                    AsyncImage(url: URL(string: drama.coverURL)) { phase in
                        if let image = phase.image {
                            image.resizable().aspectRatio(contentMode: model.feedAspectMode == .fit ? .fit : .fill)
                        }
                        else { LinearGradient(colors: [Color(hex: 0x3A2A26), Color(hex: 0x141416)], startPoint: .top, endPoint: .bottom) }
                    }
                }
            }
        }
        .overlay {
            if active, let player = preview.player {
                let mode = model.feedAspectMode.aspectMode(video: preview.videoSize, viewport: pictureSize, commentsOpen: commentsOpen)
                PlayerLayerView(player: player, aspectMode: mode) { preview.markRendered(for: player) }
                    .id(ObjectIdentifier(player))
                    .opacity(preview.rendered ? 1 : 0)
            }
        }
        .overlay {
            if !commentsOpen && active && preview.paused && !preview.ended {
                Image(systemName: "play.fill")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.94))
                    .offset(x: 2)
                    .frame(width: 68, height: 68)
                    .background(.black.opacity(0.42), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.24), lineWidth: 0.75))
            }
        }
        .frame(width: pictureSize.width, height: pictureSize.height)
        .clipped()
        .allowsHitTesting(false)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.overlay(alignment: .topLeading) {
                picture
                    .padding(.leading, insets.leading)
                    .padding(.top, commentsOpen ? insets.top : 0)
            }
            if !commentsOpen && active {
                // Leave the channel bar above the preview's UIKit tap and hold recognizers.
                if preview.failed {
                    FeedGestureView(tap: {
                        preview.play(drama, resume: watchedEntry, recommendations: preloadEnabled ? model.recommendationPreloads : nil)
                    }, holdBegan: {}, holdEnded: {})
                        .padding(.top, gestureTopInset)
                } else if preview.player != nil {
                    FeedGestureView(tap: preview.toggle, holdBegan: preview.beginHold, holdEnded: preview.endHold)
                        .padding(.top, gestureTopInset)
                }
            }
            if !commentsOpen && active && preview.holding {
                HoldSpeedBadge()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).padding(.top, insets.top + 64)
                    .allowsHitTesting(false).transition(.opacity)
            }
            if !commentsOpen { chrome }
        }.animation(.easeOut(duration: 0.2), value: preview.holding)
    }

    @ViewBuilder private var chrome: some View {
        let watched = watchedEntry
        let episodeNumber = continueEpisodeNumber(for: watched)
        VStack(spacing: 0) {
            LinearGradient(colors: [.black.opacity(0.52), .clear], startPoint: .top, endPoint: .bottom).frame(height: 108)
            Spacer(minLength: 0)
            LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .black.opacity(0.18), location: 0.44),
                .init(color: .black.opacity(0.88), location: 1)
            ], startPoint: .top, endPoint: .bottom).frame(height: roomy ? 236 : 196)
        }.allowsHitTesting(false)

        // Left column: status/heat badge + title + collapsible summary + play button with preview progress.
        // Right column: 收藏、评论、选集 aligned with the play button.
        HStack(alignment: .bottom, spacing: 14) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    statusPill(watched: watched, continues: episodeNumber != nil)
                    SeriesScoreBadge(drama: detail?.drama.id == drama.id ? (detail?.drama ?? drama) : drama)
                }
                detailLink {
                    HStack(alignment: .center, spacing: 6) {
                        Text(drama.title)
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white.opacity(0.95))
                            .frame(width: 22, height: 22)
                            .background(.white.opacity(0.18), in: Circle())
                    }
                    .padding(.vertical, 1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看《\(drama.title)》详情")
                .accessibilityIdentifier("immersive_detail_\(index)")

                if roomy && !drama.summary.isEmpty {
                    Button { withAnimation(.easeOut(duration: 0.18)) { summaryExpanded.toggle() } } label: {
                        Text(drama.summary)
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(summaryExpanded ? 3 : 1)
                            .multilineTextAlignment(.leading)
                            .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }

                playButton(episodeNumber: episodeNumber)
                    .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: roomy ? 14 : 8) {
                let favorite = model.isFavorite(drama)
                let favBusy = model.isFavoriteBusy(drama)
                let initial = initialFavorite ?? favorite
                let favoriteDelta: Int64 = (favorite && !initial) ? 1 : ((!favorite && initial) ? -1 : 0)
                let baseFavorites = active ? (preview.detail?.favorites ?? 0) : 0
                let displayFavorites = baseFavorites > 0 ? max(0, baseFavorites + favoriteDelta) : 0
                let favoriteText = SeriesMetricFormat.railCount(displayFavorites, fallback: favorite ? "已收藏" : "收藏")
                let commentCount = previewEpisode?.commentCount ?? drama.commentCount
                let commentText = SeriesMetricFormat.railCount(commentCount, fallback: "评论")
                Button { model.toggleFavorite(drama) } label: {
                    rail(favorite ? "star.fill" : "star", favoriteText,
                         tint: favorite ? Color(hex: 0xFFC56B) : .white)
                        .opacity(favBusy ? 0.65 : 1)
                }
                .disabled(favBusy)
                .accessibilityLabel(favorite ? "取消收藏" : "收藏")
                .accessibilityIdentifier("immersive_favorite_\(index)")

                Button(action: openComments) { rail("bubble.left", commentText) }
                    .accessibilityLabel("评论")
                    .accessibilityIdentifier("immersive_comments_\(index)")

                detailLink {
                    rail("square.grid.2x2", "选集")
                }
                .accessibilityIdentifier("immersive_episodes_\(index)")
            }
            .buttonStyle(.plain)
            .onAppear { initialFavorite = model.isFavorite(drama) }
            .onChange(of: drama.id) { _ in initialFavorite = model.isFavorite(drama) }
        }
        .frame(maxWidth: wide ? 560 : .infinity)
        .padding(.leading, 16 + insets.leading)
        .padding(.trailing, 12 + insets.trailing)
        .padding(.bottom, 16 + insets.bottom)
        .opacity(active && preview.holding ? 0.14 : 1)
    }

    @ViewBuilder private func detailLink<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        if let openDetail {
            Button(action: openDetail, label: label)
        } else {
            NavigationLink { DetailView(drama: drama) } label: { label() }
        }
    }

    private var active: Bool { preview.dramaID == drama.id }
    private var detail: DramaDetail? { active ? preview.detail : nil }
    private var previewEpisode: Episode? { detail?.episodes.first { $0.id == preview.episodeID } }
    private var totalEpisodes: Int { detail?.episodes.count ?? drama.episodeCount }
    private var heatLabel: String {
        guard active, let detail = preview.detail else { return "" }
        return SeriesMetricFormat.heatDisplay(hotScore: detail.hotScore, heatText: detail.heatText)
    }
    private var watchedEntry: LibraryEntry? { model.watchedEntry(for: drama) }

    private func continueEpisodeNumber(for saved: LibraryEntry?) -> Int? {
        if let detail, (saved != nil || preview.ended), let entry = preview.resumeEntry(in: detail, saved: saved),
           let index = entry.resumeIndex(in: detail.episodes), saved != nil || detail.episodes[index].id != entry.episodeID {
            return detail.episodes[index].index
        }
        guard let saved else { return nil }
        return saved.completed && saved.episodeIndex < totalEpisodes ? saved.episodeIndex + 1 : saved.episodeIndex
    }

    private func statusPill(watched: LibraryEntry?, continues: Bool) -> some View {
        let statusText: String = {
            if active && preview.ended { return "第 \(previewEpisode?.index ?? 1) 集已看完" }
            if let watched { return "看至第 \(watched.episodeIndex) 集" }
            if active && preview.player != nil { return "试播 · 第 \(previewEpisode?.index ?? 1) 集" }
            if totalEpisodes > 0 { return "全 \(totalEpisodes) 集" }
            return "精选短剧"
        }()
        return HStack(spacing: 6) {
            Circle()
                .fill(continues ? Color(hex: 0xFFC56B) : Color(hex: 0xFF805F))
                .frame(width: 6, height: 6)
            Text(statusText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
            if !heatLabel.isEmpty {
                Text("|")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.4))
                Text("\(heatLabel)热播")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(hex: 0xFFD0B8))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.46), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(.white.opacity(0.14), lineWidth: 0.75))
    }

    private func playButton(episodeNumber: Int?) -> some View {
        let continues = episodeNumber != nil
        let clampedProgress = active ? min(max(preview.progress, 0), 1) : 0
        return Button { playFull() } label: {
            ZStack {
                HStack(spacing: 6) {
                    if model.openingDramaID == drama.id {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: continues ? "forward.end.fill" : "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    Text(continues ? "继续播放" : "立即播放")
                        .font(.system(size: 14, weight: .semibold))
                    if let episodeNumber {
                        Text(verbatim: "· 第 \(episodeNumber) 集")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.88))
                    } else if totalEpisodes > 0 {
                        Text(verbatim: "· 全 \(totalEpisodes) 集")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
                .id(continues)
                .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .move(edge: .top).combined(with: .opacity)))
                .frame(maxWidth: .infinity, minHeight: roomy ? 46 : 42)
                .padding(.horizontal, 12)
            }
            .foregroundStyle(.white)
            .background {
                ZStack(alignment: .leading) {
                    if active && preview.ended {
                        Color(hex: 0xC94426)
                    } else {
                        Color.white.opacity(0.16)
                        if active && preview.player != nil {
                            GeometryReader { bar in
                                LinearGradient(
                                    colors: [
                                        Color(hex: 0xC94426).opacity(0.46),
                                        Color(hex: 0xFF805F).opacity(0.68),
                                        Color(hex: 0xFFD099).opacity(0.76)
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: bar.size.width * CGFloat(clampedProgress), height: bar.size.height)
                                .animation(.linear(duration: 0.26), value: clampedProgress)
                            }
                            .allowsHitTesting(false)
                        }
                    }
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(continues ? Color(hex: 0xFFC58A).opacity(0.45) : .white.opacity(0.22), lineWidth: 0.75)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .scaleEffect(continues ? 1.02 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(continues ? "继续播放" : "立即播放")
        .accessibilityValue(active && preview.rendered ? "试看 \(Int(preview.position)) 秒" : "")
        .accessibilityIdentifier("immersive_play_\(index)")
        .animation(.spring(response: 0.45, dampingFraction: 0.78), value: continues)
    }

    private func playFull() {
        guard isCurrent() else { return }
        if let detail { playFull(detail) }
        else { model.loadPlaybackDetail(drama, onLoad: playFull) }
    }

    private func playFull(_ detail: DramaDetail) {
        guard isCurrent(), detail.drama.id == drama.id else { return }
        model.play(detail, resume: preview.resumeEntry(in: detail, saved: watchedEntry),
                   recordsLocalHistory: true, feedPreview: preview)
    }

    private func rail(_ symbol: String, _ label: String, tint: Color = .white) -> some View {
        VStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 26))
                .foregroundStyle(tint)
                .frame(height: 30)
                .shadow(color: .black.opacity(0.55), radius: 5, y: 2)
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .shadow(color: .black.opacity(0.6), radius: 3, y: 1)
        }
        .frame(minWidth: 48, minHeight: 48)
        .contentShape(Rectangle())
    }
}

struct DiscoverView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.layoutDirection) private var layoutDirection
    @StateObject private var loader = CatalogLoader()
    @State private var genre = "short_play"
    @State private var viewportWidth: CGFloat = 0
    @State private var channelFrame = CGRect.null
    @State private var filterFrame = CGRect.null
    @GestureState(resetTransaction: Transaction(animation: .interactiveSpring(response: 0.32, dampingFraction: 0.86)))
    private var swipePage: CGFloat?
    @State private var groups: [FilterGroup] = []
    @State private var selection: [String: String] = [:]
    @State private var draft: [String: String] = [:]
    @State private var filtersVisible = false
    @State private var filtersError: String?
    @State private var filtersLoading = false
    private let genres = ["short_play", "comic_series", "ai_series"]

    private func genreTitle(_ value: String) -> String {
        switch value {
        case "short_play": return "短剧"
        case "comic_series": return "漫剧"
        case "ai_series": return "AI 剧"
        default: return value
        }
    }

    var body: some View {
        CatalogColumns(spacing: 16) {
            HStack(spacing: 10) {
                ChannelStrip(items: genres, selection: $genre, prefix: "discover", page: swipePage,
                             fixedTitleSlots: true, title: genreTitle)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("discoverViewport")) } action: { channelFrame = $0 }
                Spacer(minLength: 4)
                NavigationLink { SearchView() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13, weight: .semibold))
                        Text("搜索")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(model.appearance.ink)
                    .padding(.horizontal, 13)
                    .frame(minHeight: 40)
                    .background(model.appearance.surface, in: Capsule())
                    .overlay(Capsule().stroke(EditorialPalette.cardBorder(dark: model.appearance.dark), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索短剧")
            }

            HStack(spacing: 10) {
                NavigationLink { NewDramaCalendarView() } label: {
                    DiscoverQuickEntryCard(
                        symbol: "calendar",
                        title: "上新日历",
                        subtitle: "新剧排期 & 预约",
                        tint: Color(hex: 0xE25B33)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("新剧上新日历")

                NavigationLink { RankView() } label: {
                    DiscoverQuickEntryCard(
                        symbol: "chart.bar.fill",
                        title: "热门榜单",
                        subtitle: "热播榜 & 演员榜",
                        tint: Color(hex: 0xD9822B)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("榜单")
            }

            quickFilterBar
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("discoverViewport")) } action: { filterFrame = $0 }
        } results: {
            if model.appearance == .cards {
                LazyVStack(spacing: 12) { ForEach(loader.dramas) { drama in DramaListRow(drama: drama).onAppear { loader.itemAppeared(drama) { load() } } } }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: model.appearance == .immersive ? 100 : 112), spacing: 11, alignment: .top)], spacing: 16) {
                    ForEach(loader.dramas) { drama in
                        NavigationLink { DetailView(drama: drama) } label: {
                            EditorialPosterTile(drama: drama)
                        }
                        .buttonStyle(.plain)
                        .onAppear { loader.itemAppeared(drama) { load() } }
                    }
                }
            }
            if loader.dramas.isEmpty && !loader.isLoading && loader.error == nil { EmptyStateView(symbol: "line.3.horizontal.decrease.circle", title: "没有符合条件的剧集", message: "试试减少筛选条件，或切换内容类型。") }
            LoadMoreView(loader: loader) { load(reset: loader.dramas.isEmpty) }
        }
        .contentShape(Rectangle())
        .coordinateSpace(name: "discoverViewport")
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
        // A short drag can end over the same poster. Cancel the link press once a horizontal drag starts.
        .disabled(swipePage != nil)
        .simultaneousGesture(channelSwipe)
        .navigationTitle("发现")
        .appBackground(model.appearance).tabRoot(model.appearance)
        .refreshable { load(reset: true) }
        .task(id: genre) {
            selection = [:]
            draft = [:]
            groups = []
            load(reset: true)
            await loadFilters()
        }
        .sheet(isPresented: $filtersVisible) { filterSheet }
    }

    private var channelSwipe: some Gesture {
        DragGesture(minimumDistance: 18, coordinateSpace: .named("discoverViewport"))
            .updating($swipePage) { value, page, _ in
                page = channelPosition(for: value)
            }
            .onEnded { value in
                guard let page = channelPosition(for: value) else { return }
                let index = Int(page.rounded())
                if genres[index] != genre { genre = genres[index] }
            }
    }

    private func channelPosition(for value: DragGesture.Value) -> CGFloat? {
        // Keep edge gestures, horizontal strips and vertical list scrolling independent.
        let start = value.startLocation
        let drag = value.translation
        guard start.x > 24, start.x < viewportWidth - 24,
              !channelFrame.contains(start), !filterFrame.contains(start),
              abs(drag.width) > 1.5 * abs(drag.height),
              let index = genres.firstIndex(of: genre) else { return nil }

        let distance = min(180, viewportWidth / 3)
        let delta = (layoutDirection == .rightToLeft ? drag.width : -drag.width) / distance
        return min(CGFloat(genres.count - 1), max(0, CGFloat(index) + min(1, max(-1, delta))))
    }

    private var quickFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                EditorialTagChip(
                    title: "筛选",
                    selected: !selection.isEmpty,
                    leadingSymbol: "slider.horizontal.3",
                    badgeCount: selection.count
                ) {
                    draft = selection
                    filtersVisible = true
                }

                if let primary = groups.first {
                    let options = primary.options.filter { !$0.id.isEmpty }.prefix(10)
                    if !options.isEmpty {
                        EditorialTagChip(title: "全部", selected: selection[primary.id] == nil) {
                            if selection[primary.id] != nil {
                                selection.removeValue(forKey: primary.id)
                                load(reset: true)
                            }
                        }
                        ForEach(Array(options), id: \.id) { option in
                            let active = selection[primary.id] == option.id
                            EditorialTagChip(title: option.name, selected: active) {
                                if active { selection.removeValue(forKey: primary.id) }
                                else { selection[primary.id] = option.id }
                                load(reset: true)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 1)
        }
    }

    private var filterSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 23) {
                    if filtersLoading { ProgressView("正在读取筛选条件…") }
                    if let filtersError { FailureView(message: filtersError) { Task { await loadFilters() } } }
                    ForEach(groups, id: \.id) { group in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(group.name).font(.headline).foregroundStyle(model.appearance.ink)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    EditorialTagChip(title: "全部", selected: draft[group.id] == nil) { draft.removeValue(forKey: group.id) }
                                    ForEach(group.options.filter { !$0.id.isEmpty }, id: \.id) { option in
                                        EditorialTagChip(title: option.name, selected: draft[group.id] == option.id) {
                                            if draft[group.id] == option.id { draft.removeValue(forKey: group.id) }
                                            else { draft[group.id] = option.id }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if groups.isEmpty && !filtersLoading && filtersError == nil { Text("当前类型暂无更多筛选条件。").foregroundStyle(model.appearance.muted) }
                }.padding(20)
            }.appBackground(model.appearance).navigationTitle("筛选").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { filtersVisible = false } } }
                .safeAreaInset(edge: .bottom) { HStack(spacing: 12) { Button("重置") { draft = [:] }.buttonStyle(.bordered).frame(maxWidth: .infinity); Button("查看结果") { selection = draft; filtersVisible = false; load(reset: true) }.buttonStyle(.borderedProminent).frame(maxWidth: .infinity) }.tint(model.appearance.accent).controlSize(.large).padding().background(model.appearance.surface) }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }

    private func load(reset: Bool = false) { let kind = genre, filters = selection; loader.load(reset: reset) { try await DramaAPI.shared.browse(genre: kind, filters: filters, offset: $0) } }
    private func loadFilters() async {
        filtersLoading = true; filtersError = nil
        let selected = genre
        do { let result = try await DramaAPI.shared.filters(genre: selected); guard !Task.isCancelled, selected == genre else { return }; groups = result; filtersLoading = false }
        catch { guard !Task.isCancelled, selected == genre else { return }; filtersError = friendlyError(error); groups = []; filtersLoading = false }
    }
}

struct SearchView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var loader = CatalogLoader()
    @State private var query = ""
    @State private var submitted = ""
    @State private var initialSearchPending: Bool
    @State private var suggestions: [String] = []
    @State private var trending: [Drama] = []
    @FocusState private var focused: Bool
    init(initialQuery: String = "") {
        let term = initialQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        _query = State(initialValue: term)
        _submitted = State(initialValue: term)
        _initialSearchPending = State(initialValue: !term.isEmpty)
    }

    private var canSubmit: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            searchHeroHeader
            CatalogColumns(spacing: 16) {
                if !suggestions.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(suggestions.enumerated()), id: \.element) { idx, suggestion in
                            if idx > 0 { Divider().overlay(EditorialPalette.cardBorder(dark: model.appearance.dark)) }
                            Button { query = suggestion; submit() } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "magnifyingglass").font(.footnote).foregroundStyle(model.appearance.muted)
                                    Text(suggestion).font(.subheadline).foregroundStyle(model.appearance.ink).lineLimit(1)
                                    Spacer(minLength: 0)
                                }.frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(EditorialPalette.cardBorder(dark: model.appearance.dark), lineWidth: 1))
                }
                if submitted.isEmpty && suggestions.isEmpty && !model.searchHistory.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("最近搜索").font(.subheadline.bold()).foregroundStyle(model.appearance.ink)
                            Spacer()
                            Button("清空") { model.clearSearchHistory() }
                                .font(.caption)
                                .foregroundStyle(model.appearance.muted)
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("search.historyClear")
                        }
                        WrapFlowLayout(spacing: 8) {
                            ForEach(model.searchHistory, id: \.self) { term in
                                HStack(spacing: 4) {
                                    Button { query = term; submit() } label: {
                                        Text(term).font(.caption.weight(.medium)).foregroundStyle(model.appearance.ink).lineLimit(1)
                                    }.buttonStyle(.plain)
                                    Button { model.removeSearchHistory(term) } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(model.appearance.muted)
                                            .frame(width: 18, height: 18)
                                    }.buttonStyle(.plain).accessibilityLabel("删除搜索记录 \(term)")
                                }
                                .padding(.leading, 12)
                                .padding(.trailing, 6)
                                .padding(.vertical, 6)
                                .background(model.appearance.surface, in: Capsule())
                                .overlay(Capsule().stroke(EditorialPalette.cardBorder(dark: model.appearance.dark), lineWidth: 1))
                            }
                        }
                    }
                    .accessibilityIdentifier("search.history")
                }
            } results: {
                if submitted.isEmpty {
                    if !trending.isEmpty {
                        searchTrendingSection
                    } else if model.searchHistory.isEmpty {
                        EmptyStateView(symbol: "magnifyingglass", title: "寻找你的下一部好剧", message: "输入剧名或关键词，发现喜欢的故事。")
                    }
                } else {
                    SectionHeading(title: "“\(submitted)”的结果", subtitle: "\(loader.dramas.count) 部")
                    LazyVStack(spacing: 12) { ForEach(loader.dramas) { drama in DramaListRow(drama: drama).onAppear { loader.itemAppeared(drama) { load() } } } }
                    if loader.dramas.isEmpty && !loader.isLoading && loader.error == nil { EmptyStateView(symbol: "doc.text.magnifyingglass", title: "没有找到相关短剧", message: "换一个关键词再试试。") }
                    LoadMoreView(loader: loader) { load(reset: loader.dramas.isEmpty) }
                }
            }
        }
        .background(model.appearance.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .secondaryPage()
        .onDisappear { focused = false }
        .onAppear {
            guard initialSearchPending else { return }
            initialSearchPending = false
            load(reset: true)
        }
        .task {
            guard trending.isEmpty else { return }
            if let page = try? await DramaAPI.shared.home(feed: "recommend", offset: 0), !Task.isCancelled {
                trending = Array(page.dramas.prefix(13))
            }
        }
        // Optional help while typing: a failure simply shows no suggestions.
        .task(id: query) {
            let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value != submitted else { suggestions = []; return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            let rows = (try? await DramaAPI.shared.suggestions(query: value)) ?? []
            if !Task.isCancelled { suggestions = rows }
        }
    }

    private var searchHeroHeader: some View {
        let theme = model.appearance
        let placeholder = theme.dark ? theme.muted : Color(hex: 0x8A817A)
        let submitInk = theme.dark ? theme.background : Color.white
        let submitFill = theme.dark ? theme.accent : Color(hex: 0xD14626)
        let disabledFill = theme.dark ? theme.ink.opacity(0.08) : Color(hex: 0xEEE8E2)
        return HStack(spacing: 10) {
            Button {
                focused = false
                dismiss()
            } label: {
                EditorialHeroIcon(symbol: "chevron.left", size: 16)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(theme.dark ? theme.muted : Color(hex: 0x6B625C))
                TextField(
                    "",
                    text: $query,
                    prompt: Text("搜索剧名或关键词").foregroundColor(placeholder)
                )
                .font(.system(size: 14.5))
                .foregroundStyle(theme.dark ? theme.ink : Color(hex: 0x292421))
                .tint(theme.accent)
                .submitLabel(.search)
                .focused($focused)
                .onSubmit(submit)

                if !query.isEmpty {
                    Button {
                        query = ""
                        submitted = ""
                        suggestions = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(theme.dark ? theme.muted : Color(hex: 0x9B9088))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索词")
                }

                Button(action: submit) {
                    Text("搜索")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(canSubmit ? submitInk : placeholder)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(canSubmit ? submitFill : disabledFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
            }
            .padding(.leading, 13)
            .padding(.trailing, 4)
            .frame(minHeight: 40)
            .background(theme.surface, in: Capsule())
            .overlay {
                if theme.dark {
                    Capsule().strokeBorder(focused ? theme.accent.opacity(0.70) : theme.ink.opacity(0.18))
                        .allowsHitTesting(false)
                }
            }
            .shadow(color: .black.opacity(theme.dark ? 0 : 0.12), radius: 6, y: 2)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background { EditorialHeroBackground(theme: theme, glowRadius: 200) }
    }

    private var searchTrendingSection: some View {
        let topRail = Array(trending.prefix(5))
        let moreTitles = Array(trending.dropFirst(5))
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "flame.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(model.appearance.accent)
                    Text("热门搜剧榜")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(model.appearance.ink)
                    Spacer()
                    Text("滑动看更多")
                        .font(.system(size: 11))
                        .foregroundStyle(model.appearance.muted)
                }
                EditorialRankPosterStrip(dramas: topRail, cardWidth: 98, showEpisodeBadge: false, identifierPrefix: "search.trending")
            }

            if !moreTitles.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("更多热搜剧名")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(model.appearance.ink)
                    WrapFlowLayout(spacing: 8) {
                        ForEach(moreTitles) { drama in
                            NavigationLink { DetailView(drama: drama) } label: {
                                Text(drama.title)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(model.appearance.ink)
                                    .lineLimit(1)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(EditorialPalette.cardBorder(dark: model.appearance.dark), lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("search.trending")
    }

    private func submit() { let value = query.trimmingCharacters(in: .whitespacesAndNewlines); guard !value.isEmpty else { return }; suggestions = []; focused = false; submitted = value; model.recordSearchHistory(value); load(reset: true) }
    private func load(reset: Bool = false) { let value = submitted; loader.load(reset: reset) { try await DramaAPI.shared.search(query: value, offset: $0) } }
}

struct DramaListRow: View {
    let drama: Drama
    @EnvironmentObject private var model: AppModel
    var body: some View {
        NavigationLink { DetailView(drama: drama) } label: {
            HStack(alignment: .top, spacing: 14) {
                PosterView(drama: drama).frame(width: 88)
                VStack(alignment: .leading, spacing: 9) {
                    Text(drama.title).font(.headline).foregroundStyle(model.appearance.ink).lineLimit(2)
                    if drama.episodeCount > 0 { Text("全 \(drama.episodeCount) 集").font(.caption).foregroundStyle(model.appearance.accent) }
                    Text(drama.summary.isEmpty ? "点开查看剧集，开启一段新故事。" : drama.summary).font(.caption).foregroundStyle(model.appearance.muted).lineLimit(3)
                    Label("查看选集", systemImage: "play.circle").font(.caption.weight(.semibold)).foregroundStyle(model.appearance.accent)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(12).background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 17))
        }.buttonStyle(.plain)
    }
}
