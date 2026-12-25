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
    // 默认主题的舞台底色由 AppBackground 统一绘制。
    // 两个底色并存最坑 —— 谁按 `Palette.bg` 算对比度，跟屏幕上看到的不是一回事
    static var card: Color { VisualTheme.isStudio ? StudioPalette.paper : Color.white }
    static var ink: Color { VisualTheme.isStudio ? StudioPalette.ink : Color(hex: 0x191919) }
    static var inkSoft: Color { VisualTheme.isStudio ? StudioPalette.ink : Color(hex: 0x393939) }
    // `inkNav` 删了：0 引用
    static var dim: Color { VisualTheme.isStudio ? StudioPalette.muted : Color(hex: 0x727272) }         // 原来是 0x8A9099，对白底只有 3.03:1，正文不达标
    static var dimSoft: Color { VisualTheme.isStudio ? StudioPalette.muted : Color(hex: 0x727272) }
    static var dimFaint: Color { VisualTheme.isStudio ? StudioPalette.muted : Color(hex: 0x707070) }
    static var faint: Color { VisualTheme.isStudio ? StudioPalette.muted : Color(hex: 0x707070) }       // 原来是 0xB6BCC5，1.80:1，属于看不清
    static var line: Color { VisualTheme.isStudio ? StudioPalette.raised : Color(hex: 0xEDEDED) }
    static var fail: Color { VisualTheme.isStudio ? StudioPalette.down : Color(hex: 0xD33834) }
    static var failSoft: Color { VisualTheme.isStudio ? StudioPalette.down : Color(hex: 0xA46056) }
    /// **强调色。不是蓝的。**
    ///
    /// 主人明令：「那种蓝色有 ai 味，不要蓝色」。以前这格是 `0x2F7CF6`
    /// （标准 iOS 蓝），全项目 40 多处调用全在用它 —— 选中态勾、选中描边、
    /// 链接、重试按钮、开关 tint、头像光晕。黑气泡 + 蓝勾 + 蓝描边同屏，
    /// 比全蓝更割裂。
    ///
    /// 现在直接改成近黑（跟主人气泡同一体系）。**改的是定义行**，所以
    /// 40 多个调用点一次跟着变 —— 不用一个个改，也就不存在改漏。
    ///
    /// 名字保留 `blue` 是**故意的**：它被 40 多处引用，改名要动 40 个文件位置，
    /// 手改出错的风险比名字不贴切更贵。**值才是主人看见的东西**。
    /// 下一轮若要正名，全局替换 `Palette.blue` → `Palette.accent` 即可，那时
    /// 值已经对了，改名就是纯机械动作
    static var blue: Color { VisualTheme.isStudio ? StudioPalette.pink : Color(hex: 0x0E1218) }
    /// 用户消息使用系统灰底和随外观切换的前景色。
    static var meTop: Color { Color(hex: 0xF2F2F2) }
    static var meBottom: Color { Color(hex: 0xF2F2F2) }
    static var onMe: Color { VisualTheme.isStudio ? StudioPalette.ink : Color(uiColor: .label) }
    // `herBubble` 删了：0 引用 —— 她那条气泡实际填的是 `Color.clear`（气泡轮廓走
    // `BubbleShape`）。留一个没人用、值又跟屏幕不一样的"她气泡底色"，只会误导
    static let green = Color(hex: 0x34C759)
    static var shadow: Color { VisualTheme.isStudio ? StudioPalette.edge : Color(hex: 0x181818) }

    // 下面这批是把散在各处的硬编码色收进来，原来是 72 个色值满地跑，
    // 想统一调一次改不动。语义一样就并成一个名字。
    // 注意：这里必须写真实色值。上一版批量脚本把调用点换成名字时，
    // 连定义行自己也被换了，变成 `static let hairline = Palette.hairline`
    // 这种自己引用自己，编译直接挂
    // 下面这批原来都是浅灰，压在 #F7F8FA 上统统不到 4.5:1，
    // 小字（caption / footnote）几乎看不清。这轮按 WCAG AA 压深了一档
    static var hairline: Color { VisualTheme.isStudio ? StudioPalette.edge : Color(hex: 0x909090) }     // 分隔线（装饰，不用达标）
    static var chevron: Color { VisualTheme.isStudio ? StudioPalette.cyan : Color(hex: 0x8491A6) }      // 右箭头，按组件 3:1 收
    static var iconDeep: Color { VisualTheme.isStudio ? StudioPalette.cyan : Color(hex: 0x111418) }     // 深色图标
    static var iconGray: Color { VisualTheme.isStudio ? StudioPalette.muted : Color(hex: 0x6E7885) }     // 次要图标
    static var inkMuted: Color { VisualTheme.isStudio ? StudioPalette.muted : Color(hex: 0x5F6873) }     // 弱化正文
    static var placeholder: Color { VisualTheme.isStudio ? StudioPalette.muted : Color(hex: 0x6B7380) }  // 占位字
    static var tagText: Color { VisualTheme.isStudio ? StudioPalette.cyan : Color(hex: 0x677383) }      // 标签字
    static var dotGray: Color { VisualTheme.isStudio ? StudioPalette.edge : Color(hex: 0x687382) }      // 小圆点
    static var knob: Color { VisualTheme.isStudio ? StudioPalette.edge : Color(hex: 0x141E2D) }         // 开关滑钮
    static var knobOff: Color { VisualTheme.isStudio ? StudioPalette.raised : Color(hex: 0xCDD3DB) }      // 开关关态
    static var cardSoft: Color { VisualTheme.isStudio ? StudioPalette.raised : Color(hex: 0xF7F7F7) }     // 浅卡片
    static var veil: Color { VisualTheme.isStudio ? StudioPalette.inset : Color(hex: 0xF4F8FD) }         // 玻璃上那层薄白
    static var orbTop: Color { VisualTheme.isStudio ? StudioPalette.raised : Color(hex: 0xF1F2F4) }       // 球面渐变上（原来偏冷蓝，跟着去蓝）
    static var orbBottom: Color { VisualTheme.isStudio ? StudioPalette.paper : Color(hex: 0xFBFBFB) }    // 球面渐变下
    static var link: Color { VisualTheme.isStudio ? StudioPalette.cyan : Color(hex: 0x1E2836) }         // 链接 / 强调（同上，去蓝，走墨色）

    // 收尾这一轮把最后散落的十几个也收进来，省得下次又满地找
    static var wash: Color { VisualTheme.isStudio ? StudioPalette.inset : Color(hex: 0xF4F6F9) }         // 浅背景洗色
    static var borderCool: Color { VisualTheme.isStudio ? StudioPalette.edge : Color(hex: 0xE6EBF1) }   // 冷色描边（已并入 borderSoft 同一个值）
    static var borderSoft: Color { VisualTheme.isStudio ? StudioPalette.raised : Color(hex: 0xE6EBF1) }   // 进度条底 / 软描边
    // `glowBlue` 删了：0 引用。留着"防重生"是自我安慰 ——
    // 真有人要光晕会自己写，不会来这儿找；而它的名字会让人以为还有一条蓝色在生效
    static var inkDeep: Color { VisualTheme.isStudio ? StudioPalette.edge : Color(hex: 0x0A1423) }      // 近黑（重阴影 / 深字）
    static var hintGray: Color { VisualTheme.isStudio ? StudioPalette.muted : Color(hex: 0x667483) }     // 提示灰
    static var warn: Color { VisualTheme.isStudio ? StudioPalette.gold : Color(hex: 0xBE851C) }         // 进行中
    static var failDeep: Color { VisualTheme.isStudio ? StudioPalette.down : Color(hex: 0xC0503A) }     // 错误强调
    static var failMuted: Color { VisualTheme.isStudio ? StudioPalette.down : Color(hex: 0x8A5A50) }    // 错误说明字
    static var failWash: Color { VisualTheme.isStudio ? StudioPalette.raised : Color(hex: 0xFDF2EF) }     // 错误卡底
    static var okText: Color { VisualTheme.isStudio ? StudioPalette.cyan : Color(hex: 0x407E5E) }       // 正常状态字
}

