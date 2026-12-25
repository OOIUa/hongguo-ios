// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct LibraryView: View {
    var visit = 0
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var account = AccountService.shared
    @ObservedObject private var localReservations = LocalReservations.shared
    @AppStorage("libraryChannelOrder") private var savedOrder = ""
    @State private var section = LibraryChannel.order(UserDefaults.standard.string(forKey: "libraryChannelOrder") ?? "")[0]
    @State private var page: CGFloat?
    @State private var editing = false
    @State private var folder: FavoriteFolderSelection?
    @State private var ordering = false
    @State private var episodes: Drama?
    @State private var removed: [FollowingEntry] = []
    @State private var removalOwner: String?
    @State private var accountSection: Int?
    private var owner: String? { account.historyOwner }
    private var channels: [LibraryChannel] { LibraryChannel.order(savedOrder) }
    private var followsVisible: Bool { section == .overview || section == .following }
    private var colors: ThemeColors { model.appearance }

    var body: some View {
        VStack(spacing: 6) {
            header
            if followsVisible, let message = model.follows.storageError ?? (model.following.isEmpty ? nil : model.followingRefreshError) {
                HStack {
                    Text(message).font(.footnote).foregroundStyle(colors.muted)
                    Spacer()
                    Button("重试") { Task { await model.refreshFollowing(force: true) } }.font(.footnote.bold())
                }.padding(.horizontal, 16)
            }
            pages
        }
        .appBackground(colors).navigationTitle("片单").tabRoot(colors)
        .onChange(of: visit) { _ in reset() }
        .onChange(of: section) { _ in editing = false; removed = []; refresh() }
        .onChange(of: owner) { _ in reset(); episodes = nil; accountSection = nil; refresh() }
        .onChange(of: folder?.current(in: account)?.id) { if $0 == nil { folder = nil } }
        .onChange(of: phase) { if $0 == .active && model.tabSelection.index == 2 { refresh() } }
        .onAppear { refresh() }
        .task(id: owner) { if owner != nil { await account.backfillPlaceholderFavoritesIfNeeded() } }
        .sheet(isPresented: $ordering) {
            ChannelOrderSheet(order: channels) { updated in
                savedOrder = updated.map(\.rawValue).joined(separator: ",")
                section = updated[0]
                page = nil
            }
        }
        .sheet(item: $episodes) { LibraryEpisodeSheet(drama: $0) }
        .navigationDestination(forItem: $accountSection) { AccountView(initialSection: $0) }
        .overlay(alignment: .bottom) { undoBar }
    }

    private var header: some View {
        HStack(spacing: 8) {
            ChannelStrip(items: channels, selection: channelBinding, prefix: "library",
                         badge: model.following.contains { $0.newEpisodeCount > 0 } ? .following : nil,
                         page: page, title: { $0.title })
            Spacer(minLength: 0)
            if !editing {
                if owner != nil {
                    Menu {
                        Button { ordering = true } label: { Label("频道排序", systemImage: "arrow.up.arrow.down") }
                        Button { accountSection = 3 } label: { Label("点赞", systemImage: "heart") }
                        Button { accountSection = 2 } label: { Label("预约", systemImage: "calendar") }
                    } label: { Image(systemName: "ellipsis.circle").frame(width: 34, height: 44) }
                        .accessibilityLabel("片单选项")
                } else {
                    Button { ordering = true } label: {
                        Image(systemName: "arrow.up.arrow.down").font(.system(size: 17, weight: .semibold))
                            .frame(width: 36, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel("频道排序").accessibilityIdentifier("library.sort")
                }
            }
            if section == .following && !model.following.isEmpty {
                Button(editing ? "完成" : "编辑") { editing.toggle(); removed = [] }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(editing ? colors.accent : colors.muted)
                    .frame(minHeight: 44).accessibilityIdentifier("following.edit")
            } else if section == .history || (section == .favorites && folder?.current(in: account) == nil) {
                LibraryActions(favorites: section == .favorites, owner: owner, editing: $editing)
            }
        }
        .foregroundStyle(colors.ink).buttonStyle(.plain)
        .padding(.horizontal, 16).padding(.top, 6)
    }

    private var channelBinding: Binding<LibraryChannel> {
        Binding(get: { section }, set: { next in
            if next != section {
                editing = false
                withAnimation(.easeInOut(duration: 0.28)) { section = next }
            }
        })
    }

    @ViewBuilder private var pages: some View {
        if editing {
            content(section)
        } else {
            TabView(selection: $section) {
                ForEach(channels) { item in
                    content(item)
                        .background(GeometryReader { geo in
                            let width = max(1, geo.size.width)
                            let offset = geo.frame(in: .named("libraryPager")).minX / width
                            let index = CGFloat(channels.firstIndex(of: item) ?? 0)
                            Color.clear.preference(key: LibraryPagePosition.self,
                                                   value: abs(offset) <= 0.5 ? index - offset : nil)
                        })
                        .tag(item)
                }
            }
            .id(savedOrder)
            .tabViewStyle(.page(indexDisplayMode: .never))
            .coordinateSpace(name: "libraryPager")
            .onPreferenceChange(LibraryPagePosition.self) { value in
                guard let value else { return }
                let fraction = abs(value - value.rounded())
                page = fraction > 0.001 ? min(max(value, 0), CGFloat(channels.count - 1)) : nil
            }
        }
    }

    @ViewBuilder private func content(_ channel: LibraryChannel) -> some View {
        switch channel {
        case .overview:
            LibraryOverviewSection(history: model.visibleHistory, favorites: model.visibleFavorites, following: model.following,
                                   released: ReservationListing.playable(localReservations.entries, cloud: account.reservations, owner: owner),
                                   onChannel: { channelBinding.wrappedValue = $0 }, onEpisodes: { episodes = $0 })
        case .following:
            FollowingSection(history: model.visibleHistory, following: model.following, editing: $editing,
                             refreshing: model.followingRefreshing,
                             onRefresh: { await model.refreshFollowing(force: true) },
                             onRemove: remove, onEpisodes: { episodes = $0 })
        case .favorites, .history:
            let grid = ScrollView {
                LibraryGrid(favorites: channel == .favorites, owner: owner, editing: $editing, folder: $folder)
                    .padding(.horizontal, 16).padding(.vertical, 10)
            }
            if channel == .favorites, owner != nil {
                grid.refreshable { await account.refresh(reloadFavoriteCounts: true) }
            } else { grid }
        }
    }

    private func refresh() {
        if followsVisible { Task { await model.refreshFollowing() } }
    }

    private func reset() {
        editing = false
        folder = nil
        removed = []
        page = nil
        section = channels[0]
    }

    private func remove(_ ids: Set<String>) {
        guard owner == model.follows.owner else { return }
        let before = model.following.filter { ids.contains($0.id) }
        model.follows.remove(ids)
        if model.follows.storageError == nil {
            removalOwner = owner
            removed = before
        }
    }

    @ViewBuilder private var undoBar: some View {
        if !removed.isEmpty && owner == removalOwner {
            HStack {
                Text("已取消追更 \(removed.count) 部剧").foregroundStyle(colors.ink)
                Spacer()
                Button("撤销") {
                    model.follows.restore(removed, owner: removalOwner)
                    if model.follows.storageError == nil { removed = [] }
                }.foregroundStyle(colors.accent)
            }
            .font(.subheadline.weight(.semibold)).padding(16)
            .background(colors.surface, in: RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3).padding(16)
            .task(id: removed) {
                do { try await Task.sleep(nanoseconds: 5_000_000_000); removed = [] } catch {}
            }
        }
    }
}

private struct LibraryPagePosition: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) { value = nextValue() ?? value }
}

