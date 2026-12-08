import SwiftUI
import UIKit

// MARK: - 配色（照 UI设计.md 的表）

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        let r = Double((hex >> 16) & 0xFF) / 255
        let g = Double((hex >> 8) & 0xFF) / 255
        let b = Double(hex & 0xFF) / 255
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

enum Palette {
    static let bg = Color(hex: 0xF7F8FA)
    static let card = Color.white
    static let ink = Color(hex: 0x14181D)
    static let inkSoft = Color(hex: 0x3B424B)
    static let inkNav = Color(hex: 0x15181D)
    static let dim = Color(hex: 0x8A9099)
    static let dimSoft = Color(hex: 0x99A0AA)
    static let dimFaint = Color(hex: 0xA7AEB8)
    static let faint = Color(hex: 0xB6BCC5)
    static let line = Color(hex: 0xEDEFF2)
    static let fail = Color(hex: 0xD9534F)
    static let failSoft = Color(hex: 0xC08E86)
    static let blue = Color(hex: 0x2F7CF6)
    static let meTop = Color(hex: 0x8FCCFF)
    static let meBottom = Color(hex: 0x63B4F7)
    static let herBubble = Color(hex: 0xF0F2F5, alpha: 0.86)
    static let green = Color(hex: 0x34C759)
    static let shadow = Color(hex: 0x183050)
}

// MARK: - 背景

struct AppBackground: View {
    var body: some View {
        // 纯白底上摆白玻璃，就是这么糊成一片 —— 玻璃采样到什么就是什么颜色，
        // 底下全白它就全白。给一层几乎看不出的冷灰（肉眼看仍是白），层次才出得来。
        Color(hex: 0xF6F7F9).ignoresSafeArea()
    }
}

// MARK: - 毛玻璃

struct BlurLayer: UIViewRepresentable {
    var style: UIBlurEffect.Style = .systemThinMaterialLight

    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIBlurEffect(style: style))
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {
        uiView.effect = UIBlurEffect(style: style)
    }
}

/// 一块玻璃：系统材质打底（带真实模糊），可选再压一层极淡冷白、加一道 1px 高光边。
/// 输入框这种要压住背后文字的地方才需要 veil / border，普通卡片不用。
struct GlassSurface: View {
    var radius: CGFloat = 26
    var strength: Double = 1.0          // 兼容老调用，不参与计算
    var showsHighlight: Bool = true
    var tint: Color = .clear
    var thin: Bool = false
    var glow: Bool = false
    /// 叠在模糊之上的一层冷白，0 表示不压
    var veil: Double = 0
    /// 1px 高光边
    var border: Bool = false
    /// 玻璃形变：给同一个 id 的两块玻璃，会在 GlassEffectContainer 里互相长过去
    var glassID: String? = nil
    var glassNS: Namespace.ID? = nil

    var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                if let gid = glassID, let ns = glassNS {
                    glassBase
                        .glassEffectID(gid, in: ns)
                } else {
                    glassBase
                }
            } else {
                fallback(shape: RoundedRectangle(cornerRadius: radius, style: .continuous))
            }
        }
    }

    /// iOS 26 的本体：系统玻璃 + 我们自己压的那层薄白和高光边
    /// 抽成独立属性后脱离了调用处的 #available 作用域，自己得再标一次
    ///
    /// 每块玻璃各自包一个 spacing: 0 的容器。官方文档写得很清楚：
    /// 默认值 0 只做批处理、不产生融合；spacing 越大，相邻形状越早开始糊成一坨。
    /// 之前把 spacing 调成 20 反而是在主动催它们黏在一起，拆掉容器以后系统默认也还会糊。
    @available(iOS 26.0, *)
    private var glassBase: some View {
        GlassEffectContainer(spacing: 0) {
            Color.clear
                .glassEffect(.regular.interactive(),
                             in: .rect(cornerRadius: radius))
                // 圆角形状单独拿出来给 overlay 用，别重复算
                .overlay {
                    if veil > 0 {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(Color(hex: 0xF4F8FD).opacity(veil))
                    }
                }
                .overlay {
                    if border {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(Color.black.opacity(glow ? 0.10 : 0.07),
                                          lineWidth: glow ? 1.4 : 1)
                    }
                }
        }
    }

    @ViewBuilder
    private func fallback(shape: RoundedRectangle) -> some View {
        ZStack {
            UIBlurEffectView(style: thin ? .systemUltraThinMaterial : .systemThinMaterialLight)
            if veil > 0 {
                Color(hex: 0xF4F8FD).opacity(veil)
            }
        }
        .clipShape(shape)
        .overlay {
            if border {
                shape.strokeBorder(Color.white.opacity(glow ? 0.95 : 0.62),
                                    lineWidth: glow ? 1.6 : 1)
            }
        }
    }
}

/// 玻璃形变过渡：iOS 26 才有，外面统一套这个，免得每处都写 #available
struct GlassMorphTransition: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffectTransition(.matchedGeometry)
        } else {
            content
        }
    }
}

extension View {
    func glassMorph() -> some View {
        modifier(GlassMorphTransition())
    }
}

