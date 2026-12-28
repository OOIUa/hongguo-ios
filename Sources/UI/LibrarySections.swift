// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

private func indexedByDrama<T: Identifiable>(_ items: [T]) -> [String: T] where T.ID == String {
    Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
}

struct LibraryProgressPoster: View {
    let drama: Drama
    let progress: LibraryEntry
    let following: FollowingEntry?
    let favorite: Bool
    @EnvironmentObject private var model: AppModel

    private var caption: String {
        let count = drama.episodeCount
        if let following, following.serializing != false {
            if following.isCaughtUp(progress) { return "已追平" }
            if favorite { return "更新至 \(count) 集" }
        }
        if progress.episodeIndex > 0 {
            if count == 0 { return progress.progressLabel ?? "第 \(progress.episodeIndex) 集" }
            if progress.completed && progress.episodeIndex >= count { return "全剧已看完" }
            return "看至 \(progress.episodeIndex)/\(count) 集"
        }
        return count > 0 ? "全 \(count) 集" : "查看剧集"
    }

    private var spokenCaption: String {
        guard progress.episodeIndex > 0 else { return caption }
        if following?.isCaughtUp(progress) == true { return caption }
        let state = progress.completed ? "已看完" : "看到"
        return "\(state)第 \(progress.episodeIndex) 集"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            PosterView(drama: drama)
                .overlay(alignment: .bottomLeading) {
                    Text(caption).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
                        .padding(.horizontal, 6).padding(.bottom, 9)
                }
                .overlay(alignment: .bottom) {
                    if progress.episodeIndex > 0 && drama.episodeCount > 0 {
                        let fraction = min(1, max(0.03, CGFloat(progress.episodeIndex) / CGFloat(drama.episodeCount)))
                        GeometryReader { bar in
                            Color.white.opacity(0.4)
                            model.appearance.accent.frame(width: bar.size.width * fraction)
                        }.frame(height: 3)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 13))
            Text(drama.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(model.appearance.ink)
                .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(drama.title)，\(spokenCaption)")
    }
}

struct LibraryOverviewSection: View {
    let history: [LibraryEntry]
    let favorites: [LibraryEntry]
    let following: [FollowingEntry]
    let released: [Drama]
    let onChannel: (LibraryChannel) -> Void
    let onEpisodes: (Drama) -> Void
    @EnvironmentObject private var model: AppModel
    private var theme: ThemeColors { model.appearance }

