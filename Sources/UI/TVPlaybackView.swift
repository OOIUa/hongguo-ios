// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Downloads and local casting can overlap. Restore the user's normal lock policy only after both finish.
@MainActor enum TransferIdleTimer {
    private static var owners = Set<UUID>()
    private static var previous = false
    static func acquire(_ owner: UUID) {
        if owners.isEmpty { previous = UIApplication.shared.isIdleTimerDisabled }
        owners.insert(owner)
        UIApplication.shared.isIdleTimerDisabled = true
    }
    static func release(_ owner: UUID) {
        guard owners.remove(owner) != nil, owners.isEmpty else { return }
        UIApplication.shared.isIdleTimerDisabled = previous
    }
}

@MainActor final class TVPlayback: ObservableObject {
    private let session: PlayerSession
    @Published var devices = [DLNADevice]()
    @Published var selected: DLNADevice?
    @Published var status = ""
    @Published var scanning = false
    @Published var busy = false
    @Published private(set) var retrying = false
    @Published var playing = false
    @Published var seconds: Double
    @Published var length: Double
    @Published var index: Int
    private var server: TVMediaServer?
    private var activeURI: String?
    private var monitor: Task<Void, Never>?
    private var command: Task<Void, Never>?
    private var search: Task<Void, Never>?
    private var ticket = UUID()
    private var ownsPlayback = false
    private let idleToken = UUID()
    private var originalPlaying: (() -> Bool)?
    private var originalPause: (() -> Void)?
    private var watchingSleepTimer = false

    private func watchTimer() {
        guard !watchingSleepTimer else { return }
        watchingSleepTimer = true
        let timer = session.sleepTimer
        originalPlaying = timer.isActivelyPlaying
        originalPause = timer.onPauseRequested
        timer.isActivelyPlaying = { [weak self] in self?.playing == true }
        timer.onPauseRequested = { [weak self] in
            guard let self else { return }
            self.finish(resume: false)
            self.status = "已按定时设置结束投屏"
        }
    }
    private func restoreTimer() {
        TransferIdleTimer.release(idleToken)
        guard watchingSleepTimer else { return }
        session.sleepTimer.isActivelyPlaying = originalPlaying
        session.sleepTimer.onPauseRequested = originalPause
        originalPlaying = nil
        originalPause = nil
        watchingSleepTimer = false
    }

    init(_ session: PlayerSession) {
        self.session = session
        index = session.index
        seconds = session.position
        length = session.duration
    }
    func scan(location: String? = nil) {
        guard !scanning, !busy, selected == nil else { return }
        scanning = true
        status = "正在查找电视…"
        if location == nil { devices = [] }
        search = Task {
            defer { scanning = false }
            var urls: [URL]
            if let location {
                guard let url = URL(string: location.trimmingCharacters(in: .whitespacesAndNewlines)), DLNADevice.allowed(url) else {
                    status = "请输入电视在局域网内的 HTTP 设备描述地址。"; return
                }
                urls = [url]
            } else { urls = await DLNADevice.discover() }
            guard !Task.isCancelled else { return }
            let existing = devices.count
            await withTaskGroup(of: DLNADevice?.self) { group in
                for url in urls { group.addTask { try? await DLNADevice.resolve(url) } }
                for await result in group {
                    guard !Task.isCancelled, let device = result,
                          !devices.contains(where: { $0.endpoint == device.endpoint }) else { continue }
                    devices.append(device)
                }
            }
            guard !Task.isCancelled else { return }
            if devices.isEmpty { status = "未找到电视，请检查本地网络权限或手动添加设备。" }
            else if devices.count == existing { status = "未找到其他设备。" }
            else { status = "请选择投屏设备" }
        }
    }

    // Only retry source preparation, before any receiver command has been sent.
    private func prepareServer(for target: DLNADevice, detail: DramaDetail, episode: Int) async throws -> TVMediaServer {
        var attempt = 0
        let owner = AccountService.shared.playbackToken
        while true {
            session.sleepTimer.refresh()
            try Task.checkCancellation()
            guard owner == AccountService.shared.playbackToken else { throw CancellationError() }
            status = "正在准备投屏…"
            do {
                return try await TVMediaServer.make(for: target, drama: detail.drama, episode: detail.episodes[episode],
                                                    quality: session.app.playbackQuality, offline: session.offlineOnly)
            } catch {
                guard !session.offlineOnly, let delay = PlaybackRetry.delay(for: error, attempt: attempt) else { throw error }
                retrying = true
                defer { retrying = false }
                try await PlaybackRetry.countdown(delay) { status = "视频暂时不可用，\($0) 秒后自动重试" }
                attempt += 1
            }
        }
    }

