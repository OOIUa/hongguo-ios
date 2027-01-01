import SwiftUI
import Combine
import UIKit

enum AppTheme: String, CaseIterable, Identifiable {
    case warm, immersive, cards
    var id: String { rawValue }
    var name: String { switch self { case .warm: return "暖白精修"; case .immersive: return "沉浸暗场"; case .cards: return "内容卡片" } }
    var subtitle: String { switch self { case .warm: return "温暖留白，轻松发现好故事"; case .immersive: return "竖屏刷剧，一屏一部好剧"; case .cards: return "榜单与卡片，丰富而有序" } }
    /// The natural mode before the user picks one: 沉浸暗场 is dark, the others light.
    var defaultDark: Bool { self == .immersive }
    func colors(dark: Bool) -> ThemeColors { ThemeColors(style: self, dark: dark) }
}

/// Whether the interface is light or dark, chosen in 设置 and independent of the layout.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var name: String { switch self { case .system: return "跟随系统"; case .light: return "浅色"; case .dark: return "深色" } }
}

/// A layout in one mode. Every screen reads its colors from here.
struct ThemeColors: Equatable {
    let style: AppTheme
    let dark: Bool
    var background: Color {
        switch (style, dark) {
        case (.warm, false): return Color(hex: 0xFCF8F4)
        case (.warm, true): return Color(hex: 0x1A1512)
        case (.immersive, false): return Color(hex: 0xF6F6F8)
        case (.immersive, true): return Color(hex: 0x111113)
        case (.cards, false): return Color(hex: 0xF2F3F5)
        case (.cards, true): return Color(hex: 0x0F1012)
        }
    }
    var surface: Color {
        guard dark else { return .white }
        switch style { case .warm: return Color(hex: 0x241E1A); case .immersive: return Color(hex: 0x1E1E22); case .cards: return Color(hex: 0x1A1B1F) }
    }
    var ink: Color {
        guard dark else { return style == .immersive ? Color(hex: 0x17171B) : Color(hex: 0x292421) }
        switch style { case .warm: return Color(hex: 0xF5EEE8); case .immersive: return Color(hex: 0xF8F5F0); case .cards: return Color(hex: 0xF2F3F5) }
    }
    var muted: Color {
        guard dark else { return style == .immersive ? Color(hex: 0x62626C) : Color(hex: 0x786E67) }
        switch style { case .warm: return Color(hex: 0xB8ACA3); case .immersive: return Color(hex: 0xB3ACAA); case .cards: return Color(hex: 0xA5A9B1) }
    }
    var accent: Color {
        guard dark else { return Color(hex: 0xC94426) }
        switch style { case .warm: return Color(hex: 0xFF9B7A); case .immersive: return Color(hex: 0xFF805F); case .cards: return Color(hex: 0xFF8A80) }
    }
    var soft: Color {
        guard dark else { return style == .immersive ? Color(hex: 0xFBE9E4) : Color(hex: 0xF5EDE5) }
        switch style { case .warm: return Color(hex: 0x3A241C); case .immersive: return Color(hex: 0x332421); case .cards: return Color(hex: 0x3A1C1A) }
    }
    /// Layout checks read as before: `model.appearance == .immersive`.
    static func == (colors: ThemeColors, style: AppTheme) -> Bool { colors.style == style }
}

extension Color {
    init(hex: UInt32) { self.init(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255) }
}

struct PlaybackRequest: Identifiable {
    let id = UUID()
    let detail: DramaDetail
    let index: Int
    let position: Double
    let recordsLocalHistory: Bool
    var onClose: (@MainActor (LibraryEntry) -> Void)? = nil
    var feedHandoff: FeedPlaybackHandoff? = nil
    var offlineOnly = false
}

@MainActor
final class TabSelection: ObservableObject {
    @Published var index = 0
    @Published var libraryVisit = 0
}

