// SPDX-License-Identifier: GPL-3.0-only
// Protocol behavior adapted from hongguo-android 72d5531 / tsukiyo-zero/hongguoTV.
import Foundation
import Combine
import CryptoKit
import Network

private struct AccountSnapshot: Codable {
    var credentials: AccountCredentials
    var profileID: String
    var nickname: String
    var avatarURL: String?
    var favorites: [Drama]
    var history: [LibraryEntry]
    var reservations: [CloudReservation]
    var pendingProgress: [CloudProgressUpload]?
    var likes: [Drama]?
    var favoriteFolders: [FavoriteFolder]?
}

private struct CloudProgressUpload: Codable {
    let drama: Drama
    let episode: Episode
    let positionMS: Int64
    let durationMS: Int64
    let observedAtMS: Int64
    let revision: UUID?
}

private final class AccountTransport: NSObject, URLSessionTaskDelegate {
    static let shared = AccountTransport()
    lazy var session: URLSession = {
        makeSession()
    }()
    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }
    func cancelAndReset() {
        let previous = session
        session = makeSession()
        previous.invalidateAndCancel()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // Credentials and one-shot writes never follow redirects.
    }
}

private enum AccountVault {
    static let keyService = "com.ooiua.hongguo.ios.account-key"
    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hongguo/account-v1.enc")
    }
    static func save(_ snapshot: AccountSnapshot) throws {
        let plaintext = try JSONEncoder().encode(snapshot)
        let key = try AccountStorageKey.key(service: keyService, create: true)
        guard let data = try AES.GCM.seal(plaintext, using: key).combined else { throw HGError.message("账号加密失败") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        var file = url; var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
        #if os(iOS)
        try? FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }
    static func load() throws -> AccountSnapshot? {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        guard data.count <= 8 * 1024 * 1024 else { throw HGError.message("账号缓存文件过大") }
        let key = try AccountStorageKey.key(service: keyService, create: false)
        let clear = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key)
        return try JSONDecoder().decode(AccountSnapshot.self, from: clear)
    }
    static func clear() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try AccountStorageKey.clear(service: keyService)
    }
}

@MainActor
final class AccountService: ObservableObject {
    static let shared = AccountService()
    private static let smsDeviceStore = AccountDeviceStore(
        file: AccountVault.url.deletingLastPathComponent().appendingPathComponent("AccountDevice/identity-v1.enc"),
        key: { try AccountStorageKey.key(service: "com.ooiua.hongguo.ios.account-device-key", create: $0) }
    )
    static let website = URL(string: "https://hongguoduanju.com")!
    static let desktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36"
    private static let reservationPageSize = 20
    private static let reservationDisplayPages = 5
    private static let reservationVerificationPages = 50
    @Published private(set) var state = "未登录"
    @Published private(set) var nickname = ""
    @Published private(set) var avatarURL = ""
    @Published private(set) var authenticated = false
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var favorites: [Drama] = []
    @Published private var folderCache = FavoriteFolderCache()
    var favoriteFolders: [FavoriteFolder] { authenticated ? folderCache.folders : [] }
    var foldersUnavailable: Bool { authenticated && folderCache.unavailable }
    @Published private(set) var history: [LibraryEntry] = []
    @Published private(set) var reservations: [CloudReservation] = []
    @Published private(set) var likes: [Drama] = []
    @Published private(set) var stats: AccountStats?
    @Published private(set) var listErrors: [String] = []
    @Published private(set) var pendingFavorites = Set<String>()
    @Published private(set) var favoriteBusyIDs = Set<String>()
    @Published private(set) var pendingProgressCount = 0
    @Published private(set) var lastSyncAt: Date?
    private let progressPreference = ProgressUploadPreference(defaults: .standard)
    private let networkMonitor = NWPathMonitor()
    private var appActive = false
    private var networkAvailable: Bool?
    private var networkRevision = 0
    @Published private(set) var localReadFailed = false
    @Published private(set) var waitingForNetwork = false
    @Published var progressUploadsEnabled = false {
        didSet {
            guard authenticated, !profileID.isEmpty else { return }
            progressPreference.set(progressUploadsEnabled, for: profileID)
            if !progressUploadsEnabled { cancelUploads(); pendingProgress = [:]; try? persist() }
        }
    }
    private var credentials: AccountCredentials?
    private(set) var profileID = ""
    private var generation = UUID()
    private var favoriteRevision = UUID()
    private var favoriteOptimistic = [String: (drama: Drama, add: Bool)]()
    private var pendingProgress = [String:CloudProgressUpload]() {
        didSet { pendingProgressCount = pendingProgress.count }
    }
    private var uploadTask: Task<Void,Never>?
    private var uploadEpoch = UUID()
    private var uploadWaiting = false
    private var forceUploadPending = false
    private var lastUpload = Date.distantPast
    private var initialVerifyDone = false
    private var initialVerifyWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var session: URLSession { AccountTransport.shared.session }