/// 攻击地图那一页是深色独立界面，配色跟主界面不是一套，单独放
enum MapPalette {
    static let bg = Color(hex: 0x04060C)
    static let accent = Color(hex: 0x7EE7FF)
    static let accentSoft = Color(hex: 0x9FE9FF)
    static let accentDim = Color(hex: 0x7E9CB0)
    static let accentDeep = Color(hex: 0x40606E)
    static let line = Color(hex: 0x3FB6FF)
    static let panel = Color(hex: 0x0A1622)
    static let warn = Color(hex: 0xFFCE5C)
    static let warnText = Color(hex: 0xFFE9B8)
    static let ok = Color(hex: 0x5EE7A8)
    static let onAccent = Color(hex: 0x04121E)
    static let body = Color(hex: 0xDFF6FF)
    static let hint = Color(hex: 0x6E8FA8)
    static let danger = Color(hex: 0xE0603F)
    static let footnote = Color(hex: 0xC8DCE8)
}

// MARK: - 背景

struct AppBackground: View {
    @AppStorage(VisualTheme.storageKey) private var visualTheme = VisualTheme.near.rawValue
    var body: some View {
        // 纯白底上摆白玻璃，就是这么糊成一片 —— 玻璃采样到什么就是什么颜色，
        // 底下全白它就全白。给一层几乎看不出的冷灰（肉眼看仍是白），层次才出得来。
        Group {
            if visualTheme == VisualTheme.studio.rawValue {
                StudioWallpaper()
            } else {
                LinearGradient(colors: [Color(hex: 0xF3F3F3), Color(hex: 0xFFFFFF), Color(hex: 0xF6F6F6)],
                               startPoint: .top, endPoint: .bottom)
                    .overlay {
                        RadialGradient(colors: [.white.opacity(0.85), .clear],
                                       center: .topTrailing, startRadius: 0, endRadius: 350)
                    }
            }
        }.ignoresSafeArea()
    }
}