/// 老系统的模糊底
struct UIBlurEffectView: UIViewRepresentable {
    var style: UIBlurEffect.Style
    func makeUIView(context: Context) -> UIVisualEffectView {
        let v = UIVisualEffectView(effect: UIBlurEffect(style: style))
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {
        uiView.effect = UIBlurEffect(style: style)
    }
}

/// 按下去会缩一点、亮一点——玻璃块的手感
struct GlassPressStyle: ButtonStyle {
    /// 玻璃按下去必须看得出来。原来只缩 0.965、亮 0.05，肉眼基本没感觉，
    /// 用户会以为按钮是死的
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
            .brightness(configuration.isPressed ? 0.09 : 0)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(.spring(response: 0.24, dampingFraction: 0.66), value: configuration.isPressed)
    }
}

/// 整行卡片用的按压反馈。缩放给小一点，压暗给大一点——
/// 大块头按下去缩太多会露边，但一点反应没有又像死的
struct RowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .brightness(configuration.isPressed ? -0.055 : 0)
            .animation(.easeOut(duration: 0.13), value: configuration.isPressed)
    }
}

/// 实心卡片（内容区一律实色，不然字糊）
struct SolidCard: View {
    var radius: CGFloat = 18
    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Palette.card)
            .shadow(color: Palette.shadow.opacity(0.05), radius: 8, x: 0, y: 2)
    }
}

// MARK: - 尺寸

enum Metrics {
    static let screenW: CGFloat = 390
    static let screenH: CGFloat = 844
    static let navH: CGFloat = 46
    static let faceSize: CGFloat = 132
    static let dockH: CGFloat = 56
    static let dockInset: CGFloat = 44
    static let composeH: CGFloat = 50
    static let tabH: CGFloat = 44
    static let pagePadding: CGFloat = 16
}

// MARK: - 常用修饰

extension View {
    func glass(radius: CGFloat = 26, strength: Double = 1.0) -> some View {
        background(GlassSurface(radius: radius, strength: strength))
    }

    func softCard(radius: CGFloat = 18, padding: CGFloat = 0) -> some View {
        self
            .padding(padding)
            .background(SolidCard(radius: radius))
    }
}

// MARK: - 小控件

/// 开关：46×28，绿 #34C759
struct NearSwitch: View {
    @Binding var on: Bool

    var body: some View {
        ZStack(alignment: on ? .trailing : .leading) {
            Capsule()
                .fill(on ? Palette.green : Color(hex: 0xD9DDE4))
                .frame(width: 46, height: 28)
            Circle()
                .fill(Color.white)
                .frame(width: 24, height: 24)
                .shadow(color: .black.opacity(0.18), radius: 2, x: 0, y: 1)
                .padding(.horizontal, 2)
        }
        .frame(width: 46, height: 28)
        .animation(.easeOut(duration: 0.2), value: on)
        .contentShape(Rectangle())
        .onTapGesture { on.toggle() }
    }
}

/// 分段选择
struct NearSegment: View {
    let options: [String]
    @Binding var pick: Int

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(options.enumerated()), id: \.offset) { idx, name in
                Text(name)
                    .font(.system(size: 12.5))
                    .foregroundColor(idx == pick ? Palette.ink : Color(hex: 0x6E7783))
                    .lineLimit(1)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        Group {
                            if idx == pick {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(Color.white)
                                    .shadow(color: Palette.shadow.opacity(0.10), radius: 2, x: 0, y: 1)
                            } else {
                                Color.clear
                            }
                        }
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { pick = idx } }
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(hex: 0x788CAA).opacity(0.10))
        )
    }
}

/// 圆脸下面挂着的那块玻璃：上面是名字，下面一行才是状态（照豆包那个来）
struct NamePill: View {
    let title: String
    let status: String
    let working: Bool

    var body: some View {
        VStack(spacing: 1.5) {
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(Color(hex: 0x2E343C))
                .tracking(0.4)

            if !status.isEmpty {
                HStack(spacing: 5) {
                    if working {
                        Circle()
                            .fill(Palette.blue)
                            .frame(width: 4.5, height: 4.5)
                    }
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundColor(Color(hex: 0x8B939E))
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 7)
        .background(GlassSurface(radius: 18, strength: 1.15))
    }
}

// MARK: - 图标（内置 SF Symbol 替身，和设计里的线条图标同一味）

enum Icon {
    static let chat = "bubble.left"
    static let her = "face.smiling"
    static let look = "circle.dashed"
    static let more = "gearshape"
    static let back = "chevron.left"
    static let forward = "chevron.right"
    static let plus = "plus"
    static let camera = "camera"
    static let photo = "photo"
    static let file = "folder"
    static let quote = "quote.opening"
    static let command = "command"
    static let model = "cpu"
    static let plan = "list.bullet.rectangle"
    static let think = "lightbulb"
    static let team = "person.2"
    static let shield = "shield"
    static let send = "arrowtriangle.right.fill"
    static let stop = "square.fill"
    static let filter = "line.3.horizontal.decrease"
    static let newChat = "square.and.pencil"
    static let pin = "pin.fill"
}
