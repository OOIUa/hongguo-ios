// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

@main @MainActor
struct HongguoTVApp: App {
    @StateObject private var store = Store()
    @Environment(\.scenePhase) private var scene

    private var checking: Bool {
        #if DEBUG
        return TVLiveCheck.isRequested
        #else
        return false
        #endif
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                if checking {
                    ProgressView("正在检查搜索、封面和剧集目录…")
                } else if Store.reelsOnly {
                    ShowScreen(card: TestReel.card)
                } else {
                    TabView {
                        HomeScreen().id(store.account.guessOwner).tabItem { Label("首页", systemImage: "house.fill") }
                        Charts().tabItem { Label("榜单", systemImage: "chart.bar.fill") }
                        SearchScreen().tabItem { Label("搜索", systemImage: "magnifyingglass") }
                        ShelfScreen().tabItem { Label("片单", systemImage: "rectangle.stack.fill") }
                        SettingsScreen().tabItem { Label("设置", systemImage: "gearshape.fill") }
                    }
                    .navigationDestination(for: Drama.self) { ShowScreen(card: $0) }
                }
            }
            .environmentObject(store)
            .preferredColorScheme(.dark)
            .task {
                guard !Store.reelsOnly else { return }
                #if DEBUG
                if await TVLiveCheck.runIfRequested() { return }
                #endif
                AccountService.shared.setAppActive(scene == .active)
                await AccountService.shared.restoreAtLaunch()
            }
            .onChange(of: scene) { _, phase in
                guard !checking else { return }
                if !Store.reelsOnly { AccountService.shared.setAppActive(phase == .active) }
                if phase != .active { store.library.flush() }
            }
        }
    }
}
