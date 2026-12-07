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
        .frame(height: 58)
        .background(GlassSurface(radius: 29, strength: 1.35))
        .overlay(
            RoundedRectangle(cornerRadius: 29, style: .continuous)
                .strokeBorder(Color(hex: 0xE6EAEF), lineWidth: 1)
        )
        .padding(.horizontal, Metrics.dockInset)
    }

    private func tab(_ id: AppTab, icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                if on {
                    // 照微信那套：选中的是浅灰圆角块，不是黑底
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(hex: 0xEFEFF2))
                        .frame(width: 50, height: 40)
                }
                Image(systemName: icon)
                    .font(.system(size: 17, weight: on ? .medium : .regular))
                    .foregroundColor(on ? Color(hex: 0x111418) : Color(hex: 0x9AA1AB))
            }
            .frame(width: 54, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(GlassPressStyle())
        .frame(maxWidth: .infinity)
    }
}
