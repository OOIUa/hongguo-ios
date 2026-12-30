import SwiftUI

extension DramaDetail {
    func episodeCountLabel(_ prefix: String = "共") -> String {
        guard serializing == true else { return "\(prefix) \(episodes.count) 集" }
        return episodes.isEmpty ? "连载中" : "更新至 \(latestEpisodeIndex) 集"
    }
}

/// Detail and both episode pickers share the same eligibility and confirmation rules.
struct FollowSeriesRow: View {
    @ObservedObject var model: AppModel
    let detail: DramaDetail
    let colors: ThemeColors
    @ObservedObject private var account = AccountService.shared
    @ObservedObject private var cloud = AccountService.shared.following
    @State private var confirming = false

    private var status: String {
        switch detail.serializing {
        case .some(true):
            let frequency = detail.updateFrequency.trimmingCharacters(in: .whitespacesAndNewlines)
            return frequency.isEmpty ? "连载中" : "连载中 · \(frequency)"
        case .some(false): return "已完结"
        case .none: return "我的追更"
        }
    }

    var body: some View {
        let owner = account.playbackToken
        let local = model.followingEntry(for: detail.drama.id) != nil
        let eligible = detail.serializing == true && !detail.episodes.isEmpty
        let sync = account.authenticated && AccountFollowing.supports(detail)
        let state = sync ? cloud.status(detail.drama.id) : AccountFollowing.Status()
        let remote = state.followed == true
        let following = local || remote
        let pending = state.pending != nil
        let unavailable = sync && state.followed == nil && state.message != nil
        let title = pending ? "核对追更" : (following ? "已追更" : "追更")
        if following || eligible || pending {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(status).font(.footnote)
                    if let notice = model.follows.storageError ?? state.message {
                        Text(notice).font(.caption).foregroundStyle(colors.accent)
                    } else if sync && !pending && state.followed == nil {
                        Text(local ? "本机已追更，正在核对账号" : "正在核对账号追更").font(.caption)
                    } else if sync {
                        Text(pending ? "账号追更结果待核对" : scope(local: local, remote: remote))
                            .font(.caption)
                    }
                }
                .foregroundStyle(colors.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                Button {
                    if pending || following || unavailable { confirming = true }
                    else if sync { change(true, owner: owner) }
                    else { model.setLocalFollowing(detail, enabled: true) }
                } label: {
                    HStack(spacing: 5) {
                        if state.busy { ProgressView().controlSize(.small) }
                        else { Image(systemName: pending ? "arrow.clockwise" : (following ? "checkmark" : "plus")) }
                        Text(sync ? title : (local ? "本机已追更" : "本机追更"))
                    }
                    .font(.subheadline.weight(.semibold))
                    .fixedSize()
                    .foregroundStyle(following ? colors.ink : colors.accent)
                    .padding(.horizontal, 13).padding(.vertical, 8)
                    .background(following ? colors.surface : colors.soft, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(state.busy)
                .accessibilityIdentifier("series.follow")
                .confirmationDialog("《\(detail.drama.title)》追更设置", isPresented: $confirming, titleVisibility: .visible) {
                    if pending {
                        Button("核对账号追更") { change(nil, owner: owner) }
                        Button("停止核对", role: .destructive) {
                            account.discardFollowingCheck(detail.drama.id, expectedOwner: owner)
                        }
                    } else if unavailable {
                        Button("重新读取账号追更") { change(nil, owner: owner) }
                        if !local { Button("仅在本机追更") { model.setLocalFollowing(detail, enabled: true) } }
                    } else if sync && eligible && local && !remote {
                        Button("同步到红果账号") { change(true, owner: owner) }
                    } else if remote && eligible && !local {
                        Button("在本机也追更") { model.setLocalFollowing(detail, enabled: true) }
                    }
                    if !pending && remote {
                        Button(local ? "取消本机和账号追更" : "取消账号追更", role: .destructive) { change(false, owner: owner) }
                    } else if !pending && local {
                        Button("取消本机追更", role: .destructive) { model.setLocalFollowing(detail, enabled: false) }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    if pending { Text("停止核对只清除本机待核对记录，无法撤回已提交的操作。") }
                }
            }
            .task(id: detail.drama.id + (sync ? owner.uuidString : "")) {
                guard sync, !pending else { return }
                await model.syncFollowing(detail, target: nil, owner: owner)
            }
        }
    }

    private func scope(local: Bool, remote: Bool) -> String {
        if remote { return local ? "本机和账号已追更" : "仅账号已追更" }
        return local ? "仅本机已追更" : "同步到红果账号"
    }

    private func change(_ target: Bool?, owner: UUID) {
        Task { await model.syncFollowing(detail, target: target, owner: owner) }
    }
}

extension View {
    func episodeMarker(_ episode: Episode, played: Bool, newAfter baseline: Int?, color: Color) -> some View {
        let isNew = baseline.map { episode.index > $0 } ?? false
        let label = "播放第 \(episode.index) 集" + (played ? "，已播放" : "") + (isNew ? "，新集" : "")
        return overlay(alignment: .topLeading) {
            if isNew {
                Circle().fill(color).frame(width: 6, height: 6).padding(5)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .accessibilityLabel(label)
    }
}

struct DetailView: View {
    let drama: Drama
    var resume: LibraryEntry? = nil
    var fromRanking = false
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var account = AccountService.shared
    @State private var detail: DramaDetail?
    @State private var loading = false
    @State private var error: String?
    @State private var selected = 0
    @State private var lastPlayback: LibraryEntry?
    @State private var reverseEpisodes = false
    @State private var showFullSummary = false
    @State private var related: [RelatedWork] = []
    @State private var relatedShelfWidth: CGFloat = 0
    @State private var studioLookup: (id: String, name: String)?
    @State private var reservationChange: ReservationChange?
    @ObservedObject private var localReservations = LocalReservations.shared
    @State private var castIntroID: String?
    @State private var visibleEpisodeID: String?
    @State private var showReviews = false
    @State private var showPosterPreview = false
    @StateObject private var reviews = SeriesReviewsModel()

    private var reviewRating: Double? {
        SeriesMetricFormat.displayRating(for: drama, detail: detail, fromRanking: fromRanking)
    }

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 640 || (geometry.size.width >= 600 && geometry.size.width > geometry.size.height)
            ZStack(alignment: wide ? .trailing : .bottom) {
                HStack(alignment: .top, spacing: 0) {
                    if wide {
                        ScrollView { information.padding(16) }.frame(width: geometry.size.width * 0.47)
                        Divider()
                    }
                    episodeScroll(wide: wide).frame(maxWidth: .infinity)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { playButton }
                .accessibilityHidden(showReviews)
                if showReviews {
                    Color.black.opacity(0.28).ignoresSafeArea().onTapGesture { showReviews = false }
                        .accessibilityHidden(true)
                    SeriesReviewsPanel(reviews: reviews, title: drama.title, rating: reviewRating, close: { showReviews = false })
                        .frame(width: wide ? min(430, geometry.size.width * 0.55) : geometry.size.width,
                               height: wide ? geometry.size.height : geometry.size.height * 0.8)
                        .background(model.appearance.background, in: RoundedRectangle(cornerRadius: 18))
                        .accessibilityAddTraits(.isModal)
                        .accessibilityAction(.escape) { showReviews = false }
                }
            }
        }.appBackground(model.appearance).navigationTitle("剧集详情").navigationBarTitleDisplayMode(.inline)
            .task(id: drama.id) { await reviews.open(seriesID: drama.id) }
            .task(id: drama.id) {
                reverseEpisodes = false
                if lastPlayback?.id != drama.id { lastPlayback = nil }
                await load()
            }
            .onChange(of: account.playbackToken) { _ in lastPlayback = nil }
            // Secondary content: a failure leaves the section out without affecting the drama itself.
            .task(id: drama.id) { await loadRelatedWorks(for: drama.id, into: $related) }
            .task(id: detail?.drama.id) { await lookupStudioIfNeeded() }
            .reservationConfirmation($reservationChange, account: account)
            .fullScreenCover(isPresented: $showPosterPreview) {
                PosterOriginalPreview(drama: detail?.drama ?? drama)
            }
    }

    @ViewBuilder private func episodeScroll(wide: Bool) -> some View {
        // Keep the same scroll view and episode IDs while the metadata moves to its own column.
        let scroll = ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !wide { information }
                episodePicker
            }.padding(wide ? 16 : 20)
        }
        if #available(iOS 17, *) {
            scroll.scrollPosition(id: $visibleEpisodeID, anchor: .top)
        } else {
            scroll
        }
    }

