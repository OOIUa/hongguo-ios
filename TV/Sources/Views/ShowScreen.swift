// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

@MainActor
struct ShowScreen: View {
    let card: Drama
    @EnvironmentObject private var store: Store
    @State private var show: Show?
    @State private var error: String?
    @State private var attempt = 0
    @State private var reloading = false
    @State private var playing: PlayRoute?
    @State private var synopsis = false
    @State private var reviews: [SeriesReview] = []
    @State private var page = 0
    @State private var autoStarted = false
    @Namespace private var controls

    private var entry: LibraryEntry? { store.progress(for: card.id) }

    var body: some View {
        ZStack {
            Backdrop(drama: show?.drama ?? card)
            if let show {
                ScrollView {
                    VStack(alignment: .leading, spacing: 40) {
                        overview(show)
                        episodes(show)
                        reviewList
                        if entry != nil {
                            Button("移除这部剧的观看记录") { store.forget(card.id) }
                                .padding(.vertical, 18)
                        }
                    }
                    .padding(.horizontal, 50).padding(.vertical, 48)
                }
            } else if let error {
                MessagePanel(title: "无法打开剧集", message: error) { attempt += 1 }
            } else {
                ProgressView("正在载入剧集…")
            }
        }
        .buttonStyle(TVButtonStyle())
        .focusScope(controls)
        .task(id: attempt) { [request = attempt] in await loadCatalogue(request) }
        .task(id: show?.drama.id) {
            guard let show, !show.isDemo, reviews.isEmpty else { return }
            if let page = try? await CommunityCatalog.reviews(seriesID: show.drama.id, offset: 0),
               !Task.isCancelled { reviews = Array(page.reviews.prefix(10)) }
        }
        .fullScreenCover(item: $playing, onDismiss: {
            if let show, let resume = show.resume(entry) { page = resume.index / EpisodePages.size }
        }) { route in
            PlayerScreen(route: route, store: store)
        }
        .fullScreenCover(isPresented: $synopsis) {
            if let show {
                ZStack {
                    Backdrop(drama: show.drama)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 28) {
                            Text(show.drama.title).font(.title.bold())
                            Text(show.drama.summary).font(.system(size: 34)).lineSpacing(12)
                            if !show.detail.cast.isEmpty {
                                Text("主演").font(.system(size: 32, weight: .bold))
                                ForEach(Array(show.detail.cast.indices), id: \.self) { i in
                                    let actor = show.detail.cast[i]
                                    Text(actor.nickname + "    " + actor.roleName).foregroundStyle(Palette.secondary)
                                }
                            }
                        }.frame(maxWidth: 1280, alignment: .leading).padding(.vertical, 70)
                    }.focusable()
                }
                .onExitCommand { synopsis = false }
            }
        }
    }

    private func loadCatalogue(_ request: Int) async {
        guard request == attempt, show == nil || reloading else { return }
        defer { if request == attempt { reloading = false } }
        let previous = show
        error = nil
        do {
            let result = try await TVShowLoader.load(previous?.drama ?? card,
                                                     allowPublic: previous == nil,
                                                     forceRefresh: request > 0)
            guard !Task.isCancelled, request == attempt else { return }
            if let previous, result.episodes.count <= previous.episodes.count {
                let count = previous.episodes.count
                guard result.episodes.count == count else {
                    error = "本次仅返回 \(result.episodes.count) 集，已保留原目录的 \(count) 集。"
                    return
                }
                error = "本次仍返回 \(count) 集，暂无新增分集。"
                // Upgrade a public fallback to the primary catalogue even at the same length.
                guard previous.isPublicListing, !result.isPublicListing else { return }
            }
            if previous == nil || entry != nil {
                page = (result.resume(entry)?.index ?? 0) / EpisodePages.size
            }
            show = result
            if result.isDemo && TestReel.smokeID != nil && !autoStarted {
                autoStarted = true
                playing = result.resume(nil)
            }
        } catch {
            guard !Task.isCancelled, request == attempt else { return }
            let retained = previous.map { "已保留原目录的 \($0.episodes.count) 集。" } ?? ""
            self.error = retained + friendlyError(error)
        }
    }

    private func prefersRefresh(_ show: Show) -> Bool {
        guard show.needsCatalogueRefresh, let entry else { return false }
        let last = show.detail.latestEpisodeIndex
        return entry.episodeIndex > last || (entry.completed && entry.episodeIndex == last)
    }

    private func overview(_ show: Show) -> some View {
        HStack(alignment: .center, spacing: 65) {
            CoverArt(card: show.drama)
                .frame(width: 360, height: 490)
                .clipShape(RoundedRectangle(cornerRadius: 21))
                .shadow(color: .black.opacity(0.35), radius: 28, y: 15)
            VStack(alignment: .leading, spacing: 24) {
                if !show.detail.tags.isEmpty {
                    Text(show.detail.tags.joined(separator: "   /   ")).lineLimit(1)
                        .font(.system(size: 25, weight: .semibold)).foregroundStyle(Palette.peach)
                }
                Text(show.drama.title).font(.system(size: 63, weight: .heavy))
                    .lineLimit(2).minimumScaleFactor(0.62)
                MetaLine(drama: show.drama, heat: show.detail.heatText, open: show.episodes.count)
                if !show.drama.summary.isEmpty {
                    Text(show.drama.summary).font(.system(size: 28)).lineSpacing(6)
                        .foregroundStyle(Palette.secondary).lineLimit(3)
                }
                if show.needsCatalogueRefresh {
                    HStack(spacing: 18) {
                        let source = show.isPublicListing ? "官网公开目录" : "当前目录"
                        Text(error ?? "\(source)仅列出 \(show.episodes.count) 集，可重试完整目录。")
                            .font(.system(size: 24)).foregroundStyle(Palette.peach).lineLimit(2)
                        Button(reloading ? "正在重试…" : "重试完整目录") {
                            guard !reloading else { return }
                            reloading = true
                            attempt += 1
                        }
                        .prefersDefaultFocus(prefersRefresh(show), in: controls)
                    }.focusSection()
                } else if let error {
                    Text(error).font(.system(size: 24)).foregroundStyle(Palette.peach).lineLimit(2)
                }
                actions(show).padding(.top, 8)
                if let warning = store.warning { Text(warning).font(.caption).foregroundStyle(Palette.peach) }
                if !show.isDemo, store.owner != nil {
                    if store.account.pendingFavorites.contains(show.drama.id) {
                        Text("收藏状态待核对，请在设置里刷新账号数据。").font(.caption)
                    } else if let message = store.account.message {
                        Text(message).font(.caption).foregroundStyle(Palette.peach).lineLimit(2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func actions(_ show: Show) -> some View {
        HStack(spacing: 30) {
            if let resume = show.resume(entry) {
                Button {
                    playing = resume
                } label: {
                    Label(playTitle(resume.episode, seconds: resume.position), systemImage: "play.fill")
                }
                .buttonStyle(TVButtonStyle(selected: true))
                .prefersDefaultFocus(!prefersRefresh(show), in: controls)
                .onPlayPauseCommand { if !reloading { playing = resume } }
                .disabled(reloading)
            }
            if !show.isDemo {
                let saved = store.library.isFavorite(show.drama)
                Button { store.library.toggleFavorite(show.drama) } label: {
                    Label(saved ? "本机已收藏" : "本机收藏", systemImage: saved ? "heart.fill" : "heart")
                }
                if store.owner != nil {
                    let cloud = store.account.isFavorite(show.drama)
                    Button {
                        let owner = store.account.playbackToken
                        Task { @MainActor in
                            guard store.account.playbackToken == owner else { return }
                            await store.account.setFavorite(show.drama, add: !cloud)
                        }
                    } label: {
                        Text(cloud ? "取消云收藏" : "云收藏")
                    }
                    .disabled(store.account.busy || store.account.favoriteBusyIDs.contains(show.drama.id))
                }
            }
            if !show.drama.summary.isEmpty || !show.detail.cast.isEmpty {
                Button("简介") { synopsis = true }
            }
        }.font(.system(size: 28, weight: .semibold)).focusSection()
    }

    private func playTitle(_ ep: Episode, seconds: Double) -> String {
        if seconds > 0 { return "续播 第 \(ep.index) 集 · \(Browse.clock(seconds))" }
        if entry?.completed == true && ep.index == 1 {
            return show?.needsCatalogueRefresh == true ? "从第 1 集播放" : "重新播放"
        }
        return ep.index == 1 ? "开始播放" : "播放 第 \(ep.index) 集"
    }

    @ViewBuilder private func episodes(_ show: Show) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline, spacing: 25) {
                Text("选集").font(.system(size: 36, weight: .bold))
                if show.isDemo {
                    Text("每段 20 秒").font(.system(size: 24)).foregroundStyle(Palette.secondary)
                }
            }
            if show.episodes.isEmpty {
                Text("暂无可选分集。").foregroundStyle(Palette.peach)
            } else {
                let ranges = EpisodePages.pages(show.episodes.count)
                let selected = min(page, ranges.count - 1)
                if ranges.count > 1 {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 28) {
                                ForEach(ranges.indices, id: \.self) { offset in
                                    let range = ranges[offset]
                                    let first = show.episodes[range.lowerBound].index
                                    let last = show.episodes[range.upperBound - 1].index
                                    TVFilter(title: "\(first)–\(last)", selected: selected == offset) { page = offset }
                                        .id(offset)
                                }
                            }.padding(.vertical, 16).padding(.horizontal, 12)
                        }
                        .focusSection()
                        .onChange(of: selected, initial: true) { _, target in proxy.scrollTo(target, anchor: .center) }
                    }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: show.isDemo ? 360 : 205), spacing: 27)], spacing: 28) {
                    ForEach(Array(ranges[selected]), id: \.self) { index in
                        let ep = show.episodes[index]
                        let active = entry?.episodeID == ep.id
                        let seen = entry?.hasPlayed(ep) == true
                        Button {
                            playing = show.route(at: index, progress: entry)
                        } label: {
                            HStack(spacing: 12) {
                                if seen {
                                    Image(systemName: active && entry?.completed == false ? "play.circle.fill" : "checkmark.circle")
                                }
                                Text(ep.title.isEmpty ? "第 \(ep.index) 集" : ep.title).lineLimit(1).minimumScaleFactor(0.7)
                            }.font(.system(size: 26, weight: .medium)).frame(maxWidth: .infinity)
                        }
                    }
                }.padding(.vertical, 12).focusSection().disabled(reloading)
            }
        }
    }

    @ViewBuilder private var reviewList: some View {
        if !reviews.isEmpty {
            VStack(alignment: .leading, spacing: 24) {
                Text("剧评").font(.system(size: 36, weight: .bold))
                ForEach(reviews) { review in
                    VStack(alignment: .leading, spacing: 13) {
                        HStack {
                            Text(review.author.isEmpty ? "红果用户" : review.author)
                            if let score = review.score {
                                Label(String(format: "%.1f", score), systemImage: "star.fill").foregroundStyle(Palette.peach)
                            }
                        }.font(.system(size: 25, weight: .bold))
                        Text(review.text).font(.system(size: 26)).lineSpacing(6).foregroundStyle(Palette.secondary)
                    }
                    .padding(28).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.panel, in: RoundedRectangle(cornerRadius: 20))
                    .focusable()
                }
            }
        }
    }
}
