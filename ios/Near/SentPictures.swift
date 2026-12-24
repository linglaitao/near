import SwiftUI
import UIKit

/// 引擎历史只回传引用。仅用本机生成的 UUID 定位缓存，不打开事件里任意路径。
enum SentPictures {
    private static let queue = DispatchQueue(label: "near.sent-pictures", qos: .utility)

    private static func file(_ request: String, _ index: Int) -> URL? {
        guard request.hasPrefix("near:app:"),
              let id = UUID(uuidString: String(request.dropFirst("near:app:".count))),
              let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return root.appendingPathComponent("SentPictures", isDirectory: true)
            .appendingPathComponent("\(id.uuidString)-\(index).jpg")
    }

    static func store(_ pictures: [Data], request: String) {
        queue.async {
            for (index, bytes) in pictures.enumerated() {
                guard let url = file(request, index) else { return }
                do {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try bytes.write(to: url, options: [.atomic, .completeFileProtection])
                } catch { NearLog.log("chat", "图片缓存写入失败") }
            }
        }
    }

    static func load(_ request: String?, _ index: Int) async -> Data? {
        guard let request, let url = file(request, index) else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: try? Data(contentsOf: url)) }
        }
    }
}

struct CachedSentPicture: View {
    let request: String?
    let index: Int
    @State private var image: UIImage?
    @State private var missing = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(maxWidth: 210, maxHeight: 250)
                    .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 16))
                    .contextMenu {
                        Button("复制图片") { UIPasteboard.general.image = image }
                    }
            } else if missing {
                Label("本机没有这张历史图片", systemImage: "photo").font(.caption)
            } else {
                ProgressView()
            }
        }
        .task(id: request) {
            image = nil
            missing = false
            let bytes = await SentPictures.load(request, index)
            guard !Task.isCancelled else { return }
            image = bytes.flatMap { UIImage(data: $0) }
            missing = image == nil
        }
    }
}
