import SwiftUI
import ImageIO

struct StudioCast: View {
    private static let portrait: CGImage? = {
        guard let url = Bundle.main.url(forResource: "Kangelidle", withExtension: "gif", subdirectory: "StudioCast"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }()

    var body: some View {
        if let image = Self.portrait {
            Image(decorative: image, scale: 1, orientation: .up)
                .resizable().interpolation(.none).scaledToFit()
                .accessibilityHidden(false).accessibilityLabel("超天酱")
        } else {
            Text("立绘未加载").font(.studio())
        }
    }
}
