import SwiftUI
import QuickLook
import ImageIO

struct ReplyFileCard: View {
    let file: ReplyFile
    @State private var preview: URL?
    @State private var local: URL?
    @State private var thumbnail: UIImage?
    @State private var failed = false
    @State private var size: String?

    var body: some View {
        Group {
            if let url = file.webURL {
                VStack(alignment: .leading, spacing: 5) {
                    if file.image {
                        RemoteChatPicture(url: url, label: file.name).id(url)
                            .frame(maxWidth: 235)
                    }
                    Link(destination: url) { label("打开链接") }
                    if ["mp4", "mov", "m4v", "m3u8"].contains(url.pathExtension.lowercased()) {
                        ChatVideoExport(url: url).id(url)
                    } else {
                        ShareLink(item: url) { Label("分享链接", systemImage: "square.and.arrow.up") }
                            .font(.caption)
                    }
                }
            } else {
                Button {
                    preview = local
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        if file.image {
                            Group {
                                if let thumbnail, let local {
                                    picture(Image(uiImage: thumbnail))
                                        .modifier(ChatPhotoActions(original: .file(local)))
                                } else if local == nil && !failed {
                                    ProgressView()
                                } else {
                                    Image(systemName: "photo").foregroundStyle(Palette.dim)
                                }
                            }
                            .frame(height: 220)
                        }
                        label(failed ? "附件已失效或无法读取" : local == nil ? "正在读取…" : (size.map { $0 + " · " } ?? "") + "点按预览")
                    }
                }
                .disabled(local == nil)
                .quickLookPreview($preview)
                .task(id: file.id) { await load() }
                if let local {
                    ShareLink(item: local) { Label("分享或存储", systemImage: "square.and.arrow.up") }
                        .font(.caption)
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.ink)
    }

    private func picture(_ image: Image) -> some View {
        image.resizable().scaledToFit()
            .frame(maxWidth: 235, maxHeight: 260)
            .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 14))
    }

    private func label(_ detail: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: file.image ? "photo" : "doc")
            VStack(alignment: .leading, spacing: 3) {
                Text(file.name).font(.subheadline.weight(.medium)).lineLimit(2).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(Palette.dim)
            }
        }
        .padding(10)
        .frame(maxWidth: 235, alignment: .leading)
        .background(Palette.line.opacity(0.35), in: RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 12))
    }

    @MainActor private func load() async {
        guard local == nil else { return }
        let root = URL(fileURLWithPath: NearEngine.shared.workspacePath, isDirectory: true)
        let result = await Task.detached(priority: .utility) { [file] () -> (URL, UIImage?)? in
            guard let url = try? file.localURL(workspace: root) else { return nil }
            guard file.image, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return (url, nil) }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                           kCGImageSourceCreateThumbnailWithTransform: true,
                                           kCGImageSourceThumbnailMaxPixelSize: 720]
            let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            return (url, thumb.map { UIImage(cgImage: $0) })
        }.value
        guard !Task.isCancelled else { return }
        if let url = result?.0, let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        }
        local = result?.0
        thumbnail = result?.1
        failed = result == nil
    }
}
