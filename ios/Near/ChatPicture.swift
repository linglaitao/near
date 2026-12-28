import SwiftUI
import Photos
import ImageIO

enum ChatPhoto {
    case data(Data)
    case file(URL)

    func save() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw EngineStateFailure("无法添加照片。请在「设置 → Near → 照片」允许添加照片。")
        }
        try await PHPhotoLibrary.shared().performChanges {
            let asset = PHAssetCreationRequest.forAsset()
            switch self {
            case .data(let data): asset.addResource(with: .photo, data: data, options: nil)
            case .file(let url): asset.addResource(with: .photo, fileURL: url, options: nil)
            }
        }
    }
}

struct ChatPhotoActions: ViewModifier {
    let original: ChatPhoto
    var copy: UIImage?
    var showButton = false
    @State private var saving = false
    @State private var result: String?

    private var saveButton: some View {
        Button {
            guard !saving else { return }
            saving = true
            Task { @MainActor in
                defer { saving = false }
                do {
                    try await original.save()
                    result = "已保存到相册"
                } catch {
                    result = "保存失败 · " + error.localizedDescription
                }
            }
        } label: {
            Label(saving ? "正在保存" : "保存图片", systemImage: "square.and.arrow.down")
        }.disabled(saving)
    }

    func body(content: Content) -> some View {
        content
            .studioContext {
                saveButton
                if let copy {
                    Button { UIPasteboard.general.image = copy } label: {
                        Label("复制图片", systemImage: "doc.on.doc")
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if showButton {
                    saveButton.font(.callout).foregroundStyle(.white)
                        .padding(.horizontal, 16).frame(minHeight: 44)
                        .background(.black.opacity(0.65), in: Capsule()).padding()
                }
            }
            .alert(result ?? "", isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } })) {
                Button("好", role: .cancel) {}
            }
    }
}

/// 缩略图和保存共用同一份响应。固定占位高度，加载完成不再把正在阅读的消息推走。
struct RemoteChatPicture: View {
    let url: URL
    let label: String
    @State private var loaded: (data: Data, image: UIImage)?
    @State private var failed = false

    var body: some View {
        Group {
            if let loaded {
                ChatPicture(image: Image(uiImage: loaded.image), label: label, original: .data(loaded.data))
            } else if failed {
                Text("图片未能加载，请打开原链接").font(.caption)
            } else { ProgressView() }
        }
        .frame(maxWidth: .infinity).frame(height: 220)
        .task(id: url) {
            guard loaded == nil else { return }
            failed = false
            do {
                let result = try await Self.fetch(url)
                try Task.checkCancellation()
                loaded = result
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private nonisolated static func fetch(_ url: URL) async throws -> (Data, UIImage) {
        let (data, response) = try await URLSession.shared.data(from: url)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw URLError(.badServerResponse) }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 2048]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw URLError(.cannotDecodeContentData)
        }
        return (data, UIImage(cgImage: cg))
    }
}

/// 各入口复用已经解码的图，预览网络图时无需再次请求。
struct ChatPicture: View {
    let image: Image
    var label = "图片"
    let original: ChatPhoto
    var copy: UIImage?
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            image.resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 13))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label.isEmpty ? "查看大图" : "查看大图，\(label)")
        .modifier(ChatPhotoActions(original: original, copy: copy))
        .fullScreenCover(isPresented: $showing) {
            PictureViewer(image: image)
                .modifier(ChatPhotoActions(original: original, copy: copy, showButton: true))
        }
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
                    ChatPicture(image: Image(uiImage: ui), original: .data(data), copy: ui)
                        .frame(maxWidth: 210, maxHeight: 250)
                } else {
                    Text("这张图读不出来").font(.caption).foregroundStyle(Palette.failSoft)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .me ? .trailing : .leading)
    }
}