    private init() {
        readSavedAccount()
        networkMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(available) }
        }
        networkMonitor.start(queue: DispatchQueue(label: "hongguo.account.reconnect"))
    }

    private func readSavedAccount() {
        do {
            let snapshot = try AccountVault.load()
            localReadFailed = false
            message = nil
            progressUploadsEnabled = progressPreference.restore(savedOwner: snapshot?.profileID)
            guard let snapshot else { state = "未登录"; return }
            credentials = snapshot.credentials; profileID = snapshot.profileID; nickname = snapshot.nickname
            avatarURL = snapshot.avatarURL.flatMap(AccountRules.safeImageURL) ?? ""
            favorites = snapshot.favorites; history = snapshot.history; reservations = snapshot.reservations; likes = snapshot.likes ?? []
            folderCache.update(snapshot.favoriteFolders ?? [], on: Set(favorites.map(\.id)))
            if progressUploadsEnabled { for entry in snapshot.pendingProgress ?? [] { pendingProgress[entry.drama.id] = entry } }
            pendingProgressCount = pendingProgress.count
            state = "登录态待验证"
        } catch {
            localReadFailed = true
            state = "暂时无法读取本机账号"
            message = "本机登录资料已保留。请解锁设备后重新读取。"
        }
    }

    func retrySavedAccount() async {
        guard localReadFailed, !busy else { return }
        readSavedAccount()
        if hasCredentials { await verify() }
    }

    func restoreAtLaunch() async {
        if localReadFailed {
            for delay in [250, 750] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, localReadFailed else { return }
                await retrySavedAccount()
                if !localReadFailed { return }
            }
        } else if hasCredentials { await verify() }
    }

    func clearUnreadableAccount() {
        guard localReadFailed, !busy else { return }
        do {
            try AccountVault.clear()
            localReadFailed = false
            _ = progressPreference.restore(savedOwner: nil)
            state = "未登录"
            message = nil
        } catch { message = "登录资料清理失败，请稍后重试。" }
    }

    func setAppActive(_ active: Bool) {
        guard active != appActive else { return }
        appActive = active
        if active { retryOnlineIfNeeded() }
    }

    private func networkChanged(_ available: Bool) {
        guard available != networkAvailable else { return }
        let previous = networkAvailable
        networkAvailable = available
        guard available, previous == false else { return }
        networkRevision += 1
        retryOnlineIfNeeded()
    }

    private func retryOnlineIfNeeded() {
        guard appActive, networkAvailable != false, waitingForNetwork, !busy else { return }
        let ticket = generation
        Task {
            guard self.appActive, self.networkAvailable != false, self.waitingForNetwork,
                  ticket == self.generation, self.hasCredentials, !self.authenticated else { return }
            await self.verify()
        }
    }
    var hasCredentials: Bool { credentials != nil }
    var playbackToken: UUID { generation }
    var historyOwner: String? { authenticated && !profileID.isEmpty ? profileID : nil }
    var statusPill: String {
        if localReadFailed { return "待重读" }
        if waitingForNetwork { return "等待联网" }
        if authenticated { return progressUploadsEnabled ? "同步已开" : "已登录" }
        if busy { return "确认中" }
        if hasCredentials { return state.contains("官网已登录") ? "待连接" : "待验证" }
        return "未登录"
    }
    func clearMessage() { message = nil }
    func flushPendingUploads() { scheduleUploads(force: true) }

    /// Automatically refreshes when cached cloud favorites contain placeholder titles or missing posters.
    func backfillPlaceholderFavoritesIfNeeded() async {
        guard authenticated, !busy, favorites.contains(where: AccountRules.needsMetadata) else { return }
        await refresh()
    }

    func importCookie(_ cookie: String, source: String = "WEBSITE", deviceID: String = "", installID: String = "") async {
        await importCredentials(AccountCredentials(cookie: cookie, source: source, deviceID: deviceID, installID: installID))
    }

    static func smsDevice() async throws -> AccountDeviceIdentity {
        let session = AccountTransport.shared.session
        return try await smsDeviceStore.identity {
            let identity = try await PlaybackRegistration.registerAccount(session: session)
            return AccountDeviceIdentity(deviceID: identity.deviceID, installID: identity.installID,
                                         profile: identity.profile, appDeviceCookie: identity.appDeviceCookie)
        }
    }

    func importCredentials(_ candidate: AccountCredentials) async {
        guard !busy, !localReadFailed else { return }
        let cookie = candidate.cookie
        guard cookie.count <= 131072, !cookie.isEmpty,
              !cookie.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            message = "登录态格式无效"; return
        }
        guard candidate.source == "WEBSITE" || (candidate.source == "APP" &&
                ProtocolJSON.identifier(candidate.deviceID) != nil && ProtocolJSON.identifier(candidate.installID) != nil) else {
            message = "App 登录态需提供有效且对应的设备和安装标识。"; return
        }
        do { try AccountVault.clear() } catch { message = "旧账号安全存储无法清理，请稍后重试。"; return }
        AccountTransport.shared.cancelAndReset()
        cancelUploads(); pendingProgress = [:]
        generation = UUID(); authenticated = false
        folderCache = FavoriteFolderCache()
        profileID = ""; nickname = ""; avatarURL = ""; favorites = []; history = []; reservations = []; likes = []; stats = nil; pendingFavorites = []; favoriteBusyIDs = []; favoriteOptimistic = [:]; lastSyncAt = nil
        progressUploadsEnabled = false
        credentials = candidate
        await verify()
    }

    func verify() async {
        guard var candidate = credentials, !busy else { return }
        cancelUploads(); authenticated = false
        let ticket = generation
        let initialRevision = networkRevision
        waitingForNetwork = false
        busy = true; message = nil; state = "正在验证账号"
        var websiteVerified = false
        var website: (avatar: String?, name: String?) = (nil, nil)
        defer {
            if ticket == generation {
                busy = false
                if initialRevision != networkRevision { retryOnlineIfNeeded() }
            }
            finishInitialVerificationWaiters()
        }
        do {
            if candidate.source == "WEBSITE" {
                website = try await validateWebsite(candidate)
                guard ticket == generation else { return }
                websiteVerified = true
                // Shown on 我的 even if the cloud account cannot connect yet; the app profile overrides below.
                if nickname.isEmpty, let name = website.name { nickname = name }
                if avatarURL.isEmpty, let avatar = website.avatar { avatarURL = avatar }
                state = "官网已登录，正在连接云账号"
            }
            if ProtocolJSON.identifier(candidate.deviceID) == nil || ProtocolJSON.identifier(candidate.installID) == nil {
                let identity = try await PlaybackRegistration.register(session: session)
                guard ticket == generation else { return }
                candidate.deviceID = identity.deviceID; candidate.installID = identity.installID
                candidate.device = identity.device; candidate.appDeviceCookie = identity.appDeviceCookie
                credentials = candidate
            }
            let (json, response) = try await appJSON(candidate, path: "/reading/user/info/v1/")
            let data = ProtocolJSON.dictionary(json["data"])
            guard let rawID = AccountRules.businessID(data["biz_user_id"]) else {
                // A valid session on a number that never opened the official App has no business account (hongguoTV 0.1.18).
                throw HGError.message(candidate.source == "APP" && ProtocolJSON.text(data["biz_user_id"]).isEmpty ? "该账号还没有红果账号资料，请先用官方红果 App 登录一次后再试" : "账号资料未返回有效的业务身份，请重新验证。")
            }
            let gateway = response.value(forHTTPHeaderField: "X-Tt-Agw-Login")
            guard rawID != candidate.deviceID, rawID != candidate.installID,
                  ProtocolJSON.identifier(rawID) != nil || gateway == "1" else {
                throw HGError.message("官网会话已确认，但手机云账号未接通。可稍后重新验证。")
            }
            guard ticket == generation else { return }
            if !profileID.isEmpty && profileID != rawID {
                expire(); message = "账号身份发生变化，请重新登录后再同步数据。"; return
            }
            profileID = rawID; nickname = ProtocolJSON.text(data["user_name"])
            if nickname.isEmpty { nickname = website.name ?? "红果用户" }
            avatarURL = AccountRules.avatarURL(data) ?? website.avatar ?? ""
            credentials = candidate
            try persist()
            progressUploadsEnabled = progressPreference.enabled(for: rawID)
            authenticated = true; state = "云账号已连接"
            // The recommendation owner is known before the slower library refresh completes.
            finishInitialVerificationWaiters()
            scheduleUploads(force: false)
            busy = false
            await refresh()
        } catch {
            guard ticket == generation else { return }
            authenticated = false
            state = websiteVerified ? "官网已登录，手机云账号未接通" : "登录态待验证"
            message = safeMessage(error)
            if let failure = error as? AccountFailure, failure.expired {
                expire()
            } else {
                if AccountRecovery.canRetryAfterReconnect(error) {
                    waitingForNetwork = true
                    state = "等待联网验证"
                    message = "登录资料已保留。恢复网络后将自动验证，也可手动重试。"
                }
                if websiteVerified { try? persist() }
            }
        }
    }

    func logout() {
        cancelUploads(); pendingProgress = [:]
        AccountTransport.shared.cancelAndReset()
        generation = UUID(); credentials = nil; profileID = ""; nickname = ""; avatarURL = ""
        authenticated = false; busy = false; state = "未登录"
        folderCache = FavoriteFolderCache()
        waitingForNetwork = false; progressUploadsEnabled = false
        finishInitialVerificationWaiters()
        favorites = []; history = []; reservations = []; likes = []; stats = nil; listErrors = []; pendingFavorites = []; favoriteBusyIDs = []; favoriteOptimistic = [:]; lastSyncAt = nil
        do { try AccountVault.clear(); message = nil } catch { message = "账号已退出，但本机加密缓存清理失败，请重试退出。" }
    }

    func refresh(reloadFavoriteCounts: Bool = false) async {
        guard authenticated, let candidate = credentials, !busy else { return }
        busy = true; let ticket = generation; listErrors = []; message = nil
        defer { if ticket == generation { busy = false } }
        var folderRevision: UUID?
        do {
            let revision = favoriteRevision
            let checking = pendingFavorites.subtracting(favoriteBusyIDs)
            let result = try await fetchFavorites(candidate, reloadCounts: reloadFavoriteCounts)
            guard ticket == generation else { return }
            // A background refresh can finish after a newer write or its readback.
            if revision == favoriteRevision {
                favorites = mergingOptimisticFavorites(result)
                pendingFavorites.subtract(checking)
                if favoriteBusyIDs.isEmpty {
                    folderCache.retain(on: Set(favorites.map(\.id)))
                    folderRevision = revision
                }
            }
        } catch {
            guard ticket == generation else { return }
            if handleExpired(error) { return }
            listErrors.append("收藏：" + safeMessage(error))
        }
        do {
            let result = try await fetchHistory(candidate)
            guard ticket == generation else { return }
            history = result
        } catch {
            guard ticket == generation else { return }
            if handleExpired(error) { return }
            listErrors.append("账户历史：" + safeMessage(error))
        }
        do {
            let fetched = try await allReservations(candidate)
            guard ticket == generation else { return }
            reservations = fetched
        } catch {
            guard ticket == generation else { return }
            if handleExpired(error) { return }
            listErrors.append("账户预约：" + safeMessage(error))
        }
        do {
            let result = try await fetchLikes(candidate)
            guard ticket == generation else { return }
            likes = result
        } catch {
            guard ticket == generation else { return }
            if handleExpired(error) { return }
            listErrors.append("账户点赞：" + safeMessage(error))
        }
        // Optional counters: a failure simply leaves them out.
        if let (raw,_) = try? await appJSON(candidate, path: "/reading/user/basic_info/get/v1/"), ticket == generation { stats = AccountRules.stats(raw) }
        // Publish the regular lists first. An unavailable folder endpoint must not invalidate them.
        if let folderRevision {
            await refreshFavoriteFolders(candidate, ticket: ticket, revision: folderRevision)
        }
        if ticket == generation {
            if listErrors.isEmpty { lastSyncAt = Date() }
            try? persist(); scheduleUploads(force: false)
        }
    }

    private func refreshFavoriteFolders(_ candidate: AccountCredentials, ticket: UUID, revision: UUID) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && authenticated && generation == ticket
                && favoriteRevision == revision && favoriteBusyIDs.isEmpty
        }
        guard isCurrent() else { return }
        let shelf = Set(favorites.map(\.id))
        let directory: [FavoriteFolder]?
        do {
            directory = try await FavoriteFolderReader.read(ownerID: profileID, visibleIDs: shelf) { path, body in
                guard isCurrent() else { throw CancellationError() }
                do {
                    return try await appJSON(candidate, path: path, body: body, gzip: true).0
                } catch let failure as AccountFailure where failure.expired {
                    // Stop issuing optional detail requests. Regular account reads own session expiry.
                    throw URLError(.userAuthenticationRequired)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            directory = nil
        }
        guard isCurrent() else { return }
        folderCache.update(directory, on: shelf)
    }

    /// Whose 猜你喜欢 a new round shows: the verified app account's session, or nil for the anonymous feed.
    var guessOwner: UUID? { authenticated && credentials != nil ? generation : nil }
    var guessHistoryKey: String { authenticated && !profileID.isEmpty ? "account:" + profileID : "anonymous" }
    var awaitingInitialVerification: Bool { hasCredentials && !authenticated && !initialVerifyDone }

    /// Returns false on timeout or cancellation. Waiting without a deadline still respects cancellation.
    @discardableResult
    func waitForInitialVerificationIfNeeded(timeout: TimeInterval? = 2.5) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard awaitingInitialVerification else { return true }
        // A cancelled task group would keep waiting for a suspended checked continuation.
        // Each AsyncStream ends independently on cancellation, timeout or verification.
        let id = UUID()
        let (stream, waiter) = AsyncStream<Void>.makeStream()
        initialVerifyWaiters[id] = waiter
        let timer = timeout.map { seconds in
            Task {
                try? await Task.sleep(for: .seconds(max(0, seconds)))
                waiter.finish()
            }
        }
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        timer?.cancel()
        initialVerifyWaiters[id] = nil
        return !Task.isCancelled && !awaitingInitialVerification
    }

    private func finishInitialVerificationWaiters() {
        initialVerifyDone = true
        for waiter in initialVerifyWaiters.values { waiter.finish() }
        initialVerifyWaiters.removeAll()
    }

    /// One 猜你喜欢 batch, or the continuation-first form when `direct` is set. A non-nil owner carries that account's
    /// login cookie only while the same login session is still active, so an old round's pagination never mixes into a
    /// new account.
    func guessBatch(owner: UUID?, cursor: GuessCursor, direct: Bool = false) async throws -> GuessBatch {
        var account: GuessAccount?
        if let owner {
            guard owner == generation, authenticated, let candidate = credentials else { throw HGError.message("账号已变化，请刷新猜你喜欢") }
            account = GuessAccount(cookie: candidate.cookie, device: candidate.device)
        }
        let session = self.session
        return try await GuessFeed.batch(account: account, cursor: cursor,
                                         identity: { try await GuessIdentity.shared.identity(session: session) },
                                         forget: { await GuessIdentity.shared.forget($0) },
                                         directFlow: direct ? GuessFeed.directFlow : nil) { request in
            let (bytes, response) = try await session.data(for: request)
            try Task.checkCancellation()
            if let owner, owner != generation { throw CancellationError() }
            guard let http = response as? HTTPURLResponse else {
                throw GuessHTTPStatusError(statusCode: 0)
            }
            guard http.statusCode == 200 else {
                throw GuessHTTPStatusError(statusCode: http.statusCode)
            }
            guard !bytes.isEmpty else { throw GuessEmptyResponse() }
            return try ProtocolJSON.object(bytes)
        }
    }

    /// 尽力异步上报已展示的推荐卡片曝光过滤信号；账号已变化或失败时静默忽略。
    func reportRecommendationImpressions(owner: UUID?, impressions: [GuessImpression]) async {
        guard !impressions.isEmpty else { return }
        var account: GuessAccount?
        if let owner {
            guard owner == generation, authenticated, let candidate = credentials else { return }
            account = GuessAccount(cookie: candidate.cookie, device: candidate.device)
        }
        let session = self.session
        await GuessFeed.reportImpressions(
            account: account,
            impressions: impressions,
            identity: { try await GuessIdentity.shared.identity(session: session) }
        ) { request in
            let (bytes, response) = try await session.data(for: request)
            try Task.checkCancellation()
            if let owner, owner != self.generation { throw CancellationError() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, !bytes.isEmpty else {
                throw HGError.message("推荐曝光上报未确认")
            }
            return try ProtocolJSON.object(bytes)
        }
    }

    func isFavorite(_ drama: Drama) -> Bool { favorites.contains { $0.id == drama.id } }
    func resumePendingUploads() { scheduleUploads(force: false) }
    /// Called only for the current player after a displayed frame; never scans local history.
    func observePlayback(drama: Drama, episode: Episode, position: Double, duration: Double, token: UUID, force: Bool) {
        guard progressUploadsEnabled, authenticated, token == generation, position.isFinite, duration.isFinite,
              position >= 0, duration > 0, position < 1e10, duration < 1e10,
              ProtocolJSON.identifier(drama.id) != nil, ProtocolJSON.identifier(episode.id) != nil else { return }
        pendingProgress[drama.id] = CloudProgressUpload(drama: drama, episode: episode,
            positionMS: Int64(min(position, duration) * 1000), durationMS: Int64(duration * 1000),
            observedAtMS: Int64(Date().timeIntervalSince1970 * 1000), revision: UUID())
        if pendingProgress.count > 200, let oldest = pendingProgress.values.min(by: { $0.observedAtMS < $1.observedAtMS }) {
            pendingProgress.removeValue(forKey: oldest.drama.id)
        }
        try? persist()
        scheduleUploads(force: force)
    }
    private func scheduleUploads(force: Bool) {
        guard progressUploadsEnabled, authenticated, !pendingProgress.isEmpty else { return }
        if force {
            forceUploadPending = true
            if uploadWaiting { cancelUploads(keepForce: true) }
        }
        // Keep one write in flight; a later acknowledgement may not discard newer observed progress.
        guard uploadTask == nil else { return }
        let ticket = generation
        let epoch = UUID(); uploadEpoch = epoch
        let sendNow = forceUploadPending || force
        forceUploadPending = false
        uploadWaiting = !sendNow
        uploadTask = Task { [weak self] in
            guard let self else { return }
            var failed = false
            defer {
                if ticket == self.generation && epoch == self.uploadEpoch {
                    self.uploadTask = nil; self.uploadWaiting = false
                    if !failed && !self.pendingProgress.isEmpty { self.scheduleUploads(force: self.forceUploadPending) }
                }
            }
            if !sendNow {
                let delay = max(0, 15 - Date().timeIntervalSince(self.lastUpload))
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            }
            guard !Task.isCancelled, ticket == self.generation, epoch == self.uploadEpoch, self.authenticated else { return }
            self.uploadWaiting = false
            guard let candidate = self.credentials else { return }
            let entries = self.pendingProgress.values.sorted { $0.observedAtMS < $1.observedAtMS }
            for entry in entries {
                guard !Task.isCancelled, ticket == self.generation, epoch == self.uploadEpoch, self.authenticated, self.progressUploadsEnabled else { return }
                do {
                    let record: [String:Any] = ["book_id":entry.drama.id,"item_id":entry.episode.id,
                        "vid_index":entry.episode.index,"current_play_time":entry.positionMS,"current_total_time":entry.durationMS,
                        "episode_count":entry.drama.episodeCount,"read_timestamp_ms":entry.observedAtMS,"book_type":2,
                        "progress_rate":String(Double(entry.positionMS) / Double(max(1,entry.durationMS))),
                        "player_cumulative_total_duration":entry.positionMS]
                    self.lastUpload = Date()
                    _ = try await self.appJSON(candidate, path:"/reading/bookapi/read_progress/upload/v1/", body:ProtocolJSON.data(["books":[record],"write_mode":1]))
                    guard ticket == self.generation, epoch == self.uploadEpoch, self.authenticated else { return }
                    if self.pendingProgress[entry.drama.id]?.revision == entry.revision { self.pendingProgress.removeValue(forKey: entry.drama.id) }
                    self.lastSyncAt = Date()
                    try self.persist()
                } catch {
                    failed = true
                    guard !Task.isCancelled, ticket == self.generation, epoch == self.uploadEpoch else { return }
                    if !self.handleExpired(error) { self.message = "进度已保留，待联网后继续同步。" }
                    return
                }
            }
        }
    }
    private func cancelUploads(keepForce: Bool = false) {
        uploadEpoch = UUID(); uploadTask?.cancel(); uploadTask = nil; uploadWaiting = false
        if !keepForce { forceUploadPending = false }
    }
    func isReserved(_ id: String) -> Bool { reservations.contains { $0.matches(id) } }

    /// Reserves an upcoming work. The write is followed by a separate read, because code 0 only acknowledges it; a failure is never retried.
    func reserve(_ work: RelatedWork, expectedOwner: UUID, source: AccountRules.ReservationSource) async {
        guard expectedOwner == generation, authenticated, let candidate = credentials,
              !busy, work.upcoming else { return }
        let ticket = generation; busy = true; message = nil
        defer { if ticket == generation { busy = false } }
        var submitted = false
        var acknowledged = false
        do {
            let write = try AccountRules.reservationWrite(id: work.id, source: source)
            let before = try await allReservations(candidate)
            guard ticket == generation else { return }
            reservations = before
            if isReserved(work.id) { message = "已在云端预约"; return }
            submitted = true
            _ = try await appJSON(candidate, write: write)
            guard ticket == generation else { return }
            acknowledged = true
            let after = try await allReservations(candidate)
            guard ticket == generation else { return }
            reservations = after; try? persist()
            message = isReserved(work.id) ? "已确认云端预约成功" : "云端未确认本次预约，请稍后刷新核对；不会自动重试"
        } catch {
            guard ticket == generation else { return }
            if !handleExpired(error) {
                if submitted, !acknowledged, let refusal = error as? AccountFailure { message = AccountRules.reserveRefusal(code: refusal.code) }
                else { message = submitted ? "预约结果不确定，请稍后刷新核对；不会自动重试" : safeMessage(error) }
            }
        }
    }

    /// Resolves the fresh list item and category before sending one delete.
    func cancelReservation(_ id: String, expectedOwner: UUID, source: AccountRules.ReservationSource) async {
        guard expectedOwner == generation, authenticated, let candidate = credentials, !busy else { return }
        let ticket = generation
        busy = true; message = nil
        defer { if ticket == generation { busy = false } }
        var submitted = false
        var acknowledged = false
        do {
            let before = try await allReservations(candidate)
            guard ticket == generation else { return }
            guard let target = CloudReservation.cancellationTarget(id, cached: reservations, fresh: before) else {
                message = "暂时无法核对这条预约，请刷新后重试。"
                return
            }
            reservations = before
            try? persist()
            let write = try AccountRules.reservationWrite(id: id, source: source, cancelling: target)
            submitted = true
            let (reply, _) = try await appJSON(candidate, write: write)
            guard ticket == generation else { return }
            acknowledged = true
            if try AccountRules.reservationDeleteRejected(reply) {
                message = "红果拒绝了本次取消预约，请稍后重试。"
                return
            }
            let after = try await allReservations(candidate, requireComplete: true)
            guard ticket == generation else { return }
            let displayLimit = Self.reservationPageSize * Self.reservationDisplayPages
            reservations = Array(after.filter(\.online).prefix(displayLimit)) +
                           Array(after.filter { !$0.online }.prefix(displayLimit))
            try? persist()
            let remains = after.contains { $0.matches(target.itemID) || $0.matches(target.displayID) || $0.matches(id) }
            message = remains ? "云端尚未确认取消预约，请稍后刷新核对。" : "已取消预约"
        } catch {
            guard ticket == generation, !handleExpired(error) else { return }
            if submitted, !acknowledged, let failure = error as? AccountFailure {
                message = "红果拒绝了本次取消预约（错误码 \(failure.code)）。"
            } else {
                message = submitted ? "取消预约的结果待确认，请稍后刷新核对。" : safeMessage(error)
            }
        }
    }

    func toggleFavorite(_ drama: Drama) async {
        await setFavorite(drama, add: !isFavorite(drama))
    }

    func setFavorite(_ drama: Drama, add: Bool) async {
        guard authenticated, let candidate = credentials else { return }
        guard !favoriteBusyIDs.contains(drama.id) else { return }
        guard !pendingFavorites.contains(drama.id) else { await refresh(); return }
        let ticket = generation
        let wasPresent = favorites.contains { $0.id == drama.id }
        favoriteRevision = UUID()
        favoriteBusyIDs.insert(drama.id)
        favoriteOptimistic[drama.id] = (drama, add)
        favorites = mergingOptimisticFavorites(favorites)
        message = nil
        var submitted = false
        var acknowledged = false
        defer {
            if ticket == generation {
                favoriteRevision = UUID()
                favoriteBusyIDs.remove(drama.id)
                favoriteOptimistic.removeValue(forKey: drama.id)
            }
        }
        do {
            let confirmed = try await AccountRules.updateFavorite(id: drama.id, add: add) {
                guard ticket == generation else { throw CancellationError() }
                let shelf = try await fetchFavoriteShelf(candidate, extraKnown: [drama])
                guard ticket == generation else { throw CancellationError() }
                // Check the complete list before the 200-entry display limit, including preflight
                // removals by another device. Re-adding a favorite does not restore its old groups.
                folderCache.retain(on: Set(shelf.ids), fullShelf: true)
                return shelf.entries
            } submit: { write in
                guard ticket == generation else { throw CancellationError() }
                submitted = true
                pendingFavorites.insert(drama.id)
                _ = try await appJSON(candidate, write: write)
                acknowledged = true
            }
            guard ticket == generation else { return }
            favoriteOptimistic.removeValue(forKey: drama.id)
            favorites = mergingOptimisticFavorites(confirmed)
            guard confirmed.contains(where: { $0.id == drama.id }) == add else {
                throw HGError.message("收藏请求已提交，云端尚未确认。请刷新核对，不要重复提交。")
            }
            pendingFavorites.remove(drama.id)
            message = add ? "已收藏" : "已取消收藏"
            do { try persist() } catch { message = "云端已确认，保存本机缓存失败，请刷新片单。" }
        } catch {
            guard ticket == generation else { return }
            favoriteOptimistic.removeValue(forKey: drama.id)
            if submitted, !acknowledged, let refusal = error as? AccountFailure, !refusal.expired {
                pendingFavorites.remove(drama.id)
                if wasPresent {
                    if !favorites.contains(where: { $0.id == drama.id }) { favorites.insert(drama, at: 0) }
                } else {
                    favorites.removeAll { $0.id == drama.id }
                }
                message = AccountRules.favoriteRefusal(code: refusal.code)
                return
            }
            if !pendingFavorites.contains(drama.id) {
                if wasPresent {
                    if !favorites.contains(where: { $0.id == drama.id }) { favorites.insert(drama, at: 0) }
                } else {
                    favorites.removeAll { $0.id == drama.id }
                }
            }
            if !handleExpired(error) {
                message = pendingFavorites.contains(drama.id)
                    ? "收藏结果尚未确认，请刷新核对，不要重复提交。" : safeMessage(error)
            }
        }
    }

    private func mergingOptimisticFavorites(_ base: [Drama]) -> [Drama] {
        var result = base
        for (id, op) in favoriteOptimistic {
            if op.add {
                if !result.contains(where: { $0.id == id }) { result.insert(op.drama, at: 0) }
            } else {
                result.removeAll { $0.id == id }
            }
        }
        return unique(result)
    }

    /// Returns the website profile's avatar and name, used when the app profile has none.
    private func validateWebsite(_ candidate: AccountCredentials) async throws -> (avatar: String?, name: String?) {
        let ticket = generation
        var components = URLComponents(url: Self.website.appendingPathComponent("passport/account/info/v2/"), resolvingAgainstBaseURL: false)!
        components.queryItems = ["aid":"513755","passport_jssdk_version":"3.4.10","passport_jssdk_type":"normal","account_sdk_source":"web","is_from_ttaccountsdk":"1","language":"zh"].sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: components.url!); request.httpShouldHandleCookies = false
        request.setValue(candidate.cookie, forHTTPHeaderField: "Cookie")
        request.setValue(Self.desktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.website.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue(Self.website.absoluteString + "/", forHTTPHeaderField: "Referer")
        let cookies = AccountCredentials.cookiePairs(candidate.cookie)
        request.setValue(cookies["passport_csrf_token"] ?? cookies["passport_csrf_token_default"], forHTTPHeaderField: "x-tt-passport-csrf-token")
        let (bytes, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard ticket == generation else { throw CancellationError() }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else { throw HGError.message("官网登录验证暂时不可用") }
        let reply = try ProtocolJSON.object(bytes), data = ProtocolJSON.dictionary(reply["data"])
        let code = ProtocolJSON.integer(data["error_code"])
        guard ProtocolJSON.text(reply["message"]) == "success" else { throw AccountFailure(expired: [13,1003].contains(code), code: code) }
        guard AccountRules.websiteAuthenticated(reply) else { throw HGError.message("官网尚未确认登录，请先在官方页面完成验证") }
        return (AccountRules.avatarURL(data), AccountRules.displayName(data))
    }

    private func appJSON(_ candidate: AccountCredentials, write: AccountRules.WriteRequest) async throws -> ([String:Any], HTTPURLResponse) {
        try await appJSON(candidate, path: write.path, body: write.body, gzip: write.gzip)
    }

    private func appJSON(_ candidate: AccountCredentials, path: String, params: [String:String] = [:], body plainBody: Data? = nil, gzip: Bool = false) async throws -> ([String:Any], HTTPURLResponse) {
        let body = gzip ? try plainBody.map(HGCrypto.gzip) : plainBody
        let ticket = generation
        try Task.checkCancellation()
        var device = candidate.appDevice(base: PlaybackRegistration.deviceProfile)
        for key in ["version_code","manifest_version_code","update_version_code","pv_player"] { device[key] = body == nil ? "72232" : "73932" }
        device["version_name"] = body == nil ? "7.2.2.32" : "7.3.9.32"
        device["ts"] = String(Int64(Date().timeIntervalSince1970))
        let query = device.merging(params) { _,new in new }.sorted { $0.key < $1.key }.map { [$0.key,$0.value] }
        let signed = try await ProtocolSigner.shared.signedRequest(baseURL: "https://api5-normal-sinfonlinea.fqnovel.com" + path, query: query, body: body, device: device)
        try Task.checkCancellation()
        guard ticket == generation, credentials?.cookie == candidate.cookie else { throw CancellationError() }
        var request = URLRequest(url: signed.url); request.httpShouldHandleCookies = false
        request.httpMethod = body == nil ? "GET" : "POST"; request.httpBody = body
        for (key,value) in signed.headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue(body == nil
            ? "com.phoenix.read/72232 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3)"
            : "com.phoenix.read/71332 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; Cronet/TTNetVersion:04657795 2026-01-23 QuicVersion:c67e9834 2025-09-08)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json; charset=utf-8,application/x-protobuf", forHTTPHeaderField: "Accept")
        for (key,value) in ["x-tt-request-tag":"t=0;n=0","sdk-version":"2","passport-sdk-version":"50561","x-xs-from-web":"0","x-tt-dt":""] { request.setValue(value,forHTTPHeaderField:key) }
        if body != nil { request.setValue("3.7.2.cn",forHTTPHeaderField:"x-vc-bdturing-sdk-version") }
        request.setValue(candidate.appRequestCookie, forHTTPHeaderField: "Cookie")
        if body != nil { request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type") }
        if gzip { request.setValue("gzip", forHTTPHeaderField: "Content-Encoding") }
        let (bytes,response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard ticket == generation else { throw CancellationError() }
        guard let response = response as? HTTPURLResponse else { throw HGError.message("账号请求未完成") }
        guard response.statusCode == 200 else { throw HGError.message("账号服务暂时不可用（HTTP \(response.statusCode)）") }
        let json = try ProtocolJSON.object(bytes)
        guard json["code"] != nil else { throw HGError.message("账号服务数据格式发生变化") }
        let code = ProtocolJSON.integer(json["code"])
        guard code == 0 else { throw AccountFailure(expired: code == 1003, code: code) }
        return (json,response)
    }

    /// Lightweight shelf read without multi-detail enrichment, used by favorite write confirmation.
    private func fetchFavoriteShelf(_ candidate: AccountCredentials, extraKnown: [Drama] = []) async throws -> (entries: [Drama], ids: [String]) {
        let ticket = generation
        let light: [String]?
        do { light = try AccountRules.favoriteList(try await appJSON(candidate, path: "/reading/bookapi/bookshelf/video/list/v1/").0) }
        catch let failure as AccountFailure where failure.expired { throw failure }
        catch is CancellationError { throw CancellationError() }
        catch { light = nil }
        let ids: [String]
        var legacy = [String: Drama]()
        if let light, !light.isEmpty {
            ids = light
        } else {
            do {
                let rows = try await fetchLegacyFavoriteShelf(candidate, ticket: ticket)
                ids = rows.map(\.id)
                legacy = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
            } catch let failure as AccountFailure where failure.expired { throw failure }
            catch is CancellationError { throw CancellationError() }
            catch {
                guard light != nil else { throw error }
                ids = []
            }
        }
        var known = [String: Drama]()
        for item in favorites + history.map(\.drama) + likes + reservations.map(\.drama) + extraKnown {
            known[item.id] = known[item.id].map { AccountRules.mergingMetadata(item, update: $0) } ?? item
        }
        let entries = AccountRules.favoriteWindow(ids, checking: extraKnown.first?.id).map { id in
            let row = legacy[id] ?? Drama(id: id, title: "剧集 \(id)", coverURL: "", summary: "", episodeCount: 0)
            return AccountRules.mergingMetadata(known[id] ?? row, update: row)
        }
        return (entries, ids)
    }

    /// Current official clients read the light `video/list` shelf and name it from the detail batch; `video/info`
    /// stays as the fallback when the light list fails, or is empty for an account still on the old logic.
    private func fetchFavorites(_ candidate: AccountCredentials, reloadCounts: Bool) async throws -> [Drama] {
        let ticket = generation
        let shelf = try await fetchFavoriteShelf(candidate).entries
        let requested = AccountRules.favoritesToEnrich(shelf, reloadCounts: reloadCounts)
        guard !requested.isEmpty else { return shelf }
        let filled = try await enrich(requested, candidate: candidate, ticket: ticket)
        let byID = Dictionary(uniqueKeysWithValues: filled.map { ($0.id, $0) })
        return shelf.map { AccountRules.mergingMetadata($0, update: byID[$0.id]) }
    }

    private func fetchLegacyFavoriteShelf(_ candidate: AccountCredentials, ticket: UUID) async throws -> [Drama] {
        guard ticket == generation else { throw CancellationError() }
        let (raw,_) = try await appJSON(candidate, path: "/reading/bookapi/bookshelf/video/info/v1/")
        let data = ProtocolJSON.dictionary(raw["data"])
        guard data["video_shelf_info"] != nil else { throw HGError.message("账户收藏数据格式发生变化") }
        let rows = ProtocolJSON.array(data["video_shelf_info"])
        let result = rows.compactMap { value -> Drama? in
            let row = ProtocolJSON.dictionary(value), video = ProtocolJSON.dictionary(row["video_data"])
            return drama(row: row, video: video)
        }
        guard rows.isEmpty || !result.isEmpty else { throw HGError.message("账户收藏条目格式发生变化") }
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
    }
    /// The endpoint intermittently answers with an empty body, so one read is repeated once.
    private func fetchLikes(_ candidate: AccountCredentials) async throws -> [Drama] {
        let ticket = generation
        let params = ["count":"50","object_type_list":"6,15,10","offset":"0","action_type":"3"]
        let liked: [Drama]
        do { liked = AccountRules.likes(try await appJSON(candidate, path: "/reading/ugc/action/mget/v1/", params: params).0) }
        catch let failure as AccountFailure where failure.expired { throw failure }
        catch is CancellationError { throw CancellationError() }
        catch {
            guard ticket == generation else { throw CancellationError() }
            liked = AccountRules.likes(try await appJSON(candidate, path: "/reading/ugc/action/mget/v1/", params: params).0)
        }
        guard !liked.isEmpty else { return liked }
        return try await enrich(liked, candidate: candidate, ticket: ticket)
    }

    /// Watch records add works the progress list leaves out; a failure there keeps the progress list.
    private func fetchRecords(_ candidate: AccountCredentials) async -> [LibraryEntry] {
        guard let (raw,_) = try? await appJSON(candidate, path: "/reading/bookapi/read_history/list/v1/", params: ["book_type":"2","limit":"0","offset":"0",
            "last_min_read_timestamp_ms":"0","full_field":"true","is_first_load":"true","query_soft_deleted":"false"]) else { return [] }
        return (try? AccountRules.readHistory(raw)) ?? []
    }

    private func fetchHistory(_ candidate: AccountCredentials) async throws -> [LibraryEntry] {
        let ticket = generation
        let (raw,_) = try await appJSON(candidate, path: "/reading/bookapi/read_progress/list/v1/", params: ["book_types":"2","limit":"50"])
        let data = ProtocolJSON.dictionary(raw["data"])
        guard let rows = (raw["video_data"] ?? data["video_data"]) as? [[String:Any]] else { throw HGError.message("账户历史数据格式发生变化") }
        var result = rows.compactMap { row -> LibraryEntry? in
            guard let id = ProtocolJSON.identifier(row["series_id"] ?? row["book_id"]), let episode = ProtocolJSON.identifier(row["vid"]) else { return nil }
            var stamp = Double(ProtocolJSON.text(row["last_watch_time"])) ?? 0
            if stamp > 1e11 { stamp /= 1000 }
            let drama = Drama(id: id, title: "剧集", coverURL: "", summary: "", episodeCount: ProtocolJSON.integer(row["episode_count"]))
            return LibraryEntry(drama: drama, episodeID: episode, episodeIndex: max(1, ProtocolJSON.integer(row["vid_index"])), position: max(0, (Double(ProtocolJSON.text(row["current_play_time"])) ?? 0) / 1000), updatedAt: Date(timeIntervalSince1970: stamp))
        }
        guard rows.isEmpty || !result.isEmpty else { throw HGError.message("账户历史条目格式发生变化") }
        guard ticket == generation else { throw CancellationError() }
        result = AccountRules.mergingHistory(result + (await fetchRecords(candidate)))
        let enriched = try await enrich(result.map(\.drama), candidate: candidate, ticket: ticket)
        return zip(result, enriched).map { item, drama in
            LibraryEntry(drama: drama, episodeID: item.episodeID, episodeIndex: item.episodeIndex, position: item.position, updatedAt: item.updatedAt)
        }
    }
    private func allReservations(_ candidate: AccountCredentials, requireComplete: Bool = false) async throws -> [CloudReservation] {
        let ticket = generation
        let online = try await fetchReservations(candidate, online: true, requireComplete: requireComplete)
        guard ticket == generation else { throw CancellationError() }
        let upcoming = try await fetchReservations(candidate, online: false, requireComplete: requireComplete)
        return online + upcoming
    }

    private func fetchReservations(_ candidate: AccountCredentials, online: Bool, requireComplete: Bool = false) async throws -> [CloudReservation] {
        var collected: [CloudReservation] = []
        var seen = Set<String>()
        let pageSize = Self.reservationPageSize
        let pageLimit = requireComplete ? Self.reservationVerificationPages : Self.reservationDisplayPages
        var offset = 0
        var sessionID: String?
        var complete = false
        for page in 0..<pageLimit {
            var params = [
                "offset": String(offset), "limit": String(pageSize), "is_online": String(online), "tab_type": "13",
                "subscribe_order_type": "0", "swipe_type": "0", "need_calendar_schema": "false", "subscribe_offset": String(offset)
            ]
            if let sessionID { params["session_id"] = sessionID }
            let raw: [String: Any]
            do {
                raw = try await appJSON(candidate, path: "/reading/user/subscribe/list/v0/", params: params).0
            } catch let failure as AccountFailure where failure.expired { throw failure }
            catch is CancellationError { throw CancellationError() }
            catch {
                if page == 0 || requireComplete { throw error }
                break
            }
            let data = ProtocolJSON.dictionary(raw["data"])
            guard let rawRows = data["subscribe_items"], rawRows is [Any] || rawRows is NSNull else {
                if page == 0 || requireComplete { throw HGError.message("预约数据格式发生变化") }
                break
            }
            let rows = ProtocolJSON.array(rawRows)
            var added = 0
            for value in rows {
                let row = ProtocolJSON.dictionary(value)
                let video = ProtocolJSON.dictionary(row["subscribe_data"] ?? row["video_data"] ?? row)
                let itemID = AccountRules.reservationItemID(in: row)
                if requireComplete && itemID == nil { throw HGError.message("预约条目标识发生变化") }
                var item = drama(row: row, video: video)
                if item == nil, let itemID {
                    let title = ProtocolJSON.text(row["name"])
                    if requireComplete || !title.isEmpty {
                        item = Drama(id: "reservation:" + itemID, title: title.isEmpty ? "预约作品" : title,
                                     coverURL: ProtocolJSON.text(row["thumb_url"]), summary: ProtocolJSON.text(row["item_desc"]), episodeCount: 0)
                    }
                }
                guard let item, !item.title.isEmpty, seen.insert(itemID ?? item.id).inserted else { continue }
                let publishText = [
                    row["expected_rec_text"], video["expected_rec_text"],
                    row["sub_info"], video["sub_info"],
                    row["release_time_text"], video["release_time_text"],
                    row["online_time_text"], video["online_time_text"],
                ].map { ProtocolJSON.text($0).trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
                let publishAt = [
                    row["schedule_publish_time"], video["schedule_publish_time"],
                    row["expected_publish_time"], video["expected_publish_time"],
                    row["publish_time"], video["publish_time"],
                    row["online_time"], video["online_time"],
                ].map { DramaAPI.publishMilliseconds($0) }.first { $0 > 0 } ?? 0
                let itemType = row["item_type"].map { ProtocolJSON.integer($0) }
                collected.append(CloudReservation(drama: item, online: online, publishText: publishText, publishAt: publishAt,
                                                  itemID: itemID, itemType: itemType))
                added += 1
            }
            do {
                guard let nextOffset = try AccountRules.nextReservationOffset(data, offset: offset, rowCount: rows.count,
                                                                            pageSize: pageSize, addedRows: added > 0) else {
                    complete = true
                    break
                }
                offset = nextOffset
            } catch {
                if requireComplete { throw error }
                break
            }
            if let cursorSession = data["session_id"] as? String, !cursorSession.isEmpty { sessionID = cursorSession }
        }
        if requireComplete && !complete { throw HGError.message("预约列表未读取完整") }
        guard !online else { return collected }
        var enriched = 0
        for index in collected.indices {
            if (collected[index].publishAt ?? 0) > 0 || !collected[index].publishText.isEmpty || enriched >= 12 { continue }
            let rawID = CloudReservation.unprefixed(collected[index].id)
            guard ProtocolJSON.identifier(rawID) != nil else { continue }
            enriched += 1
            if let text = try? await DramaAPI.shared.upcomingRelease(id: rawID, title: collected[index].drama.title), !text.isEmpty {
                collected[index] = CloudReservation(drama: collected[index].drama, online: false, publishText: text,
                                                    publishAt: collected[index].publishAt, itemID: collected[index].itemID,
                                                    itemType: collected[index].itemType)
            }
        }
        return collected
    }

    private func drama(row: [String:Any], video: [String:Any]) -> Drama? {
        guard let item = AccountRules.metadataDrama(row: row, video: video), !item.title.isEmpty else { return nil }
        return item
    }

    private func enrich(_ values: [Drama], candidate: AccountCredentials, ticket: UUID) async throws -> [Drama] {
        guard ticket == generation else { throw CancellationError() }
        let previous = favorites + history.map(\.drama) + likes + reservations.map(\.drama)
        return try await AccountRules.enrichDramas(values, previous: previous) { ids in
            guard ticket == self.generation else { throw CancellationError() }
            do {
                let (raw,_) = try await self.appJSON(candidate, path: "/reading/bookapi/multi-detail/v1/",
                                                    params: ["book_id":ids.joined(separator: ","), "book_type":"2"])
                guard ticket == self.generation else { throw CancellationError() }
                return raw
            } catch let failure as AccountFailure where failure.expired { throw failure }
            catch is CancellationError { throw CancellationError() }
            catch { try Task.checkCancellation(); return [:] }
        }
    }
    private func unique(_ values: [Drama]) -> [Drama] {
        var seen = Set<String>(); return Array(values.filter { seen.insert($0.id).inserted }.prefix(200))
    }
    private func persist() throws {
        guard let credentials else { return }
        try AccountVault.save(AccountSnapshot(credentials: credentials, profileID: profileID, nickname: nickname, avatarURL: avatarURL,
                                              favorites: favorites, history: history, reservations: reservations,
                                              pendingProgress: Array(pendingProgress.values), likes: likes, favoriteFolders: folderCache.folders))
    }
    private func handleExpired(_ error: Error) -> Bool {
        guard let failure = error as? AccountFailure, failure.expired else { return false }
        expire(); return true
    }
    private func expire() {
        cancelUploads(); pendingProgress = [:]
        generation = UUID(); AccountTransport.shared.cancelAndReset()
        credentials = nil; authenticated = false; busy = false; state = "登录已过期"
        folderCache = FavoriteFolderCache()
        waitingForNetwork = false; progressUploadsEnabled = false
        nickname = ""; avatarURL = ""; profileID = ""; favorites = []; history = []; reservations = []; likes = []; stats = nil; pendingFavorites = []; favoriteBusyIDs = []; favoriteOptimistic = [:]; lastSyncAt = nil
        message = "登录会话已失效，请重新登录。"
        try? AccountVault.clear()
    }
    private func safeMessage(_ error: Error) -> String {
        if let error = error as? HGError { return error.localizedDescription }
        if let error = error as? AccountFailure { return error.localizedDescription }
        return "账号请求未完成，请检查网络后重试。"
    }
}

private struct AccountFailure: LocalizedError {
    let expired: Bool
    let code: Int
    var errorDescription: String? { expired ? "登录会话已失效，请重新登录。" : "账号验证未完成（错误码 \(code)），请稍后重试。" }
}

extension AccountService {
    func episodeComments(seriesID: String, episodeID: String, cursor: String?) async throws -> EpisodeCommentPage {
        let body = try EpisodeCommentProtocol.listBody(seriesID: seriesID, episodeID: episodeID, cursor: cursor)
        let account = authenticated ? credentials : nil
        let ticket = generation
        let path = EpisodeCommentProtocol.listPath(episodeID: episodeID)
        let root = try await episodeCommentJSON(path: path, body: body, account: account, ticket: ticket)
        try checkEpisodeCommentAccount(account, ticket: ticket)
        do {
            return try EpisodeCommentProtocol.page(root, seriesID: seriesID, episodeID: episodeID, cursor: cursor)
        } catch EpisodeCommentError.loginExpired {
            if account != nil { expire() }
            throw EpisodeCommentError.loginExpired
        }
    }

    func sendEpisodeComment(seriesID: String, episodeID: String, text: String) async throws -> EpisodeComment? {
        guard authenticated, let account = credentials else { throw EpisodeCommentError.notSignedIn }
        let body = try EpisodeCommentProtocol.sendBody(seriesID: seriesID, episodeID: episodeID, text: text)
        let path = EpisodeCommentProtocol.sendPath
        let ticket = generation
        let root = try await episodeCommentJSON(path: path, body: body, account: account, ticket: ticket)
        try checkEpisodeCommentAccount(account, ticket: ticket)
        do {
            return try EpisodeCommentProtocol.postedComment(root, seriesID: seriesID, episodeID: episodeID)
        } catch EpisodeCommentError.loginExpired {
            expire()
            throw EpisodeCommentError.loginExpired
        }
    }

    private func episodeCommentJSON(path: String, body: Data, account: AccountCredentials?, ticket: UUID) async throws -> [String: Any] {
        let session = self.session
        let sending = path == EpisodeCommentProtocol.sendPath
        let device: [String: String]
        let cookie: String
        if let account {
            var profile = PlaybackRequestProfile.parameters
            for key in ["cdid", "klink_egdi"] { profile[key] = account.device[key] }
            profile["device_id"] = account.deviceID; profile["iid"] = account.installID
            device = profile
            cookie = account.appRequestCookie
        } else {
            guard let identity = try await GuessIdentity.shared.identity(session: session) else {
                throw HGError.message("暂时无法连接匿名评论服务，请稍后重试。")
            }
            device = identity.device
            cookie = identity.appDeviceCookie
        }
        try checkEpisodeCommentAccount(account, ticket: ticket)
        guard let deviceID = ProtocolJSON.identifier(device["device_id"]), ProtocolJSON.identifier(device["iid"]) != nil else {
            throw HGError.message("评论服务的设备资料无效，请稍后重试。")
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let query = device.sorted { $0.key < $1.key }.map { [$0.key, $0.value] }
        let host = EpisodeCommentProtocol.host
        let signed = try await ProtocolSigner.shared.signedPlaybackV5(baseURL: "https://" + host + path,
                                                                          query: query, body: body, device: device, now: now)
        try checkEpisodeCommentAccount(account, ticket: ticket)
        guard let components = URLComponents(url: signed.url, resolvingAgainstBaseURL: false),
              components.scheme == "https", components.host == host, components.path == path,
              components.port == nil, components.user == nil, components.password == nil,
              let encodedQuery = components.percentEncodedQuery,
              let requestTicket = components.queryItems?.first(where: { $0.name == "_rticket" })?.value else {
            throw EpisodeCommentError.invalidResponse
        }

        var headers = try PlayerSign.headers(query: encodedQuery, body: body, nowMs: now, deviceID: deviceID)
        headers.merge(signed.headers) { $1 }
        headers["x-ss-req-ticket"] = requestTicket
        headers["x-xs-from-web"] = "0"

        var request = URLRequest(url: signed.url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.httpShouldHandleCookies = false
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue(PlaybackRequestProfile.mobileUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("4", forHTTPHeaderField: "Comment-Source")
        request.setValue("18", forHTTPHeaderField: "Server-Channel")
        request.setValue("2", forHTTPHeaderField: "Sdk-Version")
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }

        // There is no fallback host or replay here. The server may already have accepted a send whose response we lost.
        do {
            let (bytes, response) = try await session.bytes(for: request)
            try checkEpisodeCommentAccount(account, ticket: ticket)
            guard let response = response as? HTTPURLResponse else { throw EpisodeCommentError.invalidResponse }
            guard response.statusCode == 200 else { throw EpisodeCommentError.http(response.statusCode) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < EpisodeCommentProtocol.maximumResponseBytes else { throw EpisodeCommentError.invalidResponse }
                data.append(byte)
            }
            try checkEpisodeCommentAccount(account, ticket: ticket)
            return try ProtocolJSON.object(data)
        } catch {
            try checkEpisodeCommentAccount(account, ticket: ticket)
            if !sending { throw error }
            if case .http(let status)? = error as? EpisodeCommentError, [400, 401, 403, 404, 429].contains(status) { throw error }
            throw EpisodeCommentError.sendUnconfirmed
        }
    }

    private func checkEpisodeCommentAccount(_ account: AccountCredentials?, ticket: UUID) throws {
        try Task.checkCancellation()
        guard ticket == generation, (authenticated ? credentials?.cookie : nil) == account?.cookie else {
            throw CancellationError()
        }
    }
}
