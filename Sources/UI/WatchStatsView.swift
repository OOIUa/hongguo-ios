// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// The menu and detail need a new local date even when no playback updates the snapshot.
struct WatchStatsReader<Content: View>: View {
    @ObservedObject private var store = WatchStatsStore.shared
    @Environment(\.scenePhase) private var phase
    @State private var today = Calendar(identifier: .gregorian).startOfDay(for: Date())
    private let content: (WatchStatsSnapshot, Date) -> Content

    init(@ViewBuilder content: @escaping (WatchStatsSnapshot, Date) -> Content) {
        self.content = content
    }

    var body: some View {
        content(store.snapshot, today)
            .onAppear(perform: refresh)
            .onChange(of: phase) { if $0 == .active { refresh() } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                refresh()
            }
    }

    private func refresh() {
        today = Calendar(identifier: .gregorian).startOfDay(for: Date())
        store.refresh()
    }
}

struct WatchStatsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        WatchStatsReader { snapshot, today in
            GeometryReader { geometry in
                let size = geometry.size
                let wide = size.width >= 640 || (size.width >= 600 && size.width > size.height)
                let width = max(1, wide ? (size.width - 60) / 2 : size.width - 40)
                let layout = wide
                    ? AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                    : AnyLayout(VStackLayout(spacing: 16))
                ScrollView {
                    layout {
                        WatchSummaryCard(snapshot: snapshot, today: today, colors: model.appearance)
                            .frame(width: width)
                        WatchHeatmapCard(
                            snapshot: snapshot, today: today, dates: watchHeatmapDates(today: today),
                            colors: model.appearance, width: width,
                            maxCell: wide ? min(28, max(14, (size.height - 200) / 7)) : 28
                        )
                        .frame(width: width)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 20)
                }
            }
        }
        .appBackground(model.appearance)
        .tint(model.appearance.accent)
        .navigationTitle("观看统计")
        .navigationBarTitleDisplayMode(.inline)
        .secondaryPage()
    }
}

private func monthDay(_ date: Date) -> String {
    let calendar = Calendar(identifier: .gregorian)
    return "\(calendar.component(.month, from: date))月\(calendar.component(.day, from: date))日"
}

private func weekday(_ date: Date) -> String {
    let index = Calendar(identifier: .gregorian).component(.weekday, from: date) - 1
    return ["周日", "周一", "周二", "周三", "周四", "周五", "周六"][index]
}

private struct WatchSummaryCard: View {
    let snapshot: WatchStatsSnapshot
    let today: Date
    let colors: ThemeColors

