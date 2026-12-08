import SwiftUI

/// 胶囊悬浮底栏：外层一块玻璃，里面四个等距 Tab，选中态是颗白色滑块，切换时滑过去
struct DockBar: View {

    @ObservedObject var store: AppStore
    var active: AppTab = .chat
    var onChat: () -> Void
    var openSettings: (String) -> Void

    @Namespace private var pillNS

    private enum Slot: String, CaseIterable {
        case chat, live2d, settings, shape

        var icon: String {
            switch self {
            case .chat:     return "bubble.left"
            case .live2d:   return "slider.horizontal.3"
            case .settings: return "gearshape"
            case .shape:    return "arrow.up.left.and.arrow.down.right"
            }
        }

        var title: String {
            switch self {
            case .chat:     return "会话"
            case .live2d:   return "live2d"
            case .settings: return "设置"
            case .shape:    return "形态"
            }
        }
    }

    private var activeSlot: Slot {
        if store.faceMode { return .shape }
        switch active {
        case .chat: return .chat
        case .her:  return .shape
        case .look: return .live2d
        case .more: return .settings
        }
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            // 多块玻璃要放进同一个容器，才共用同一片采样区，折射才对得上
            GlassEffectContainer(spacing: 10) {
                content
            }
        } else {
            content
        }
    }

    private var content: some View {
        HStack(spacing: 0) {
            ForEach(Slot.allCases, id: \.self) { slot in
                Button {
                    if bringBackIfHidden() { return }
                    handle(slot)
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
                            // 选中滑块：白色半透明，切换时滑到新位置
                            Capsule()
                                .fill(Color.white.opacity(0.92))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 5)
                                .shadow(color: Color.white.opacity(0.7), radius: 8)
                                .shadow(color: Color(hex: 0x16263F).opacity(0.10), radius: 4, x: 0, y: 2)
                                .matchedGeometryEffect(id: "selectionPill", in: pillNS)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(GlassPressStyle())
            }
        }
        .frame(height: Metrics.dockH)
        .background(
            GlassSurface(radius: Metrics.dockH / 2, thin: false, veil: 0.14, border: true)
                .allowsHitTesting(false)
        )
        .padding(.horizontal, 20)
        .padding(.bottom, 6 + Screen.bottom * 0.3)
        .animation(.spring(response: 0.38, dampingFraction: 0.72), value: activeSlot)
    }

    private func handle(_ slot: Slot) {
        switch slot {
        case .chat:
            onChat()
        case .live2d:
            openSettings("character")
        case .settings:
            openSettings("home")
        case .shape:
            store.toggleFaceMode()
            onChat()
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
