// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AVKit
import UIKit

/// Settings page backed by the hotd0g sandbox escape. Grants the Media root through
/// siriactionsd + PhotosFileProvider, then lists and opens photo/video originals.
struct PhotosSandboxView: View {
    @EnvironmentObject private var model: AppModel
    @State private var phase: Phase = .idle
    @State private var files: [Hotd0gPhoto] = []
    @State private var statusText = ""
    @State private var preview: PreviewItem?
    @State private var isPreparingPreview = false

    private enum Phase: Equatable {
        case idle, working, granted, failed
    }

    private struct PreviewItem: Identifiable {
        let id = UUID()
        let name: String
        let url: URL
        let isVideo: Bool
    }

    var body: some View {
        Form {
            Section {
                Button {
                    Task { await run() }
                } label: {
                    HStack {
                        Image(systemName: "photo.on.rectangle.angled")
                        Text(phase == .working ? "正在获取授权…" : "获取相册访问")
                        Spacer()
                        if phase == .working { ProgressView() }
                    }
                }
                .disabled(phase == .working)
                .accessibilityIdentifier("photos.grant")

                Button {
                    Task { await diagnose() }
                } label: {
                    HStack {
                        Image(systemName: "stethoscope")
                        Text("运行诊断")
                        Spacer()
                        if phase == .working { ProgressView() }
                    }
                }
                .disabled(phase == .working)
                .accessibilityIdentifier("photos.diagnose")

                if !statusText.isEmpty {
                    Text(statusText)
                        .font(.footnote)
                        .foregroundStyle(model.appearance.muted)
                        .textSelection(.enabled)
                }
            } header: {
                Text("沙盒扩展")
            } footer: {
                Text("通过 siriactionsd 的 XPC 接口解析伪造书签，再用 PhotosFileProvider 的路径穿越拿到 /private/var/mobile/Media。仅以 mobile 用户权限运行，读不到钥匙串与受 TCC 保护的数据。")
            }

            if !files.isEmpty {
                Section {
                    ForEach(files) { item in
                        Button {
                            open(item)
                        } label: {
                            HStack(spacing: 10) {
                                PhotoThumbnailView(path: item.path)
                                    .frame(width: 44, height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(item.name)
                                            .lineLimit(1)
                                        if !item.sourceLabel.isEmpty {
                                            Text(item.sourceLabel)
                                                .font(.caption2.weight(.medium))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(model.appearance.soft, in: Capsule())
                                                .foregroundStyle(model.appearance.muted)
                                        }
                                    }
                                    Text(item.relativeName)
                                        .font(.caption2)
                                        .foregroundStyle(model.appearance.muted)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("相册文件（\(files.count) / 最多 \(Hotd0g.photoLimit)）")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .appBackground(model.appearance)
        .tint(model.appearance.accent)
        .navigationTitle("相册访问")
        .navigationBarTitleDisplayMode(.inline)
        .secondaryPage()
        .fullScreenCover(item: $preview) { item in
            previewScreen(item)
        }
    }

    private func previewScreen(_ item: PreviewItem) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 12) {
                HStack {
                    Text(item.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    Button("关闭") { preview = nil }
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                if item.isVideo {
                    VideoPreviewView(url: item.url)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let image = UIImage(contentsOfFile: item.url.path) {
                    ScrollView([.horizontal, .vertical]) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "photo")
                            .font(.largeTitle)
                        Text("无法显示")
                            .font(.headline)
                        Text("文件读取失败")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onDisappear { try? FileManager.default.removeItem(at: item.url) }
    }

    /// Runs the whole chain off the main thread: connect, grant, list originals under
    /// DCIM with hidden items first (capped at 200).
    @MainActor
    private func run() async {
        phase = .working
        statusText = "正在连接 siriactionsd…"
        isPreparingPreview = false
        let result: (grant: Hotd0gGrant, photos: [Hotd0gPhoto]) =
            await Task.detached(priority: .userInitiated) {
                let conn = Hotd0g.connect()
                guard conn.ok else {
                    let g = Hotd0gGrant(ok: false, route: "XPC", resolvedPath: "",
                                        tokenClass: "none", detail: "控制调用无响应：\(conn.control)")
                    return (g, [])
                }
                let grant = Hotd0g.grantPhotosLibrary()
                guard grant.ok else { return (grant, []) }
                return (grant, Hotd0g.listPhotos())
            }.value

        phase = result.grant.ok ? .granted : .failed
        statusText = result.grant.summary
        if result.grant.ok {
            files = result.photos
            if files.isEmpty { statusText += "\n已获授权，但 DCIM 下未找到图片或视频。" }
        }
        isPreparingPreview = false
    }

    private func diagnose() async {
        phase = .working
        statusText = "正在诊断…"
        let report: String = await Task.detached(priority: .userInitiated) {
            Hotd0g.diagnose()
        }.value
        statusText = report
        phase = .idle
    }

    private func open(_ item: Hotd0gPhoto) {
        isPreparingPreview = true
        Task {
            guard let original = item.originalPath else {
                statusText = "原片未下载，无法查看：\(item.name)"
                isPreparingPreview = false
                return
            }
            let exists: Bool = await Task.detached(priority: .userInitiated) { Hotd0g.hasOriginal(item) }.value
            guard exists else {
                statusText = "原片未下载，无法查看：\(item.name)"
                isPreparingPreview = false
                return
            }
            let local: String? = await Task.detached(priority: .userInitiated) {
                Hotd0g.copyToAppDocuments(original)
            }.value
            guard let local else {
                statusText = "原片读取失败：\(item.name)"
                isPreparingPreview = false
                return
            }
            isPreparingPreview = false
            preview = PreviewItem(name: item.name,
                                  url: URL(fileURLWithPath: local),
                                  isVideo: Hotd0g.isVideoPath(original))
        }
    }
}

/// Lazily loads a thumbnail from the Media path for one list row.
private struct PhotoThumbnailView: View {
    let path: String
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.secondary.opacity(0.12))
        .task(id: path) {
            guard image == nil, path.contains("/Thumbnails/"), Hotd0g.isPreviewImagePath(path) else { return }
            let data = await Task.detached(priority: .utility) { Hotd0g.thumbnailData(path) }.value
            if let data, let ui = UIImage(data: data) { image = ui }
        }
    }
}

/// Minimal AVPlayer-backed video view for previewing copied movie files.
private struct VideoPreviewView: View {
    let url: URL

    var body: some View {
        PlayerContainerViewWrapper(url: url)
    }
}

private struct PlayerContainerViewWrapper: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        uiView.play(url: url)
    }
}

private final class PlayerContainerView: UIView {
    private let playerLayer = AVPlayerLayer()
    private var player: AVPlayer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspect
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }

    func play(url: URL) {
        guard player == nil else { return }
        let p = AVPlayer(url: url)
        player = p
        playerLayer.player = p
        p.play()
    }
}
