// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

private enum RankTabSelection: Hashable {
    case drama(RankBoard)
    case actor
}

private struct RankPodiumSlot<Value: Identifiable>: Identifiable {
    let value: Value
    let rank: Int
    var id: Value.ID { value.id }
}

struct RankView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var board: RankBoard? = .all
    @State private var actorBoard = ActorBoard.drama
    @Namespace private var boardNamespace

    private var activeSelection: RankTabSelection {
        if let board { return .drama(board) }
        return .actor
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorialHeroHeader(onBack: { dismiss() }) {
                VStack(spacing: 2) {
                    Text("红果热播榜单")
                        .font(.system(size: 17, weight: .black))
                        .foregroundStyle(.white)
                    Text("每日实时更新 · 发现当下最火")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.78))
                }
            } bottom: {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(RankBoard.allCases) { item in
                            boardPill(label: item.label, selected: activeSelection == .drama(item)) {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                    board = item
                                }
                            }
                        }
                        boardPill(label: "演员榜", selected: activeSelection == .actor) {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                board = nil
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }

            GeometryReader { geometry in
                let maxWidth: CGFloat? = geometry.size.width >= 640 ? 780 : nil
                Group {
                    if let board {
                        DramaRankList(board: board).id(board)
                    } else {
                        ActorRankEntries(board: $actorBoard).id(actorBoard)
                    }
                }
                .frame(maxWidth: maxWidth)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .background(model.appearance.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .secondaryPage()
    }

    private func boardPill(label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        let theme = model.appearance
        let inactiveInk = theme.dark ? theme.ink.opacity(0.8) : Color.white.opacity(0.92)
        return Button(action: action) {
            Text(label)
                .font(.system(size: 13, weight: selected ? .bold : .medium))
                .foregroundStyle(selected ? EditorialPalette.heroSelectionInk(theme) : inactiveInk)
                .lineLimit(1)
                .padding(.horizontal, 15)
                .frame(minHeight: 34)
                .background {
                    if selected {
                        Capsule()
                            .fill(EditorialPalette.heroSelection(theme))
                            .overlay {
                                if theme.dark {
                                    Capsule().strokeBorder(EditorialPalette.accentBorder(theme))
                                }
                            }
                            .matchedGeometryEffect(id: "rankBoardPill", in: boardNamespace)
                    } else {
                        Capsule()
                            .fill(EditorialPalette.heroControl(theme))
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct DramaRankList: View {
    let board: RankBoard
    @EnvironmentObject private var model: AppModel
    @State private var entries: [RankEntry] = []
    @State private var page = 0
    @State private var totalPages = 0
    @State private var loading = false
    @State private var error: String?
    @State private var request: Task<Void, Never>?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 11) {
                if entries.count >= 3 {
                    dramaPodium(Array(entries.prefix(3)))
                    ForEach(entries.dropFirst(3)) { entry in
                        NavigationLink { DetailView(drama: entry.drama, fromRanking: true) } label: { row(entry) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("rank.series.\(entry.id)")
                            .onAppear { if entry.id == entries.last?.id { loadMore() } }
                    }
                } else {
                    ForEach(entries) { entry in
                        NavigationLink { DetailView(drama: entry.drama, fromRanking: true) } label: { row(entry) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("rank.series.\(entry.id)")
                            .onAppear { if entry.id == entries.last?.id { loadMore() } }
                    }
                }
                if let error { FailureView(message: error) { self.error = nil; loadMore() } }
                if loading { ProgressView().frame(maxWidth: .infinity).padding(20) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .onAppear { if entries.isEmpty && !loading { reset() } }
        .onDisappear { request?.cancel(); loading = false }
    }

    private func dramaPodium(_ topThree: [RankEntry]) -> some View {
        // 视觉领奖台顺序：第 2 名（左）· 第 1 名（中，升高高亮）· 第 3 名（右）
        let ordered: [RankPodiumSlot<RankEntry>] = [
            RankPodiumSlot(value: topThree[1], rank: 2),
            RankPodiumSlot(value: topThree[0], rank: 1),
            RankPodiumSlot(value: topThree[2], rank: 3),
        ]
        return HStack(alignment: .bottom, spacing: 10) {
            ForEach(ordered) { slot in
                let entry = slot.value
                let isFirst = slot.rank == 1
                let medal = EditorialPalette.rankMedalColor(slot.rank, dark: model.appearance.dark)
                NavigationLink { DetailView(drama: entry.drama, fromRanking: true) } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        PosterView(drama: entry.drama)
                            .overlay(alignment: .bottom) {
                                LinearGradient(
                                    colors: [.clear, .black.opacity(0.72)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                                .frame(height: 46)
                                .clipShape(RoundedRectangle(cornerRadius: 13))
                                .allowsHitTesting(false)
                            }
                            .overlay(alignment: .topLeading) {
                                Text("TOP \(slot.rank)")
                                    .font(.system(size: 10, weight: .black))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2.5)
                                    .background(medal, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .padding(6)
                            }
                            .overlay(alignment: .topTrailing) { SeriesScoreBadge(drama: entry.drama).padding(6) }
                            .overlay(alignment: .bottomLeading) {
                                if !entry.heat.isEmpty {
                                    Text(entry.heat)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.95))
                                        .lineLimit(1)
                                        .padding(.horizontal, 7)
                                        .padding(.bottom, 5)
                                }
                            }
                            .overlay {
                                if isFirst {
                                    RoundedRectangle(cornerRadius: 13)
                                        .stroke(medal, lineWidth: 2)
                                }
                            }

                        Text(entry.drama.title)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(model.appearance.ink)
                            .lineLimit(1)
                        Text(entry.drama.episodeCount > 0 ? "全 \(entry.drama.episodeCount) 集" : "查看剧集")
                            .font(.system(size: 11))
                            .foregroundStyle(model.appearance.muted)
                            .lineLimit(1)
                    }
                    .padding(.bottom, isFirst ? 8 : 0)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("rank.series.\(entry.id)")
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    private func row(_ entry: RankEntry) -> some View {
        let medal = (1...3).contains(entry.rank)
            ? EditorialPalette.rankMedalColor(entry.rank, dark: model.appearance.dark)
            : model.appearance.muted
        return HStack(alignment: .center, spacing: 12) {
            Text(entry.rank > 0 ? String(entry.rank) : "–")
                .font(.system(size: 16, weight: .black).monospacedDigit())
                .frame(width: 28)
                .foregroundStyle(medal)

            PosterView(drama: entry.drama).frame(width: 72)
                .overlay(alignment: .topTrailing) { SeriesScoreBadge(drama: entry.drama).padding(5) }

            VStack(alignment: .leading, spacing: 5) {
                Text(entry.drama.title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(model.appearance.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                let facts = [entry.heat, entry.drama.episodeCount > 0 ? "全 \(entry.drama.episodeCount) 集" : ""]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · ")
                if !facts.isEmpty {
                    Text(facts)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(model.appearance.accent)
                        .lineLimit(1)
                }
                if !entry.drama.summary.isEmpty {
                    Text(entry.drama.summary)
                        .font(.caption)
                        .foregroundStyle(model.appearance.muted)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(11)
        .background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(EditorialPalette.cardBorder(dark: model.appearance.dark), lineWidth: 1)
        )
        .contentShape(Rectangle())
    }

    private func reset() {
        request?.cancel(); entries = []; page = 0; totalPages = 0; error = nil; loading = false
        load(board: board, page: 1)
    }

    private func loadMore() {
        guard !loading, error == nil, page == 0 || page < totalPages else { return }
        load(board: board, page: page + 1)
    }

    private func load(board: RankBoard, page next: Int) {
        loading = true
        request = Task {
            do {
                let result = try await DramaAPI.shared.rank(board: board, page: next)
                try Task.checkCancellation()
                guard board == self.board else { return }
                let known = Set(entries.map(\.id))
                entries += result.entries.filter { !known.contains($0.id) }
                page = result.page; totalPages = result.totalPages; loading = false
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                loading = false; self.error = friendlyError(error)
            }
        }
    }
}

private struct ActorRankEntries: View {
    @Binding var board: ActorBoard
    @EnvironmentObject private var model: AppModel
    @State private var actors: [RankedActor] = []
    @State private var next: ActorRankCursor?
    @State private var loaded = false
    @State private var loading = false
    @State private var error: String?
    @State private var request = UUID()
    @State private var finishedRequest: UUID?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 11) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ActorBoard.allCases) { item in
                            EditorialTagChip(title: item.title, selected: item == board) {
                                board = item
                            }
                        }
                    }
                    .padding(.bottom, 4)
                }

                if actors.count >= 3 {
                    actorPodium(Array(actors.prefix(3)))
                    ForEach(actors.dropFirst(3)) { actor in
                        actorRow(actor)
                    }
                } else {
                    ForEach(actors) { actor in
                        actorRow(actor)
                    }
                }

                if let error {
                    FailureView(message: error) { request = UUID() }
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity).padding()
                } else if next != nil {
                    Button("加载更多演员") { request = UUID() }.frame(maxWidth: .infinity, minHeight: 44)
                } else if loaded && actors.isEmpty {
                    EmptyStateView(symbol: "person.2", title: "暂无演员榜数据", message: "请稍后再来看看。")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .task(id: request) {
            guard finishedRequest != request, !loaded || next != nil else { return }
            loading = true
            error = nil
            let ticket = request
            defer {
                if !Task.isCancelled {
                    loading = false
                    finishedRequest = ticket
                }
            }
            do {
                let result = try await CommunityCatalog.actors(board, cursor: next)
                try Task.checkCancellation()
                let known = Set(actors.map(\.id))
                actors += result.actors.filter { !known.contains($0.id) }
                next = result.next
                loaded = true
            } catch { if !Task.isCancelled { self.error = friendlyError(error) } }
        }
    }

    private func actorPodium(_ topThree: [RankedActor]) -> some View {
        let ordered: [RankPodiumSlot<RankedActor>] = [
            RankPodiumSlot(value: topThree[1], rank: 2),
            RankPodiumSlot(value: topThree[0], rank: 1),
            RankPodiumSlot(value: topThree[2], rank: 3),
        ]
        return HStack(alignment: .bottom, spacing: 10) {
            ForEach(ordered) { slot in
                let actor = slot.value
                let isFirst = slot.rank == 1
                let medal = EditorialPalette.rankMedalColor(slot.rank, dark: model.appearance.dark)
                NavigationLink { SearchView(initialQuery: actor.name) } label: {
                    VStack(spacing: 6) {
                        Text("TOP \(slot.rank)")
                            .font(.system(size: 10, weight: .black))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(medal, in: Capsule())

                        AsyncImage(url: actor.avatar) { phase in
                            if let image = phase.image {
                                image.resizable().scaledToFill()
                            } else {
                                Text(String(actor.name.prefix(1)))
                                    .font(.system(size: isFirst ? 20 : 17, weight: .bold))
                                    .foregroundStyle(model.appearance.accent)
                            }
                        }
                        .frame(width: isFirst ? 56 : 46, height: isFirst ? 56 : 46)
                        .background(model.appearance.soft, in: Circle())
                        .clipShape(Circle())
                        .overlay {
                            if isFirst { Circle().stroke(medal, lineWidth: 2) }
                        }

                        Text(actor.name)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(model.appearance.ink)
                            .lineLimit(1)

                        if !actor.popularity.isEmpty {
                            Text(actor.popularity)
                                .font(.system(size: 11))
                                .foregroundStyle(model.appearance.accent)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 8)
                    .padding(.vertical, isFirst ? 14 : 10)
                    .background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(
                                isFirst ? EditorialPalette.accentBorder(model.appearance) : EditorialPalette.cardBorder(dark: model.appearance.dark),
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityHint("搜索演员作品")
                .accessibilityIdentifier("rank.actor.\(actor.id)")
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 4)
    }

    private func actorRow(_ actor: RankedActor) -> some View {
        let medal = (1...3).contains(actor.rank)
            ? EditorialPalette.rankMedalColor(actor.rank, dark: model.appearance.dark)
            : model.appearance.muted
        return NavigationLink { SearchView(initialQuery: actor.name) } label: {
            HStack(spacing: 12) {
                Text(actor.rank > 0 ? String(actor.rank) : "–")
                    .font(.system(size: 16, weight: .black).monospacedDigit())
                    .foregroundStyle(medal)
                    .frame(minWidth: 26)

                AsyncImage(url: actor.avatar) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                    else { Text(String(actor.name.prefix(1))).font(.headline).foregroundStyle(model.appearance.accent) }
                }
                .frame(width: 48, height: 48)
                .background(model.appearance.soft, in: Circle())
                .clipShape(Circle())

                VStack(alignment: .leading, spacing: 4) {
                    Text(actor.name)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(model.appearance.ink)
                    if !actor.popularity.isEmpty {
                        Text(actor.popularity)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(model.appearance.accent)
                    }
                    if !actor.intro.isEmpty {
                        Text(actor.intro)
                            .font(.caption)
                            .foregroundStyle(model.appearance.muted)
                            .lineLimit(2)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(model.appearance.muted)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(EditorialPalette.cardBorder(dark: model.appearance.dark), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("搜索演员作品")
        .accessibilityIdentifier("rank.actor.\(actor.id)")
    }
}
