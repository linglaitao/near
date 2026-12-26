import SwiftUI

/// 各入口复用已经解码的图，预览网络图时无需再次请求。
struct ChatPicture: View {
    let image: Image
    var label = "图片"
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            image.resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 13))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label.isEmpty ? "查看大图" : "查看大图，\(label)")
        .fullScreenCover(isPresented: $showing) { PictureViewer(image: image) }
    }
}

private struct PictureViewer: View {
    let image: Image
    @Environment(\.dismiss) private var dismiss
    @State private var zoom: CGFloat = 1
    @State private var offset = CGSize.zero
    @State private var fittedSize = CGSize.zero
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var drag = CGSize.zero

    var body: some View {
        GeometryReader { geo in
            let factor = scale(zoom * pinch)
            let translation = bounded(drag, scale: factor, size: geo.size)
            image.resizable().scaledToFit()
                .background {
                    GeometryReader { imageBox in
                        Color.clear
                            .onAppear { fittedSize = imageBox.size }
                            .onChange(of: imageBox.size) { size in
                                fittedSize = size
                                offset = .zero
                            }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(factor)
                .offset(translation)
                .contentShape(Rectangle())
                .gesture(MagnificationGesture()
                    .updating($pinch) { value, state, _ in state = value }
                    .onEnded { value in
                        zoom = scale(zoom * value)
                        offset = bounded(.zero, scale: zoom, size: geo.size)
                    })
                .simultaneousGesture(DragGesture(coordinateSpace: .global)
                    .updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { offset = bounded($0.translation, scale: zoom, size: geo.size) })
                .onTapGesture(count: 2) { toggleZoom() }
        }
        .background(Color.black.ignoresSafeArea())
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 10) {
                Button(action: toggleZoom) {
                    Image(systemName: zoom > 1 ? "minus.magnifyingglass" : "plus.magnifyingglass")
                        .frame(width: 44, height: 44)
                }.accessibilityLabel(zoom > 1 ? "还原" : "放大")
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }.accessibilityLabel("关闭预览")
            }
            .foregroundStyle(.white).background(.black.opacity(0.6), in: Capsule()).padding(12)
        }
    }

    private func toggleZoom() {
        zoom = zoom > 1 ? 1 : 2.5
        offset = .zero
    }

    private func scale(_ value: CGFloat) -> CGFloat { min(6, max(1, value)) }

    private func bounded(_ delta: CGSize, scale: CGFloat, size: CGSize) -> CGSize {
        let x = max(0, fittedSize.width * scale - size.width) / 2
        let y = max(0, fittedSize.height * scale - size.height) / 2
        return CGSize(width: min(x, max(-x, offset.width + delta.width)),
                      height: min(y, max(-y, offset.height + delta.height)))
    }
}

struct MessagePictures: View {
    let message: ChatMessage

    var body: some View {
        VStack(alignment: message.role == .me ? .trailing : .leading, spacing: 6) {
            ForEach(message.images.indices, id: \.self) { index in
                let data = message.images[index]
                if data.isEmpty {
                    CachedSentPicture(request: message.rpcId, index: index)
                } else if let ui = UIImage(data: data) {
                    ChatPicture(image: Image(uiImage: ui))
                        .frame(maxWidth: 210, maxHeight: 250)
                        .studioContext {
                            Button { UIPasteboard.general.image = ui } label: {
                                Label("复制图片", systemImage: "doc.on.doc")
                            }
                        }
                } else {
                    Text("这张图读不出来").font(.caption).foregroundStyle(Palette.failSoft)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .me ? .trailing : .leading)
    }
}
