import SwiftUI
import Combine
import UIKit

struct RootView: View {

    @StateObject private var store = AppStore()
    @State private var showSettings = false
    @State private var settingsEntry = "home"
    @State private var settingsDepth = 1
    @State private var kbHeight: CGFloat = 0

    private var activeTab: AppTab {
        if showSettings { return .more }
        if store.showSessions { return .chat }
        return store.faceMode ? .her : .chat
    }

    /// 一级页面常亮；进了二级页面（设置里的子页）就收起来
    private var dockVisible: Bool {
        guard kbHeight == 0 else { return false }
        if store.sheetOpen { return false }
        if showSettings && settingsDepth > 1 { return false }
        return true
    }

    var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                // 顶层一个容器罩住全部：聊天页的输入条、底栏、状态胶囊才共享同一片采样区
                GlassEffectContainer(spacing: 20) {
                    rootContent
                }
            } else {
                rootContent
            }
        }
        .animation(.easeInOut(duration: 0.26), value: showSettings)
        .animation(.easeInOut(duration: 0.26), value: store.showSessions)
        .preferredColorScheme(.light)
        .ignoresSafeArea()
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let h = max(0, Screen.height - frame.origin.y)
            withAnimation(.easeOut(duration: 0.22)) {
                kbHeight = h > 40 ? h : 0
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.easeOut(duration: 0.22)) {
                kbHeight = 0
            }
        }
    }

    private var rootContent: some View {
        ZStack {
            ChatView(store: store, openSettings: openSettings)
                .zIndex(0)

            if store.showSessions {
                SessionsView(store: store, openSettings: openSettings, close: closeSessions)
                    .transition(.move(edge: .leading))
                    .zIndex(1)
            }

            if showSettings {
                SettingsView(store: store, entry: settingsEntry, close: closeSettings,
                             onDepthChange: { settingsDepth = $0 })
                    .id(settingsEntry)
                    .transition(.move(edge: .trailing))
                    .zIndex(2)
            }

            // 常亮的那条：一级页面都在，点它就换页
            DockBar(
                store: store,
                active: activeTab,
                onChat: backToChat,
                openSettings: openSettings
            )
            .frame(maxHeight: .infinity, alignment: .bottom)
            // 贴着底下走，只留一点点让 home indicator 不打架
            .padding(.bottom, 6 + Screen.bottom * 0.3)
            .opacity(dockVisible ? (store.chromeHidden ? 0 : 1) : 0)
            .offset(y: dockVisible ? (store.chromeHidden ? 110 : 0) : 40)
            .scaleEffect(store.chromeHidden ? 0.95 : 1, anchor: .bottom)
            // 沉下去的时候仍然能点：点一下就把它们叫回来，别让人以为坏了
            .allowsHitTesting(dockVisible)
            .animation(.easeInOut(duration: 0.24), value: dockVisible)
            .zIndex(10)
        }
    }

    private func openSettings(_ key: String) {
        settingsEntry = key
        settingsDepth = 1
        withAnimation(.easeInOut(duration: 0.26)) {
            showSettings = true
            store.showSessions = false
        }
    }

    private func closeSettings() {
        withAnimation(.easeInOut(duration: 0.26)) {
            showSettings = false
        }
    }

    private func closeSessions() {
        withAnimation(.easeInOut(duration: 0.26)) {
            store.showSessions = false
        }
    }

    private func backToChat() {
        withAnimation(.easeInOut(duration: 0.26)) {
            showSettings = false
            store.showSessions = false
        }
    }
}
