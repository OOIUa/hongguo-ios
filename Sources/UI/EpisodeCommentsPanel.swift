// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UIKit

private enum EpisodeCommentsColors {
    static let footerBackground = Color(hex: 0x181719)
    static let headerBackground = Color(hex: 0x211D20)
    static let ink = Color(hex: 0xF7F0ED)
    static let muted = Color(hex: 0xB9ADB0)
    static let accent = Color(hex: 0xF3AD97)
    static let controlFill = Color.white.opacity(0.075)
    static let rule = Color.white.opacity(0.09)
}

/// Use the whole window for orientation and the safe area for interactive content.
/// The player and the feed keep their video layers mounted when the drawer changes sides.
struct EpisodeCommentsLayout {
    let side: Bool
    let stage: CGSize
    let drawer: CGSize
    var transition: AnyTransition { .move(edge: side ? .trailing : .bottom).combined(with: .opacity) }

    init(in geometry: GeometryProxy, visible: Bool) {
        let safe = geometry.size
        let insets = geometry.safeAreaInsets
        // A portrait tablet has room for a full-height video beside a readable comment column.
        side = safe.width >= 700 || safe.width + insets.leading + insets.trailing > safe.height + insets.top + insets.bottom
        if side {
            let width = min(safe.width * 0.45, 400)
            drawer = CGSize(width: width, height: safe.height)
            stage = CGSize(width: visible ? safe.width - width : safe.width, height: safe.height)
        } else {
            let height = min(max(safe.height * 0.62, 220), max(0, safe.height - 40))
            drawer = CGSize(width: safe.width, height: height)
            stage = CGSize(width: safe.width, height: visible ? safe.height - height : safe.height)
        }
    }
}

struct EpisodeCommentsPanel: View {
    let episodeNumber: Int
    let side: Bool
    let onClose: () -> Void
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var account = AccountService.shared
    @StateObject private var comments: EpisodeCommentsModel
    @State private var emojiPackReady = false
    @State private var showsLogin = false

    init(seriesID: String, episodeID: String, episodeNumber: Int, side: Bool, onClose: @escaping () -> Void) {
        self.episodeNumber = episodeNumber
        self.side = side
        self.onClose = onClose
        _comments = StateObject(wrappedValue: EpisodeCommentsModel(seriesID: seriesID, episodeID: episodeID))
    }

    var body: some View {
        GeometryReader { geometry in
            EpisodeCommentsDrawer(episodeNumber: episodeNumber, side: side, canRefresh: !comments.loading,
                                  canClose: !comments.sending, onRefresh: comments.refresh, onClose: onClose) {
                commentList
                composer(compact: geometry.size.height < 220)
            }
        }
        .onAppear {
            emojiPackReady = DanmakuEmojiPack.shared.isReady
            DanmakuEmojiPack.shared.prepareIfNeeded()
            comments.startReading(owner: account.guessOwner)
        }
        .onReceive(NotificationCenter.default.publisher(for: DanmakuEmojiPack.didUpdateNotification)) { _ in
            emojiPackReady = DanmakuEmojiPack.shared.isReady
        }
        .onDisappear(perform: comments.stopReading)
        .onChange(of: account.guessOwner) { owner in
            comments.accountChanged(to: owner)
            if owner != nil { showsLogin = false }
        }
        .sheet(isPresented: $showsLogin) { loginSheet }
    }