@MainActor
final class AppModel: ObservableObject {
    @Published var theme: AppTheme { didSet { UserDefaults.standard.set(theme.rawValue, forKey: "theme"); recommendationPreloads.clear() } }
    /// nil until the user picks a mode; defaults to following the system appearance.
    @Published var appearanceMode: AppearanceMode? { didSet { UserDefaults.standard.set(appearanceMode?.rawValue, forKey: "appearanceMode") } }
    /// 沉浸暗场's video feed stays dark in every mode, including its status bar and tab bar.
    @Published var feedOnScreen = false
    @Published var autoNext: Bool { didSet { UserDefaults.standard.set(autoNext, forKey: "autoNext") } }
    @Published var automaticPictureInPicture: Bool { didSet { UserDefaults.standard.set(automaticPictureInPicture, forKey: "automaticPictureInPicture") } }
    @Published var backgroundPlayback: Bool { didSet { UserDefaults.standard.set(backgroundPlayback, forKey: "backgroundPlayback") } }
    @Published var portraitHideStatusBar: Bool { didSet { UserDefaults.standard.set(portraitHideStatusBar, forKey: "portraitHideStatusBar") } }
    let recommendationPreloads = RecommendationPreloads()
    @Published var preloadRecommend: Bool {
        didSet {
            UserDefaults.standard.set(preloadRecommend, forKey: "preloadRecommend")
            if !preloadRecommend { recommendationPreloads.clear() }
        }
    }
    @Published var preloadDepth: Int { didSet { UserDefaults.standard.set(preloadDepth, forKey: "preloadDepth") } }
    @Published var enhancement: EnhancementPreferences { didSet { enhancement.save(UserDefaults.standard, prefix: "") } }
    @Published var preloadNext: Bool { didSet { UserDefaults.standard.set(preloadNext, forKey: "preloadNext") } }
    @Published var speedPopupStyle: SpeedPopupStyle {
        didSet { UserDefaults.standard.set(speedPopupStyle.rawValue, forKey: "speedPopupStyle") }
    }
    @Published var speed: Float { didSet { UserDefaults.standard.set(speed, forKey: "speed") } }
    @Published var playerAspectModes: PlayerAspectModes { didSet { playerAspectModes.store(in: .standard) } }
    @Published var feedAspectMode: FeedPicture { didSet { feedAspectMode.store(in: .standard) } }
    @Published var playbackQuality: String {
        didSet {
            recommendationPreloads.clear()
            let normalized = PlaybackQuality.normalize(playbackQuality)
            if normalized != playbackQuality { playbackQuality = normalized; return }
            UserDefaults.standard.set(normalized, forKey: "playbackQuality")
        }
    }
    /// 弹幕参数快照；每一项落盘一次，键名与 Android 端保持同一语义（coverage 用千分数）。
    @Published var danmaku: DanmakuSettings { didSet { danmaku.store(in: .standard) } }
    /// 横屏播放手势偏好；竖屏保持原有上下滑切集与长按后拖动调进度。
    @Published var playerGestures: PlayerGestureSettings { didSet { playerGestures.store(in: .standard) } }
    @Published private(set) var searchHistory: [String] {
        didSet { UserDefaults.standard.set(searchHistory, forKey: "search_history") }
    }
    let tabSelection = TabSelection()
    @Published var systemDark = UITraitCollection.current.userInterfaceStyle == .dark
    @Published var playback: PlaybackRequest?
    @Published var openingDramaID: String?
    @Published var openError: String?
    private var openTask: Task<Void, Never>?
    let library = LibraryStore.shared
    let follows = FollowingStore(owner: AccountService.shared.historyOwner)
    private var followingObservers = Set<AnyCancellable>()
    private var checkedFollowing: Date?
    private var refreshID: UUID?
    @Published private(set) var followingRefreshing = false
    @Published private(set) var followingRefreshError: String?
    var currentMode: AppearanceMode { appearanceMode ?? .system }
    private var modeDark: Bool {
        switch currentMode { case .system: return systemDark; case .light: return false; case .dark: return true }
    }
    private var feedForcesDark: Bool { feedOnScreen && theme == .immersive }
    var isDark: Bool { modeDark || feedForcesDark }
    var appearance: ThemeColors { theme.colors(dark: isDark) }
    /// Applied to the window directly: `preferredColorScheme(nil)` does not reliably return to the system after an explicit value.
    var windowStyle: UIUserInterfaceStyle { currentMode == .system && !feedForcesDark ? .unspecified : (isDark ? .dark : .light) }
    private var windowScene: UIWindowScene? { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first }
    private var observingSystemAppearance = false

