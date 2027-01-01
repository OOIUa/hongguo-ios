// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct ShelfScreen: View {
    @EnvironmentObject private var store: Store
    @State private var favorites = false

    var body: some View {
        ZStack {
            Backdrop()
            VStack(alignment: .leading, spacing: 28) {
                HStack(spacing: 30) {
                    Text("我的片单").font(.title.bold())
                    if store.owner != nil { Text("本机与账号").font(.caption).foregroundStyle(Palette.peach) }
                    Spacer()
                    Button {
                        favorites = false
                    } label: {
                        Label("观看记录 \(store.history.count)", systemImage: favorites ? "clock" : "checkmark.circle.fill")
                    }
                    .buttonStyle(TVButtonStyle(selected: !favorites))
                    .accessibilityAddTraits(favorites ? [] : .isSelected)
                    Button {
                        favorites = true
                    } label: {
                        Label("收藏 \(store.favorites.count)", systemImage: favorites ? "checkmark.circle.fill" : "heart")
                    }
                    .buttonStyle(TVButtonStyle(selected: favorites))
                    .accessibilityAddTraits(favorites ? .isSelected : [])
                }.focusSection()
                if let warning = store.warning { Text(warning).foregroundStyle(Palette.peach) }
                if favorites ? store.favorites.isEmpty : store.history.isEmpty {
                    MessagePanel(title: favorites ? "还没有收藏" : "还没有观看记录",
                                 message: favorites ? "在剧集详情里选择「收藏」，就能在这里找到它。" : "播放后会在这台 Apple TV 上记住你的进度。")
                } else {
                    ScrollView {
                        if favorites { CardGrid(cards: store.favorites) }
                        else { CardGrid(cards: store.history.map(\.drama), history: store.history) }
                    }.focusSection()
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 34).padding(.top, 38)
        }
    }
}

