import SwiftUI

/// 底部胶囊：常亮，所有一级页面共用。系统原生液态玻璃，三个入口
struct DockBar: View {

    @ObservedObject var store: AppStore
    var active: AppTab = .chat
    var onChat: () -> Void
    var openSettings: (String) -> Void

    var body: some View {
        HStack(spacing: 0) {
            // 当前会话
            tab(icon: "bubble.left", on: active == .chat) {
                onChat()
            }

            // live2d 设置
            tab(icon: "slider.horizontal.3", on: false) {
                openSettings("character")
            }

            // 切换大小模式
            tab(icon: store.faceMode
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right",
                on: active == .her) {
                store.toggleFaceMode()
                onChat()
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
        .padding(.horizontal, Metrics.dockInset)
    }

    private func tab(icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                if on {
                    // 选中：发光的圆环透过玻璃，像一块被灯从后面照亮的小透镜
                    Circle()
                        .fill(Color.white.opacity(0.95))
                        .frame(width: 46, height: 46)
                        .overlay(
                            Circle().strokeBorder(Color.white, lineWidth: 1.5)
                        )
                        .shadow(color: Color.white.opacity(0.85), radius: 9, x: 0, y: 0)
                        .shadow(color: Color(hex: 0x16263F).opacity(0.13), radius: 5, x: 0, y: 2)
                }
                Image(systemName: icon)
                    .font(.system(size: 18, weight: on ? .semibold : .regular))
                    .foregroundColor(on ? Color(hex: 0x111418) : Color(hex: 0x9AA1AB).opacity(0.75))
            }
            .frame(maxWidth: .infinity)
            .frame(height: Metrics.dockH)
            .contentShape(Rectangle())
        }
        .buttonStyle(GlassPressStyle())
    }
}
