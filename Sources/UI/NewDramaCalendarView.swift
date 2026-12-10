// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

private enum NewDramaCalendarTab: String, CaseIterable, Identifiable {
    case today = "今日上新"
    case recent14 = "近 14 天"
    case upcoming = "即将上线"
    var id: String { rawValue }
}

private enum UpcomingCalendarScope: String, CaseIterable, Identifiable {
    case official = "官方预约榜"
    case mine = "我的预约"
    var id: String { rawValue }
}

private struct TodayCalendarStamp {
    let monthLabel: String
    let dayLabel: String
    let weekdayLabel: String

    static func current() -> Self {
        let cal = Calendar.current
        let now = Date()
        let month = cal.component(.month, from: now)
        let day = cal.component(.day, from: now)
        let weekdayIndex = cal.component(.weekday, from: now)
        let weekday: String = {
            switch weekdayIndex {
            case 1: return "周日"
            case 2: return "周一"
            case 3: return "周二"
            case 4: return "周三"
            case 5: return "周四"
            case 6: return "周五"
            default: return "周六"
            }
        }()
        return Self(monthLabel: "\(month)月", dayLabel: String(format: "%02d", day), weekdayLabel: weekday)
    }
}

/// Official new dramas (today / 7d / 14d by online time), public upcoming reservation board, and signed-in reservation schedule.
struct NewDramaCalendarView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var account = AccountService.shared
    @StateObject private var loader = CatalogLoader()
    @State private var tab: NewDramaCalendarTab = .today
    @State private var genre = "short_play"
    @State private var upcomingScope: UpcomingCalendarScope = .official
    @State private var upcomingEntries: [UpcomingRankEntry] = []
    @State private var upcomingPage = 0
    @State private var upcomingTotalPages = 0
    @State private var upcomingLoading = false
    @State private var upcomingError: String?
    @State private var upcomingFailedPage = 1
    @State private var upcomingTask: Task<Void, Never>?
    @State private var reservationChange: ReservationChange?
    private let genres = [("short_play", "短剧"), ("comic_series", "漫剧"), ("ai_series", "AI 剧")]
    private let todayStamp = TodayCalendarStamp.current()

    private var todayTabLabel: String {
        genre == "short_play" ? "今日上新" : "近 7 天上新"
    }

    private func tabTitle(_ item: NewDramaCalendarTab) -> String {
        item == .today ? todayTabLabel : item.rawValue
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorialHeroHeader(
                onBack: { dismiss() },
                center: {
                    HStack(spacing: 10) {
                        VStack(spacing: 0) {
                            Text(todayStamp.monthLabel)
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 1.5)
                                .background(Color.white.opacity(0.24))
                            Text(todayStamp.dayLabel)
                                .font(.system(size: 13.5, weight: .black))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.28), lineWidth: 1))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("新剧上新日历")
                                .font(.system(size: 17, weight: .black))
                                .foregroundStyle(.white)
                            Text("\(todayStamp.weekdayLabel)上新 · 热剧排期抢先看")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.78))
                        }
                    }
                },
                trailing: {
                    if tab == .upcoming && upcomingScope == .mine {
                        if account.authenticated {
                            Button {
                                Task { await account.refresh() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 36, height: 36)
                                    .background(Color.white.opacity(0.16), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(account.busy)
                            .accessibilityLabel(account.busy ? "同步中…" : "同步预约")
                        }
                    } else if tab == .upcoming {
                        Button { loadUpcoming(page: 1, force: true) } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(Color.white.opacity(0.16), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(upcomingLoading)
                        .accessibilityLabel("刷新官方预约榜")
                    } else {
                        Button { loadRecent(reset: true) } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(Color.white.opacity(0.16), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(loader.isLoading)
                        .accessibilityLabel("刷新新剧")
                    }
                },
                bottom: {
                    EditorialSlidingPillBar(
                        items: NewDramaCalendarTab.allCases,
                        selection: $tab,
                        title: tabTitle,
                        style: .hero,
                        equalWidth: true
                    )
                    .padding(.horizontal, 16)
                }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if tab != .upcoming {
                        HStack(spacing: 8) {
                            ForEach(genres, id: \.0) { value, title in
                                EditorialTagChip(title: title, selected: genre == value) { genre = value }
                            }
                            Spacer(minLength: 0)
                        }
                        recentGrid
                    } else {
                        upcomingContent
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 24)
            }
            .refreshable {
                if tab == .upcoming {
                    if upcomingScope == .official {
                        loadUpcoming(page: 1, force: true)
                    } else if account.authenticated {
                        await account.refresh()
                    }
                } else {
                    loadRecent(reset: true)
                }
            }
        }
        .background(model.appearance.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .secondaryPage()
        .onDisappear { upcomingTask?.cancel() }
        .task(id: "\(tab.rawValue)-\(genre)-\(upcomingScope.rawValue)") {
            if tab == .upcoming {
                if upcomingScope == .official {
                    if upcomingPage == 0 && upcomingError == nil { loadUpcoming(page: 1, force: false) }
                } else if account.authenticated && !account.busy {
                    await account.refresh()
                }
            } else {
                loadRecent(reset: true)
            }
        }
        .reservationConfirmation($reservationChange, account: account)
    }

    private func loadRecent(reset: Bool) {
        let selectedGenre = genre
        let isTodayTab = tab == .today
        let onlyToday = isTodayTab && selectedGenre == "short_play"
        var filters: [String: String] = ["sort": "online_time"]
        if !onlyToday {
            filters["days"] = isTodayTab ? "days_7" : "days_14"
        }
        loader.load(reset: reset) { offset in
            try await DramaAPI.shared.browse(genre: selectedGenre, filters: filters, offset: offset, onlyToday: onlyToday)
        }
    }

    private func loadUpcoming(page: Int, force: Bool) {
        if upcomingLoading && !force { return }
        upcomingTask?.cancel()
        upcomingLoading = true
        upcomingError = nil
        upcomingFailedPage = page
        upcomingTask = Task {
            do {
                let result = try await DramaAPI.shared.upcomingRank(page: page)
                try Task.checkCancellation()
                if page == 1 {
                    upcomingEntries = result.entries
                } else {
                    let known = Set(upcomingEntries.map(\.id))
                    upcomingEntries += result.entries.filter { !known.contains($0.id) }
                }
                upcomingPage = result.page
                upcomingTotalPages = result.totalPages
                upcomingLoading = false
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                upcomingLoading = false
                upcomingError = friendlyError(error)
            }
        }
    }

    @ViewBuilder private var recentGrid: some View {
        if loader.isLoading && loader.dramas.isEmpty {
            ProgressView("正在加载新剧…")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
        } else if let error = loader.error, loader.dramas.isEmpty {
            FailureView(message: error) { loadRecent(reset: true) }
        } else if loader.dramas.isEmpty {
            EmptyStateView(
                symbol: "calendar",
                title: tab == .today && genre == "short_play" ? "今日暂无上新短剧" : "暂无近期新剧",
                message: tab == .today && genre == "short_play" ? "可以切换到「近 14 天」或稍后刷新查看。" : "可以切换分类或稍后刷新。"
            )
        } else {
            LazyVGrid(columns: threePosterColumns, spacing: 16) {
                ForEach(loader.dramas) { drama in
                    NavigationLink { DetailView(drama: drama) } label: {
                        EditorialPosterTile(
                            drama: drama,
                            badge: tab == .today ? (genre == "short_play" ? "今日" : "新上") : nil
                        )
                    }
                    .buttonStyle(.plain)
                    .onAppear { loader.itemAppeared(drama) { loadRecent(reset: false) } }
                }
            }
            LoadMoreView(loader: loader) { loadRecent(reset: false) }
        }
    }

    @ViewBuilder private var upcomingContent: some View {
        let myCount = account.reservations.count
        HStack(spacing: 8) {
            EditorialTagChip(title: "官方预约榜", selected: upcomingScope == .official) {
                upcomingScope = .official
            }
            EditorialTagChip(
                title: account.authenticated && myCount > 0 ? "我的预约 (\(myCount))" : "我的预约",
                selected: upcomingScope == .mine
            ) {
                upcomingScope = .mine
            }
            Spacer(minLength: 0)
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

        if upcomingScope == .official {
            officialUpcomingBoard
        } else {
            myUpcomingSchedule
        }
    }

    @ViewBuilder private var officialUpcomingBoard: some View {
        if upcomingLoading && upcomingEntries.isEmpty {
            ProgressView("正在加载官方预约榜…")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
        } else if let error = upcomingError, upcomingEntries.isEmpty {
            FailureView(message: error) { loadUpcoming(page: upcomingFailedPage, force: true) }
        } else if upcomingPage > 0 && upcomingEntries.isEmpty {
            EmptyStateView(symbol: "calendar", title: "暂无待上线作品", message: "可以刷新榜单或稍后查看。")
        } else {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(Array(upcomingEntries.enumerated()), id: \.element.id) { index, entry in
                    officialUpcomingRow(
                        entry: entry,
                        showConnector: index < upcomingEntries.count - 1,
                        reserved: account.isReserved(entry.id)
                    )
                    .onAppear {
                        if index >= upcomingEntries.count - 3 && upcomingPage > 0 && upcomingPage < upcomingTotalPages && !upcomingLoading && upcomingError == nil {
                            loadUpcoming(page: upcomingPage + 1, force: false)
                        }
                    }
                }
                if let error = upcomingError {
                    FailureView(message: error) { loadUpcoming(page: upcomingFailedPage, force: true) }
                } else if upcomingLoading {
                    ProgressView().frame(maxWidth: .infinity).padding(16)
                }
            }
        }
    }

    private func officialUpcomingRow(entry: UpcomingRankEntry, showConnector: Bool, reserved: Bool) -> some View {
        let publishText = entry.expectedPublishText.isEmpty ? "待公布上线时间" : entry.expectedPublishText
        let stamp = parseScheduleTearOff(publishText)
        let highlighted = stamp.bottom == "明日" || stamp.bottom == "今日"

        return HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 6) {
                VStack(spacing: 0) {
                    Text(stamp.top)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(highlighted ? .white : model.appearance.muted)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 2.5)
                        .background(highlighted ? model.appearance.accent : model.appearance.soft)
                    Text(stamp.bottom)
                        .font(.system(size: 13, weight: .black))
                        .foregroundStyle(highlighted ? model.appearance.accent : model.appearance.ink)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                }
                .frame(width: 46)
                .background(model.appearance.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(highlighted ? EditorialPalette.accentBorder(model.appearance) : EditorialPalette.cardBorder(dark: model.appearance.dark), lineWidth: 1)
                )

                if showConnector {
                    Capsule()
                        .fill(EditorialPalette.cardBorder(dark: model.appearance.dark))
                        .frame(width: 1.5)
                        .frame(minHeight: 42, maxHeight: .infinity)
                }
            }

            HStack(alignment: .top, spacing: 11) {
                PosterView(drama: entry.drama)
                    .frame(width: 68)

                VStack(alignment: .leading, spacing: 6) {
                    Text(entry.drama.title)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(model.appearance.ink)
                        .lineLimit(2)

                    Text(publishText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(model.appearance.accent)
                        .lineLimit(1)

                    if !entry.tags.isEmpty {
                        HStack(spacing: 5) {
                            ForEach(Array(entry.tags.prefix(2)), id: \.self) { tag in
                                Text(tag)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(model.appearance.muted)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(model.appearance.soft, in: Capsule())
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        if !entry.subscribeText.isEmpty {
                            Text(entry.subscribeText)
                                .font(.caption2)
                                .foregroundStyle(model.appearance.muted)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if account.authenticated {
                            Button {
                                if reserved {
                                    reservationChange = .cancel(entry.drama, owner: account.playbackToken)
                                } else {
                                    reservationChange = .reserve(RelatedWork(
                                        drama: entry.drama,
                                        season: "预告",
                                        upcoming: true,
                                        seasonNumber: 0,
                                        releaseText: entry.expectedPublishText
                                    ), owner: account.playbackToken)
                                }
                            } label: {
                                Text(reserved ? "取消预约" : "预约")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(reserved ? model.appearance.muted : .white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(reserved ? model.appearance.soft : model.appearance.accent, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(account.busy)
                            .accessibilityLabel(reserved ? "取消《\(entry.drama.title)》的预约" : "预约《\(entry.drama.title)》")
                        }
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
        }
    }

    @ViewBuilder private var myUpcomingSchedule: some View {
        if !account.authenticated {
            VStack(spacing: 14) {
                EmptyStateView(symbol: "calendar.badge.clock", title: "登录后查看我的预约", message: "连接红果账号后，将自动同步你在官方与本机预约的待上线新剧及预计上线时间。")
                NavigationLink { AccountView() } label: {
                    Text("登录红果账号")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(model.appearance.accent, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        } else {
            let upcoming = account.reservations
                .filter { !$0.online }
                .sorted { lhs, rhs in
                    let l = lhs.publishAt ?? 0, r = rhs.publishAt ?? 0
                    if (l > 0) != (r > 0) { return l > 0 }
                    return l < r
                }
            let online = account.reservations.filter(\.online)
            if upcoming.isEmpty && online.isEmpty {
                EmptyStateView(
                    symbol: "calendar",
                    title: account.busy ? "正在同步预约排期…" : "暂无预约中的新剧",
                    message: "在「官方预约榜」或剧集详情页预约待上线作品后，这里会按上线日期自动分组展示。"
                )
            } else {
                let groups = groupedUpcoming(upcoming)
                ForEach(groups, id: \.heading) { group in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Circle().fill(model.appearance.accent).frame(width: 7, height: 7)
                            Text(group.heading).font(.subheadline.bold()).foregroundStyle(model.appearance.ink)
                            Text("\(group.items.count) 部").font(.caption).foregroundStyle(model.appearance.muted)
                        }
                        LazyVGrid(columns: threePosterColumns, spacing: 16) {
                            ForEach(group.items) { item in
                                reservationTile(item)
                            }
                        }
                    }
                }
                if !online.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Circle().fill(Color.green).frame(width: 7, height: 7)
                            Text("已上线预约作品").font(.subheadline.bold()).foregroundStyle(model.appearance.ink)
                            Text("\(online.count) 部").font(.caption).foregroundStyle(model.appearance.muted)
                        }
                        LazyVGrid(columns: threePosterColumns, spacing: 16) {
                            ForEach(online) { item in
                                reservationTile(item)
                            }
                        }
                    }
                }
            }
        }
    }

    private func reservationTile(_ item: CloudReservation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if item.canOpen {
                NavigationLink { DetailView(drama: item.drama) } label: {
                    EditorialPosterTile(drama: item.drama, badge: "已上线", badgeColor: .green, caption: "已上线 · 点击观看")
                }.buttonStyle(.plain)
            } else if item.online {
                EditorialPosterTile(drama: item.drama, badge: "已上线", badgeColor: .green, caption: "已上线")
            } else {
                let label = releaseLabel(item.publishText, publishAtMs: item.publishAt ?? 0)
                EditorialPosterTile(drama: item.drama, badge: "预约", caption: label.isEmpty ? "待公布上线时间" : label)
            }
            ReservationCancelButton(drama: item.drama, disabled: account.busy) {
                reservationChange = .cancel(item.drama, owner: account.playbackToken)
            }
        }
    }

    private func groupedUpcoming(_ items: [CloudReservation]) -> [(heading: String, items: [CloudReservation])] {
        var order: [String] = []
        var map: [String: [CloudReservation]] = [:]
        for item in items {
            let key = releaseDateHeading(item.publishText, publishAtMs: item.publishAt ?? 0)
            if map[key] == nil { order.append(key) }
            map[key, default: []].append(item)
        }
        return order.map { ($0, map[$0] ?? []) }
    }
}