private struct ChannelOrderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    @State var order: [LibraryChannel]
    let onSave: ([LibraryChannel]) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(order) { channel in
                        HStack {
                            Text(channel.title).foregroundStyle(model.appearance.ink)
                            Spacer()
                            move(channel, by: -1)
                            move(channel, by: 1)
                        }.listRowBackground(model.appearance.surface)
                    }
                } footer: { Text("打开片单时，默认显示排在第一位的频道。") }
            }
            .scrollContentBackground(.hidden).background(model.appearance.background)
            .navigationTitle("频道排序").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { onSave(order); dismiss() }.accessibilityIdentifier("library.sort.save")
                }
            }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }

    private func move(_ item: LibraryChannel, by step: Int) -> some View {
        let index = order.firstIndex(of: item) ?? 0
        let next = index + step
        return Button {
            withAnimation { order.swapAt(index, next) }
        } label: {
            Image(systemName: step < 0 ? "arrow.up" : "arrow.down").frame(width: 40, height: 38)
        }.buttonStyle(.borderless).disabled(!order.indices.contains(next))
            .accessibilityLabel((step < 0 ? "上移" : "下移") + item.title)
            .accessibilityIdentifier("library.sort.\(step < 0 ? "up" : "down").\(item.rawValue)")
    }
}