    @ViewBuilder private var playButton: some View {
        if let detail, !detail.episodes.isEmpty {
            Button { play(detail, index: selected) } label: {
                Label("播放第 \(detail.episodes[min(selected, detail.episodes.count - 1)].index) 集", systemImage: "play.fill")
                    .font(.headline).frame(maxWidth: .infinity).frame(height: 52)
            }
            .buttonStyle(.borderedProminent).tint(model.appearance.accent)
            .frame(maxWidth: 520)
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(maxWidth: .infinity).background(model.appearance.background)
            .accessibilityIdentifier("detail.play")
        }
    }

    private func play(_ detail: DramaDetail, index: Int) {
        model.play(detail, index: index, resume: lastPlayback ?? resume, recordsLocalHistory: resume == nil) {
            [selected = $selected, lastPlayback = $lastPlayback] entry in
            guard let index = detail.episodes.firstIndex(where: { $0.id == entry.episodeID }) else { return }
            lastPlayback.wrappedValue = entry
            selected.wrappedValue = index
        }
    }

    private var information: some View {
        let current = detail?.drama ?? drama
        let episodesText = detail?.episodeCountLabel("全")
            ?? (drama.episodeCount > 0 ? "共 \(drama.episodeCount) 集" : (loading ? "正在读取剧集" : "短剧详情"))
        let progressEntry = resume ?? model.progress(for: drama.id)
        let watchedCaption: String? = {
            if let entry = progressEntry {
                if entry.seriesCompleted, detail?.serializing != true { return "全剧已看完" }
                if entry.episodeIndex > 0 { return "看至第 \(entry.episodeIndex) 集" }
            }
            return nil
        }()
        let posterWidth: CGFloat = 114
        let posterHeight: CGFloat = posterWidth / 0.7

        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                Button { showPosterPreview = true } label: {
                    PosterView(drama: current)
                        .frame(width: posterWidth)
                        .overlay(alignment: .bottomTrailing) {
                            if !current.coverURL.isEmpty {
                                Text("看原图")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.94))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(.black.opacity(0.54), in: Capsule())
                                    .padding(6)
                            }
                        }
                        .overlay(RoundedRectangle(cornerRadius: 13).stroke(.white.opacity(model.isDark ? 0.16 : 0.45), lineWidth: 1))
                        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看《\(current.title)》海报原图")
                .accessibilityIdentifier("detail.poster")

                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(current.title)
                            .font(.title3.bold())
                            .foregroundStyle(model.appearance.ink)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 5) {
                            Text(episodesText)
                                .foregroundStyle(model.appearance.muted)
                                .layoutPriority(1)
                            if let watchedCaption {
                                Text("·")
                                    .foregroundStyle(model.appearance.muted)
                                Text(watchedCaption)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(model.appearance.accent)
                            }
                        }
                        .font(.caption)
                        .lineLimit(1)
                    }

                    Spacer(minLength: 10)

                    SeriesReviewStats(
                        detail: detail,
                        reviewCount: reviews.total,
                        rating: reviewRating,
                        onReviews: { showReviews = true }
                    )
                }
                .frame(maxWidth: .infinity, minHeight: posterHeight, alignment: .topLeading)
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 12)
            .background {
                GeometryReader { bg in
                    ZStack {
                        AsyncImage(url: URL(string: current.coverURL)) { phase in
                            if let image = phase.image {
                                image.resizable().scaledToFill()
                                    .frame(width: bg.size.width, height: bg.size.height)
                                    .blur(radius: 28, opaque: true)
                                    .opacity(model.isDark ? 0.36 : 0.28)
                                    .clipped()
                            } else {
                                Color.clear
                            }
                        }
                        LinearGradient(
                            colors: [model.appearance.background.opacity(0.15), model.appearance.background.opacity(0.75), model.appearance.background],
                            startPoint: .top, endPoint: .bottom
                        )
                    }
                }
                .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            VStack(spacing: 8) {
                favoriteButton
                if let detail {
                    FollowSeriesRow(model: model, detail: detail, colors: model.appearance)
                        .id(account.historyOwner)
                }
            }
            if let message = account.message, !message.isEmpty {
                HStack(spacing: 8) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(model.appearance.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("知道了") { account.clearMessage() }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(model.appearance.accent)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            if let tags = detail?.tags, !tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tags, id: \.self) { tag in
                            Text(tag).font(.caption.weight(.medium)).foregroundStyle(model.appearance.ink)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(model.appearance.soft, in: Capsule())
                        }
                    }
                }
                .accessibilityIdentifier("detail.tags")
            }
            if !studioName.isEmpty {
                StudioWorks(studio: studioName, currentID: drama.id)
                    .id(drama.id + ":" + studioName)
            }
            let summary = current.summary
            if !summary.isEmpty {
                VStack(alignment: .leading, spacing: 12) { SectionHeading(title: "故事简介"); Text(summary).font(.subheadline).foregroundStyle(model.appearance.muted).lineSpacing(5).lineLimit(showFullSummary ? nil : 4); if summary.count > 90 { Button(showFullSummary ? "收起" : "展开全部") { showFullSummary.toggle() }.font(.caption.weight(.semibold)).foregroundStyle(model.appearance.accent) } }
                    .padding(18).background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 18))
            }
            if let cast = detail?.cast, !cast.isEmpty { castSection(cast) }
            if loading { ProgressView("正在获取完整选集…").frame(maxWidth: .infinity).padding(30) }
            if let error { FailureView(message: error) { Task { await load() } } }
            if !related.isEmpty { relatedSection }
        }
    }

    @ViewBuilder private var episodePicker: some View {
        if let detail {
            let indexed = Array(detail.episodes.enumerated())
            let displayed = reverseEpisodes ? Array(indexed.reversed()) : indexed
            let baseline = model.followingEntry(for: detail.drama.id)?.baseline
            let history = library.visibleHistory(owner: account.historyOwner, cloud: account.history).first { $0.id == detail.drama.id }
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    SectionHeading(title: "选集", subtitle: detail.episodeCountLabel())
                    if !detail.episodes.isEmpty { EpisodeDownloadButton(detail: detail) }
                    if detail.episodes.count > 1 {
                        Button { reverseEpisodes.toggle() } label: {
                            Label(reverseEpisodes ? "倒序" : "正序", systemImage: "arrow.up.arrow.down")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(model.appearance.muted)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(model.appearance.surface, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("detail.episodes.sort")
                    }
                }
                SeasonSelector(model: model, detail: detail, works: related, colors: model.appearance) {
                    model.play($0)
                }
                .id(detail.drama.id)
                if let progress = resume ?? model.progress(for: drama.id), let label = progress.progressLabel {
                    let caption = detail.serializing == true && progress.completed
                        ? (progress.episodeIndex >= detail.latestEpisodeIndex
                            ? "已看至最新一集" : "第 \(progress.episodeIndex) 集已看完 · 接着看下一集")
                        : label
                    Text(caption).font(.caption).foregroundStyle(model.appearance.accent)
                }
                if detail.episodes.isEmpty { EmptyStateView(symbol: "film", title: "暂无可播放剧集", message: "可以稍后重试获取选集。") }
                let grid = LazyVGrid(columns: [GridItem(.adaptive(minimum: 47), spacing: 10)], spacing: 10) {
                    ForEach(displayed, id: \.element.id) { index, episode in
                        let played = selected != index && history?.hasPlayed(episode) == true
                        Button { selected = index; play(detail, index: index) } label: {
                            Text("\(episode.index)").font(.subheadline.weight(selected == index ? .bold : .regular)).frame(maxWidth: .infinity).frame(height: 46)
                                .foregroundStyle(selected == index ? .white : (played ? model.appearance.muted : model.appearance.ink))
                                .background(selected == index ? model.appearance.accent : model.appearance.surface, in: RoundedRectangle(cornerRadius: 11))
                        }.buttonStyle(.plain)
                            .episodeMarker(episode, played: played, newAfter: baseline, color: selected == index ? .white : model.appearance.accent)
                            .id(episode.id)
                    }
                }
                if #available(iOS 17, *) {
                    grid.scrollTargetLayout()
                } else {
                    grid
                }
            }
        }
    }

    /// Single unified favorite button; routes to cloud when signed in and clears both local and cloud on removal.
    private var favoriteButton: some View {
        let target = detail?.drama ?? drama
        let favorite = model.isFavorite(target)
        let busy = model.isFavoriteBusy(target)
        let pending = model.isFavoritePending(target)
        let title = pending ? "核对收藏状态" : (favorite ? "已收藏" : "收藏")
        return Button {
            model.toggleFavorite(target)
        } label: {
            HStack(spacing: 8) {
                if busy {
                    ProgressView()
                        .tint(favorite ? model.appearance.accent : model.appearance.ink)
                } else {
                    Image(systemName: favorite ? "star.fill" : "star")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(favorite ? model.appearance.accent : model.appearance.ink)
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(favorite ? model.appearance.accent : model.appearance.ink)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(favorite ? model.appearance.soft : model.appearance.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(favorite ? model.appearance.accent.opacity(0.45) : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel(pending ? "核对收藏状态" : (favorite ? "取消收藏" : "收藏"))
        .accessibilityIdentifier("detail.favorite")
    }

    private var studioName: String {
        if let current = detail?.drama, current.id == drama.id, !current.studio.isEmpty { return current.studio }
        if !drama.studio.isEmpty { return drama.studio }
        guard let studioLookup, studioLookup.id == drama.id else { return "" }
        return studioLookup.name
    }

    /// Some catalogue responses omit the studio provided by search. A title alone is never a match.
    private func lookupStudioIfNeeded() async {
        guard let current = detail?.drama, current.id == drama.id, studioName.isEmpty,
              studioLookup?.id != current.id else { return }
        let title = current.title.isEmpty ? drama.title : current.title
        guard !title.isEmpty else { return }
        let page = try? await DramaAPI.shared.search(query: title, offset: 0)
        guard !Task.isCancelled, detail?.drama.id == current.id else { return }
        studioLookup = (current.id, page?.dramas.first(where: { $0.id == current.id })?.studio ?? "")
    }

    /// Other seasons and same-IP works. An on-line work opens; an upcoming one can be reserved.
    private var relatedSection: some View {
        let spacing: CGFloat = 12
        let columns = max(1, floor((relatedShelfWidth + spacing) / (100 + spacing)))
        let cardWidth = relatedShelfWidth > 0 ? (relatedShelfWidth + spacing) / columns - spacing : 104
        return VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "相关作品")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(related) { work in
                        if work.upcoming { relatedCard(work, width: cardWidth) }
                        else { NavigationLink { DetailView(drama: work.drama) } label: { relatedCard(work, width: cardWidth) }.buttonStyle(.plain) }
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { relatedShelfWidth = $0 }
        }
    }

    private func relatedCard(_ work: RelatedWork, width: CGFloat) -> some View {
        let reserved = account.authenticated ? account.isReserved(work.id) : localReservations.contains(work.id)
        return VStack(alignment: .leading, spacing: 6) {
            ZStack {
                PosterView(drama: work.drama)
                    .frame(width: width)
                VStack {
                    HStack {
                        Text(work.season.isEmpty ? "相关" : work.season)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 2.5)
                            .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.16), lineWidth: 0.5))
                        Spacer(minLength: 0)
                    }
                    .padding(6)
                    Spacer(minLength: 0)
                    if work.upcoming {
                        ZStack(alignment: .bottom) {
                            LinearGradient(
                                colors: [.clear, .black.opacity(0.45), .black.opacity(0.78)],
                                startPoint: .top, endPoint: .bottom
                            )
                            .frame(height: 58)
                            .allowsHitTesting(false)
                            reserveCapsule(work, reserved: reserved)
                                .padding(6)
                        }
                    }
                }
            }
            .frame(width: width)
            .clipShape(RoundedRectangle(cornerRadius: 13))

            PosterTextLine(text: work.drama.title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(model.appearance.ink)

            if work.upcoming {
                PosterTextLine(text: work.releaseText.isEmpty ? "待上线" : work.releaseText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(model.appearance.accent)
            } else {
                Text("全 \(work.drama.episodeCount) 集")
                    .font(.caption2)
                    .foregroundStyle(model.appearance.muted)
                    .lineLimit(1)
            }
        }
        .frame(width: width, alignment: .topLeading)
    }

    @ViewBuilder private func reserveCapsule(_ work: RelatedWork, reserved: Bool) -> some View {
        if account.authenticated {
            Button {
                let owner = account.playbackToken
                reservationChange = reserved ? .cancel(work.drama, owner: owner) : .reserve(work, owner: owner)
            } label: {
                reservePillLabel(symbol: reserved || account.busy ? nil : "bookmark",
                                 text: reserved ? "取消预约" : (account.busy ? "预约中…" : "预约"), reserved: reserved)
            }
            .buttonStyle(.plain)
            .disabled(account.busy)
            .accessibilityLabel(reserved ? "取消《\(work.drama.title)》的预约" : "预约《\(work.drama.title)》")
        } else {
            Button {
                reservationChange = reserved ? .removeLocal(work.drama) : .local(work)
            } label: {
                reservePillLabel(symbol: reserved ? nil : "bookmark", text: reserved ? "取消预约" : "本机预约", reserved: reserved)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(reserved ? "取消《\(work.drama.title)》的本机预约" : "在本机预约《\(work.drama.title)》")
        }
    }

    private func reservePillLabel(symbol: String?, text: String, reserved: Bool) -> some View {
        HStack(spacing: 3) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 10, weight: .bold))
            }
            Text(text).font(.system(size: 11, weight: .bold)).lineLimit(1)
        }
        .foregroundStyle(reserved ? .white.opacity(0.9) : .white)
        .frame(maxWidth: .infinity).frame(height: 28)
        .background(reserved ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(model.appearance.accent), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(reserved ? 0.24 : 0), lineWidth: 0.75))
        .environment(\.colorScheme, .dark)
    }

    /// 演员表:来自上游详情响应的 celebrities 数据;点演员卡展开其简介,上游没给数据时整个区块不出现。
    private func castSection(_ cast: [CastMember]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "演员表", subtitle: "共 \(cast.count) 位")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(cast) { member in castCard(member) }
                }.padding(.vertical, 2)
            }
            if let member = cast.first(where: { $0.id == castIntroID }), !member.intro.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(member.nickname).font(.caption.weight(.semibold)).foregroundStyle(model.appearance.accent)
                    Text(member.intro).font(.caption).foregroundStyle(model.appearance.muted).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                }.padding(.top, 2).transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(18).background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 18))
        .animation(.easeOut(duration: 0.18), value: castIntroID)
    }

    private func castCard(_ member: CastMember) -> some View {
        Button {
            guard !member.intro.isEmpty else { return }
            castIntroID = castIntroID == member.id ? nil : member.id
        } label: {
            VStack(spacing: 6) {
                CastAvatar(member: member, highlighted: castIntroID == member.id)
                Text(member.nickname).font(.caption.weight(.semibold)).foregroundStyle(model.appearance.ink).lineLimit(1)
                Text(member.roleName.isEmpty ? "演员" : "饰 \(member.roleName)").font(.caption2).foregroundStyle(model.appearance.muted).lineLimit(1)
            }.frame(width: 72)
        }.buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(member.roleName.isEmpty ? "演员 \(member.nickname)" : "演员 \(member.nickname)，饰演 \(member.roleName)")
        .accessibilityHint(member.intro.isEmpty ? "" : "点按查看简介")
    }

    private func load() async {
        loading = true; error = nil
        let owner = account.historyOwner
        do {
            model.recommendationPreloads.clear(keeping: drama.id)
            let loaded: DramaDetail
            // A follow refresh replaces the API catalogue, but a recommendation may still hold an older copy.
            if model.followingEntry(for: drama.id) == nil,
               let cached = model.recommendationPreloads.cachedDetail(for: drama.id, owner: owner) {
                loaded = cached
            } else {
                loaded = try await model.libraryDetail(drama)
            }
            try Task.checkCancellation()
            detail = loaded
            if owner == account.historyOwner { model.updateFollowingDetail(loaded) }
            let lastEpisodeID = lastPlayback?.episodeID
            selected = loaded.episodes.firstIndex { $0.id == lastEpisodeID }
                ?? (resume ?? model.progress(for: drama.id))?.resumeIndex(in: loaded.episodes) ?? 0
            loading = false
        } catch is CancellationError { }
        catch { loading = false; self.error = friendlyError(error) }
    }
}

