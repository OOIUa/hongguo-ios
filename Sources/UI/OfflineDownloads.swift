// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

@MainActor final class DownloadLibrary: ObservableObject {
    static let shared = DownloadLibrary()
    struct Job: Codable, Identifiable {
        let drama: Drama
        let episode: Episode
        let quality: String
        var id: String { SavedEpisode.key(drama.id, episode.id) }
        var state: String = "排队中"
        var fraction: Double = 0
        var waiting = true
    }
    @Published private(set) var jobs = [Job]()
    @Published private(set) var saved = [SavedEpisode]()
    @Published var message: String?
    private var running: String?
    private var worker: Task<Void, Never>?
    private let archive = OfflineArchive.library
    private var queueURL: URL { archive.root.appendingPathComponent("queue.json") }

    private init() {
        do {
            saved = try archive.list()
            if FileManager.default.fileExists(atPath: queueURL.path) {
                let queue = try JSONDecoder().decode([Job].self, from: Data(contentsOf: queueURL))
                jobs = queue.filter { job in !saved.contains { $0.id == job.id } }.map {
                    var j = $0; j.waiting = false; j.fraction = 0; j.state = "已暂停"; return j
                }
            }
        } catch { message = "下载记录暂时无法读取，请稍后重试。" }
    }

    func local(_ drama: Drama, _ episode: Episode) -> (URL, String)? {
        guard let entry = saved.first(where: { $0.drama.id == drama.id && $0.episode.id == episode.id }),
              archive.exists(entry) else { return nil }
        return (archive.movie(entry), entry.definition)
    }

    func enqueue(_ detail: DramaDetail, ids: Set<String>, quality: String) {
        var taken = Set(saved.map(\.id) + jobs.map(\.id))
        for episode in detail.episodes where ids.contains(episode.id) {
            let job = Job(drama: detail.drama, episode: episode, quality: quality)
            if taken.insert(job.id).inserted { jobs.append(job) }
        }
        persistQueue()
        startNext()
    }

    private func persistQueue() {
        do {
            try FileManager.default.createDirectory(at: archive.root, withIntermediateDirectories: true)
            try JSONEncoder().encode(jobs).write(to: queueURL, options: .atomic)
        } catch { message = "无法保存队列，请检查剩余空间。" }
    }

    func remove(_ entry: SavedEpisode) {
        do { try archive.remove(entry); saved.removeAll { $0.id == entry.id } }
        catch { message = "删除未完成，请稍后重试。" }
    }
    func cancel(_ job: Job) {
        if running == job.id { worker?.cancel() }
        jobs.removeAll { $0.id == job.id }
        persistQueue()
    }
    func toggle(_ job: Job) {
        guard let i = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        if running == job.id { worker?.cancel() }
        jobs[i].waiting.toggle()
        jobs[i].state = jobs[i].waiting ? "排队中" : "已暂停"
        jobs[i].fraction = 0
        persistQueue()
        startNext()
    }

    private func startNext() {
        guard running == nil, let job = jobs.first(where: \.waiting) else { return }
        running = job.id
        worker = Task {
            let activity = UUID()
            TransferIdleTimer.acquire(activity)
            defer { TransferIdleTimer.release(activity); running = nil; worker = nil; persistQueue(); startNext() }
            do {
                let track = try await DramaAPI.shared.track(episodeID: job.episode.id, seriesID: job.drama.id, quality: job.quality,
                                                            isAlbumEpisode: job.episode.isAlbumEpisode)
                try Task.checkCancellation()
                let source = try await MediaPreparer.shared.prepare(track: track, episodeID: job.episode.id) { [weak owner = self] status, progress in
                    Task { @MainActor in
                        guard let self = owner, self.running == job.id,
                              let i = self.jobs.firstIndex(where: { $0.id == job.id && $0.waiting }) else { return }
                        self.jobs[i].state = status
                        self.jobs[i].fraction = progress.isFinite ? min(max(progress, 0), 1) : 0
                    }
                }
                try Task.checkCancellation()
                await MediaPreparer.shared.pin(source)
                defer { Task { await MediaPreparer.shared.unpin(source) } }
                let archive = archive
                let copy = Task.detached(priority: .utility) {
                    try archive.store(source, drama: job.drama, episode: job.episode, definition: track.definition)
                }
                let entry = try await withTaskCancellationHandler(operation: { try await copy.value }, onCancel: { copy.cancel() })
                guard jobs.contains(where: { $0.id == job.id }) else { try? archive.remove(entry); return }
                saved.insert(entry, at: 0)
                jobs.removeAll { $0.id == job.id }
            } catch {
                guard !Task.isCancelled, let i = jobs.firstIndex(where: { $0.id == job.id }) else { return }
                jobs[i].state = (error as? CocoaError)?.code == .fileWriteOutOfSpace ? "存储空间不足" : "下载失败，可重试"
                jobs[i].waiting = false
            }
        }
    }
}

struct EpisodeDownloadButton: View {
    let detail: DramaDetail
    @State private var shown = false
    var body: some View {
        Button { shown = true } label: { Label("下载", systemImage: "arrow.down.circle") }
            .accessibilityIdentifier("detail.download")
            .sheet(isPresented: $shown) { EpisodeDownloadPicker(detail: detail) }
    }
}

