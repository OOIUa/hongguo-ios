// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Combine

@MainActor
final class UpdateService: ObservableObject {
    static let shared = UpdateService()
    enum Phase { case idle, checking, current, available, unsupported, downloading, ready, failed }
    @Published var route: UpdateRoute {
        didSet { UserDefaults.standard.set(route.rawValue, forKey: "updates.route") }
    }
    @Published var checksOnLaunch: Bool {
        didSet { UserDefaults.standard.set(checksOnLaunch, forKey: "updates.checkOnLaunch") }
    }
    @Published var includeBeta: Bool {
        didSet {
            UserDefaults.standard.set(includeBeta, forKey: "updates.includeBeta")
            if !includeBeta && manifestIsBeta && phase != .downloading {
                discardFile()
                manifest = nil; manifestIsBeta = false; usedRoute = nil; phase = .idle; message = Self.idleMessage
            }
        }
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var manifest: UpdateManifest?
    @Published private(set) var manifestIsBeta = false
    @Published private(set) var message = UpdateService.idleMessage
    private static let idleMessage = "点按“检查更新”获取最新版本。"
    @Published private(set) var progress: Double = 0
    @Published private(set) var receivedBytes: Int64 = 0
    @Published private(set) var verifiedFile: URL?
    @Published private(set) var usedRoute: UpdateRoute?
    private var operation: Task<Void, Never>?
    private var generation = UUID()
    static var cacheDirectory: URL { CacheStorage.defaultUpdatesDirectory }
    private let directory: URL
    let currentVersion: String
    let currentBuild: Int
    let systemVersion: String

    var busy: Bool { phase == .checking || phase == .downloading }
    var hasPendingUpdate: Bool {
        guard let manifest else { return false }
        return UpdateRules.isNewer(version: manifest.version, build: manifest.build, currentVersion: currentVersion, currentBuild: currentBuild)
            && UpdateRules.supports(manifest.minimumOSVersion, systemVersion: systemVersion)
            && (phase == .available || phase == .downloading || phase == .ready)
    }
    var canDownload: Bool {
        guard let manifest else { return false }
        return !busy && verifiedFile == nil && UpdateRules.isNewer(version: manifest.version, build: manifest.build, currentVersion: currentVersion, currentBuild: currentBuild)
            && UpdateRules.supports(manifest.minimumOSVersion, systemVersion: systemVersion)
    }
    init(bundle: Bundle = .main) {
        currentVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        currentBuild = Int(bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
        let version = ProcessInfo.processInfo.operatingSystemVersion
        systemVersion = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        route = UpdateRoute(rawValue: UserDefaults.standard.string(forKey: "updates.route") ?? "automatic") ?? .automatic
        checksOnLaunch = UserDefaults.standard.object(forKey: "updates.checkOnLaunch") as? Bool ?? true
        includeBeta = UserDefaults.standard.bool(forKey: "updates.includeBeta")
        directory = Self.cacheDirectory
        // The updater owns this folder; partial or previous-launch downloads are never offered as verified.
        if let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
    }
    func check() {
        guard !busy else { return }
        discardFile()
        manifest = nil; manifestIsBeta = false; usedRoute = nil; phase = .checking; message = "正在检查更新…"
        let ticket = UUID(); generation = ticket
        let selectedRoute = route
        let checkBeta = includeBeta
        let routes = selectedRoute.candidates
        operation = Task { [weak self] in
            guard let self else { return }
            let betaTask: Task<(UpdateManifest, UpdateRoute)?, Error>? = checkBeta ? Task {
                try await Self.fetchBetaManifest(route: selectedRoute)
            } : nil

            var stableResult: Result<(UpdateManifest, UpdateRoute), Error> = .failure(UpdateError.network)
            for (index, line) in routes.enumerated() {
                guard !Task.isCancelled, ticket == self.generation else { betaTask?.cancel(); return }
                if index > 0 { self.message = "上一条线路未完成检查，正在尝试\(line.title)…" }
                do {
                    let transfer = UpdateTransfer(address: line.manifestURL, target: .manifest)
                    guard case .manifest(let data) = try await transfer.run() else { throw UpdateError.invalidManifest }
                    let decoded = try UpdateRules.decode(data)
                    stableResult = .success((decoded, line))
                    break
                } catch is CancellationError { betaTask?.cancel(); return }
                catch { stableResult = .failure(error) }
            }

            var betaCandidate: (UpdateManifest, UpdateRoute)?
            var betaFailed = false
            if let betaTask {
                do { betaCandidate = try await betaTask.value }
                catch is CancellationError { return }
                catch { betaFailed = true }
            }

            try? Task.checkCancellation()
            guard !Task.isCancelled, ticket == self.generation else { return }

            let stable = try? stableResult.get()
            let chosenBeta: (UpdateManifest, UpdateRoute)? = betaCandidate.flatMap { candidate in
                let m = candidate.0
                let newerThanInstalled = UpdateRules.isNewer(version: m.version, build: m.build, currentVersion: self.currentVersion, currentBuild: self.currentBuild)
                let supported = UpdateRules.supports(m.minimumOSVersion, systemVersion: self.systemVersion)
                guard newerThanInstalled && supported else { return nil }
                if let stableManifest = stable?.0,
                   UpdateRules.supports(stableManifest.minimumOSVersion, systemVersion: self.systemVersion),
                   !UpdateRules.isNewer(version: m.version, build: m.build, currentVersion: stableManifest.version, currentBuild: stableManifest.build) {
                    return nil
                }
                return candidate
            }

            if let (betaManifest, betaRoute) = chosenBeta {
                self.manifest = betaManifest; self.manifestIsBeta = true; self.usedRoute = betaRoute; self.operation = nil
                self.phase = .available; self.message = "发现 Beta 版本 \(betaManifest.version)（\(betaManifest.build)）。"
                return
            }

            switch stableResult {
            case .success(let (stableManifest, stableRoute)):
                self.manifest = stableManifest; self.manifestIsBeta = false; self.usedRoute = stableRoute; self.operation = nil
                if !UpdateRules.supports(stableManifest.minimumOSVersion, systemVersion: self.systemVersion) {
                    self.phase = .unsupported; self.message = "最新版本需要 iOS \(stableManifest.minimumOSVersion)，当前为 iOS \(self.systemVersion)。"
                } else if UpdateRules.isNewer(version: stableManifest.version, build: stableManifest.build, currentVersion: self.currentVersion, currentBuild: self.currentBuild) {
                    self.phase = .available; self.message = "发现新版本 \(stableManifest.version)（\(stableManifest.build)）。"
                } else if betaFailed {
                    self.phase = .current; self.message = "当前已是最新正式版本，暂时无法检查 Beta 更新。"
                } else {
                    self.phase = .current; self.message = "当前已是最新版本。"
                }
            case .failure(let error):
                self.phase = .failed; self.message = self.safeMessage(error); self.operation = nil
            }
        }
    }

    private static func fetchBetaManifest(route: UpdateRoute) async throws -> (UpdateManifest, UpdateRoute)? {
        var listError: Error = UpdateError.network
        var resolvedTag: String?
        for entry in UpdateRules.betaReleaseListRoutes(for: route) {
            try Task.checkCancellation()
            do {
                let transfer = UpdateTransfer(address: entry.url, target: .betaReleaseList)
                guard case .manifest(let data) = try await transfer.run() else { throw UpdateError.invalidManifest }
                resolvedTag = try UpdateRules.newestBetaTag(from: data)
                listError = UpdateError.noRelease
                break
            } catch is CancellationError { throw CancellationError() }
            catch { listError = error }
        }
        guard let tag = resolvedTag else {
            if case UpdateError.noRelease = listError { return nil }
            throw listError
        }
        var manifestError: Error = UpdateError.network
        for line in route.candidates {
            try Task.checkCancellation()
            guard let url = UpdateRules.betaManifestURL(tag: tag, route: line) else { continue }
            do {
                let transfer = UpdateTransfer(address: url, target: .betaManifest(tag: tag))
                guard case .manifest(let data) = try await transfer.run() else { throw UpdateError.invalidManifest }
                let decoded = try UpdateRules.decode(data, expectedTag: tag)
                return (decoded, line)
            } catch is CancellationError { throw CancellationError() }
            catch { manifestError = error }
        }
        throw manifestError
    }
    /// Quiet launch check: returns a newer, installable release the user has not ignored. Failures stay silent and leave the manual page idle.
    func checkOnLaunch() async -> UpdateManifest? {
        guard checksOnLaunch, phase == .idle else { return nil }
        check()
        await operation?.value
        guard phase == .available, let manifest else {
            if phase == .failed { phase = .idle; manifest = nil; usedRoute = nil; message = Self.idleMessage }
            return nil
        }
        return UserDefaults.standard.string(forKey: "updates.ignoredRelease") == Self.releaseKey(manifest) ? nil : manifest
    }
    /// Stops the launch prompt for this exact release; a manual check still offers it.
    func ignore(_ manifest: UpdateManifest) { UserDefaults.standard.set(Self.releaseKey(manifest), forKey: "updates.ignoredRelease") }
    private static func releaseKey(_ manifest: UpdateManifest) -> String { "\(manifest.version)+\(manifest.build)" }
    func download() {
        guard canDownload, let manifest else { return }
        discardFile()
        phase = .downloading; message = "正在下载并校验 IPA…"; progress = 0; receivedBytes = 0
        let ticket = UUID(); generation = ticket
        let routes = route.candidates
        operation = Task { [weak self] in
            guard let self else { return }
            var failure: Error = UpdateError.network
            do { try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true) }
            catch { self.phase = .failed; self.message = UpdateError.storage.localizedDescription; self.operation = nil; return }
            for (index, line) in routes.enumerated() {
                guard !Task.isCancelled, ticket == self.generation else { return }
                let destination = self.directory.appendingPathComponent(UUID().uuidString + ".ipa")
                self.progress = 0; self.receivedBytes = 0
                if index > 0 { self.message = "上一条线路未完成下载，正在尝试\(line.title)…" }
                do {
                    let transfer = UpdateTransfer(address: manifest.assetURL(for: line),
                        target: .ipa(destination: destination, official: manifest.officialURL, size: manifest.size, sha256: manifest.sha256)) { [weak self] received, total in
                        Task { @MainActor in
                            guard let self, ticket == self.generation else { return }
                            self.receivedBytes = received; self.progress = min(1, Double(received) / Double(max(1, total)))
                        }
                    }
                    guard case .ipa(let file) = try await transfer.run() else { throw UpdateError.invalidIPA }
                    do { try Task.checkCancellation() } catch { try? FileManager.default.removeItem(at: file); throw error }
                    guard ticket == self.generation else { try? FileManager.default.removeItem(at: file); return }
                    let readable = self.directory.appendingPathComponent("Hongguo-iOS-\(manifest.version)-\(manifest.build)-unsigned.ipa")
                    do { try FileManager.default.moveItem(at: file, to: readable) }
                    catch { try? FileManager.default.removeItem(at: file); throw UpdateError.storage }
                    self.verifiedFile = readable; self.usedRoute = line; self.progress = 1; self.phase = .ready
                    self.message = "安装包大小和 SHA-256 校验通过。请导出到全能签，使用你自己的签名后安装。"
                    self.operation = nil; return
                } catch is CancellationError { try? FileManager.default.removeItem(at: destination); return }
                catch { try? FileManager.default.removeItem(at: destination); failure = error }
            }
            guard ticket == self.generation else { return }
            self.phase = .failed; self.message = self.safeMessage(failure); self.operation = nil
        }
    }
    func cancel() {
        guard busy else { return }
        generation = UUID(); operation?.cancel(); operation = nil
        phase = manifest == nil ? .idle : .available
        progress = 0; receivedBytes = 0; message = "已取消。未完成的下载文件会被清理。"
    }
    func discardFile() {
        guard phase != .downloading else { return }
        if let verifiedFile { try? FileManager.default.removeItem(at: verifiedFile) }
        CacheStorage.deleteChildren(of: directory)
        verifiedFile = nil
        if phase == .ready { phase = .available; message = "已清理更新安装包。" }
    }
    private func safeMessage(_ error: Error) -> String { (error as? UpdateError)?.localizedDescription ?? UpdateError.network.localizedDescription }
}