// MARK: - 毛玻璃


/// 一块玻璃：系统材质打底（带真实模糊），可选再压一层极淡冷白、加一道 1px 高光边。
/// 输入框这种要压住背后文字的地方才需要 veil / border，普通卡片不用。
struct GlassSurface: View {
    @AppStorage("near.glassOn") private var wantsGlass = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var radius: CGFloat = 26
    /// 玻璃厚度：0.4 薄 / 1.0 标准 / 1.3 厚。
    /// 以前这个参数只收不花（注释都写了「不参与计算」），调用处传 1.25 的
    /// 以为调厚了，其实一个像素没变。现在真接到内衬和高光边上
    var strength: Double = 1.0
    /// false 就不画那道 1px 高光边
    var showsHighlight: Bool = true
    /// 叠一层染色。平时不用，强调态可以给
    var tint: Color = .clear
    var thin: Bool = false
    var glow: Bool = false
    /// 叠在模糊之上的一层冷白，0 表示不压
    var veil: Double = 0
    /// 1px 高光边
    var border: Bool = false
    /// 要不要开触摸跟踪。装饰玻璃（页面底、被盖住的背景）关掉能省一大笔：
    /// `.interactive()` 会逐帧跟踪手指，一屏四五块白烧
    /// **默认 false：装饰玻璃不该逐帧跟踪手指。**
    ///
    /// `.interactive()` 会让这块玻璃持续跟手（每帧重算材质），而绝大多数
    /// 玻璃只是「面板底 / 顶栏按钮组底」这种纯装饰。以前默认 `true`，
    /// 一屏四五块全在烧；真正需要按压反馈的只有按钮 label 那几块，
    /// 那些调用点显式写 `interactive: true` 就行
    var interactive: Bool = false
    /// 玻璃形变：给同一个 id 的两块玻璃，会在 GlassEffectContainer 里互相长过去
    var glassID: String? = nil
    var glassNS: Namespace.ID? = nil

    private var thickness: Double { min(1.6, max(0.4, strength)) }

    /// 内衬那层薄白的实际不透明度。夹在 0...1，别给负值
    private var innerVeil: Double {
        max(0, min(1, veil + (thickness - 1) * 0.18))
    }

