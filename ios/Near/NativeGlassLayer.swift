import SwiftUI
import UIKit

/// 系统原生液态玻璃。iOS 26 起 UIKit 有 UIGlassEffect，真折射、真流光，
/// 那是电话/设置那套控件用的东西；老系统退回我们自己的模糊材质。
struct NativeGlassLayer: UIViewRepresentable {

    var fallbackStyle: UIBlurEffect.Style = .systemUltraThinMaterialLight

    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: UIVisualEffectView) {
        if #available(iOS 26.0, *) {
            view.effect = UIGlassEffect(style: .regular)
        } else {
            view.effect = UIBlurEffect(style: fallbackStyle)
        }
    }
}
