import SwiftUI
import Combine
import UIKit

/// 页面骨架。底栏交给系统的 TabView —— iOS 26 会给它铺成浮动胶囊，
/// 按下变成玻璃透镜、能把下面的图标放大，扔着滑也能跟手，松手才换页；
/// 往下滚还会自己收起来。这些都不用我们画。
struct RootView: View {

    @StateObject private var store = AppStore()
    @State private var tab: AppTab = .chat

    var body: some View {
        ZStack {
            tabs

            // 会话列表还是全屏盖上来，它不属于任何一个 tab
            if store.showSessions {
                SessionsView(store: store, openSettings: openSettings, close: closeSessions)
                    .transition(.move(edge: .leading))
                    .zIndex(5)
            }
        }
        .animation(.easeInOut(duration: 0.26), value: store.showSessions)
        .preferredColorScheme(.light)
        // 这里不能再 ignoresSafeArea：要让 TabView 自己算安全区，底栏位置才对
    }

    private var tabs: some View {
        Group {
            if #available(iOS 26.0, *) {
                // 往下滚就把底栏收起来，对应之前手写的 chromeHidden
                baseTabs.tabBarMinimizeBehavior(.onScrollDown)
            } else {
                baseTabs
            }
        }
    }

    private var baseTabs: some View {
        TabView(selection: $tab) {
            ChatView(store: store, openSettings: openSettings)
                .tabItem { Label("会话", systemImage: "bubble.left") }
                .tag(AppTab.chat)

            SettingsView(store: store, entry: "character", close: { tab = .chat })
                .tabItem { Label("live2d", systemImage: "slider.horizontal.3") }
                .tag(AppTab.look)

            SettingsView(store: store, entry: "home", close: { tab = .chat })
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(AppTab.more)
        }
    }

    private func openSettings(_ key: String) {
        // 角色那页归 live2d 这个 tab，其余都进设置
        tab = (key == "character") ? .look : .more
        store.showSessions = false
    }

    private func closeSessions() {
        withAnimation(.easeInOut(duration: 0.26)) {
            store.showSessions = false
        }
    }
}
