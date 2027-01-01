// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

@MainActor
struct Charts: View {
    @EnvironmentObject private var store: Store
    @State private var board = RankBoard.all
    @State private var entries: [RankEntry] = []
    @State private var request: Task<Void, Never>?
    @State private var error: String?
    @State private var retryRefresh = false
    @State private var next: Int? = 1
    @State private var current: String?

    private var featured: RankEntry? { entries.first { $0.id == current } ?? entries.first }

    var body: some View {
        ZStack {
            Backdrop(drama: featured?.drama).animation(.easeInOut(duration: 0.3), value: featured?.id)
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 30) {
                    Wordmark()
                    Spacer()
                    ForEach(RankBoard.allCases) { item in
                        TVFilter(title: item.label + "榜", selected: board == item) {
                            guard board != item else { return }
                            cancel()
                            board = item
                            entries = []
                            current = nil
                            next = 1
                            load(item)
                        }
                    }
                    Button { load(board, refresh: true) } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("刷新榜单")
                        .disabled(request != nil)
                }.focusSection()
                if let featured {
                    ChartHero(entry: featured, board: board)
                    HStack {
                        Text(board.label + "热播榜").font(.system(size: 33, weight: .bold))
                        Spacer()
                        if request != nil { ProgressView().scaleEffect(0.7) }
                        Text(error ?? "已载入 \(entries.count) 部")
                            .font(.system(size: 23)).foregroundStyle(Palette.secondary).lineLimit(1)
                    }
                    posters.id(board)
                } else {
                    Spacer()
                    if let error {
                        MessagePanel(title: "榜单加载失败", message: error) { load(board, refresh: true) }
                        NavigationLink("播放本机测试片", value: TestReel.card).frame(maxWidth: .infinity)
                    } else {
                        ProgressView("正在载入榜单…").frame(maxWidth: .infinity)
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 34).padding(.top, 34)
        }
        .buttonStyle(TVButtonStyle())
        .onAppear { if entries.isEmpty { load(board) } }
        .onDisappear { cancel() }
    }

    private var posters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 36) {
                ForEach(entries) { item in
                    Poster(drama: item.drama, rank: item.rank, width: 210) {
                        current = item.id
                        if error == nil, entries.suffix(5).contains(where: { $0.id == item.id }) {
                            load(board)
                        }
                    }
                }
                if next != nil || error != nil {
                    Button(error == nil ? "加载更多" : "重试") {
                        load(board, refresh: error != nil && retryRefresh)
                    }
                    .disabled(request != nil)
                    .padding(.horizontal, 30)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 25)
        }
        .frame(height: 390)
        .focusSection()
    }

    private func cancel() {
        request?.cancel()
        request = nil
    }

    private func load(_ selection: RankBoard, refresh: Bool = false) {
        guard request == nil, let page = refresh ? 1 : next else { return }
        error = nil
        request = Task { @MainActor in
            defer { if !Task.isCancelled { request = nil } }
            do {
                let result = try await DramaAPI.shared.rank(board: selection, page: page)
                guard !Task.isCancelled, selection == board else { return }
                var seen = Set<String>()
                let combined = (refresh ? [] : entries) + result.entries
                let updated = combined.filter { seen.insert($0.id).inserted }
                guard !updated.isEmpty else { throw HGError.message("这个榜单暂时没有内容。") }
                let advanced = refresh || updated.count > entries.count
                next = advanced && result.page == page && page < min(100, result.totalPages) ? page + 1 : nil
                entries = updated
                if refresh { current = entries.first?.id }
                store.add(result.entries.map(\.drama))
            } catch {
                if !Task.isCancelled && selection == board {
                    retryRefresh = refresh
                    self.error = friendlyError(error)
                }
            }
        }
    }
}

private struct ChartHero: View {
    let entry: RankEntry
    let board: RankBoard

    var body: some View {
        HStack(spacing: 55) {
            VStack(alignment: .leading, spacing: 14) {
                Text("\(board.label)榜  ·  第 \(entry.rank) 名")
                    .font(.system(size: 26, weight: .bold)).foregroundStyle(Palette.peach)
                Text(entry.drama.title)
                    .font(.system(size: 60, weight: .heavy))
                    .lineLimit(2).minimumScaleFactor(0.64)
                MetaLine(drama: entry.drama, heat: entry.heat)
                if !entry.drama.summary.isEmpty {
                    Text(entry.drama.summary).font(.system(size: 26))
                        .lineSpacing(5).foregroundStyle(Palette.secondary).lineLimit(2)
                }
            }
            .frame(maxWidth: 1020, alignment: .leading)
            Spacer(minLength: 0)
            CoverArt(card: entry.drama)
                .frame(width: 198, height: 268)
                .clipShape(RoundedRectangle(cornerRadius: 19))
                .shadow(color: .black.opacity(0.36), radius: 26, y: 16)
                .id(entry.id)
                .padding(.trailing, 110)
        }
        .padding(.horizontal, 30)
        .frame(maxHeight: .infinity)
    }
}
