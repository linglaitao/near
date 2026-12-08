import SwiftUI

/// 底部一条通栏玻璃：三个入口 + 一个独立圆，都直接排在这块玻璃上，不再套小胶囊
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

            Button {
                if bringBackIfHidden() { return }
                store.toggleFaceMode()
                onChat()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.55))
                    Image(systemName: store.faceMode
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundColor(active == .her ? Color(hex: 0x111418) : Color(hex: 0x6E7885))
                }
                .frame(width: Metrics.dockH - 14, height: Metrics.dockH - 14)
                .contentShape(Circle())
            }
            .buttonStyle(GlassPressStyle())
        }
        .padding(.horizontal, 20)
        .frame(height: Metrics.dockH)
        .background(
            // 通栏：左右和底部都铺到屏幕边
            GlassSurface(radius: 0)
                .ignoresSafeArea(edges: [.horizontal, .bottom])
                .allowsHitTesting(false)
        )
        .padding(.bottom, 6 + Screen.bottom * 0.3)
    }

    /// 底栏沉下去的时候，第一下点击只是把它叫回来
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
                        .frame(width: 44, height: 44)
                        .shadow(color: Color.white.opacity(0.8), radius: 8)
                        .shadow(color: Color(hex: 0x16263F).opacity(0.12), radius: 4, x: 0, y: 2)
                }
                Image(systemName: icon)
                    .font(.system(size: 18, weight: on ? .semibold : .regular))
                    .foregroundColor(on ? Color(hex: 0x111418) : Color(hex: 0x9AA1AB).opacity(0.8))
            }
            .frame(width: 62, height: Metrics.dockH)
            .contentShape(Rectangle())
        }
        .buttonStyle(GlassPressStyle())
    }
}