    var body: some View {
        GeometryReader { geometry in
            // The 16pt margins and 10pt gaps leave at least 97pt for each poster on wider windows.
            let columns = max(3, Int((geometry.size.width - 22) / 107))
            let items = LibraryOverviewItems(history: history, following: following, favorites: favorites, released: released, columns: columns)
            let watched = indexedByDrama(history)
            let followed = indexedByDrama(following)
            ScrollView {
                VStack(spacing: 8) {
                    if !items.watching.isEmpty {
                        posters(items.watching, columns: columns, followed: followed, watching: true)
                    }
                    if !following.isEmpty {
                        updates(items.updates, watched: watched)
                    }
                    if !items.released.isEmpty {
                        reservations(items.released, columns: columns)
                    }
                    if !items.favorites.isEmpty {
                        posters(items.favorites, columns: columns, followed: followed, watching: false)
                    }
                    if items.watching.isEmpty && items.released.isEmpty && items.favorites.isEmpty && following.isEmpty {
                        if !history.isEmpty { heading("观看历史", channel: .history) }
                        EmptyStateView(symbol: "rectangle.stack", title: history.isEmpty ? "片单还是空的" : "最近看的剧都看完了",
                                       message: "看过的剧、收藏和追更会在这里汇总。")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
        }
    }

    private func heading(_ title: String, channel: LibraryChannel, note: String? = nil, highlight: Bool = false) -> some View {
        Button { onChannel(channel) } label: {
            headingLabel(title, link: "全部\(channel.title)", note: note, highlight: highlight)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("library.overview.all.\(channel.rawValue)")
    }

    private func headingLabel(_ title: String, link: String, note: String? = nil, highlight: Bool = false) -> some View {
        HStack(spacing: 7) {
            Text(title).font(.headline).foregroundStyle(theme.ink)
            if let note {
                Text(note).font(.caption.weight(.medium)).foregroundStyle(highlight ? theme.accent : theme.muted)
            }
            Spacer(minLength: 0)
            Text(link).font(.caption).foregroundStyle(theme.muted)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(theme.muted)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func reservations(_ dramas: [Drama], columns: Int) -> some View {
        VStack(spacing: 0) {
            NavigationLink { NewDramaCalendarView(showReservations: true) } label: {
                headingLabel("预约已上线", link: "全部预约")
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("library.overview.all.reservations")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns)) {
                ForEach(dramas) { drama in
                    NavigationLink { DetailView(drama: drama) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            PosterView(drama: drama, ratio: 0.82)
                                .clipShape(RoundedRectangle(cornerRadius: 13))
                            Text(drama.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(theme.ink)
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("library.overview.reservation.\(drama.id)")
                }
            }
        }
    }

    private func posters(_ entries: [LibraryEntry], columns: Int, followed: [String: FollowingEntry], watching: Bool) -> some View {
        VStack(spacing: 0) {
            heading(watching ? "继续观看" : "最近收藏", channel: watching ? .history : .favorites)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns)) {
                ForEach(entries) { entry in
                    let show = followed[entry.id]
                    let drama = show?.drama ?? entry.drama
                    Button {
                        if watching { model.playFromLibrary(drama) } else { onEpisodes(drama) }
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            PosterView(drama: drama, ratio: 0.82)
                                .overlay(alignment: .bottom) {
                                    if watching { watchProgress(entry, total: drama.episodeCount) }
                                }
                                .overlay(alignment: .topLeading) {
                                    if watching, let show, show.newEpisodeCount > 0 {
                                        NewEpisodesBadge(count: show.newEpisodeCount).padding(5)
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 13))
                            Text(drama.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(theme.ink)
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("library.overview.\(watching ? "resume" : "favorite").\(drama.id)")
                }
            }
        }
    }

    private func watchProgress(_ entry: LibraryEntry, total: Int) -> some View {
        let episode = max(1, entry.episodeIndex + (entry.completed ? 1 : 0))
        let fraction = total > 0 ? min(1, max(0.03, CGFloat(entry.episodeIndex) / CGFloat(total))) : 0.05
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: "play.fill").font(.system(size: 10))
                Text("第 \(episode) 集").font(.system(size: 12, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(.white)
            GeometryReader { bar in
                Capsule().fill(.white.opacity(0.32))
                Capsule().fill(theme.accent).frame(width: bar.size.width * fraction)
            }
            .frame(height: 3)
        }
        .padding(.horizontal, 8).padding(.bottom, 7).padding(.top, 20)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .top, endPoint: .bottom))
    }

    private func updates(_ entries: [FollowingEntry], watched: [String: LibraryEntry]) -> some View {
        let count = following.filter { $0.newEpisodeCount > 0 }.count
        let caughtUp = following.allSatisfy { $0.isCaughtUp(watched[$0.id]) }
        let note = count > 0 ? "\(count) 部有更新" : (caughtUp ? "已全部追平" : "暂无更新")
        return VStack(spacing: 0) {
            heading("追更动态", channel: .following, note: note, highlight: count > 0)
            if !entries.isEmpty {
                VStack(spacing: 0) {
                    ForEach(entries) { entry in
                        if entry.id != entries.first?.id { Divider().padding(.leading, 56) }
                        Button { model.playFromLibrary(entry.drama) } label: {
                            HStack(spacing: 10) {
                                PosterView(drama: entry.drama, ratio: 0.76).frame(width: 46)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.drama.title).font(.subheadline.weight(.semibold)).foregroundStyle(theme.ink).lineLimit(1)
                                    ViewThatFits(in: .horizontal) {
                                        HStack(spacing: 4) {
                                            Text("更新至 \(entry.drama.episodeCount) 集").foregroundStyle(theme.accent)
                                            Text("· 新增 \(entry.newEpisodeCount) 集")
                                        }
                                        .fixedSize()
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("更新至 \(entry.drama.episodeCount) 集").foregroundStyle(theme.accent)
                                            Text("新增 \(entry.newEpisodeCount) 集")
                                        }
                                    }
                                    .font(.caption).foregroundStyle(theme.muted)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                LibraryPlayPill(title: entry.resumeLabel(watched[entry.id])).fixedSize()
                            }
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("library.overview.update.\(entry.id)")
                    }
                }
                .padding(.horizontal, 12)
                .background(theme.surface, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            }
        }
    }
}

private enum FollowingGroup: String, CaseIterable {
    case updated = "有更新"
    case watching = "继续追看"
    case caughtUp = "已追平"
}

struct FollowingSection: View {
    let history: [LibraryEntry]
    let following: [FollowingEntry]
    @Binding var editing: Bool
    let refreshing: Bool
    let onRefresh: () async -> Void
    let onRemove: (Set<String>) -> Void
    let onEpisodes: (Drama) -> Void
    @EnvironmentObject private var model: AppModel
    @State private var selected = Set<String>()
    @State private var confirming = false
    private var theme: ThemeColors { model.appearance }

    var body: some View {
        let watched = indexedByDrama(history)
        let ids = Set(following.map(\.id))
        let groups = Dictionary(grouping: following) { entry -> FollowingGroup in
            if entry.isCaughtUp(watched[entry.id]) { return .caughtUp }
            return entry.newEpisodeCount > 0 ? .updated : .watching
        }
        let sections = FollowingGroup.allCases.filter { groups[$0] != nil }
        ScrollView {
            LazyVStack(spacing: 14) {
                if following.isEmpty {
                    EmptyStateView(symbol: "bell", title: "还没有追更的剧", message: "在连载剧的详情页或选集面板追更。")
                }
                ForEach(sections, id: \.self) { group in
                    if let entries = groups[group] {
                        VStack(spacing: 0) {
                            groupHeader(group, count: entries.count, first: group == sections.first)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 292), spacing: 20, alignment: .top)], spacing: 0) {
                                ForEach(entries) { entry in
                                    FollowingRow(entry: entry, history: watched[entry.id], editing: editing,
                                                 selected: selected.contains(entry.id), onSelect: { toggle(entry.id) },
                                                 onEpisodes: { onEpisodes(entry.drama) })
                                        .overlay(alignment: .top) { Divider() }
                                }
                            }
                            .padding(.horizontal, 14)
                        }
                        .background(theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, editing ? 12 : 24)
        }
        .refreshable {
            if !editing && !refreshing && !following.isEmpty { await onRefresh() }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if editing && !following.isEmpty { editingBar(ids: ids) }
        }
        .alert(confirmationTitle, isPresented: $confirming) {
            Button("取消追更", role: .destructive) {
                onRemove(selected.intersection(ids))
                editing = false
            }
            Button("保留追更", role: .cancel) {}
        } message: { Text("只移除本机追更，不影响账号追更、收藏和观看历史。") }
        .onChange(of: editing) { _ in
            selected.removeAll()
            confirming = false
        }
        .onChange(of: ids) { remaining in
            selected.formIntersection(remaining)
            confirming = false
            if remaining.isEmpty { editing = false }
        }
    }

    private var confirmationTitle: String {
        if selected.count == 1, let entry = following.first(where: { selected.contains($0.id) }) {
            return "取消追更《\(entry.drama.title)》？"
        }
        return "取消追更这 \(selected.count) 部剧？"
    }

    private func toggle(_ id: String) {
        if !selected.insert(id).inserted { selected.remove(id) }
    }

    private func groupHeader(_ group: FollowingGroup, count: Int, first: Bool) -> some View {
        HStack(spacing: 7) {
            if group == .updated { Circle().fill(theme.accent).frame(width: 7, height: 7) }
            Text(group.rawValue).font(.headline).foregroundStyle(theme.ink).accessibilityAddTraits(.isHeader)
            Text("\(count)").font(.footnote).foregroundStyle(group == .updated ? theme.accent : theme.muted)
            Spacer()
            if first && !editing {
                Button { Task { await onRefresh() } } label: {
                    Group {
                        if refreshing { ProgressView() }
                        else { Image(systemName: "arrow.clockwise").foregroundStyle(theme.muted) }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(refreshing)
                .accessibilityLabel("刷新追更").accessibilityIdentifier("following.refresh")
            }
        }
        .padding(.leading, 16).padding(.trailing, 5).frame(minHeight: 44)
    }

    private func editingBar(ids: Set<String>) -> some View {
        let all = selected == ids
        return HStack {
            Button { selected = all ? [] : ids } label: {
                HStack(spacing: 8) {
                    FollowingCheck(selected: all)
                    Text("全选").font(.subheadline).foregroundStyle(theme.ink)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityAddTraits(all ? .isSelected : [])
            .accessibilityIdentifier("following.selectAll")
            Spacer()
            Button { confirming = true } label: {
                Text(selected.isEmpty ? "取消追更" : "取消追更（\(selected.count)）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.dark ? theme.background : .white)
                    .padding(.horizontal, 18).frame(minHeight: 40)
                    .background(theme.accent, in: Capsule())
            }
            .buttonStyle(.plain).disabled(selected.isEmpty).opacity(selected.isEmpty ? 0.45 : 1)
            .accessibilityIdentifier("following.remove")
        }
        .padding(.horizontal, 20).padding(.vertical, 6)
        .background(theme.background)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct FollowingRow: View {
    let entry: FollowingEntry
    let history: LibraryEntry?
    let editing: Bool
    let selected: Bool
    let onSelect: () -> Void
    let onEpisodes: () -> Void
    @EnvironmentObject private var model: AppModel
    private var theme: ThemeColors { model.appearance }
    private var caughtUp: Bool { entry.isCaughtUp(history) }
    private var updated: Bool { !caughtUp && entry.newEpisodeCount > 0 }

    var body: some View {
        Group {
            if editing {
                Button(action: onSelect) {
                    HStack(spacing: 12) {
                        poster
                        details
                        FollowingCheck(selected: selected)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("following.item.\(entry.id)")
            } else {
                HStack(spacing: 12) {
                    Button(action: onEpisodes) { poster }
                        .accessibilityLabel("\(entry.drama.title)选集")
                    Button { model.playFromLibrary(entry.drama) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            details
                            LibraryPlayPill(title: entry.resumeLabel(history), caughtUp: caughtUp)
                                .padding(.trailing, 58).frame(minHeight: 44)
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("following.item.\(entry.id)")
                    .overlay(alignment: .bottomTrailing) {
                        Button(action: onEpisodes) {
                            HStack(spacing: 4) {
                                Image(systemName: "list.bullet")
                                Text("选集")
                            }
                            .font(.system(size: 13)).foregroundStyle(theme.muted)
                            .frame(minWidth: 52, minHeight: 44).contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("following.episodes.\(entry.id)")
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.vertical, editing ? 10 : 12)
    }

    private var poster: some View {
        PosterView(drama: entry.drama, ratio: 0.75)
            .frame(width: editing ? 60 : 76)
            .overlay(alignment: .bottomLeading) {
                if updated { NewEpisodesBadge(count: entry.newEpisodeCount).padding(4) }
            }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(entry.drama.title).font(.system(size: 16, weight: .bold)).foregroundStyle(theme.ink).lineLimit(2)
            caption.font(.footnote).foregroundStyle(theme.muted).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var caption: Text {
        let progress: String
        if let history, history.episodeIndex > 0 {
            progress = history.completed ? "看完第 \(history.episodeIndex) 集" : "看到第 \(history.episodeIndex) 集"
        } else {
            progress = "还没看"
        }
        if caughtUp {
            let status: String
            if entry.serializing == false { status = "已完结" }
            else if !entry.updateFrequency.isEmpty { status = entry.updateFrequency }
            else { status = entry.serializing == true ? "连载中" : "" }
            return Text(status.isEmpty ? progress : "\(progress) · \(status)")
        }
        guard entry.drama.episodeCount > 0 else { return Text(progress) }
        let latest = entry.serializing == false ? "全 \(entry.drama.episodeCount) 集" : "更新至 \(entry.drama.episodeCount) 集"
        return Text("\(progress) / \(Text(latest).foregroundColor(updated ? theme.accent : theme.muted))")
    }
}

private struct FollowingCheck: View {
    let selected: Bool
    @EnvironmentObject private var model: AppModel
    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 21))
            .foregroundStyle(selected ? model.appearance.accent : model.appearance.muted)
            .accessibilityHidden(true)
    }
}

private struct NewEpisodesBadge: View {
    let count: Int
    @EnvironmentObject private var model: AppModel
    var body: some View {
        let theme = model.appearance
        Text("新增 \(count) 集").font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
            .foregroundStyle(theme.dark ? theme.background : .white)
            .padding(.horizontal, 5).padding(.vertical, 3)
            .background(theme.accent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

private struct LibraryPlayPill: View {
    let title: String
    var caughtUp = false
    @EnvironmentObject private var model: AppModel
    var body: some View {
        let theme = model.appearance
        HStack(spacing: 4) {
            Image(systemName: caughtUp ? "clock.arrow.circlepath" : "play.fill").font(.system(size: 11))
            Text(title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(caughtUp ? theme.ink : theme.accent)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(caughtUp ? theme.background : theme.soft, in: Capsule())
    }
}
