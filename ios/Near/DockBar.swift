import SwiftUI

/// 底部胶囊：常亮，所有页面共用。选中是白色凸起那种，不是黑底也不是灰块
struct DockBar: View {

    @ObservedObject var store: AppStore
    var active: AppTab = .chat
    var onChat: () -> Void
    var openSettings: (String) -> Void

    var body: some View {
        HStack(spacing: 0) {
            tab(icon: Icon.chat, on: active == .chat) {
                onChat()
            }
            tab(icon: Icon.her, on: active == .her) {
                // 来回都能切：大点小、小点回大
                store.toggleFaceMode()
                onChat()
            }
            tab(icon: Icon.look, on: false) {
                openSettings("character")
            }
            tab(icon: Icon.more, on: active == .more) {
                openSettings("home")
            }
        }
        .frame(height: Metrics.dockH)
        .background(GlassSurface(radius: Metrics.dockH / 2, strength: 1.1).allowsHitTesting(false))
        .overlay(
            Capsule()
                .strokeBorder(Color(hex: 0xE6EAEF).opacity(0.55), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .padding(.horizontal, Metrics.dockInset)
    }

    private func tab(icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                if on {
                    Capsule()
                        .fill(Color.white)
                        .frame(width: 60, height: 42)
                        .shadow(color: Color(hex: 0x183050).opacity(0.10), radius: 7, x: 0, y: 2)
                }
                Image(systemName: icon)
                    .font(.system(size: 17, weight: on ? .semibold : .regular))
                    .foregroundColor(on ? Color(hex: 0x111418) : Color(hex: 0x9AA1AB))
            }
            .frame(height: 44)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(GlassPressStyle())
    }
}
