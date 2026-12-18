// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// A late release date updates the existing button without replacing the episode grid.
@MainActor
func loadRelatedWorks(for id: String, into works: Binding<[RelatedWork]>) async {
    works.wrappedValue = []
    guard let rows = try? await DramaAPI.shared.related(id: id), !Task.isCancelled else { return }
    works.wrappedValue = rows
    for work in rows.filter(\.upcoming).prefix(3) {
        guard !Task.isCancelled else { return }
        guard let text = try? await DramaAPI.shared.upcomingRelease(id: work.id, title: work.drama.title),
              !text.isEmpty, !Task.isCancelled,
              let index = works.wrappedValue.firstIndex(where: { $0.id == work.id }) else { continue }
        works.wrappedValue[index].releaseText = text
    }
}

struct SeasonSelector: View {
    let model: AppModel
    let detail: DramaDetail
    let works: [RelatedWork]
    let colors: ThemeColors
    let onPlay: (DramaDetail) -> Void

    @ObservedObject private var account = AccountService.shared
    @ObservedObject private var localReservations = LocalReservations.shared
    @State private var reservationChange: ReservationChange?
    @State private var selected: String?
    @State private var error: String?

    var body: some View {
        let choices = RelatedWorks.seasonChoices(currentID: detail.drama.id, title: detail.drama.title, works: works)
        if let current = choices.first(where: { $0.work == nil }) {
            VStack(alignment: .leading, spacing: 8) {
                Text("共 \(choices.count) 季 · 当前第 \(current.number) 季")
                    .font(.caption.weight(.medium)).foregroundStyle(colors.muted)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(choices) { choice in
                                seasonButton(choice).id(choice.number)
                            }
                        }
                    }
                    .onAppear { proxy.scrollTo(current.number, anchor: .center) }
                }
                if let error { Text(error).font(.caption).foregroundStyle(colors.muted) }
            }
            .accessibilityIdentifier("season.selector")
            .reservationConfirmation($reservationChange, account: account)
            .task(id: selected) {
                guard let selected, let work = choices.compactMap(\.work).first(where: { $0.id == selected && !$0.upcoming }) else { return }
                let owner = account.playbackToken
                defer { if self.selected == selected { self.selected = nil } }
                do {
                    let loaded = try await model.libraryDetail(work.drama)
                    guard !Task.isCancelled, owner == account.playbackToken, self.selected == selected,
                          loaded.drama.id == selected else { return }
                    guard !loaded.episodes.isEmpty else { error = "这一季暂时没有可播放的剧集"; return }
                    onPlay(loaded)
                } catch {
                    if !Task.isCancelled, owner == account.playbackToken { self.error = friendlyError(error) }
                }
            }
            .onChange(of: account.playbackToken) { _ in selected = nil; error = nil }
        }
    }

    private func seasonButton(_ choice: SeasonChoice) -> some View {
        let current = choice.work == nil
        let upcoming = choice.work?.upcoming == true
        let reserved = choice.work.map { account.authenticated ? account.isReserved($0.id) : localReservations.contains($0.id) } ?? false
        let action = reserved ? "取消预约" : (account.authenticated ? "预约" : "本机预约")
        return Button {
            guard let work = choice.work else { return }
            error = nil
            if !work.upcoming {
                selected = work.id
            } else if account.authenticated {
                let owner = account.playbackToken
                reservationChange = reserved ? .cancel(work.drama, owner: owner) : .reserve(work, owner: owner)
            } else {
                reservationChange = reserved ? .removeLocal(work.drama) : .local(work)
            }
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("第 \(choice.number) 季").font(.subheadline.weight(.semibold))
                        .foregroundStyle(current ? Color.white : colors.ink)
                    if let work = choice.work, upcoming {
                        Text(work.releaseText.isEmpty ? "待上线" : work.releaseText)
                            .font(.caption2).foregroundStyle(colors.muted)
                    }
                }
                if upcoming {
                    Text(action).font(.caption.weight(.semibold)).foregroundStyle(colors.accent)
                } else if let selected, choice.work?.id == selected {
                    ProgressView().controlSize(.small)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 14).padding(.vertical, 4)
            .frame(minHeight: 44)
            .background(current ? Color(hex: 0xC94426) : colors.surface, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(current || selected != nil || (upcoming && account.authenticated && account.busy))
        .accessibilityAddTraits(current ? .isSelected : [])
        .accessibilityIdentifier("season.\(choice.number)")
    }
}