    /// **「玻璃模糊」开关（`设置 → 外观 → 主题`）。**
    ///
    /// 关了就别上模糊材质 —— 平涂一块底。**这真有省电意义**：
    /// 一屏四五块玻璃，每块都在做模糊采样，弱机型上是笔真开销。
    ///
    /// 走 UserDefaults（`AppStore.binding(toggle:)` 把 `glassOn` 同步写进去），
    /// 因为这里是 `View` 的 body 里算的，不走 actor 也好
    static var glassEnabled: Bool {
        if VisualTheme.isStudio || UIAccessibility.isReduceTransparencyEnabled { return false }
        let d = UserDefaults.standard
        if d.object(forKey: "near.glassOn") == nil { return true }
        return d.bool(forKey: "near.glassOn")
    }

    // 静态判断也服务于工具栏。视图要订阅偏好与系统环境，切换时才能立即刷新。
    private var showsGlass: Bool {
        if !Self.glassEnabled { return false }
        return wantsGlass && !reduceTransparency
    }

    var body: some View {
        Group {
            if VisualTheme.isStudio {
                StudioPanel(fill: tint == .clear ? StudioPalette.paper : tint)
            } else if !showsGlass {
                // **关了模糊：平涂一块卡片底**，不带采样。
                // 排版、圆角、内衬都保留 —— 关掉的是「模糊」不是「这块面板」
                cardFlat
            } else if #available(iOS 26.0, *) {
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

    /// 「关掉玻璃模糊」时的样子：一块实的卡片底，不做模糊采样
    private var cardFlat: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Palette.card)
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous).fill(tint)
            }
            .overlay {
                if innerVeil > 0 {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(Palette.veil.opacity(innerVeil))
                }
            }
            .overlay {
                if border && showsHighlight {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(Color.black.opacity((glow ? 0.10 : 0.07) * thickness),
                                      lineWidth: (glow ? 1.4 : 1) * thickness)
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
                .glassEffect(interactive ? .regular.interactive() : .regular,
                             in: .rect(cornerRadius: radius))
                .overlay {
                    if tint != .clear {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(tint)
                    }
                }
                // 圆角形状单独拿出来给 overlay 用，别重复算
                .overlay {
                    if innerVeil > 0 {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(Palette.veil.opacity(innerVeil))
                    }
                }
                .overlay {
                    if border && showsHighlight {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(Color.black.opacity((glow ? 0.10 : 0.07) * thickness),
                                          lineWidth: (glow ? 1.4 : 1) * thickness)
                    }
                }
        }
    }

    @ViewBuilder
    private func fallback(shape: RoundedRectangle) -> some View {
        ZStack {
            UIBlurEffectView(style: thin ? .systemUltraThinMaterial : .systemThinMaterialLight)
            if tint != .clear { tint }
            if innerVeil > 0 {
                Palette.veil.opacity(innerVeil)
            }
        }
        .clipShape(shape)
        .overlay {
            if border && showsHighlight {
                shape.strokeBorder(Color.white.opacity(min(0.95, (glow ? 0.95 : 0.62) * thickness)),
                                   lineWidth: (glow ? 1.6 : 1) * thickness)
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

// MARK: - 动画（Reduce Motion 统一入口）
//
// **为什么要一层包装**：全项目 30+ 处 `.spring(...)`，一处都没读
// `accessibilityReduceMotion` —— 系统里开了「减弱动态效果」的人，
// 这个 App 照旧弹弹簧。iOS 无障碍审核会挑这个，而且这不是「观感偏好」，
// 是有些人会晕。
//
// 用法：`withAnimation(Motion.select) { ... }`，或者
// `.animation(Motion.open, value: x)`。**读一次环境变量，别在每个调用点
// 各读一遍** —— 那会 30 份重复代码，改一次要改 30 处

/// 一个动画档位。`reduce == true` 时换成「几乎不动的线性」，
/// 而不是简单地传 `nil` —— `nil` 会让状态切换瞬间硬跳，看着像卡了一下
enum Motion {

    /// 读系统设置。**视图里要传 `.environment(\.accessibilityReduceMotion)`**
    /// 的值得进来；不传就用 `UIAccessibility.isReduceMotionEnabled` 兜底
    static var reduceMotion: Bool {
        UIAccessibility.isReduceMotionEnabled
    }

    /// **「界面动效」这个开关（`设置 → 外观 → 主题` 那一行）。**
    ///
    /// 走 UserDefaults 直存 —— `Motion.spring` 不在任何 actor 里，
    /// 读不了 `AppStore` 的 `@Published` 字典。`AppStore.binding(toggle:)`
    /// 那边把 `animOn` 同步写进 `near.animOn`，这里读。
    ///
    /// **没写过 = 开**（跟系统「减弱动态」的语义一致：不去关它就默认有动效）
    static var animEnabled: Bool {
        let d = UserDefaults.standard
        if d.object(forKey: "near.animOn") == nil { return true }
        return d.bool(forKey: "near.animOn")
    }

    /// 选一个动画：正常走弹簧，减弱动态时走极短的线性
    static func spring(response: Double, dampingFraction: Double) -> Animation {
        // 用户关了动效 / 系统开了「减弱动态」→ 都走「几乎不动的线性」
        if reduceMotion || !animEnabled {
            // 0.01 秒：肉眼是「直接到位」，但仍然走一次过渡，
            // 不会让 SwiftUI 跳过插值导致内容闪
            return .linear(duration: 0.01)
        }
        return .spring(response: response, dampingFraction: dampingFraction)
    }

    /// 常用几档，省得每处都写字面量（数值跟原来那些保持一致）
    static var select: Animation { spring(response: 0.2, dampingFraction: 0.86) }
    static var open: Animation { spring(response: 0.32, dampingFraction: 0.82) }
    static var close: Animation { spring(response: 0.24, dampingFraction: 0.86) }
    static var press: Animation { spring(response: 0.22, dampingFraction: 0.86) }
}

/// 老系统的模糊底
///
/// **`updateUIView` 里不许无条件重设 `effect`。** 每次新建一个
/// `UIBlurEffect` 都会让 `UIVisualEffectView` 重新做一遍模糊采样 ——
/// 一屏常态有四五块玻璃，流式时每帧全重算一遍，主线程就被吃掉一块。
/// 只有 `style` 真的变了才动它（这就是 `updateUIView` 该干的事）
struct UIBlurEffectView: UIViewRepresentable {
    var style: UIBlurEffect.Style
    func makeUIView(context: Context) -> UIVisualEffectView {
        let v = UIVisualEffectView(effect: UIBlurEffect(style: style))
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {
        // 用 `context.coordinator` 记住上一次的 style：`UIVisualEffectView.effect`
        // 是个不透明的 `UIBlurEffect?`，直接比不出来是什么 style
        if context.coordinator.applied != style {
            context.coordinator.applied = style
            uiView.effect = UIBlurEffect(style: style)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator {
        var applied: UIBlurEffect.Style?
    }
}

/// 按下去会缩一点、亮一点——玻璃块的手感
// MARK: - 触觉

/// 震动。Apple 的规矩是每个有意义的操作都得给一下，不然按了跟按墙一样
enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func soft() { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
    static func rigid() { UIImpactFeedbackGenerator(style: .rigid).impactOccurred() }
    static func select() { UISelectionFeedbackGenerator().selectionChanged() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func warn() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
}

struct GlassPressStyle: ButtonStyle {
    /// 玻璃按下去必须看得出来。原来只缩 0.965、亮 0.05，肉眼基本没感觉，
    /// 用户会以为按钮是死的。顺手在这儿挂上震动，一处改动覆盖所有玻璃按钮
    var feedback = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && Motion.animEnabled && !Motion.reduceMotion ? 0.96 : 1)
            .brightness(configuration.isPressed ? 0.035 : 0)
            .opacity(configuration.isPressed ? 0.91 : 1)
            .animation(Motion.spring(response: 0.24, dampingFraction: 0.66), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed && feedback { Haptics.soft() }
            }
    }
}

/// 整行卡片用的按压反馈。缩放给小一点，压暗给大一点——
/// 大块头按下去缩太多会露边，但一点反应没有又像死的
struct RowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && Motion.animEnabled && !Motion.reduceMotion ? 0.985 : 1)
            .brightness(configuration.isPressed ? -0.055 : 0)
            .animation(Motion.spring(response: 0.13, dampingFraction: 0.86), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed { Haptics.select() }
            }
    }
}

// MARK: - 内容层卡片

struct NearCardBackground: View {
    var radius: CGFloat
    var material: Material = .regularMaterial
    @AppStorage("near.glassOn") private var wantsGlass = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if VisualTheme.isStudio {
            StudioPanel()
        } else if reduceTransparency || !wantsGlass {
            SolidCard(radius: radius)
        } else {
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(material)
        }
    }
}

extension View {
    /// 内容层的卡片底。Apple 的规矩是 Liquid Glass 只贴给浮在内容上面的控件，
    /// 卡片、整行、背景这些属于内容层，用标准材质或实色，不能上玻璃。
    /// 视觉上跟原来的玻璃几乎一样（本来也是模糊打底），但折射没了、性能更省
    @ViewBuilder
    func contentCard(radius: CGFloat = 20, material: Material = .regularMaterial) -> some View {
        self.background(NearCardBackground(radius: radius, material: material))
    }
}

// MARK: - 玻璃控件底

extension View {
    @ViewBuilder
    func nearPillButton() -> some View {
        if #available(iOS 26.0, *), GlassSurface.glassEnabled {
            self.buttonStyle(.glass).controlSize(.large).buttonBorderShape(.capsule)
        } else {
            self.buttonStyle(GlassPressStyle())
                .frame(minHeight: 44)
                .background(GlassSurface(radius: 22))
        }
    }

    @ViewBuilder
    func toolbarGlassGroup() -> some View {
        if #available(iOS 26.0, *), GlassSurface.glassEnabled {
            GlassEffectContainer(spacing: 4) { self }
        } else {
            self
        }
    }

    /// 圆形玻璃底。关键是玻璃要长在**按钮 label 里面**：
    /// 以前是拿 GlassSurface 垫在 ZStack 背后、还挂了 allowsHitTesting(false)，
    /// 触摸永远到不了玻璃上，按压反馈完全收不到，看着像死的
    ///
    /// **2026-12-17：这里不能再带 `.interactive()`。** 主人报「有的液态玻璃
    /// 按钮点了没效果」—— 聊天页上面两个（引擎网页版、攻击可视化）和网页版
    /// 的退出键，正好都是这个修饰符。`.interactive()` 是给**自定义视图**做
    /// 跟手弹动的；挂在 Button label 上时它和 Button 自己的触摸识别抢手势，
    /// 点下去玻璃动了、按钮的 action 不触发。按 Apple 的规矩：按钮的玻璃
    /// 反馈交给 `ButtonStyle`（我们已有 GlassPressStyle 的缩放 + 震动），
    /// 这里只画静态玻璃
    ///
    /// **命中区补到 44**：这些圆原来只有 30pt/38pt，手指点边缘经常落在
    /// 圆外一点就「没反应」。外扩到至少 44×44（视觉玻璃大小不变，居中）。
    @ViewBuilder
    func glassCircle(_ size: CGFloat) -> some View {
        let hit = max(size, 44)
        if VisualTheme.isStudio {
            self.frame(width: hit, height: hit)
                .background(StudioPanel(fill: StudioPalette.inset))
                .contentShape(Rectangle())
        } else if !GlassSurface.glassEnabled {
            self.frame(width: size, height: size)
                .background(Palette.card, in: Circle())
                .overlay(Circle().strokeBorder(Palette.borderCool))
                .frame(width: hit, height: hit)
                .contentShape(Circle())
        } else if #available(iOS 26.0, *) {
            self
                .frame(width: size, height: size)
                .glassEffect(.regular, in: .circle)
                .frame(width: hit, height: hit)
                .contentShape(Circle())
        } else {
            self
                .frame(width: size, height: size)
                .background(UIBlurEffectView(style: .systemThinMaterialLight))
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.62), lineWidth: 1))
                .frame(width: hit, height: hit)
                .contentShape(Circle())
        }
    }

    /// 胶囊玻璃底，同样长在 label 上。**不带 `.interactive()`**（同 glassCircle）
    @ViewBuilder
    func glassCapsule() -> some View {
        if VisualTheme.isStudio {
            self.padding(.horizontal, 14).padding(.vertical, 8)
                .background(StudioPanel(fill: StudioPalette.inset))
                .contentShape(Rectangle())
        } else if !GlassSurface.glassEnabled {
            self.padding(.horizontal, 14).padding(.vertical, 8)
                .background(Palette.card, in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.borderCool))
                .contentShape(Capsule())
        } else if #available(iOS 26.0, *) {
            self
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
                .contentShape(Capsule())
        } else {
            self
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(UIBlurEffectView(style: .systemThinMaterialLight))
                .clipShape(Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.62), lineWidth: 1))
                .contentShape(Capsule())
        }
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