    func applyWindowStyle() {
        let style = windowStyle
        windowScene?.windows.forEach { $0.overrideUserInterfaceStyle = style }
        if style == .unspecified { refreshSystemAppearance() }
    }
    /// The scene's traits ignore the windows' override, so this always reads the real system setting.
    func refreshSystemAppearance() {
        let dark = (windowScene?.traitCollection ?? UITraitCollection.current).userInterfaceStyle == .dark
        if dark != systemDark { systemDark = dark }
    }
    func startAppearanceTracking() {
        refreshSystemAppearance()
        applyWindowStyle()
        guard #available(iOS 17.0, *), !observingSystemAppearance, let windowScene else { return }
        observingSystemAppearance = true
        windowScene.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: UIWindowScene, _: UITraitCollection) in
            self?.refreshSystemAppearance()
        }
    }

    init() {
        let defaults = UserDefaults.standard
        theme = AppTheme(rawValue: defaults.string(forKey: "theme") ?? AppTheme.immersive.rawValue) ?? .immersive
        // The old switch 深色模式时自动切换 meant following the system.
        appearanceMode = defaults.string(forKey: "appearanceMode").flatMap(AppearanceMode.init) ?? (defaults.bool(forKey: "followSystemDark") ? .system : nil)
        autoNext = defaults.object(forKey: "autoNext") as? Bool ?? true
        automaticPictureInPicture = defaults.bool(forKey: "automaticPictureInPicture")
        backgroundPlayback = defaults.bool(forKey: "backgroundPlayback")
        portraitHideStatusBar = defaults.bool(forKey: "portraitHideStatusBar")
        preloadRecommend = defaults.object(forKey: "preloadRecommend") as? Bool ?? true
        preloadDepth = EpisodePreloadDepth.clamp(defaults.object(forKey: "preloadDepth") as? Int ?? 2)
        enhancement = EnhancementPreferences(defaults, prefix: "")
        preloadNext = defaults.object(forKey: "preloadNext") as? Bool ?? true
        let saved = defaults.float(forKey: "speed")
        speed = PlaybackSpeed.normalize(saved)
        speedPopupStyle = defaults.string(forKey: "speedPopupStyle").flatMap(SpeedPopupStyle.init(rawValue:)) ?? .glass
        playerAspectModes = PlayerAspectModes.load(from: defaults)
        feedAspectMode = FeedPicture.load(from: defaults)
        playbackQuality = PlaybackQuality.normalize(defaults.string(forKey: "playbackQuality"))
        danmaku = DanmakuSettings.load(from: defaults)
        playerGestures = PlayerGestureSettings.load(from: defaults)
        searchHistory = (defaults.stringArray(forKey: "search_history") ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(15)
            .map { $0 }
        follows.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &followingObservers)
        Publishers.Merge(library.objectWillChange, AccountService.shared.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncFollowingHistory() }
            .store(in: &followingObservers)
        syncFollowingHistory()
    }

    func recordSearchHistory(_ query: String) {
        let clean = String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !clean.isEmpty else { return }
        var next = searchHistory.filter { $0.caseInsensitiveCompare(clean) != .orderedSame }
        next.insert(clean, at: 0)
        searchHistory = Array(next.prefix(15))
    }

    func removeSearchHistory(_ term: String) {
        searchHistory.removeAll { $0 == term }
    }

    func clearSearchHistory() {
        searchHistory = []
    }

    /// Stores every danmaku preference at once; values are clamped before they reach disk.
    func setDanmaku(_ next: DanmakuSettings) { danmaku = next.normalized() }

    func progress(for id: String) -> LibraryEntry? {
        let account = AccountService.shared
        return library.visibleHistory(owner: account.historyOwner, cloud: account.history).first { $0.id == id }
            ?? library.favorites.first { $0.id == id }
    }

    /// Unified favorite state: guest uses device storage; signed-in merges cloud and pre-login device favorites.
    func isFavorite(_ drama: Drama) -> Bool {
        let account = AccountService.shared
        return library.isFavorite(drama) || (account.historyOwner != nil && account.isFavorite(drama))
    }

    func isFavoriteBusy(_ drama: Drama) -> Bool {
        AccountService.shared.favoriteBusyIDs.contains(drama.id)
    }

    func isFavoritePending(_ drama: Drama) -> Bool {
        AccountService.shared.pendingFavorites.contains(drama.id)
    }

    var visibleFavorites: [LibraryEntry] {
        let account = AccountService.shared
        guard let owner = account.historyOwner else { return library.favorites }
        let history = library.visibleHistory(owner: owner, cloud: account.history)
        return library.visibleFavorites(cloud: account.favorites, progress: history)
    }

    /// Toggles the single unified favorite: signed-in writes go to cloud; removing clears both cloud and local.
    func toggleFavorite(_ drama: Drama) {
        let account = AccountService.shared
        if account.pendingFavorites.contains(drama.id) {
            Task { await account.refresh() }
            return
        }
        if isFavorite(drama) {
            removeFavorite(drama)
        } else if account.authenticated {
            Task { await account.setFavorite(drama, add: true) }
        } else {
            library.toggleFavorite(drama)
        }
    }

    func removeFavorite(_ drama: Drama) {
        let account = AccountService.shared
        let onDevice = library.isFavorite(drama)
        let inAccount = account.historyOwner != nil && (account.isFavorite(drama) || account.pendingFavorites.contains(drama.id))
        if onDevice { library.removeFavorite(id: drama.id) }
        if inAccount {
            if account.authenticated {
                Task { await account.setFavorite(drama, add: false) }
            } else if !onDevice {
                openError = "当前未连接红果账号，请重新验证后再取消该收藏。"
            }
        }
    }

    func play(_ detail: DramaDetail, index: Int? = nil, resume: LibraryEntry? = nil, recordsLocalHistory: Bool? = nil,
              feedPreview: FeedPreview? = nil,
              useFavoriteProgress: Bool = true, offlineOnly: Bool = false,
              onClose: (@MainActor (LibraryEntry) -> Void)? = nil) {
        guard !detail.episodes.isEmpty else { openError = "这部剧暂时没有可播放剧集。"; return }
        if !offlineOnly { updateFollowingDetail(detail) }
        let entry = resume ?? (useFavoriteProgress ? progress(for: detail.drama.id) : nil)
        let selected = index ?? entry?.resumeIndex(in: detail.episodes) ?? 0
        let bounded = min(max(selected, 0), detail.episodes.count - 1)
        let savedPosition = entry.map { !$0.completed && ($0.episodeID == detail.episodes[bounded].id || $0.episodeIndex == detail.episodes[bounded].index) ? $0.position : 0 } ?? 0
        recommendationPreloads.clear(keeping: detail.drama.id)
        let handoff = feedPreview?.makeHandoff(for: detail, episodeID: detail.episodes[bounded].id, quality: playbackQuality)
        playback = PlaybackRequest(detail: detail, index: bounded, position: savedPosition,
                                   recordsLocalHistory: recordsLocalHistory ?? (resume == nil), onClose: onClose,
                                   feedHandoff: handoff, offlineOnly: offlineOnly)
    }

    func play(_ drama: Drama, resume: LibraryEntry? = nil) {
        loadPlaybackDetail(drama) { [weak self] detail in
            self?.play(detail, resume: resume, recordsLocalHistory: true)
        }
    }

    func loadPlaybackDetail(_ drama: Drama, onLoad: @escaping @MainActor (DramaDetail) -> Void) {
        openTask?.cancel()
        let owner = AccountService.shared.historyOwner
        if followingEntry(for: drama.id) == nil,
           let detail = recommendationPreloads.cachedDetail(for: drama.id, owner: owner) {
            openingDramaID = nil
            onLoad(detail)
            return
        }
        openingDramaID = drama.id
        openTask = Task { [weak self] in
            do {
                guard let self else { return }
                let detail = try await self.libraryDetail(drama)
                try Task.checkCancellation()
                self.openingDramaID = nil
                if AccountService.shared.historyOwner == owner { onLoad(detail) }
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled else { return }
                self?.openingDramaID = nil
                self?.openError = friendlyError(error)
            }
        }
    }
}