    func connect(_ target: DLNADevice, episode: Int) {
        guard !busy, session.detail.episodes.indices.contains(episode),
              let local = DLNADevice.route(to: target.ip) else { status = "请将手机和电视连接到同一局域网。"; return }
        let first = selected == nil
        if !first { session.saveTVProgress(index: index, seconds: seconds, length: length) }
        let fallback = first ? session.isPlaying : playing
        search?.cancel()
        monitor?.cancel()
        command?.cancel()
        busy = true
        status = "正在准备投屏…"
        let generation = UUID()
        ticket = generation
        if first { session.pause(); TransferIdleTimer.acquire(idleToken); watchTimer() }
        let resume = first && episode == session.index ? session.position : 0
        let detail = session.detail
        command = Task {
            var pending: TVMediaServer?
            do {
                let next = try await prepareServer(for: target, detail: detail, episode: episode)
                pending = next
                let uri = try await next.start(local: local)
                try Task.checkCancellation()
                let meta = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><item id=\"1\" parentID=\"0\" restricted=\"1\"><dc:title>Hongguo \(detail.episodes[episode].index)</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo=\"http-get:*:video/mp4:*\">\(uri)</res></item></DIDL-Lite>"
                let escaped = meta.replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                try await target.action("SetAVTransportURI", "<CurrentURI>\(uri)</CurrentURI><CurrentURIMetaData>\(escaped)</CurrentURIMetaData>")
                try Task.checkCancellation()
                selected = target
                activeURI = uri
                ownsPlayback = true
                try await target.play()
                try Task.checkCancellation()
                server?.stop()
                server = next
                selected = target
                index = episode
                length = episode == session.index ? session.duration : 0
                seconds = 0
                playing = true
                status = "正在投屏"
                if resume >= 2 {
                    try await Task.sleep(nanoseconds: 400_000_000)
                    do { try await target.seek(resume); seconds = resume }
                    catch { status = "电视未能跳到上次进度，可尝试手动拖动。" }
                }
                guard generation == ticket else { return }
                busy = false
                poll(target)
            } catch {
                pending?.stop()
                guard generation == ticket else { return }
                busy = false
                if ownsPlayback { finish(resume: fallback) }
                else if first {
                    restoreTimer()
                    if fallback && !session.isPlaying { session.toggle() }
                }
                status = "投屏未成功，请确认电视已开启 DLNA 并支持此视频格式。"
            }
        }
    }

    private func poll(_ device: DLNADevice) {
        monitor = Task {
            var failed = 0
            var lastRecord = Date.distantPast
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, !busy else { continue }
                do {
                    let info = try await device.action("GetPositionInfo")
                    try Task.checkCancellation()
                    if let uri = info["TrackURI"], !uri.isEmpty, uri != "NOT_IMPLEMENTED", uri != activeURI {
                        ownsPlayback = false
                        finish(resume: false)
                        status = "电视已切换播放内容。"
                        return
                    }
                    let state = try? await device.action("GetTransportInfo")["CurrentTransportState"]
                    guard !Task.isCancelled, !busy else { continue }
                    let duration = DLNADevice.seconds(info["TrackDuration"]) ?? 0
                    if duration > 0 { length = duration }
                    let reported = DLNADevice.seconds(info["RelTime"])
                    if state == "STOPPED" || state == "NO_MEDIA_PRESENT" {
                        let ended = length > 0 && max(seconds, reported ?? 0) >= length - 3
                        let timedOut = ended && session.sleepTimer.consumeEpisodeEnded()
                        if !timedOut, session.app.autoNext, ended, index + 1 < session.detail.episodes.count {
                            playing = false
                            connect(device, episode: index + 1)
                        } else {
                            finish(resume: false)
                            status = "电视播放已停止。"
                        }
                        return
                    }
                    if let reported {
                        seconds = reported
                        if reported > 0, Date().timeIntervalSince(lastRecord) >= 10 {
                            session.saveTVProgress(index: index, seconds: reported, length: length)
                            lastRecord = Date()
                        }
                    }
                    if state == "PLAYING" { playing = true }
                    if state == "PAUSED_PLAYBACK" { playing = false }
                    failed = 0
                } catch {
                    guard !Task.isCancelled else { return }
                    failed += 1
                    if failed >= 3 {
                        ownsPlayback = false
                        finish(resume: false)
                        status = "电视连接已断开，已回到本机。"
                        return
                    }
                }
            }
        }
    }

    func control(position: Double? = nil) {
        guard !busy, let selected else { return }
        busy = true
        command = Task {
            defer { busy = false }
            do {
                if let position { try await selected.seek(position); seconds = position }
                else if playing { try await selected.action("Pause"); playing = false }
                else { try await selected.play(); playing = true }
                status = playing ? "正在投屏" : "已暂停"
            } catch { status = "电视未执行此操作。" }
        }
    }

    func finish(resume: Bool) {
        restoreTimer()
        ticket = UUID()
        monitor?.cancel(); monitor = nil
        command?.cancel(); command = nil
        search?.cancel(); search = nil
        server?.stop(); server = nil
        if let target = selected, ownsPlayback, let uri = activeURI {
            Task {
                if let current = try? await target.action("GetPositionInfo")["TrackURI"], current == uri {
                    _ = try? await target.action("Stop")
                }
            }
        }
        if selected != nil {
            session.saveTVProgress(index: index, seconds: seconds, length: length)
            if index != session.index { session.load(index: index, startAt: seconds, autoPlay: resume) }
            else {
                session.setSeeking(true)
                session.previewPosition = seconds
                session.setSeeking(false)
                if resume && !session.isPlaying { session.toggle() }
            }
        }
        selected = nil
        busy = false
        ownsPlayback = false
        activeURI = nil
    }
}