/// **只留一个真在用的。**
///
/// 原来这里有九个常量，其中八个零引用 —— 包括 `screenW = 390` / `screenH = 844`
/// 这种**把设备尺寸写死**的。那个最危险：现在没人用所以没出事，
/// 哪天有人顺手拿它当真实尺寸，iPad、SE、Pro Max 上直接错。
/// 真尺寸一律走 `Screen.width` / `Screen.height`（运行时读），
/// **不留一个假的在旁边**
enum Metrics {
    static let dockH: CGFloat = 56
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
// Preserve the Near capsule/circle path and use a square outline on the pixel desktop.
struct NearPill: InsettableShape {
    private var amount: CGFloat = 0
    private var round = false
    private let studio = VisualTheme.isStudio

    init(round: Bool = false) { self.round = round }

    func inset(by extra: CGFloat) -> Self {
        var shape = self
        shape.amount += extra
        return shape
    }

    func path(in rect: CGRect) -> Path {
        let bounds = rect.insetBy(dx: amount, dy: amount)
        guard bounds.width > 0, bounds.height > 0 else { return Path() }
        if studio { return Path(bounds) }
        return round ? Circle().path(in: bounds) : Capsule().path(in: bounds)
    }
}

struct NearSwitch: View {
    @Binding var on: Bool

