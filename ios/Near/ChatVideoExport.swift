import SwiftUI

/// 流媒体播放列表只能分享地址。普通视频按需下载到临时文件，分享结束即清理。
struct ChatVideoExport: View {
    let url: URL
    @State private var preparing = false
    @State private var file: ShareFile?
    @State private var temporaryURL: URL?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                ShareLink(item: url) { Label("分享视频链接", systemImage: "link") }
                if url.pathExtension.lowercased() != "m3u8" {
                    Button {
                        failure = nil
                        preparing.toggle()
                    } label: {
                        Label(preparing ? "取消下载" : "另存或分享视频",
                              systemImage: preparing ? "xmark.circle" : "square.and.arrow.up")
                    }
                    .frame(minHeight: 44)
                }
            }
            if let failure { Text(failure).foregroundStyle(Palette.failDeep) }
        }
        .font(.caption)
        .sheet(item: $file, onDismiss: cleanUp) { ActivityView(items: [$0.url]) }
        .onDisappear { if file == nil { cleanUp() } }
        .task(id: preparing) {
            guard preparing else { return }
            do {
                let (download, response) = try await URLSession.shared.download(from: url)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      http.mimeType?.hasPrefix("video/") == true || http.mimeType == "application/octet-stream"
                else { throw URLError(.badServerResponse) }
                let destination = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
                try FileManager.default.moveItem(at: download, to: destination)
                temporaryURL = destination
                file = ShareFile(url: destination)
            } catch {
                guard !Task.isCancelled else { return }
                failure = "视频下载失败 · " + error.localizedDescription
            }
            preparing = false
        }
    }

    private func cleanUp() {
        guard let temporaryURL else { return }
        try? FileManager.default.removeItem(at: temporaryURL)
        self.temporaryURL = nil
    }
}