struct TVPlaybackView: View {
    let session: PlayerSession
    @StateObject private var control: TVPlayback
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var account = AccountService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var scrubbing = false
    @State private var preview = 0.0

    init(session: PlayerSession) {
        self.session = session
        _control = StateObject(wrappedValue: TVPlayback(session))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(session.detail.drama.title).font(.headline)
                    HStack {
                        if control.busy || control.scanning { ProgressView() }
                        Text(control.status).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if control.retrying {
                        Button("取消自动重试") { control.finish(resume: false); dismiss() }
                    }
                }
                if let tv = control.selected {
                    let history = library.visibleHistory(owner: account.historyOwner, cloud: account.history).first { $0.id == session.detail.drama.id }
                    Section(tv.name) {
                        if control.length > 0 {
                            Slider(value: Binding(get: { scrubbing ? preview : min(control.seconds, control.length) }, set: { preview = $0 }),
                                   in: 0...max(1, control.length)) { editing in
                                if editing { preview = control.seconds } else { control.control(position: preview) }
                                scrubbing = editing
                            }
                            Text("\(clock(scrubbing ? preview : control.seconds)) / \(clock(control.length))").font(.caption.monospacedDigit())
                        }
                        Picker("选集", selection: Binding(get: { control.index }, set: { control.connect(tv, episode: $0) })) {
                            ForEach(session.detail.episodes.indices, id: \.self) { i in
                                let episode = session.detail.episodes[i]
                                let played = i != control.index && history?.hasPlayed(episode) == true
                                Text(played ? "第 \(episode.index) 集 · 已播放" : "第 \(episode.index) 集").tag(i)
                            }
                        }
                        Button(control.playing ? "暂停" : "继续播放") { control.control() }
                    }.disabled(control.busy)
                    Button("结束投屏，回到手机", role: .destructive) { control.finish(resume: control.playing); dismiss() }
                } else {
                    Section {
                        ForEach(control.devices) { tv in
                            Button { control.connect(tv, episode: session.index) } label: {
                                Label("\(tv.name) · \(tv.ip)", systemImage: "tv")
                            }
                        }
                        Button("重新搜索") { control.scan() }.disabled(control.scanning)
                    } header: { Text("同一局域网的 DLNA 电视") }
                    Section {
                        TextField("http://电视IP:端口/设备描述.xml", text: $address)
                            .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button("添加设备") { control.scan(location: address) }.disabled(address.isEmpty || control.scanning)
                    } header: { Text("手动添加") } footer: {
                        Text("自动搜索需要本地网络及组播权限。可输入电视提供的设备描述地址。仅在可信网络使用，视频通过局域网 HTTP 传输。")
                    }
                }
                Text("投屏时请保持这个页面在前台，关闭页面会结束投屏。").font(.footnote).foregroundStyle(.secondary)
            }.navigationTitle("电视投屏").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() }.disabled(control.busy) } }
        }.interactiveDismissDisabled(control.busy || control.selected != nil)
        .task { control.scan() }
        .onDisappear { control.finish(resume: control.playing) }
    }

    private func clock(_ seconds: Double) -> String {
        let safe = max(0, Int(min(seconds, 86400)))
        return String(format: "%02d:%02d", safe / 60, safe % 60)
    }
}