/// A directory refresh may replace the membership or remove a folder. Only retain its
/// identity, scoped to the authenticated session that supplied it.
struct FavoriteFolderSelection {
    let session: UUID
    let id: String

    @MainActor func current(in account: AccountService) -> FavoriteFolder? {
        guard account.historyOwner != nil, account.playbackToken == session else { return nil }
        return account.favoriteFolders.first { $0.id == id }
    }
}

/// Keep the merged shelf's ordering, progress and metadata, but never put device-only
/// favorites in a cloud folder, even when using cached membership.
struct FavoriteFolderShelf<Content: View>: View {
    let entries: [LibraryEntry]
    @Binding var selection: FavoriteFolderSelection?
    var onSelect: () -> Void = {}
    @ViewBuilder var content: ([LibraryEntry]) -> Content
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var account = AccountService.shared

    var body: some View {
        let current = selection?.current(in: account)
        let cloudIDs = Set(account.favorites.map(\.id)).intersection(entries.map(\.id))
        let visible = current.map { folder in
            entries.filter { cloudIDs.contains($0.id) && folder.seriesIDs.contains($0.id) }
        } ?? entries
        if account.historyOwner != nil && (!account.favoriteFolders.isEmpty || account.foldersUnavailable) {
            VStack(alignment: .leading, spacing: 8) {
                if !account.favoriteFolders.isEmpty {
                    chips(current: current, cloudIDs: cloudIDs)
                }
                if let message = notice(for: current) {
                    Text(message).font(.caption).foregroundStyle(model.appearance.muted)
                        .accessibilityIdentifier("favoriteFolder.notice")
                }
                if current != nil {
                    Text("请在「全部收藏」中管理收藏").font(.caption).foregroundStyle(model.appearance.muted)
                        .accessibilityIdentifier("favoriteFolder.readOnly")
                }
            }
        }
        if let current, visible.isEmpty {
            Text(emptyMessage(for: current)).foregroundStyle(model.appearance.muted)
                .frame(maxWidth: .infinity).padding(.vertical, 24)
        } else {
            content(visible)
        }
    }

    private func chips(current: FavoriteFolder?, cloudIDs: Set<String>) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ChoiceChip(title: "全部收藏 \(entries.count)", selected: current == nil) {
                        onSelect()
                        selection = nil
                    }
                    .accessibilityIdentifier("favoriteFolder.all").id("all")
                    ForEach(account.favoriteFolders) { folder in
                        let count = folder.seriesIDs.intersection(cloudIDs).count
                        let suffix = folder.partial ? "可见 \(count)" : "\(count)"
                        let name = folder.name.count > 14 ? String(folder.name.prefix(13)) + "…" : folder.name
                        ChoiceChip(title: "\(name) \(suffix)", selected: current?.id == folder.id) {
                            onSelect()
                            selection = FavoriteFolderSelection(session: account.playbackToken, id: folder.id)
                        }
                        .accessibilityLabel("\(folder.name)，\(suffix) 部")
                        .accessibilityIdentifier("favoriteFolder.\(folder.id)").id(folder.id)
                    }
                }.padding(1)
            }
            .onAppear { proxy.scrollTo(current?.id ?? "all", anchor: .center) }
            .onChange(of: current?.id) { proxy.scrollTo($0 ?? "all", anchor: .center) }
        }
    }

    private func notice(for current: FavoriteFolder?) -> String? {
        if account.foldersUnavailable {
            return account.favoriteFolders.isEmpty ? "收藏夹暂时无法同步，仍可查看全部收藏" : "收藏夹暂时无法同步，已保留上次记录"
        }
        if current?.detailUnavailable == true { return "这个收藏夹暂时无法完整刷新，仅显示已同步的作品" }
        if current?.partial == true { return "仅显示已同步到片单的作品" }
        return nil
    }

    private func emptyMessage(for folder: FavoriteFolder) -> String {
        if folder.partial { return "这个收藏夹的作品尚未同步完整" }
        return folder.seriesIDs.isEmpty ? "这个收藏夹是空的" : "这个收藏夹暂无可显示的作品"
    }
}

