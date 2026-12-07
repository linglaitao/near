import SwiftUI

struct RootView: View {

    @StateObject private var store = AppStore()
    @State private var showSettings = false
    @State private var settingsEntry = "home"

    var body: some View {
        ZStack {
            ChatView(store: store, openSettings: openSettings)
                .zIndex(0)

            if store.showSessions {
                SessionsView(store: store, openSettings: openSettings, close: closeSessions)
                    .transition(.move(edge: .leading))
                    .zIndex(1)
            }

            if showSettings {
                SettingsView(store: store, entry: settingsEntry, close: closeSettings)
                    .id(settingsEntry)
                    .transition(.move(edge: .trailing))
                    .zIndex(2)
            }
        }
        .animation(.easeInOut(duration: 0.26), value: showSettings)
        .animation(.easeInOut(duration: 0.26), value: store.showSessions)
        .preferredColorScheme(.light)
    }

    private func openSettings(_ key: String) {
        settingsEntry = key
        withAnimation(.easeInOut(duration: 0.26)) {
            showSettings = true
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
}
