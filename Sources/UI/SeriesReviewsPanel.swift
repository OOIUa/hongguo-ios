import SwiftUI

/// The detail counter and the open list share the first page, including across geometry changes.
@MainActor
final class SeriesReviewsModel: ObservableObject {
    @Published private(set) var reviews: [SeriesReview] = []
    @Published private(set) var total: Int?
    @Published private(set) var averageScore: Double?
    @Published private(set) var nextOffset: Int? = 0
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    private var seriesID = ""
    private var requestID = UUID()

    func open(seriesID: String) async {
        if self.seriesID != seriesID {
            self.seriesID = seriesID
            requestID = UUID()
            reviews = []
            total = nil
            averageScore = nil
            nextOffset = 0
            loading = false
            error = nil
        }
        if nextOffset == 0, error == nil { await load() }
    }

    func load() async {
        guard !loading, !seriesID.isEmpty, let offset = nextOffset else { return }
        let ticket = UUID()
        requestID = ticket
        loading = true
        error = nil
        defer { if requestID == ticket { loading = false } }
        do {
            let page = try await CommunityCatalog.reviews(seriesID: seriesID, offset: offset)
            try Task.checkCancellation()
            guard requestID == ticket else { return }
            let known = Set(reviews.map(\.id))
            reviews += page.reviews.filter { !known.contains($0.id) }
            total = page.total ?? total
            averageScore = page.averageScore ?? averageScore
            nextOffset = page.nextOffset
        } catch {
            if !Task.isCancelled, requestID == ticket { self.error = friendlyError(error) }
        }
    }
}

struct SeriesReviewsPanel: View {
    @ObservedObject var reviews: SeriesReviewsModel
    let title: String
    let close: () -> Void
    @EnvironmentObject private var model: AppModel
    @State private var request: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("剧评").font(.headline).accessibilityAddTraits(.isHeader)
                    Text(title).font(.caption).lineLimit(1).foregroundStyle(model.appearance.muted)
                }
                Spacer()
                Button(action: close) { Image(systemName: "xmark").frame(width: 44, height: 44) }
                    .accessibilityLabel("关闭剧评")
            }
            if reviews.total != nil || reviews.averageScore != nil {
                HStack {
                    if let score = reviews.averageScore { Label("\(score.formatted(.number.precision(.fractionLength(0...1)))) 分", systemImage: "star.fill") }
                    if let total = reviews.total { Text("共 \(total) 条") }
                }.font(.subheadline).foregroundStyle(model.appearance.accent).padding(.bottom, 8)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(reviews.reviews) { review in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(review.author).font(.subheadline.bold())
                                Spacer()
                                if let score = review.score {
                                    Text("\(score.formatted(.number.precision(.fractionLength(0...1)))) 分")
                                        .font(.caption).foregroundStyle(model.appearance.accent)
                                }
                            }
                            Text(review.text).font(.subheadline)
                            HStack {
                                if let date = review.date { Text(date, format: .dateTime.year().month().day()) }
                                if review.likes > 0 { Label("\(review.likes)", systemImage: "hand.thumbsup") }
                            }.font(.caption).foregroundStyle(model.appearance.muted)
                        }
                        Divider()
                    }
                    if let error = reviews.error { FailureView(message: error, retry: fetchMore) }
                    else if reviews.loading { ProgressView("正在读取剧评").frame(maxWidth: .infinity) }
                    else if reviews.nextOffset != nil { Button("加载更多剧评", action: fetchMore).frame(maxWidth: .infinity, minHeight: 44) }
                    else if reviews.reviews.isEmpty {
                        Text("暂无可显示的文字剧评").foregroundStyle(model.appearance.muted).frame(maxWidth: .infinity)
                    }
                }.padding(.vertical, 12)
            }
        }
        .padding(16)
        .onDisappear { request?.cancel() }
    }

    private func fetchMore() { request = Task { await reviews.load() } }
}

/// Detail-page 2+1 bento metrics placed beside the vertical poster:
/// top row shows heat and favorites cards; bottom bar opens the reviews panel.
struct SeriesReviewStats: View {
    let detail: DramaDetail?
    let reviewCount: Int?
    let averageScore: Double?
    let onReviews: () -> Void
    @EnvironmentObject private var model: AppModel

    private var heatValue: String {
        guard let detail else { return "" }
        return SeriesMetricFormat.heatDisplay(hotScore: detail.hotScore, heatText: detail.heatText)
    }

    private var favoriteValue: String {
        guard let detail else { return "" }
        return SeriesMetricFormat.compactWan(detail.favorites)
    }

    private var reviewLabel: String {
        let count = reviewCount.map { "\($0) 条剧评" } ?? "剧评"
        guard let score = averageScore, score > 0, score <= 10 else { return count }
        return "\(score.formatted(.number.precision(.fractionLength(0...1)))) 分 · \(count)"
    }

    var body: some View {
        let cardSurface = model.appearance.surface.opacity(model.isDark ? 0.78 : 0.88)
        let cardBorder = model.isDark ? Color.white.opacity(0.11) : model.appearance.ink.opacity(0.08)
        let starTint = model.isDark ? Color(hex: 0xF5B841) : Color(hex: 0xD68910)

        VStack(alignment: .leading, spacing: 7) {
            if !heatValue.isEmpty || !favoriteValue.isEmpty {
                HStack(spacing: 7) {
                    if !heatValue.isEmpty {
                        DetailMetricCard(
                            symbol: "flame.fill",
                            symbolTint: model.appearance.accent,
                            label: "热度",
                            value: heatValue,
                            surface: cardSurface,
                            border: cardBorder
                        )
                    }
                    if !favoriteValue.isEmpty {
                        DetailMetricCard(
                            symbol: "star.fill",
                            symbolTint: starTint,
                            label: "收藏",
                            value: favoriteValue,
                            surface: cardSurface,
                            border: cardBorder
                        )
                    }
                }
            }

            Button(action: onReviews) {
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "text.bubble.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(model.appearance.accent)
                        Text(reviewLabel)
                            .font(.caption.bold())
                            .foregroundStyle(model.appearance.accent)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 2) {
                        Text("查看")
                            .font(.caption2.weight(.semibold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(model.appearance.accent)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(model.appearance.soft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(model.appearance.accent.opacity(0.28), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("detail.reviews")
        }
    }
}

private struct DetailMetricCard: View {
    let symbol: String
    let symbolTint: Color
    let label: String
    let value: String
    let surface: Color
    let border: Color
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(symbolTint)
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(model.appearance.muted)
                    .lineLimit(1)
            }
            Text(value)
                .font(.subheadline.weight(.heavy))
                .foregroundStyle(model.appearance.ink)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(border, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }
}