/// Shared by 收藏 and sub-pages opened from 我的.
struct LocalLibraryGrid: View {
    let favorites: Bool
    @Binding var editing: Bool
    @ObservedObject private var account = AccountService.shared
    var body: some View { LibraryGrid(favorites: favorites, owner: favorites ? account.historyOwner : nil, editing: $editing) }
}

private struct LibraryGrid: View {
    let favorites: Bool
    let owner: String?
    @Binding var editing: Bool
    var folder: Binding<FavoriteFolderSelection?>?
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var account = AccountService.shared
    private var entries: [LibraryEntry] {
        if !favorites { return library.visibleHistory(owner: owner, cloud: account.history) }
        guard let owner, owner == account.historyOwner else { return library.favorites }
        return model.visibleFavorites
    }

    var body: some View {
        let entries = self.entries
        VStack(alignment: .leading, spacing: 20) {
                if let error = library.storageError { FailureView(message: error) { library.reload() } }
                if let owner {
                    let scoped = library.historyStore(for: owner)
                    if let error = scoped.storageError { FailureView(message: error) { scoped.reload() } }
                    ForEach(account.listErrors.filter { $0.contains(favorites ? "收藏" : "历史") }, id: \.self) { message in
                        FailureView(message: message) { Task { await account.refresh(reloadFavoriteCounts: favorites) } }
                    }
                }
                if favorites, let owner, owner == account.historyOwner, let folder {
                    FavoriteFolderShelf(entries: entries, selection: folder, onSelect: { editing = false }) { visible in
                        posters(visible)
                    }
                } else {
                    posters(entries)
                }
                if owner == nil && !entries.isEmpty { Text("未登录时收藏与历史各最多保留 200 部，登录红果账号后可跨设备同步。").font(.caption).lineSpacing(4).foregroundStyle(model.appearance.muted).padding(.top, 12) }
        }
        .onChange(of: entries.isEmpty) { empty in if empty { editing = false } }
        .task(id: "\(favorites)-\(owner ?? "")") {
            if favorites, owner != nil { await account.backfillPlaceholderFavoritesIfNeeded() }
        }
    }

    @ViewBuilder private func posters(_ entries: [LibraryEntry]) -> some View {
        if entries.isEmpty && !library.storageLocked {
            EmptyStateView(symbol: favorites ? "star" : "clock.arrow.circlepath",
                           title: favorites ? "把喜欢的故事留在这里" : "从一部好剧开始",
                           message: favorites ? "在首页、详情或播放器中点星标收藏。" : "开始播放后，这里会记住看到哪一集。")
        } else {
            LazyVGrid(columns: threePosterColumns, spacing: 18) { ForEach(entries) { entry in libraryCell(entry) } }
        }
    }

    private func libraryCell(_ entry: LibraryEntry) -> some View {
        let busy = favorites && model.isFavoriteBusy(entry.drama)
        let follow = owner == account.historyOwner ? model.followingEntry(for: entry.id) : nil
        let drama = follow?.drama ?? entry.drama
        let progress = favorites ? (model.visibleHistory.first { $0.id == entry.id } ?? entry) : entry
        return Button { model.play(drama, resume: progress.episodeIndex > 0 ? progress : nil) } label: {
            LibraryProgressPoster(drama: drama, progress: progress, following: follow, favorite: favorites)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            if editing && (!favorites || folder?.wrappedValue?.current(in: account) == nil) {
                Button(role: .destructive) { if favorites { model.removeFavorite(entry.drama) } else { library.removeFromVisibleHistory(entry, owner: owner) } } label: {
                    Image(systemName: "minus.circle.fill").font(.title3).symbolRenderingMode(.palette).foregroundStyle(.white, .red).frame(width: 44, height: 44)
                        .opacity(busy ? 0.45 : 1)
                }
                .disabled(busy)
                .accessibilityLabel(favorites ? "取消收藏\(entry.drama.title)" : "移除\(entry.drama.title)的观看记录")
            }
        }
    }
}

