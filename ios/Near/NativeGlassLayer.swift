import SwiftUI
import UIKit

/// 系统原生液态玻璃。iOS 26 起 UIKit 有 UIGlassEffect，真折射、真流光；
/// 老系统退回 UIBlurEffect 的材质档位。
/// thin = true 走最薄那档（输入框这类要极透的地方用）
struct NativeGlassLayer: UIViewRepresentable {

    var thin: Bool = false
    var fallbackStyle: UIBlurEffect.Style = .systemUltraThinMaterialLight

    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.effect = Self.makeEffect(thin: thin, fallback: fallbackStyle)
        return view
    }

    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {
        // 只在材质真变了才重设，反复赋值会让玻璃闪一下
        let want = Self.makeEffect(thin: thin, fallback: fallbackStyle)
        let now = uiView.effect.map { String(describing: type(of: $0)) } ?? ""
        let next = String(describing: type(of: want))
        if now != next {
            uiView.effect = want
        }
    }

    private static func makeEffect(thin: Bool, fallback: UIBlurEffect.Style) -> UIVisualEffect {
        if #available(iOS 26.0, *) {
            return UIGlassEffect(style: thin ? .clear : .regular)
        }
        return UIBlurEffect(style: thin ? .systemUltraThinMaterial : fallback)
    }
}
