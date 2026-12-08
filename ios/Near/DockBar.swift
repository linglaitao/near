import SwiftUI

/// 底部：一条椭圆玻璃胶囊（会话 / live2d 设置 / 设置）+ 右边一个独立的圆（切换大小模式）
struct DockBar: View {

    @ObservedObject var store: AppStore
    var active: AppTab = .chat
    var onChat: () -> Void
    var openSettings: (String) -> Void

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                tab(icon: "bubble.left", on: active == .chat) {
                    onChat()
                }
                tab(icon: "slider.horizontal.3", on: false) {
                    openSettings("character")
                }
                tab(icon: "gearshape", on: active == .more) {
                    openSettings("home")
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: Metrics.dockH)
            .background(
                // 白底上系统玻璃太淡，压一层极薄冷白 + 一道高光边才立得住
                GlassSurface(radius: Metrics.dockH / 2, thin: false,
                             veil: 0.16, border: true)
                    .allowsHitTesting(false)
            )

            Button {
                if bringBackIfHidden() { return }
                store.toggleFaceMode()
                onChat()
            } label: {
                ZStack {
                    GlassSurface(radius: Metrics.dockH / 2, thin: false, veil: 0.16, border: true)
                        .allowsHitTesting(false)
                    Image(systemName: store.faceMode
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundColor(active == .her ? Color(hex: 0x111418) : Color(hex: 0x6E7885))
                }
                .frame(width: Metrics.dockH, height: Metrics.dockH)
                .contentShape(Circle())
            }
            .buttonStyle(GlassPressStyle())
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 6 + Screen.bottom * 0.3)
    }

    @discardableResult
    private func bringBackIfHidden() -> Bool {
        guard store.chromeHidden else { return false }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.72)) {
            store.chromeHidden = false
        }
        return true
    }

    private func tab(icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button {
            if bringBackIfHidden() { return }
            action()
        } label: {
            ZStack {
                if on {
                    Circle()
                        .fill(Color.white.opacity(0.95))
                        .frame(width: 46, height: 46)
                        .shadow(color: Color.white.opacity(0.85), radius: 9)
                        .shadow(color: Color(hex: 0x16263F).opacity(0.12), radius: 4, x: 0, y: 2)
                }
                Image(systemName: icon)
                    .font(.system(size: 19, weight: on ? .semibold : .regular))
                    .foregroundColor(on ? Color(hex: 0x111418) : Color(hex: 0x9AA1AB).opacity(0.85))
            }
            .frame(maxWidth: .infinity)
            .frame(height: Metrics.dockH)
            .contentShape(Rectangle())
        }
        .buttonStyle(GlassPressStyle())
    }
}