/// Keep studio search separate from season relationships. CatalogLoader deduplicates pages by ID.
private struct StudioWorks: View {
    let studio: String
    let currentID: String
    @EnvironmentObject private var model: AppModel
    @StateObject private var loader = CatalogLoader()
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 8) {
                    Text("制作方 · \(studio)").font(.subheadline.weight(.semibold))
                        .foregroundStyle(model.appearance.ink).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Text(expanded ? "收起" : "查看作品").font(.caption.weight(.medium))
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption.bold())
                }
                .foregroundStyle(model.appearance.accent)
                .frame(minHeight: 46)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("detail.studio")
            if expanded {
                works.padding(.bottom, 12)
                    .onAppear { if !loader.hasLoaded { load() } }
                    .onDisappear { loader.cancel() }
            }
        }
        .padding(.horizontal, 14)
        .background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    private var works: some View {
        let matches = loader.dramas.filter { $0.id != currentID && $0.studio == studio }
        return VStack(alignment: .leading, spacing: 8) {
            if !matches.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(matches) { work in
                            NavigationLink { DetailView(drama: work) } label: {
                                DramaPoster(drama: work).frame(width: 104)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("detail.studio.work.\(work.id)")
                        }
                    }
                }
            }
            if loader.isLoading {
                ProgressView("正在查找同制作方作品…").font(.caption)
            } else if loader.error != nil {
                Button("加载失败，点按重试", action: load)
            } else if loader.hasMore {
                Button(matches.isEmpty ? "继续查找同制作方作品" : "加载更多作品", action: load)
            } else if matches.isEmpty && loader.hasLoaded {
                Text("暂未找到其他同制作方作品").font(.footnote).foregroundStyle(model.appearance.muted)
            }
        }
        .font(.subheadline)
        .tint(model.appearance.accent)
    }

    private func load() {
        loader.load { try await DramaAPI.shared.search(query: studio, offset: $0) }
    }
}