struct PlayerTransferActions: View {
    let session: PlayerSession
    @State private var download = false
    @State private var cast = false
    var body: some View {
        HStack(spacing: 8) {
            if !session.offlineOnly {
                Button { download = true } label: {
                    Label("下载", systemImage: "arrow.down.circle").frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityIdentifier("player.download")
                .sheet(isPresented: $download) { EpisodeDownloadPicker(detail: session.detail, initial: session.index) }
            }
            Button { cast = true } label: {
                Label("投屏", systemImage: "tv").frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityIdentifier("player.dlna")
            .sheet(isPresented: $cast) { TVPlaybackView(session: session) }
        }.font(.subheadline.weight(.medium)).buttonStyle(.bordered).tint(.white)
    }
}

private struct EpisodeDownloadPicker: View {
    let detail: DramaDetail
    var initial: Int = 0
    @ObservedObject private var store = DownloadLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selection = Set<String>()
    @AppStorage("offline.quality") private var quality = ""
    private var available: [Episode] {
        let taken = Set(store.saved.map(\.id) + store.jobs.map(\.id))
        return detail.episodes.filter { !taken.contains(SavedEpisode.key(detail.drama.id, $0.id)) }
    }

    var body: some View {
        let ids = Set(available.map(\.id))
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text(detail.drama.title).font(.headline).lineLimit(2)
                Picker("下载清晰度", selection: $quality) {
                    ForEach(PlaybackQuality.options, id: \.self) { Text(PlaybackQuality.label($0)).tag($0) }
                }.pickerStyle(.segmented)
                HStack {
                    Button(selection == ids ? "取消全选" : "全选") { selection = selection == ids ? [] : ids }
                    Spacer()
                    Button("从本集选 10 集") {
                        selection = Set(detail.episodes.dropFirst(initial).filter { ids.contains($0.id) }.prefix(10).map(\.id))
                    }
                }.disabled(ids.isEmpty)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 56))], spacing: 10) {
                        ForEach(detail.episodes) { episode in
                            let selected = selection.contains(episode.id)
                            let enabled = ids.contains(episode.id)
                            Button {
                                if selected { selection.remove(episode.id) } else { selection.insert(episode.id) }
                            } label: {
                                Text(enabled ? "\(episode.index)" : "✓ \(episode.index)")
                                    .font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 44)
                                    .background(selected ? Color.orange : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                                    .foregroundStyle(selected ? Color.white : Color.primary)
                            }.buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.5)
                        }
                    }
                }
                Text("已下载或排队中的剧集会显示勾号。请保持应用在前台，使用蜂窝网络会消耗流量。").font(.caption).foregroundStyle(.secondary)
                Button {
                    store.enqueue(detail, ids: selection.intersection(ids), quality: quality)
                    dismiss()
                } label: {
                    Text("加入下载队列（\(selection.intersection(ids).count) 集）").frame(maxWidth: .infinity, minHeight: 35)
                }.buttonStyle(.borderedProminent).disabled(selection.isDisjoint(with: ids)).accessibilityIdentifier("download.enqueue")
            }.padding().navigationTitle("下载选集").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
                .onAppear { if detail.episodes.indices.contains(initial), ids.contains(detail.episodes[initial].id) { selection.insert(detail.episodes[initial].id) } }
        }.tint(.orange)
    }
}

struct OfflineDownloadsView: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject private var store = DownloadLibrary.shared
    @State private var removals = [SavedEpisode]()
    private var groups: [[SavedEpisode]] {
        var seen = Set<String>()
        let all = Dictionary(grouping: store.saved, by: { $0.drama.id })
        return store.saved.compactMap { e in
            seen.insert(e.drama.id).inserted ? all[e.drama.id]?.sorted { $0.episode.index < $1.episode.index } : nil
        }
    }
    var body: some View {
        List {
            if let message = store.message { Text(message).foregroundStyle(.secondary) }
            if !store.jobs.isEmpty {
                Section {
                    ForEach(store.jobs) { job in
                        HStack {
                            VStack(alignment: .leading) {
                                Text("\(job.drama.title) · 第 \(job.episode.index) 集").lineLimit(2)
                                Text(job.state).font(.caption).foregroundStyle(.secondary)
                                if job.waiting { ProgressView(value: job.fraction) }
                            }
                            Spacer()
                            Button(job.waiting ? "暂停" : (job.state == "已暂停" ? "继续" : "重试")) { store.toggle(job) }
                            Button("取消", role: .destructive) { store.cancel(job) }
                        }.buttonStyle(.borderless)
                    }
                } header: { Text("下载队列") } footer: { Text("请保持应用在前台。暂停后会从该集开头重试，已完成的分集不受影响。") }
            }
            if store.saved.isEmpty && store.jobs.isEmpty {
                Section { Label("在剧集详情或播放页的「更多」中选择下载", systemImage: "arrow.down.circle") }
            }
            ForEach(groups, id: \.first?.drama.id) { group in
                Section {
                    ForEach(group) { entry in
                        Button {
                            let episodes = group.map(\.episode)
                            let detail = DramaDetail(drama: entry.drama, episodes: episodes)
                            app.play(detail, index: group.firstIndex(where: { $0.id == entry.id }), offlineOnly: true)
                        } label: {
                            HStack {
                                Image(systemName: "play.circle.fill").foregroundStyle(.orange)
                                Text("第 \(entry.episode.index) 集").foregroundStyle(.primary)
                                Spacer()
                                Text(entry.definition + " · " + ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }.accessibilityIdentifier("download.play." + entry.id).swipeActions { Button("删除", role: .destructive) { removals = [entry] } }
                    }
                } header: {
                    HStack {
                        Text(group.first?.drama.title ?? "").lineLimit(2)
                        Spacer()
                        Button("删除整剧") { removals = group }
                    }
                }
            }
        }.navigationTitle("下载管理").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("删除选中的 \(removals.count) 集下载？", isPresented: Binding(
            get: { !removals.isEmpty }, set: { if !$0 { removals = [] } }), titleVisibility: .visible, presenting: removals) { entries in
                Button("删除下载", role: .destructive) { entries.forEach(store.remove) }
            }
    }
}
