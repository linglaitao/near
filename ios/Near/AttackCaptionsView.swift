import SwiftUI

/// 攻击可视化那套 `@@EV` 事件的左下角字幕。
///
/// 定位是**控制台字幕**，不是聊天记录：短、滚、看完就散。
/// 所以它没有背景板、没有列表边框、没有滚动条 —— 一行一句话，
/// 到点自己消失。平时没有攻击事件的时候整块 opacity 为 0，
/// 也不吃点击，聊天界面看不见它。
///
/// 数据从 `AppStore.captions` 来，源头是 `EngineEventReducer` 剥出来的
/// `AttackEvent`；这里只管画。
struct AttackCaptionsView: View {

    @ObservedObject var captions: CaptionQueue

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(captions.visible) { c in
                row(c)
            }
        }
        .frame(maxWidth: 300, alignment: .leading)
        .opacity(captions.visible.isEmpty ? 0 : 1)
        .allowsHitTesting(false)
        // 只有条数变的时候做个淡出，打字机那部分不参与动画，
        // 不然每 25ms 一个字会让整块一直在抖
        .animation(.easeOut(duration: 0.22), value: captions.visible.count)
    }

    private func row(_ c: Caption) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if !c.marker.isEmpty {
                Text(c.marker)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(tint(c))
            }
            Text(c.display)
                .font(.system(size: 12,
                              weight: c.kind == .error ? .semibold : .regular,
                              design: isMonospaced(c.kind) ? .monospaced : .default))
                .foregroundStyle(tint(c))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func isMonospaced(_ k: Caption.Kind) -> Bool {
        switch k {
        case .toolStart, .toolEnd: return true
        default: return false
        }
    }

    private func tint(_ c: Caption) -> Color {
        switch c.kind {
        case .think:      return Palette.dimSoft
        case .toolStart:  return Palette.dimSoft
        // `Palette.accent` 不存在 —— accent 那套是 MapPalette（深色页）的。
        // 聊天页是白底，用 green 表示「工具跑通了」对比最清楚
        case .toolEnd:    return c.failed ? Palette.warn : Palette.green
        case .warn:       return Palette.warn
        case .error:      return Palette.warn
        }
    }
}
