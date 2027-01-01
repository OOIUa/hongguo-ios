// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

@MainActor
struct SearchScreen: View {
    @EnvironmentObject private var store: Store
    @StateObject private var loader = CatalogLoader()
    @State private var text = ""
    @State private var submitted = ""
    @State private var suggestions: [Drama] = []
    @State private var suggestionError: String?
    @State private var retry = 0

    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearching: Bool { !submitted.isEmpty && submitted == query }
    private var validKeyword: Bool {
        !query.isEmpty && query.count <= 80 && !query.contains("://") && Browse.seriesID(query) == nil
    }

    private var local: [Drama] {
        let known = store.history.map(\.drama) + store.favorites + store.index + suggestions
        if query.isEmpty { return Array(Browse.unique(known).prefix(18)) }
        if let id = Browse.seriesID(query) {
            let exact = known.first { $0.id == id }
            return [exact ?? Drama(id: id, title: "打开剧集详情", coverURL: "", summary: "", episodeCount: 0)]
        }
        return validKeyword ? Browse.local(query, in: known) : []
    }

    var body: some View {
        let cards = isSearching ? Browse.unique(loader.dramas + local) : local
        ZStack {
            Backdrop()
            VStack(alignment: .leading, spacing: 26) {
                HStack(spacing: 26) {
                    TextField("输入剧名、官网链接或剧集编号", text: $text)
                        .onSubmit { search() }
                        .onChange(of: query) { _, newValue in
                            guard submitted != newValue else { return }
                            loader.cancel()
                            submitted = ""
                        }
                    Button("搜索") { search() }
                        .buttonStyle(TVButtonStyle(selected: true))
                        .disabled(!validKeyword || loader.isLoading)
                    if !query.isEmpty { Button("清空") { text = "" } }
                }
                .buttonStyle(TVButtonStyle())
                .focusSection()
                Text(caption(count: cards.count)).font(.system(size: 26))
                    .foregroundStyle(Palette.secondary).lineLimit(2)
                ScrollView {
                    if isSearching {
                        TVResults(cards: cards, loader: loader) { load(submitted) }
                    } else if query.isEmpty && cards.isEmpty {
                        if let suggestionError {
                            MessagePanel(title: "暂时无法载入热播剧", message: suggestionError) { retry += 1 }
                        } else {
                            ProgressView("正在加载热播剧…")
                        }
                    } else {
                        CardGrid(cards: cards)
                    }
                }
                // Typing a link or number alone must not issue a metadata lookup.
                .environment(\.allowCoverLookup, isSearching || query.isEmpty)
                .id(query)
                .focusSection()
            }
            .padding(.horizontal, 34).padding(.top, 38)
        }
        .task(id: query.isEmpty ? retry : -1) {
            guard query.isEmpty, local.isEmpty else { return }
            suggestionError = nil
            do {
                let board = try await DramaAPI.shared.rank(board: .all, page: 1)
                try Task.checkCancellation()
                suggestions = Array(board.entries.prefix(18).map(\.drama))
                if suggestions.isEmpty { suggestionError = "官网暂无热播剧，请直接输入剧名搜索。" }
            } catch {
                if !Task.isCancelled { suggestionError = friendlyError(error) }
            }
        }
        .onDisappear {
            loader.cancel()
            if !loader.hasLoaded { submitted = "" }
        }
    }

    private func caption(count: Int) -> String {
        if query.isEmpty {
            if count == 0 { return "也可以用 iPhone 键盘粘贴红果官网链接。" }
            return suggestions.isEmpty ? "最近浏览和收藏" : "最近浏览、收藏和热播剧"
        }
        if Browse.seriesID(query) != nil { return "已识别剧集编号，选择卡片查看详情。" }
        if !validKeyword { return "请输入 80 字以内的剧名，或粘贴红果官网的详情页、播放页链接。" }
        if !isSearching { return "本机匹配 \(count) 部，选择「搜索」查找更多剧集。" }
        if loader.isLoading { return "正在搜索「\(submitted)」…" }
        if loader.dramas.isEmpty && count > 0 { return "本机匹配 \(count) 部" }
        return "「\(submitted)」 · 共 \(count) 部"
    }

    // Local matches update while typing. Only explicit submission sends a keyword.
    private func search() {
        guard validKeyword, !loader.isLoading else { return }
        submitted = query
        load(query, reset: true)
    }

    private func load(_ term: String, reset: Bool = false) {
        guard !term.isEmpty, term == query else { return }
        loader.load(reset: reset, onSuccess: { store.add($0) }) { offset in
            do {
                let page = try await DramaAPI.shared.search(query: term, offset: offset)
                let covers = page.dramas.filter { TVArtwork.url($0.coverURL) != nil }.count
                TVDiagnostics.log("search", "items=\(page.dramas.count) covers=\(covers)")
                return page
            } catch {
                if !Task.isCancelled { TVDiagnostics.log("search", "error=\(TVDiagnostics.code(error))") }
                throw error
            }
        }
    }
}