/// 管理 and 清空 for a list.
struct LocalLibraryActions: View {
    let favorites: Bool
    @Binding var editing: Bool
    @ObservedObject private var account = AccountService.shared
    var body: some View { LibraryActions(favorites: favorites, owner: favorites ? account.historyOwner : nil, editing: $editing) }
}

private struct LibraryActions: View {
    let favorites: Bool
    let owner: String?
    @Binding var editing: Bool
    @State private var confirmClear = false
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var account = AccountService.shared
    private var entries: [LibraryEntry] {
        if favorites { return owner == nil ? library.favorites : model.visibleFavorites }
        return library.visibleHistory(owner: owner, cloud: account.history)
    }
    private var canClearAll: Bool { !favorites || owner == nil }

    var body: some View {
        HStack(spacing: 12) {
            if editing && canClearAll && !entries.isEmpty { Button("清空", role: .destructive) { confirmClear = true }.font(.subheadline.weight(.semibold)) }
            if !entries.isEmpty { Button(editing ? "完成" : "管理") { editing.toggle() }.font(.subheadline.weight(.semibold)).tint(model.appearance.accent) }
        }
        .alert(favorites ? "清空全部收藏？" : "从本机清空观看历史？", isPresented: $confirmClear) { Button("确认清空", role: .destructive) { if favorites { library.clearFavorites() } else { library.clearVisibleHistory(entries, owner: owner) }; editing = false }; Button("取消", role: .cancel) {} } message: { Text(favorites ? "将移除当前全部收藏，观看历史会保留。" : "仅影响这台设备，账号云端历史将保留。") }
    }
}

/// 播放历史 opened from 我的 or 继续观看: a page of that tab, so going back returns there and the tab bar stays put.
/// A signed-in account's history comes first unless the entry was about this device's records.
struct PlayHistoryView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var account = AccountService.shared
    @State private var showLocal: Bool
    @State private var editing = false
    private var showsAccount: Bool { account.historyOwner != nil && !showLocal }

    init(startLocal: Bool = false) { _showLocal = State(initialValue: startLocal) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if account.authenticated {
                    Picker("历史来源", selection: $showLocal) { Text("全部").tag(false); Text("本机").tag(true) }.pickerStyle(.segmented)
                }
                LibraryGrid(favorites: false, owner: showsAccount ? account.historyOwner : nil, editing: $editing)
            }.padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 20)
        }
        .appBackground(model.appearance).navigationTitle("播放历史").navigationBarTitleDisplayMode(.inline).secondaryPage()
        .toolbar { ToolbarItem(placement: .topBarTrailing) { LibraryActions(favorites: false, owner: showsAccount ? account.historyOwner : nil, editing: $editing) } }
        .onChange(of: showsAccount) { _ in editing = false }
    }
}

struct FavoritesView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var account = AccountService.shared
    @State private var editing = false
    @State private var folder: FavoriteFolderSelection?

    var body: some View {
        ScrollView {
            LibraryGrid(favorites: true, owner: account.historyOwner, editing: $editing, folder: $folder)
                .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 20)
        }
        .onChange(of: account.historyOwner) { _ in folder = nil; editing = false }
        .onChange(of: folder?.current(in: account)?.id) { if $0 == nil { folder = nil } }
        .refreshable { if account.authenticated { await account.refresh(reloadFavoriteCounts: true) } }
        .appBackground(model.appearance).navigationTitle("我的收藏").navigationBarTitleDisplayMode(.inline).secondaryPage()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 12) {
                    if account.authenticated {
                        Button { Task { await account.refresh(reloadFavoriteCounts: true) } } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(account.busy)
                        .accessibilityLabel("刷新云端收藏")
                    }
                    if folder?.current(in: account) == nil {
                        LibraryActions(favorites: true, owner: account.historyOwner, editing: $editing)
                    }
                }
            }
        }
    }
}