extension AppModel {
    var visibleHistory: [LibraryEntry] {
        let account = AccountService.shared
        return library.visibleHistory(owner: account.historyOwner, cloud: account.history)
    }

    var following: [FollowingEntry] {
        follows.owner == AccountService.shared.historyOwner ? follows.entries : []
    }

    func followingEntry(for id: String) -> FollowingEntry? {
        following.first { $0.id == id }
    }

    func libraryDetail(_ drama: Drama) async throws -> DramaDetail {
        let latest = followingEntry(for: drama.id)?.drama.episodeCount ?? 0
        return try await DramaAPI.shared.detail(drama: drama, minimumEpisodeIndex: latest)
    }

    private func syncFollowingHistory() {
        let owner = AccountService.shared.historyOwner
        if follows.owner != owner {
            refreshID = nil
            checkedFollowing = nil
            followingRefreshing = false
            followingRefreshError = nil
            follows.selectOwner(owner)
        }
        if following.contains(where: { $0.newEpisodeCount > 0 }) {
            follows.merge([:], history: visibleHistory)
        }
    }

    func setLocalFollowing(_ detail: DramaDetail, enabled: Bool) {
        guard follows.owner == AccountService.shared.historyOwner,
              (followingEntry(for: detail.drama.id) != nil) != enabled else { return }
        follows.toggle(detail)
        if follows.entries.isEmpty { followingRefreshError = nil }
    }

