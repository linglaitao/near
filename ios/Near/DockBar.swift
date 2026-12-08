import SwiftUI

/// 胶囊悬浮底栏：胶囊里三个 Tab（会话 / live2d / 设置），形态那个单独做一个圆按钮
struct DockBar: View {

    @ObservedObject var store: AppStore
    var active: AppTab = .chat
    var onChat: () -> Void
    var openSettings: (String) -> Void

    @Namespace private var pillNS

    private enum Slot: String, CaseIterable {
        case chat, live2d, settings

        var icon: String {
            switch self {
            case .chat:     return "bubble.left"
            case .live2d:   return "slider.horizontal.3"
            case .settings: return "gearshape"
            }
        }

        var title: String {
            switch self {
            case .chat:     return "会话"
            case .live2d:   return "live2d"
            case .settings: return "设置"
            }
        }
    }

    /// 当前选中哪个 Tab；小形态时三个都不选中
    private var activeSlot: Slot? {
        if store.faceMode { return nil }
        switch active {
        case .chat: return .chat
        case .look: return .live2d
        case .more: return .settings
        case .her:  return nil
        }
    }

    var body: some View {
        // 别用 GlassEffectContainer：相邻玻璃会自动融成一坨（metaball 那种黏连），
        // 底栏、形态圆、输入条挨得近就全粘一起了。各块独立，边界才干净。
        content
    }

    private var content: some View {
        HStack(spacing: 10) {
            // 胶囊：三个等距 Tab
            HStack(spacing: 0) {
                ForEach(Slot.allCases, id: \.self) { slot in
                    tabButton(slot)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: Metrics.dockH)
            .background(
                GlassSurface(radius: Metrics.dockH / 2, thin: false, veil: 0, border: true)
                    .allowsHitTesting(false)
            )
            // 手指在胶囊上滑：滑到哪个图标就切到哪个，选中滑块跟着走
            .overlay(
                GeometryReader { geo in
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { v in
                                    let count = CGFloat(Slot.allCases.count)
                                    let step = geo.size.width / count
                                    let idx = min(Slot.allCases.count - 1,
                                                  max(0, Int(v.location.x / max(1, step))))
                                    let slot = Slot.allCases[idx]
                                    if activeSlot != slot { select(slot) }
                                }
                        )
                }
            )

            // 单独的圆：切换大小模式
            Button {
                if bringBackIfHidden() { return }
                store.toggleFaceMode()
                onChat()
            } label: {
                ZStack {
                    GlassSurface(radius: Metrics.dockH / 2, thin: false, veil: 0, border: true)
                        .allowsHitTesting(false)
                    Image(systemName: store.faceMode
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundColor(store.faceMode ? Color(hex: 0x111418) : Color(hex: 0x6E7885))
                }
                .frame(width: Metrics.dockH, height: Metrics.dockH)
                .overlay(
                    Circle()
                        .strokeBorder(store.faceMode ? Color.white.opacity(0.8) : Color.clear,
                                      lineWidth: 1)
                        .allowsHitTesting(false)
                )
                .contentShape(Circle())
            }
            .buttonStyle(GlassPressStyle())
        }
        // 和输入条左右对齐：那边是 20，这边整体含右侧形态圆，往外放一点才是同一条边
        .padding(.horizontal, 17)
        .padding(.bottom, 6 + Screen.bottom * 0.3)
        .animation(.spring(response: 0.38, dampingFraction: 0.72), value: activeSlot)
        .animation(.spring(response: 0.34, dampingFraction: 0.8), value: store.faceMode)
    }

    private func tabButton(_ slot: Slot) -> some View {
        Button {
            if bringBackIfHidden() { return }
            select(slot)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: slot.icon)
                    .font(.system(size: 18, weight: activeSlot == slot ? .semibold : .regular))
                Text(slot.title)
                    .font(.system(size: 10, weight: activeSlot == slot ? .semibold : .regular))
            }
            .foregroundColor(activeSlot == slot ? Color(hex: 0x111418) : Color(hex: 0x6E7885))
            .frame(maxWidth: .infinity)
            .frame(height: Metrics.dockH)
            .background {
                if activeSlot == slot {
                    // 白色压在白色上根本分不出，得给它自己的边和阴影，才看得出是「凸起的那颗」
                    Capsule()
                        .fill(Color.white)
                        .overlay {
                            // 边贴在胶囊自己的轮廓上，别再缩一圈
                            Capsule().strokeBorder(Color.black.opacity(0.06), lineWidth: 1)
                        }
                        .shadow(color: Color(hex: 0x16263F).opacity(0.18), radius: 6, x: 0, y: 3)
                        .shadow(color: Color(hex: 0x16263F).opacity(0.06), radius: 1, x: 0, y: 1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        // 放在最后：匹配的是内缩之后真正画出来的那颗
                        .matchedGeometryEffect(id: "selectionPill", in: pillNS)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(GlassPressStyle())
    }

    private func select(_ slot: Slot) {
        switch slot {
        case .chat:     onChat()
        case .live2d:   openSettings("character")
        case .settings: openSettings("home")
        }
    }

    @discardableResult
    private func bringBackIfHidden() -> Bool {
        guard store.chromeHidden else { return false }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.72)) {
            store.chromeHidden = false
        }
        return true
    }
}
