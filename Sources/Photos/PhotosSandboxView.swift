// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AVKit
import UIKit

/// Settings page backed by the hotd0g sandbox escape. Grants the Media root through
/// siriactionsd + PhotosFileProvider, then lists and opens photo/video files.
struct PhotosSandboxView: View {
    @EnvironmentObject private var model: AppModel
    @State private var phase: Phase = .idle
    @State private var files: [String] = []
    @State private var statusText = ""
    @State private var preview: PreviewItem?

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
                    ForEach(files, id: \.self) { path in
                        Button {
                            open(path)
                        } label: {
                            HStack {
                                Image(systemName: fileIcon(path))
                                    .foregroundStyle(model.appearance.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text((path as NSString).lastPathComponent)
                                        .lineLimit(1)
                                    Text(relativeName(path))
                                        .font(.caption2)
                                        .foregroundStyle(model.appearance.muted)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("相册文件（\(files.count)）")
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
                    }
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

    /// Runs the whole chain off the main thread: connect, grant, list. Files are copied
    /// into the app container lazily when tapped (videos can be very large).
    @MainActor
    private func run() async {
        phase = .working
        statusText = "正在连接 siriactionsd…"
        let result: (grant: Hotd0gGrant, files: [String]) =
            await Task.detached(priority: .userInitiated) {
                let conn = Hotd0g.connect()
                guard conn.ok else {
                    let g = Hotd0gGrant(ok: false, route: "XPC", resolvedPath: "",
                                        tokenClass: "none", detail: "控制调用无响应：\(conn.control)")
                    return (g, [])
                }
                let grant = Hotd0g.grantPhotosLibrary()
                guard grant.ok else { return (grant, []) }
                let paths = Hotd0g.photoFiles(in: Hotd0g.mediaRoot)
                return (grant, paths)
            }.value

        statusText = result.grant.summary
        if result.grant.ok {
            files = result.files
            phase = .granted
            if files.isEmpty { statusText += "\n已获授权，但未找到图片或视频文件。" }
        } else {
            phase = .failed
        }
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

    private func open(_ path: String) {
        statusText = "正在读取 \((path as NSString).lastPathComponent)…"
        Task {
            let local: String? = await Task.detached(priority: .userInitiated) {
                Hotd0g.copyToAppDocuments(path)
            }.value
            guard let local else {
                statusText = "读取失败：\(path)"
                return
            }
            let ext = (path as NSString).pathExtension.lowercased()
            let isVideo = ["mov", "mp4", "m4v", "avi", "mkv", "3gp"].contains(ext)
            preview = PreviewItem(name: (path as NSString).lastPathComponent,
                                  url: URL(fileURLWithPath: local), isVideo: isVideo)
        }
    }

    private func relativeName(_ path: String) -> String {
        path.replacingOccurrences(of: Hotd0g.mediaRoot + "/", with: "")
    }

    private func fileIcon(_ path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        if ["mov", "mp4", "m4v", "avi", "mkv", "3gp"].contains(ext) { return "video.fill" }
        return "photo.fill"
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
