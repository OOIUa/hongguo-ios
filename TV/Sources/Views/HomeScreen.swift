// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

private enum TVChannel: String, CaseIterable, Sendable {
    case recommended = "推荐", live = "真人剧", comic = "漫剧", ai = "AI 剧"

    func page(at offset: Int, pager: GuessPager?) async throws -> DramaPage {
        switch self {
        case .recommended:
            guard let pager else { throw HGError.message("请刷新推荐频道。") }
            return try await pager.next()
        case .live, .comic:
            let type: HomeChannel = self == .live ? .liveAction : .comic
            return try await DramaAPI.shared.home(feed: type.rawValue, offset: offset, recentIDs: [])
        case .ai:
            return try await DramaAPI.shared.browse(genre: "ai_series", filters: [:], offset: offset)
        }
    }
}

@MainActor
struct HomeScreen: View {
    @EnvironmentObject private var store: Store
    @State private var channel = TVChannel.recommended
    @State private var recommendations: GuessPager?
    @StateObject private var loader = CatalogLoader()

    private var recent: [LibraryEntry] {
        Array(store.history.lazy.filter { !$0.seriesCompleted }.prefix(10))
    }

    var body: some View {
        ZStack {
            Backdrop()
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 30) {
                    Wordmark()
                    Spacer()
                    ForEach(TVChannel.allCases, id: \.self) { item in
                        TVFilter(title: item.rawValue, selected: channel == item) {
                            guard channel != item else { return }
                            channel = item
                            load(item, reset: true)
                        }
                    }
                    Button { load(channel, reset: true) } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(TVButtonStyle())
                    .accessibilityLabel("刷新频道")
                    .disabled(loader.isLoading)
                }
                .focusSection()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !recent.isEmpty { resumeShelf }
                        Text(channel.rawValue).font(.title2.bold())
                        TVResults(cards: loader.dramas, loader: loader) { load(channel) }
                    }
                    .padding(.vertical, 16)
                }
                .id(channel)
            }
            .padding(.horizontal, 34).padding(.top, 34)
        }
        .onAppear { if !loader.hasLoaded { load(channel) } }
        .onDisappear { loader.cancel() }
    }

    private var resumeShelf: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("继续观看").font(.title2.bold())
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 28) {
                    ForEach(recent) { row in
                        NavigationLink(value: row.drama) {
                            HStack(spacing: 20) {
                                CoverArt(card: row.drama).frame(width: 86, height: 112)
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(row.drama.title).font(.system(size: 26, weight: .bold))
                                    Text("第 \(row.episodeIndex) 集 · " + (row.completed ? "已看完" : Browse.clock(row.position)))
                                        .font(.system(size: 23)).foregroundStyle(Palette.peach)
                                }
                                .lineLimit(1)
                                Spacer(minLength: 0)
                                Image(systemName: "play.fill").font(.system(size: 24)).padding(.trailing, 20)
                            }
                            .frame(width: 390)
                            .foregroundStyle(.white)
                            .background(Color(white: 0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                        }
                        .buttonStyle(.card)
                    }
                }
                .padding(.vertical, 24).padding(.horizontal, 12)
            }
            .focusSection()
        }
    }

    private func load(_ selection: TVChannel, reset: Bool = false) {
        if selection == .recommended {
            let owner = store.account.guessOwner
            let key = store.account.guessHistoryKey
            if reset || recommendations == nil || recommendations?.owner != owner || recommendations?.historyKey != key {
                let previous = recommendations
                recommendations = GuessPager(
                    owner: owner, previous: previous, history: .shared, historyKey: key,
                    restoreCheckpoint: previous == nil, pullRefresh: previous != nil, fallbackOldestOnEmpty: true,
                    fetch: { cursor in try await AccountService.shared.guessBatch(owner: owner, cursor: cursor) },
                    direct: { cursor in try await AccountService.shared.guessBatch(owner: owner, cursor: cursor, direct: true) }
                )
            }
        }
        let pager = recommendations
        loader.load(reset: reset, onSuccess: { cards in
            // Never mix an account's personalized recommendations into shared search suggestions.
            if selection != .recommended { store.add(cards) }
        }) { offset in
            if selection == .recommended, store.account.awaitingInitialVerification {
                _ = await store.account.waitForInitialVerificationIfNeeded(timeout: 4)
                try Task.checkCancellation()
                guard store.account.guessOwner == pager?.owner else { throw CancellationError() }
            }
            return try await selection.page(at: offset, pager: pager)
        }
    }
}

/// Keep the selection visible when focus moves down to the posters.
struct TVFilter: View {
    let title: String
    let selected: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark").opacity(selected ? 1 : 0)
                Text(title)
            }
            .font(.system(size: 26, weight: .semibold))
        }
        .buttonStyle(TVButtonStyle(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Only focus near the end of a page can prefetch. Laying out a grid never requests a page.
@MainActor
struct TVResults: View {
    let cards: [Drama]
    @ObservedObject var loader: CatalogLoader
    let loadMore: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 247), spacing: 18)], spacing: 40) {
                ForEach(cards) { drama in
                    Poster(drama: drama) {
                        loader.itemAppeared(drama, load: loadMore)
                    }
                }
            }
            .padding(.vertical, 28)
            if let error = loader.error {
                VStack(spacing: 26) {
                    Text(error).font(.system(size: 26)).foregroundStyle(Palette.secondary)
                        .multilineTextAlignment(.center).frame(maxWidth: 1050)
                    HStack(spacing: 34) {
                        Button("重试", action: loadMore)
                        NavigationLink("播放本机测试片", value: TestReel.card)
                    }
                }
            } else if loader.isLoading {
                ProgressView(cards.isEmpty ? "正在加载…" : "正在加载更多…")
            } else if loader.hasMore {
                Button("加载更多", action: loadMore)
            } else if cards.isEmpty {
                MessagePanel(title: "没有找到剧集", message: "请换个关键词或频道再试。")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 36)
        .buttonStyle(TVButtonStyle())
        .focusSection()
    }
}