/// 演员头像;缺失或加载失败时显示名字首字,占位与海报使用同一组暖色。
private struct CastAvatar: View {
    let member: CastMember
    var highlighted = false
    var body: some View {
        AsyncImage(url: URL(string: member.avatarURL)) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [Color(hex: 0xDDC3AF), Color(hex: 0x8E7062)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Text(String(member.nickname.prefix(1))).font(.system(size: 22, weight: .semibold)).foregroundStyle(.white.opacity(0.95))
                }
            }
        }
        .frame(width: 52, height: 52)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color(hex: 0x8E7062).opacity(highlighted ? 0.55 : 0.25), lineWidth: highlighted ? 1.5 : 1))
        .animation(.easeOut(duration: 0.18), value: highlighted)
    }
}

/// 原生全屏海报原图查看器，支持双指缩放、双击缩放与轻点关闭。
private struct PosterOriginalPreview: View {
    let drama: Drama
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
                .onTapGesture { dismiss() }
            AsyncImage(url: URL(string: drama.coverURL)) { phase in
                if let image = phase.image {
                    zoomablePoster(image)
                        .onTapGesture(count: 2) {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                scale = scale > 1.1 ? 1 : 2.2
                                lastScale = scale
                            }
                        }
                        .onTapGesture { dismiss() }
                } else {
                    PosterView(drama: drama).frame(maxWidth: 280)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(16)

            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .padding(18)
            .accessibilityLabel("关闭海报预览")
            .accessibilityIdentifier("detail.posterClose")
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private func zoomablePoster(_ image: Image) -> some View {
        let poster = image.resizable().scaledToFit().scaleEffect(scale)
        if #available(iOS 17, *) {
            poster.gesture(
                MagnifyGesture()
                    .onChanged { updateScale($0.magnification) }
                    .onEnded { _ in lastScale = scale }
            )
        } else {
            poster.gesture(
                MagnificationGesture()
                    .onChanged { updateScale($0) }
                    .onEnded { _ in lastScale = scale }
            )
        }
    }

    private func updateScale(_ magnification: CGFloat) {
        scale = min(max(lastScale * magnification, 1), 3.5)
    }
}