    func syncFollowing(_ detail: DramaDetail, target: Bool?, owner: UUID) async {
        let account = AccountService.shared
        guard let confirmed = await account.syncFollowing(detail, target: target, expectedOwner: owner),
              account.authenticated, account.playbackToken == owner else { return }
        setLocalFollowing(detail, enabled: confirmed)
    }

    func updateFollowingDetail(_ detail: DramaDetail) {
        guard followingEntry(for: detail.drama.id) != nil else { return }
        follows.merge([detail.drama.id: detail], history: visibleHistory)
    }

    func playFromLibrary(_ drama: Drama) {
        loadPlaybackDetail(drama) { [weak self] in self?.playFromLibrary($0) }
    }

    func playFromLibrary(_ detail: DramaDetail, index: Int? = nil) {
        let resume = visibleHistory.first { $0.id == detail.drama.id }
        play(detail, index: index, resume: resume, recordsLocalHistory: true, useFavoriteProgress: false)
    }

    func refreshFollowing(force: Bool = false) async {
        syncFollowingHistory()
        if force && follows.storageError != nil { follows.reload() }
        guard !followingRefreshing, force || Date().timeIntervalSince(checkedFollowing ?? .distantPast) >= 600 else { return }
        let dramas = following.filter { force || $0.serializing != false }.map(\.drama)
        guard !dramas.isEmpty else { followingRefreshError = nil; return }
        let id = UUID(), owner = follows.owner
        refreshID = id
        followingRefreshing = true
        followingRefreshError = nil
        defer { if refreshID == id { followingRefreshing = false; refreshID = nil } }
        var missing = Set(dramas.map(\.id))
        let size = DramaAPI.detailBatchSize
        for start in stride(from: 0, to: dramas.count, by: size) {
            do {
                let batch = Array(dramas[start..<min(start + size, dramas.count)])
                let details = try await DramaAPI.shared.refreshedDetails(batch)
                guard !Task.isCancelled, refreshID == id, owner == AccountService.shared.historyOwner else { return }
                // Merge into today's list, preserving removals made during the request.
                follows.merge(details, history: visibleHistory)
                missing.subtract(details.keys)
            } catch is CancellationError { return }
            catch { break }
        }
        guard !Task.isCancelled, refreshID == id, owner == AccountService.shared.historyOwner else { return }
        checkedFollowing = Date()
        if following.contains(where: { missing.contains($0.id) }) {
            followingRefreshError = "部分剧集未能刷新，已保留上次记录。"
        }
    }
}

func friendlyError(_ error: Error) -> String {
    if let error = error as? URLError {
        if error.code == .notConnectedToInternet { return "网络未连接，请检查网络后重试。" }
        if error.code == .timedOut { return "请求超时，请稍后重试。" }
    }
    let value = error.localizedDescription
    return value.isEmpty ? "暂时无法加载，请稍后重试。" : value
}

func timeLabel(_ seconds: Double) -> String {
    guard seconds.isFinite else { return "00:00" }
    let value = max(0, Int(seconds))
    return String(format: "%02d:%02d", value / 60, value % 60)
}

extension LibraryEntry {
    var progressLabel: String? {
        guard !episodeID.isEmpty, episodeIndex > 0 else { return nil }
        if seriesCompleted { return "全剧已看完" }
        if completed { return "第 \(episodeIndex) 集已看完 · 接着看下一集" }
        return "第 \(episodeIndex) 集 · \(timeLabel(position))"
    }
}