    private var loginSheet: some View {
        NavigationStack {
            AccountView().toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showsLogin = false }
                }
            }
        }
        .tint(model.appearance.accent)
        .environment(\.colorScheme, model.isDark ? .dark : .light)
        .preferredColorScheme(model.isDark ? .dark : .light)
        .presentationDragIndicator(.visible)
    }

    private var commentList: some View {
        GeometryReader { viewport in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(Array(comments.rows.enumerated()), id: \.element.id) { index, comment in
                        commentRow(comment).background {
                            GeometryReader { geometry in
                                let frame = geometry.frame(in: .named("episodeComments.viewport"))
                                let visible = viewport.size.height > 0 && frame.maxY > 0 && frame.minY < viewport.size.height
                                Color.clear.preference(key: LastVisibleEpisodeCommentKey.self,
                                                       value: visible ? VisibleEpisodeComment(index: index, id: comment.id) : nil)
                            }
                        }
                    }
                    if let error = comments.readError {
                        EpisodeCommentsLoadFailure(message: error, onRetry: comments.retryReading).padding(.top, 8)
                    } else if comments.loading {
                        ProgressView("正在读取评论").frame(maxWidth: .infinity, minHeight: 44)
                    } else if comments.rows.isEmpty, comments.loadedFirstPage {
                        Label("本集暂无评论", systemImage: "text.bubble")
                            .foregroundStyle(EpisodeCommentsColors.muted)
                            .frame(maxWidth: .infinity, minHeight: 80)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 16)
            }
            .coordinateSpace(name: "episodeComments.viewport")
            .onPreferenceChange(LastVisibleEpisodeCommentKey.self, perform: comments.updateVisibleComment)
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier("episodeComments.list")
        }
    }

    private func commentRow(_ comment: EpisodeComment) -> some View {
        let author = comment.author.isEmpty ? "红果用户" : comment.author
        return HStack(alignment: .top, spacing: 10) {
            AccountAvatar(url: comment.avatarURL ?? "", size: 34) {
                Text(String(author.prefix(1)))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EpisodeCommentsColors.accent)
                    .frame(width: 34, height: 34)
                    .background(EpisodeCommentsColors.controlFill, in: Circle())
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(author).font(.subheadline.bold())
                EpisodeCommentText(text: comment.text, emojiPackReady: emojiPackReady)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(EpisodeCommentsColors.ink.opacity(0.91))
                if comment.createdAt != nil || comment.likes > 0 {
                    HStack {
                        if let date = comment.createdAt { Text(date, format: .dateTime.year().month().day()) }
                        if comment.likes > 0 { Label("\(comment.likes)", systemImage: "hand.thumbsup") }
                    }.font(.caption).foregroundStyle(EpisodeCommentsColors.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(EpisodeCommentsColors.ink)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("episodeComments.row.\(comment.id)")
    }

    private func composer(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let status = comments.sendStatus {
                Text(status.message).font(.footnote)
                    .foregroundStyle(status.failed ? EpisodeCommentsColors.accent : EpisodeCommentsColors.muted)
                    .accessibilityIdentifier("episodeComments.sendStatus")
            }
            if account.authenticated {
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .trailing, spacing: 4) {
                        TextField("写下本集评论", text: Binding(get: { comments.draft }, set: comments.updateDraft), axis: .vertical)
                            .lineLimit(1...(compact ? 1 : 3))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(minHeight: 44)
                            .foregroundStyle(EpisodeCommentsColors.ink)
                            .background(EpisodeCommentsColors.controlFill, in: RoundedRectangle(cornerRadius: 12))
                            .accessibilityIdentifier("episodeComments.input")
                        if !comments.draft.isEmpty {
                            Text("\(comments.draftLength)/\(EpisodeCommentProtocol.maximumTextLength)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(comments.draftTooLong ? EpisodeCommentsColors.accent : EpisodeCommentsColors.muted)
                        }
                    }
                    Button(action: comments.send) {
                        Group {
                            if comments.sending { ProgressView().tint(EpisodeCommentsColors.accent) }
                            else { Text("发送").font(.subheadline.weight(.semibold)) }
                        }
                        .frame(minWidth: 58, minHeight: 44)
                        .foregroundStyle(comments.canSend ? EpisodeCommentsColors.footerBackground : EpisodeCommentsColors.muted)
                        .background(comments.canSend ? EpisodeCommentsColors.accent : EpisodeCommentsColors.controlFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!comments.canSend)
                    .accessibilityLabel(comments.sending ? "正在发送" : "发送")
                    .accessibilityIdentifier("episodeComments.send")
                }
            } else {
                Button { showsLogin = true } label: {
                    HStack(spacing: 8) {
                        Label("登录后发表评论", systemImage: "person.crop.circle")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(EpisodeCommentsColors.accent)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(EpisodeCommentsColors.controlFill, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("episodeComments.login")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        // Only the outer drawer paints into the home indicator area.
        .background { EpisodeCommentsColors.footerBackground }
        .overlay(alignment: .top) {
            Rectangle().fill(EpisodeCommentsColors.rule).frame(height: 1).allowsHitTesting(false)
        }
    }
}

private struct VisibleEpisodeComment: Equatable {
    let index: Int
    let id: String
}

private struct LastVisibleEpisodeCommentKey: PreferenceKey {
    static let defaultValue: VisibleEpisodeComment? = nil

    static func reduce(value: inout VisibleEpisodeComment?, nextValue: () -> VisibleEpisodeComment?) {
        if let next = nextValue(), next.index > (value?.index ?? -1) { value = next }
    }
}

struct EpisodeCommentsDrawer<Content: View>: View {
    let episodeNumber: Int?
    let side: Bool
    let canRefresh: Bool
    let canClose: Bool
    let onRefresh: () -> Void
    let onClose: () -> Void
    private let content: Content
    @State private var closingOffset: CGFloat = 0
    @GestureState(resetTransaction: Transaction(animation: .easeOut(duration: 0.18)))
    private var dragOffset: CGFloat = 0

    init(episodeNumber: Int? = nil, side: Bool, canRefresh: Bool, canClose: Bool = true, onRefresh: @escaping () -> Void,
         onClose: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.episodeNumber = episodeNumber
        self.side = side
        self.canRefresh = canRefresh
        self.canClose = canClose
        self.onRefresh = onRefresh
        self.onClose = onClose
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("episodeComments.drawer")
        .background {
            EpisodeCommentsDrawerShape(side: side).fill(
                LinearGradient(colors: [EpisodeCommentsColors.headerBackground, EpisodeCommentsColors.footerBackground],
                               startPoint: .top, endPoint: .bottom)
            )
            .ignoresSafeArea(.container, edges: side ? [.trailing, .bottom] : .bottom)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .offset(x: side ? max(dragOffset, closingOffset) : 0, y: side ? 0 : max(dragOffset, closingOffset))
        .tint(EpisodeCommentsColors.accent)
        .environment(\.colorScheme, .dark)
    }

    private var header: some View {
        VStack(spacing: 0) {
            if !side {
                Capsule().fill(EpisodeCommentsColors.ink.opacity(0.28))
                    .frame(width: 34, height: 4)
                    .padding(.top, 8)
                    .accessibilityHidden(true)
            }
            HStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("本集评论").font(.headline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text(episodeNumber.map { "第 \($0) 集" } ?? "试播")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(EpisodeCommentsColors.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(EpisodeCommentsColors.accent.opacity(0.11), in: Capsule())
                }
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .accessibilityElement(children: .combine)

                Spacer(minLength: 4)

                Button(action: onRefresh) {
                    headerIcon("arrow.clockwise")
                }
                .disabled(!canRefresh)
                .accessibilityLabel("刷新评论")

                Button(action: onClose) {
                    headerIcon("xmark")
                }
                .disabled(!canClose)
                .accessibilityLabel("关闭本集评论")
                .accessibilityIdentifier("episodeComments.done")
            }
            .buttonStyle(.borderless)
            .padding(.top, side ? 6 : 0)
            .padding(.leading, 16)
            .padding(.trailing, 10)
        }
        .foregroundStyle(EpisodeCommentsColors.ink)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("episodeComments.header")
        .simultaneousGesture(dismissDrag)
    }

    private func headerIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(EpisodeCommentsColors.muted)
            .frame(width: 30, height: 30)
            .background(EpisodeCommentsColors.controlFill, in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private var dismissDrag: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($dragOffset) { value, offset, _ in
                offset = canClose ? dismissalDistance(value.translation) : 0
            }
            .onEnded { value in
                let travel = dismissalDistance(value.translation)
                guard canClose, travel >= 20,
                      travel >= 64 || dismissalDistance(value.predictedEndTranslation) >= 120 else { return }
                closingOffset = travel
                onClose()
            }
    }

    private func dismissalDistance(_ travel: CGSize) -> CGFloat {
        let along = side ? travel.width : travel.height
        let across = side ? travel.height : travel.width
        return along > abs(across) ? along : 0
    }
}

struct EpisodeCommentsLoadFailure: View {
    let message: String
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            Text(message).multilineTextAlignment(.center).textSelection(.enabled)
                .font(.footnote).foregroundStyle(EpisodeCommentsColors.muted)
            Button(action: onRetry) { Text("重新加载").frame(minHeight: 44) }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct EpisodeCommentsDrawerShape: Shape {
    let side: Bool
    func path(in rect: CGRect) -> Path {
        Path(UIBezierPath(roundedRect: rect, byRoundingCorners: side ? [.topLeft, .bottomLeft] : [.topLeft, .topRight],
                          cornerRadii: CGSize(width: 20, height: 20)).cgPath)
    }
}

private struct EpisodeCommentText: View {
    let text: String
    let emojiPackReady: Bool
    @ScaledMetric(relativeTo: .subheadline) private var iconSize: CGFloat = 17

    private static let emojiImages: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 96
        return cache
    }()

    var body: some View {
        renderedText.font(.subheadline)
            .accessibilityLabel(Text(verbatim: DanmakuEmoji.display(text)))
    }

    private var renderedText: Text {
        guard emojiPackReady else { return Text(verbatim: DanmakuEmoji.display(text)) }
        let pack = DanmakuEmojiPack.shared
        return DanmakuEmoji.tokenize(text, resolveImage: pack.imageName).reduce(Text("")) { line, segment in
            let run: Text
            switch segment {
            case .text(let value):
                run = Text(verbatim: value)
            case .image(let name, let code):
                if let pixels = Self.emojiImage(named: name)?.cgImage {
                    let scale = CGFloat(max(pixels.width, pixels.height)) / iconSize
                    let icon = Image(decorative: pixels, scale: scale).renderingMode(.original)
                    run = Text(icon).baselineOffset(-2)
                } else {
                    run = Text(verbatim: DanmakuEmoji.display("[\(code)]"))
                }
            }
            return Text("\(line)\(run)")
        }
    }

    private static func emojiImage(named name: String) -> UIImage? {
        let key = name as NSString
        if let image = emojiImages.object(forKey: key) { return image }
        guard let data = DanmakuEmojiPack.shared.pngData(for: name), let image = UIImage(data: data) else { return nil }
        emojiImages.setObject(image, forKey: key)
        return image
    }
}

@MainActor
private final class EpisodeCommentsModel: ObservableObject {
    struct SendStatus {
        let message: String
        let failed: Bool
    }

    @Published private(set) var rows: [EpisodeComment] = []
    @Published private(set) var loadedFirstPage = false
    @Published private(set) var loading = false
    @Published private(set) var readError: String?
    @Published private(set) var draft = ""
    @Published private(set) var sending = false
    @Published private(set) var sendStatus: SendStatus?

    private let seriesID: String
    private let episodeID: String
    private var visible = false
    private var owner: UUID?
    private var readTask: Task<Void, Never>?
    private var readTicket: UUID?
    private var nextCursor: String?
    private var cursors = Set<String>()
    private var lastVisibleComment: VisibleEpisodeComment?
    private var consecutivePagesWithoutNewComments = 0
    private var failedReplacing = false
    private var sentRows: [EpisodeComment] = []

    init(seriesID: String, episodeID: String) {
        self.seriesID = seriesID
        self.episodeID = episodeID
    }

    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    var draftLength: Int { trimmedDraft.unicodeScalars.count }
    var draftTooLong: Bool { draftLength > EpisodeCommentProtocol.maximumTextLength }
    var canSend: Bool { !sending && draftLength > 0 && !draftTooLong }

    func startReading(owner: UUID?) {
        visible = true
        accountChanged(to: owner)
        if !loadedFirstPage, readError == nil { load(replacing: true) }
        preloadIfNeeded()
    }

    func stopReading() {
        visible = false
        cancelRead()
    }

    func accountChanged(to owner: UUID?) {
        guard self.owner != owner else { return }
        self.owner = owner
        cancelRead()
        sentRows = []
        rows = []
        nextCursor = nil
        cursors.removeAll()
        lastVisibleComment = nil
        consecutivePagesWithoutNewComments = 0
        loadedFirstPage = false
        readError = nil
        load(replacing: true)
    }

    func refresh() {
        cancelRead()
        load(replacing: true)
    }

    func updateVisibleComment(_ comment: VisibleEpisodeComment?) {
        lastVisibleComment = comment
        preloadIfNeeded()
    }

    func retryReading() { load(replacing: failedReplacing) }

    func updateDraft(_ text: String) {
        guard draft != text else { return }
        draft = text
        sendStatus = nil
    }

    func send() {
        guard canSend, AccountService.shared.authenticated else { return }
        let submittedDraft = draft
        let text = trimmedDraft
        let sendingOwner = AccountService.shared.guessOwner
        sending = true
        sendStatus = nil

        // A submitted write finishes independently of the drawer's cancellable reads.
        Task {
            defer { sending = false }
            guard AccountService.shared.guessOwner == sendingOwner else {
                sendStatus = SendStatus(message: "账号已变化，草稿已保留。", failed: true)
                return
            }
            do {
                let posted = try await AccountService.shared.sendEpisodeComment(seriesID: seriesID, episodeID: episodeID, text: text)
                if owner == sendingOwner {
                    if let posted {
                        sentRows = unique([posted] + sentRows)
                        rows = unique([posted] + rows)
                    } else if visible {
                        refresh()
                    }
                }
                if draft == submittedDraft { draft = "" }
                sendStatus = SendStatus(message: "已发送", failed: false)
            } catch {
                let message: String
                if case .sendUnconfirmed? = error as? EpisodeCommentError {
                    message = "发送结果未确认，草稿已保留。请先刷新确认是否已发布，再决定是否重发。"
                } else {
                    message = friendlyError(error)
                }
                sendStatus = SendStatus(message: message, failed: true)
            }
        }
    }

    private func preloadIfNeeded() {
        guard loadedFirstPage, readError == nil, nextCursor != nil, visible, readTask == nil,
              owner == AccountService.shared.guessOwner else { return }
        if !rows.isEmpty {
            let prefetchCount = rows.count - rows.count / 5
            guard let comment = lastVisibleComment, comment.index + 1 >= prefetchCount,
                  rows.indices.contains(comment.index), rows[comment.index].id == comment.id else { return }
        }
        load(replacing: false)
    }

    private func load(replacing: Bool) {
        guard visible, readTask == nil, replacing || nextCursor != nil else { return }
        let cursor = replacing ? nil : nextCursor
        let readingOwner = owner
        let ticket = UUID()
        readTicket = ticket
        readError = nil
        loading = true
        readTask = Task { [weak self, seriesID, episodeID] in
            defer { self?.finishRead(ticket) }
            do {
                guard AccountService.shared.guessOwner == readingOwner else { return }
                let page = try await AccountService.shared.episodeComments(seriesID: seriesID, episodeID: episodeID, cursor: cursor)
                try Task.checkCancellation()
                guard let self, readTicket == ticket, AccountService.shared.guessOwner == readingOwner else { return }
                if replacing {
                    cursors.removeAll()
                    consecutivePagesWithoutNewComments = 0
                }
                if let cursor { cursors.insert(cursor) }
                let previousRows = replacing ? sentRows : rows
                let updatedRows = unique(previousRows + page.comments)
                // Some pages contain only filtered or already seen rows even when the server advances its cursor.
                consecutivePagesWithoutNewComments = updatedRows.count > previousRows.count ? 0 : consecutivePagesWithoutNewComments + 1
                nextCursor = page.nextCursor.flatMap {
                    $0.isEmpty || self.cursors.contains($0) || self.consecutivePagesWithoutNewComments >= 2 ? nil : $0
                }
                rows = updatedRows
                loadedFirstPage = true
            } catch {
                guard let self, !Task.isCancelled, readTicket == ticket, AccountService.shared.guessOwner == readingOwner else { return }
                readError = friendlyError(error)
                failedReplacing = replacing
            }
        }
    }

    private func finishRead(_ ticket: UUID) {
        guard readTicket == ticket else { return }
        readTask = nil
        readTicket = nil
        loading = false
        preloadIfNeeded()
    }

    private func cancelRead() {
        readTask?.cancel()
        readTask = nil
        readTicket = nil
        loading = false
    }

    private func unique(_ comments: [EpisodeComment]) -> [EpisodeComment] {
        var seen = Set<String>()
        return comments.filter { seen.insert($0.id).inserted }
    }
}