struct SettingsScreen: View {
    @EnvironmentObject private var store: Store
    @State private var confirming = false
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    var body: some View {
        ZStack {
            Backdrop()
            HStack(alignment: .top, spacing: 100) {
                VStack(alignment: .leading, spacing: 32) {
                    Wordmark()
                    Text("播放设置").font(.system(size: 60, weight: .heavy))
                    Text("登录后可在片单查看云端收藏和历史。进度上传默认关闭。本机记录和登录缓存可能被 tvOS 清理。优先加载当前集，再按顺序缓存后续整集。缓存会占用额外流量和空间，系统可自动清理。画质增强默认关闭。「清晰增强」在原尺寸下减轻噪点、色块并增强细节。提前处理仅增强已缓存的后续剧集，来不及时播放原片。智能补帧仅支持提前处理。播放时可在「画质与缓存」开关增强状态显示。")
                        .font(.system(size: 29)).foregroundStyle(Palette.secondary).lineSpacing(9).fixedSize(horizontal: false, vertical: true)
                    Text("有个果 TV   /   \(version)  ·  非官方客户端")
                        .font(.system(size: 22)).foregroundStyle(Palette.secondary)
                    if let message = store.warning { Text(message).foregroundStyle(Palette.peach) }
                }
                .frame(maxWidth: 650, alignment: .leading).padding(.top, 34)
                SettingsRows {
                    NavigationLink { TVAccountScreen() } label: {
                        HStack {
                            Text("红果账号")
                            Spacer()
                            Text(store.account.authenticated ? store.account.nickname : store.account.state)
                                .lineLimit(1).font(.system(size: 26, weight: .medium))
                        }
                    }
                    Toggle("自动连播下一集", isOn: $store.autoNext)
                    Button {
                        if !store.preloadNext { store.preloadDepth = 1; store.preloadNext = true }
                        else if store.preloadDepth >= EpisodePreloadDepth.maximum { store.preloadNext = false }
                        else { store.preloadDepth += 1 }
                    } label: {
                        HStack {
                            Text("提前缓存")
                            Spacer()
                            Text(store.preloadNext ? "后 \(store.preloadDepth) 集" : "关闭")
                        }
                    }
                    Button {
                        let options = EnhancementMode.available
                        let index = options.firstIndex(of: store.enhancement.mode) ?? 0
                        store.enhancement.mode = options[(index + 1) % options.count]
                    } label: {
                        HStack { Text("画质增强"); Spacer(); Text(store.enhancement.mode.title) }
                    }
                    if store.enhancement.mode != .original, EnhancementTiming.canExport {
                        if store.enhancement.mode != .smooth {
                            Button {
                                store.enhancement.timing = store.enhancement.timing == .ahead ? .realtime : .ahead
                            } label: {
                                HStack { Text("增强时机"); Spacer(); Text(store.enhancement.timing.title) }
                            }
                        }
                        if store.enhancement.preparesFiles {
                            Button {
                                if !store.preloadNext { store.preloadNext = true }
                                else { store.enhancement.jobs = store.enhancement.jobs == 1 ? 2 : 1 }
                            } label: {
                                HStack {
                                    Text("提前处理")
                                    Spacer()
                                    Text(!store.preloadNext ? "点击开启缓存" : (store.enhancement.jobs == 1 ? "单路" : "双路（实验）"))
                                }
                            }
                        }
                    }
                    if EnhancementTiming.canExport {
                        NavigationLink("增强测速") { EnhancementBenchmark() }
                    }
                    NavigationLink("本机 AI 超分能力") { UpscaleCapabilities() }
                    Button {
                        let options = PlaybackQuality.options
                        let index = options.firstIndex(of: store.playbackQuality) ?? 0
                        store.playbackQuality = options[(index + 1) % options.count]
                    } label: {
                        HStack { Text("默认清晰度"); Spacer(); Text(PlaybackQuality.label(store.playbackQuality)) }
                    }
                    Button {
                        let presets = PlaybackSpeed.presets
                        let i = presets.firstIndex(of: store.speed) ?? 1
                        store.speed = presets[(i + 1) % presets.count]
                    } label: {
                        HStack { Text("默认倍速"); Spacer(); Text(PlaybackSpeed.label(store.speed)) }
                    }
                    Toggle("等比铺满（可能裁切画面）", isOn: $store.crop)
                    NavigationLink("本机横竖屏测试", value: TestReel.card)
                    Button("清空观看记录", role: .destructive) { confirming = true }.disabled(store.history.isEmpty)
                    NavigationLink("开源许可与致谢") { Notices() }
                }
                .frame(maxWidth: 850)
            }
            .padding(.top, 40)
            .alert("清空这台 Apple TV 的观看记录？", isPresented: $confirming) {
                Button("取消", role: .cancel) {}
                Button("清空", role: .destructive) { store.clearHistory() }
            } message: { Text("仅清空当前片单的本机观看记录，不会删除云端记录或收藏。") }
        }
    }
}

// A native List can apply its own focus background on top of the button's
// colors. Use a single row style with space for focus magnification instead.
private struct SettingsRows<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(spacing: 18) { content }
                .buttonStyle(TVButtonStyle(row: true))
                .toggleStyle(TVSwitchStyle())
                .padding(22)
        }
        .focusSection()
    }
}

private struct Notices: View {
    private let pages = ["TV-Notice", "GPL-3.0", "hongguo-web-MIT", "ThirdPartyNotices"]
    var body: some View {
        SettingsRows {
            ForEach(pages, id: \.self) { resource in
                NavigationLink(resource) {
                    if let url = Bundle.main.url(forResource: resource, withExtension: "txt"),
                       let contents = try? String(contentsOf: url, encoding: .utf8) {
                        ScrollView {
                            Text(contents).font(.system(size: 26)).frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(55)
                        }.focusable()
                    } else { Text("文件未随此版本打包。") }
                }
            }
        }
    }
}
