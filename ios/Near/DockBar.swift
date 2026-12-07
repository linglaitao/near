import SwiftUI

/// 底部悬浮胶囊：四个入口共用
struct DockBar: View {

    @ObservedObject var store: AppStore
    var active: AppTab = .chat
    var onChat: () -> Void
    var openSettings: (String) -> Void

    var body: some View {
        HStack(spacing: 0) {
            tab(.chat, icon: Icon.chat, on: active == .chat) {
                onChat()
            }
            tab(.her, icon: Icon.her, on: active == .her && store.faceMode) {
                store.toggleFaceMode()
                onChat()
            }
            tab(.look, icon: Icon.look, on: false) {
                openSettings("character")
            }
            tab(.more, icon: Icon.more, on: false) {
                openSettings("home")
            }
        }
        .frame(height: Metrics.dockH)
        .background(GlassSurface(radius: 32, strength: 1.35))
        .overlay(
            RoundedRectangle(cornerRadius: 32, style: .continuous)
                .strokeBorder(Color(hex: 0xE6EAEF), lineWidth: 1)
        )
        .padding(.horizontal, Metrics.dockInset)
    }

    private func tab(_ id: AppTab, icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                if on {
                    Circle()
                        .fill(Color(hex: 0x111418))
                        .frame(width: 44, height: 44)
                }
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .regular))
                    .foregroundColor(on ? .white : Color(hex: 0x9AA1AB))
            }
            .frame(width: 54, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(GlassPressStyle())
        .frame(maxWidth: .infinity)
    }
}