    var body: some View {
        if VisualTheme.isStudio {
            Button { on.toggle() } label: {
                Text(on ? "[X] 开" : "[ ] 关").font(.studio()).foregroundStyle(StudioPalette.ink)
                    .frame(minWidth: 56, minHeight: 26).background(StudioPanel(fill: StudioPalette.silver, recessed: on))
                    .frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(StudioPress())
            .accessibilityValue(on ? "开" : "关")
        } else {
            standardSwitch
        }
    }

    private var standardSwitch: some View {
        Toggle(isOn: $on) { EmptyView() }
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(Palette.green)
            .fixedSize()
            .frame(minHeight: 44)
    }
}

/// 分段选择
struct NearSegment: View {
    let options: [String]
    @Binding var pick: Int

    var body: some View {
        if VisualTheme.isStudio {
            HStack(spacing: 1) {
                ForEach(options.indices, id: \.self) { i in
                    Button { pick = i } label: {
                        Text(options[i]).font(.studio()).foregroundStyle(StudioPalette.ink)
                            .padding(6).background(StudioPanel(fill: i == pick ? StudioPalette.ocean : StudioPalette.silver, recessed: i == pick))
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(StudioPress())
                .accessibilityAddTraits(i == pick ? .isSelected : [])
                }
            }
        } else { standardSegment }
    }

    private var standardSegment: some View {
        Picker("选项", selection: Binding(
            get: { pick },
            set: { next in
                guard next != pick else { return }
                pick = next
                Haptics.select()
            }
        )) {
            ForEach(options.indices, id: \.self) { index in
                Text(options[index]).tag(index)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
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
                .font(.system(.footnote, weight: .semibold))
                .lineLimit(1).truncationMode(.middle)
                .tracking(0.4)
                .foregroundStyle(Color(hex: 0x2E343C))

            if !status.isEmpty {
                HStack(spacing: 5) {
                    if working {
                        Circle()
                            .fill(Palette.blue)
                            .frame(width: 4.5, height: 4.5)
                    }
                    Text(status)
                        .font(.system(.caption2))
                        .foregroundStyle(Palette.placeholder)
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
    static let camera = "camera"
    static let photo = "photo"
    static let file = "folder"
    static let model = "cpu"
    static let think = "lightbulb"
    static let shield = "shield"
    static let send = "arrowtriangle.right.fill"
    static let stop = "square.fill"
    static let filter = "line.3.horizontal.decrease"
    static let newChat = "square.and.pencil"
    static let pin = "pin.fill"
}
// 这里原来还有 `back` / `forward` / `plus` / `quote` / `command` / `plan` / `team`
// 七个——**全项目 0 引用**（调用点各自直接写了 SF Symbol 名）。
// 留着不是"备用"，是让下一个人以为界面上有这些图标
