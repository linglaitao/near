import SwiftUI

/// 胶囊悬浮底栏：照苹果 Floating Capsule Tab Bar 的做法。
/// 一颗玻璃胶囊里塞三个图标，选中那颗背后是一块白色玻璃；
/// 手指按下去那块会鼓一点，能在胶囊上随便滑着跟手，松开才真的跳页面。
struct DockBar: View {

    @ObservedObject var store: AppStore
    var active: AppTab = .chat
    var onChat: () -> Void
    var openSettings: (String) -> Void

    /// 手指现在在胶囊里的横坐标，松手就清空
    @State private var dragX: CGFloat? = nil
    /// 胶囊实际宽度，手势里要用
    @State private var pillW: CGFloat = 0
    /// 按着的时候整块鼓一点
    @State private var pressed = false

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

        var index: CGFloat {
            CGFloat(Slot.allCases.firstIndex(of: self) ?? 0)
        }
    }

    private var count: Int { Slot.allCases.count }

    /// 当前选中哪个 Tab；圆脸形态时三个都不选中
    private var activeSlot: Slot? {
        if store.faceMode { return nil }
        switch active {
        case .chat: return .chat
        case .look: return .live2d
        case .more: return .settings
        case .her:  return nil
        }
    }

    /// 滑块停在第几格。拖动时是小数，所以能一路跟着手指滑
    private var indicator: CGFloat {
        guard let x = dragX, pillW > 0 else {
            return activeSlot?.index ?? 0
        }
        let step = pillW / CGFloat(count)
        return min(CGFloat(count - 1), max(0, (x - step / 2) / step))
    }

    var body: some View {
        HStack(spacing: 10) {
            pill
            morphButton
        }
        // 和输入条同一条竖线
        .padding(.horizontal, 17)
        .padding(.bottom, 6 + Screen.bottom * 0.3)
        .animation(.spring(response: 0.38, dampingFraction: 0.78), value: activeSlot)
        .animation(.spring(response: 0.34, dampingFraction: 0.8), value: store.faceMode)
    }

    // MARK: - 胶囊

    private var pill: some View {
        GeometryReader { geo in
            let step = geo.size.width / CGFloat(count)

            ZStack(alignment: .leading) {
                GlassSurface(radius: Metrics.dockH / 2, thin: false, veil: 0, border: true)
                    .allowsHitTesting(false)

                // 跟着手指走的那颗。按住或滑动时鼓起来一点，松手缩回去
                Capsule()
                    .fill(Color.white)
                    .overlay {
                        Capsule().strokeBorder(Color.black.opacity(0.06), lineWidth: 1)
                    }
                    .shadow(color: Color(hex: 0x16263F).opacity(0.18), radius: 6, x: 0, y: 3)
                    .shadow(color: Color(hex: 0x16263F).opacity(0.06), radius: 1, x: 0, y: 1)
                    .frame(width: max(1, step - 12), height: Metrics.dockH - 10)
                    .scaleEffect(dragX == nil && !pressed ? 1 : 1.06, anchor: .center)
                    .offset(x: 6 + step * indicator)
                    // 拖动时别加动画，不然会拖成一条尾巴；松手才让它弹回去
                    .animation(dragX == nil
                               ? .spring(response: 0.34, dampingFraction: 0.76)
                               : nil,
                               value: indicator)

                HStack(spacing: 0) {
                    ForEach(Slot.allCases, id: \.self) { slot in
                        label(slot)
                            .frame(width: step)
                    }
                }
                .frame(width: geo.size.width, alignment: .leading)
            }
            .onAppear { pillW = geo.size.width }
            // iOS 16 只认单参数闭包那个签名，别用带两个参数的新版
            .onChange(of: geo.size.width) { _ in pillW = geo.size.width }
        }
        .frame(height: Metrics.dockH)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    pressed = true
                    dragX = v.location.x
                }
                .onEnded { v in
                    let step = max(1, pillW / CGFloat(count))
                    let raw = Int(((v.location.x - step / 2) / step).rounded())
                    let idx = min(count - 1, max(0, raw))
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.8)) {
                        dragX = nil
                        pressed = false
                    }
                    // 停下才真的跳，滑过去的时候只是预览
                    if activeSlot != Slot.allCases[idx] {
                        select(Slot.allCases[idx])
                    }
                }
        )
    }

    private func label(_ slot: Slot) -> some View {
        // 离滑块最近的那颗跟着鼓，手指滑到哪儿哪儿亮
        let near = abs(indicator - slot.index) < 0.5
        let on = dragX == nil ? (activeSlot == slot) : near

        return VStack(spacing: 2) {
            Image(systemName: slot.icon)
                .font(.system(size: 18, weight: on ? .semibold : .regular))
            Text(slot.title)
                .font(.system(size: 10, weight: on ? .semibold : .regular))
        }
        .foregroundColor(on ? Color(hex: 0x111418) : Color(hex: 0x6E7885))
        .scaleEffect(near ? 1.06 : 1)
        .frame(maxHeight: .infinity)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: near)
    }

    // MARK: - 形态

    private var morphButton: some View {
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
            .contentShape(Circle())
        }
        .buttonStyle(GlassPressStyle())
    }

    // MARK: - 动作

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
