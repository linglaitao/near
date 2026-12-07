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
    @State private var drift = false

    var body: some View {
        ZStack {
            Color(hex: 0xEDF3FB)

            RadialGradient(
                colors: [Color(hex: 0xD3E7FF), Color.clear],
                center: UnitPoint(x: 0.5, y: -0.06),
                startRadius: 0,
                endRadius: 640
            )

            RadialGradient(
                colors: [Color(hex: 0xC7DFFA), Color.clear],
                center: UnitPoint(x: 0.5, y: 1.08),
                startRadius: 0,
                endRadius: 540
            )

            // 三块慢慢漂的色团：玻璃得有东西可折才看得出是玻璃
            Circle()
                .fill(Color(hex: 0xBFC6FF).opacity(0.62))
                .frame(width: 360, height: 360)
                .blur(radius: 95)
                .offset(x: drift ? -120 : -60, y: drift ? -250 : -190)
                .animation(.easeInOut(duration: 12).repeatForever(autoreverses: true), value: drift)

            Circle()
                .fill(Color(hex: 0x9FE2F2).opacity(0.52))
                .frame(width: 320, height: 320)
                .blur(radius: 105)
                .offset(x: drift ? 130 : 60, y: drift ? 280 : 330)
                .animation(.easeInOut(duration: 15).repeatForever(autoreverses: true), value: drift)

            Circle()
                .fill(Color(hex: 0xBFD8FF).opacity(0.38))
                .frame(width: 250, height: 250)
                .blur(radius: 85)
                .offset(x: drift ? 50 : -50, y: drift ? 30 : 100)
                .animation(.easeInOut(duration: 9).repeatForever(autoreverses: true), value: drift)
        }
        .ignoresSafeArea()
        .onAppear { drift = true }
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

/// 液态玻璃：越透越像玻璃。厚材质会糊成一块白塑料，所以只用 UltraThin + 白染 + 镜面边
struct GlassSurface: View {
    var radius: CGFloat = 26
    var strength: Double = 1.0          // 0.6 弱 / 1.0 中 / 1.35 强
    var showsHighlight: Bool = true
    var tint: Color = Color(hex: 0xEAF2FF)

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        ZStack {
            BlurLayer(style: .systemUltraThinMaterialLight)

            tint.opacity(0.30 * strength)

            LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.55 * strength), location: 0),
                    .init(color: .white.opacity(0.12), location: 0.30),
                    .init(color: .white.opacity(0.02), location: 0.62),
                    .init(color: .white.opacity(0.22 * strength), location: 1)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(1.0), location: 0),
                        .init(color: .white.opacity(0.42), location: 0.30),
                        .init(color: .white.opacity(0.16), location: 0.60),
                        .init(color: .white.opacity(0.85), location: 1)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 1.4
            )
        )
        .overlay(alignment: .top) {
            if showsHighlight {
                Capsule()
                    .fill(Color.white.opacity(0.95))
                    .frame(height: 1.6)
                    .padding(.horizontal, max(8, radius * 0.45))
                    .blur(radius: 0.7)
                    .padding(.top, 0.6)
            }
        }
        .overlay(alignment: .bottom) {
            Capsule()
                .fill(Color.white.opacity(0.18))
                .frame(height: 1)
                .padding(.horizontal, max(10, radius * 0.65))
                .padding(.bottom, 1)
        }
        .shadow(color: Palette.shadow.opacity(0.16), radius: 24, x: 0, y: 12)
        .shadow(color: Palette.shadow.opacity(0.06), radius: 4, x: 0, y: 1)
    }
}

/// 按下去会缩一点、亮一点——玻璃块的手感
struct GlassPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .brightness(configuration.isPressed ? 0.05 : 0)
            .animation(.spring(response: 0.28, dampingFraction: 0.72), value: configuration.isPressed)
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
    static let dockH: CGFloat = 64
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

/// 圆脸玻璃上的名字胶囊
struct NamePill: View {
    let text: String
    let working: Bool

    var body: some View {
        HStack(spacing: 7) {
            if working {
                Circle()
                    .fill(Palette.blue)
                    .frame(width: 5, height: 5)
            }
            Text(text)
                .font(.system(size: 13.5))
                .foregroundColor(Color(hex: 0x5F6873))
                .tracking(0.6)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background(GlassSurface(radius: 17, strength: 0.9))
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
