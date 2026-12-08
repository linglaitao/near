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
        if #available(iOS 26.0, *) {
            // 底栏自己这几块玻璃互相要靠得上，缩在一个小容器里
            GlassEffectContainer(spacing: 10) {
                content
            }
        } else {
            content
        }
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
                GlassSurface(radius: Metrics.dockH / 2, thin: false, veil: 0.14, border: true)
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
                    GlassSurface(radius: Metrics.dockH / 2, thin: false, veil: 0.14, border: true)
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
        .padding(.horizontal, 20)
        .padding(.bottom, 6 + Screen.bottom * 0.3)
        .animation(.spring(response: 0.38, dampingFraction: 0.72), value: activeSlot)
        .animation(.spring(response: 0.34, dampingFraction: 0.8), value: store.faceMode)
    }

    private func tabButton(_ slot: Slot) -> some View {
        Button {
            if bringBackIfHidden() { return }
            select(slot)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: slot.icon)
                    .font(.system(size: 19, weight: activeSlot == slot ? .semibold : .regular))
                Text(slot.title)
                    .font(.system(size: 10, weight: activeSlot == slot ? .semibold : .regular))
            }
            .foregroundColor(activeSlot == slot ? Color(hex: 0x111418) : Color(hex: 0x8E96A1))
            .frame(maxWidth: .infinity)
            .frame(height: Metrics.dockH)
            .background {
                if activeSlot == slot {
                    Capsule()
                        .fill(Color.white.opacity(0.9))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 4)
                        .shadow(color: Color.white.opacity(0.75), radius: 8)
                        .shadow(color: Color(hex: 0x16263F).opacity(0.10), radius: 4, x: 0, y: 2)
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