    private var todayDuration: AttributedString {
        let millis = snapshot.millis(on: today)
        let duration = (1_000..<60_000).contains(millis) ? "\(millis / 1_000)秒" : formatWatchDuration(millis)
        var result = AttributedString()
        for character in duration {
            var part = AttributedString(String(character))
            if character.isNumber { part.font = .system(size: 38, weight: .bold, design: .rounded) }
            result.append(part)
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("今日观看").font(.subheadline.weight(.medium))
                    Spacer(minLength: 6)
                    Text("\(monthDay(today)) · \(weekday(today))")
                        .font(.caption)
                        .foregroundStyle(colors.muted)
                }
                Text(todayDuration)
                    .font(.body.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityIdentifier("watchStats.today")
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { metrics(inRow: true) }
                VStack(spacing: 8) { metrics(inRow: false) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(colors.ink)
        .padding(16)
        .background(
            LinearGradient(colors: [colors.surface, colors.soft], startPoint: .bottomLeading, endPoint: .topTrailing),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
    }

    @ViewBuilder
    private func metrics(inRow: Bool) -> some View {
        metric("本周", formatWatchDuration(snapshot.weekMillis(today: today)), inRow: inRow)
        if inRow { Spacer(minLength: 0) }
        metric("连续观看", "\(snapshot.streakDays(today: today)) 天", inRow: inRow)
        if inRow { Spacer(minLength: 0) }
        metric("近 730 天", formatWatchDuration(snapshot.totalMillis), inRow: inRow)
    }

    private func metric(_ label: String, _ value: String, inRow: Bool) -> some View {
        let layout = inRow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Text(label).font(.caption).foregroundStyle(colors.muted)
            if !inRow { Spacer(minLength: 0) }
            Text(value).font(.subheadline.weight(.semibold)).monospacedDigit()
        }
        .fixedSize(horizontal: inRow, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

private struct WatchHeatmapCard: View {
    let snapshot: WatchStatsSnapshot
    let today: Date
    let dates: [Date]
    let colors: ThemeColors
    let width: CGFloat
    let maxCell: CGFloat
    @State private var picked: Date?

    private var weeks: Int { dates.count / 7 }
    private let labelWidth: CGFloat = 21
    private var cell: CGFloat { min(maxCell, max(1, (width - 32 - labelWidth) / CGFloat(weeks))) }
    private var last: Int { dates.lastIndex(where: { $0 <= today }) ?? 0 }
    private var selected: Int { picked.flatMap { dates.firstIndex(of: $0) } ?? last }

    private func heatColor(_ level: Int) -> Color {
        switch level {
        case 1: return colors.accent.opacity(0.24)
        case 2: return colors.accent.opacity(0.46)
        case 3: return colors.accent.opacity(0.72)
        case 4: return colors.accent
        default: return colors.ink.opacity(0.08)
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("观看热力图").font(.headline).accessibilityIdentifier("watchStats.heatmap")
                Spacer(minLength: 6)
                if selected == last {
                    Text("近 16 周").font(.caption).foregroundStyle(colors.muted)
                } else {
                    Button("回到今天") { picked = nil }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(colors.accent)
                        .accessibilityIdentifier("watchStats.returnToday")
                }
            }
            .frame(minHeight: 36)
            grid
            legend
            Divider()
            dayPicker
        }
        .foregroundStyle(colors.ink)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(colors.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onChange(of: today) { _ in picked = nil }
    }

    private var grid: some View {
        let months = watchHeatmapMonths(dates: dates, today: today)
        let gridWidth = CGFloat(weeks) * cell
        let selection = selected
        return VStack(spacing: 0) {
            // Month labels share the cell stride. Keep the last label inside the calendar.
            ZStack(alignment: .leading) {
                ForEach(months, id: \.column) { item in
                    Text("\(item.month)月")
                        .offset(x: max(0, min(CGFloat(item.column) * cell, gridWidth - 26)))
                }
            }
            .frame(width: gridWidth, height: 18, alignment: .leading)
            .padding(.leading, labelWidth)
            .accessibilityHidden(true)
            ForEach(0..<7, id: \.self) { row in
                HStack(spacing: 0) {
                    Text(["一", "", "三", "", "五", "", "日"][row])
                        .frame(width: labelWidth, height: cell, alignment: .leading)
                        .accessibilityHidden(true)
                    ForEach(0..<weeks, id: \.self) { column in
                        let index = column * 7 + row
                        dayCell(index, isSelected: selection == index)
                    }
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(colors.muted)
    }

    @ViewBuilder
    private func dayCell(_ index: Int, isSelected: Bool) -> some View {
        let date = dates[index]
        if date > today {
            Color.clear.frame(width: cell, height: cell).accessibilityHidden(true)
        } else {
            let millis = snapshot.millis(on: date)
            Button { picked = date } label: {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(heatColor(watchHeatLevel(millis)))
                    .padding(isSelected ? 2.5 : 1.5)
                    .frame(width: cell, height: cell)
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(colors.ink, lineWidth: 1.4)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(monthDay(date))，\(weekday(date))")
            .accessibilityValue(millis > 0 ? formatWatchDuration(millis) : "未观看")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("watchStats.cell.\(index)")
        }
    }

    private var legend: some View {
        HStack(spacing: 4) {
            Text("\(monthDay(dates[0])) – \(monthDay(today))")
            Spacer(minLength: 0)
            Text("少")
            ForEach(0...4, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2).fill(heatColor(level)).frame(width: 10, height: 10)
            }
            Text("多")
        }
        .font(.caption2)
        .foregroundStyle(colors.muted)
    }

    private var dayPicker: some View {
        let index = selected
        let day = dates[index]
        let label = index == last ? "今天" : index == last - 1 ? "昨天" : weekday(day)
        let millis = snapshot.millis(on: day)
        return HStack {
            Button { if index > 0 { picked = dates[index - 1] } } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("前一天")
            .accessibilityIdentifier("watchStats.previous")
            .disabled(index == 0)
            Spacer(minLength: 0)
            VStack(spacing: 3) {
                Text("\(label) · \(monthDay(day))")
                    .font(.caption).foregroundStyle(colors.muted)
                    .accessibilityIdentifier("watchStats.date")
                Text(millis > 0 ? formatWatchDuration(millis) : "未观看")
                    .font(.headline).monospacedDigit()
                    .accessibilityIdentifier("watchStats.day")
            }
            Spacer(minLength: 0)
            Button { if index < last { picked = dates[index + 1] } } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("后一天")
            .accessibilityIdentifier("watchStats.next")
            .disabled(index == last)
        }
        .buttonStyle(.plain)
    }
}
