// SPDX-License-Identifier: GPL-3.0-only
import Combine
import Foundation

/// The TV application supplies the same host interface used by PlayerSession on iPhone.
typealias AppModel = Store

struct PlaybackRequest {
    let detail: DramaDetail
    let index: Int
    let position: Double
    let recordsLocalHistory: Bool
    let offlineOnly: Bool
    let needsCatalogueRefresh: Bool
    var onClose: (@MainActor (LibraryEntry) -> Void)?
    var feedHandoff: FeedPlaybackHandoff?

    init(_ route: PlayRoute) {
        detail = route.show.detail
        index = route.index
        position = route.position
        recordsLocalHistory = TestReel.smokeID == nil
        offlineOnly = route.show.isDemo
        needsCatalogueRefresh = route.show.needsCatalogueRefresh
    }
}

@MainActor
final class Store: ObservableObject {
    static let reelsOnly = ProcessInfo.processInfo.arguments.contains("-Demo")
    let library: LibraryStore
    let account = AccountService.shared
    let recommendationPreloads = RecommendationPreloads()
    let backgroundPlayback = false
    private var subscriptions = Set<AnyCancellable>()
    private let defaults = UserDefaults.standard

    @Published private(set) var index: [Drama] = []
    @Published var autoNext: Bool { didSet { defaults.set(autoNext, forKey: "autoplay") } }
    @Published var preloadNext: Bool { didSet { defaults.set(preloadNext, forKey: "tv.preload") } }
    @Published var preloadDepth: Int { didSet { defaults.set(preloadDepth, forKey: "tv.preloadDepth") } }
    @Published var enhancement: EnhancementPreferences { didSet { enhancement.save(defaults, prefix: "tv.") } }
    @Published var speed: Float { didSet { defaults.set(speed, forKey: "speed") } }
    @Published var playbackQuality: String { didSet { defaults.set(playbackQuality, forKey: "tv.quality") } }
    @Published var crop: Bool { didSet { defaults.set(crop, forKey: "crop") } }

    init() {
        let smoke = TestReel.smokeID != nil
        library = Self.reelsOnly
            ? LibraryStore(directory: URL.cachesDirectory.appendingPathComponent(smoke ? "TVSmoke" : "TVDemo"))
            : LibraryStore.shared
        let preferences = UserDefaults.standard
        autoNext = smoke || (preferences.object(forKey: "autoplay") as? Bool ?? true)
        preloadNext = !smoke && (preferences.object(forKey: "tv.preload") as? Bool ?? true)
        speed = smoke ? 1 : PlaybackSpeed.normalize(preferences.float(forKey: "speed"))
        preloadDepth = EpisodePreloadDepth.clamp(preferences.object(forKey: "tv.preloadDepth") as? Int ?? 4)
        enhancement = EnhancementPreferences(preferences, prefix: "tv.", disabled: smoke)
        playbackQuality = PlaybackQuality.normalize(preferences.string(forKey: "tv.quality"))
        crop = !smoke && preferences.bool(forKey: "crop")
        library.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        account.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
    }

    var owner: String? { Self.reelsOnly ? nil : account.historyOwner }
    var history: [LibraryEntry] {
        library.visibleHistory(owner: owner, cloud: owner == nil ? [] : account.history)
    }
    var favorites: [Drama] {
        library.visibleFavorites(cloud: owner == nil ? [] : account.favorites, progress: history).map(\.drama)
    }
    var warning: String? { library.historyStore(for: owner).storageError ?? library.storageError }

    func add(_ cards: [Drama]) { index = Array(Browse.unique(cards + index).prefix(600)) }
    func progress(for id: String) -> LibraryEntry? { history.first { $0.id == id } }

    func libraryDetail(_ drama: Drama) async throws -> DramaDetail {
        try await TVShowLoader.load(drama).detail
    }
    func updateFollowingDetail(_ detail: DramaDetail) {
        if let offset = index.firstIndex(where: { $0.id == detail.drama.id }) { index[offset] = detail.drama }
    }

    func forget(_ id: String) {
        if let row = progress(for: id) { library.removeFromVisibleHistory(row, owner: owner) }
    }
    func clearHistory() { library.clearVisibleHistory(history, owner: owner) }
}

func friendlyError(_ error: Error) -> String {
    if let url = error as? URLError {
        switch url.code {
        case .notConnectedToInternet: return "网络未连接，请检查 Apple TV 的网络设置。"
        case .timedOut: return "请求超时，请稍后重试。"
        default: return "网络请求失败，请检查连接后重试。"
        }
    }
    if error is TVNetworkIssue || error is HGError || error is DramaAPI.PlaybackRefusal || error is PublicEpisodeSource.Failure || error is MediaError {
        return error.localizedDescription
    }
    return "暂时无法加载，请稍后重试。"
}
