import SwiftUI

/// 底部：一条玻璃胶囊（会话 / live2d 设置）+ 旁边一个独立的圆形按钮（切换大小模式）
/// 就是抖音那种排法——胶囊是两个入口，切换形态那个单独浮着
struct DockBar: View {

    @ObservedObject var store: AppStore
    var active: AppTab = .chat
    var onChat: () -> Void
    var openSettings: (String) -> Void

    var body: some View {
        HStack(spacing: 10) {
            // 胶囊：三个入口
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
            .frame(height: Metrics.dockH)
            .background(
                GlassSurface(radius: Metrics.dockH / 2, strength: 1.1)
                    .allowsHitTesting(false)
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color(hex: 0xE6EAEF).opacity(0.5), lineWidth: 1)
                    .allowsHitTesting(false)
            )

            // 单独的圆：切换大小模式
            Button {
                store.toggleFaceMode()
                onChat()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.clear)
                        .background(
                            GlassSurface(radius: Metrics.dockH / 2, strength: 1.15)
                                .allowsHitTesting(false)
                        )
                    Image(systemName: store.faceMode
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundColor(active == .her ? Color(hex: 0x111418) : Color(hex: 0x6E7885))
                }
                .frame(width: Metrics.dockH, height: Metrics.dockH)
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.7), lineWidth: 1)
                        .allowsHitTesting(false)
                )
            }
            .buttonStyle(GlassPressStyle())
        }
        .padding(.horizontal, Metrics.dockInset)
    }

    private func tab(icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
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
