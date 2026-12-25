import Foundation
import UniformTypeIdentifiers

/// 保留引擎给的原始引用，历史翻页时不在主线程解码整页图片。
struct ReplyFile: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let image: Bool
    let encoded: String?
    let location: String?

    // 有些回复只给 Markdown 文件链接，原文保留，另提供可点开的卡片。
    private static let link = try? NSRegularExpression(pattern: #"(!?)\[[^\]\n]*\]\(([^)\n]+)\)"#)

    static func links(in text: String) -> [ReplyFile] {
        guard text.contains("]("), let link else { return [] }
        let source = text as NSString
        return link.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
            let raw = source.substring(with: match.range(at: 2))
            let remote = raw.hasPrefix("https://") || raw.hasPrefix("http://")
            let path = remote ? raw : (raw.removingPercentEncoding ?? raw)
            let ext = ((path.components(separatedBy: "?").first ?? path) as NSString).pathExtension
            let type = UTType(filenameExtension: ext)
            let picture = match.range(at: 1).length > 0 || type?.conforms(to: .image) == true
            if remote {
                guard picture || ["pdf", "zip", "txt", "csv", "xlsx", "docx", "pptx"].contains(ext.lowercased()) else { return nil }
            } else {
                guard !path.contains("://") || path.hasPrefix("file://"),
                      picture || !ext.isEmpty else { return nil }
            }
            return ReplyFile(["type": picture ? "image" : "file", "url": path])
        }
    }

    static func parts(in data: [String: Any]) -> [ReplyFile] {
        let message = data["message"] as? [String: Any] ?? data
        let content = message["content"] as? [[String: Any]] ?? []
        let attachments = (message["attachments"] ?? data["attachments"]) as? [[String: Any]] ?? []
        return content.compactMap { ReplyFile($0) } + attachments.compactMap { item in
            var part = item
            part["type"] = "attachment"
            return ReplyFile(part)
        }
    }

    init(name: String, image: Bool, encoded: String?, location: String?) {
        self.name = name
        self.image = image
        self.encoded = encoded
        self.location = location
    }

    init?(_ part: [String: Any]) {
        let kind = part["type"] as? String ?? ""
        guard ["image", "file", "attachment", "image_url", "output_image", "output_file"].contains(kind) else { return nil }
        let sources = [part] + ["source", "attachment", "file", "image", "image_url", "data"]
            .compactMap { part[$0] as? [String: Any] }
        func field(_ keys: String...) -> String? {
            for source in sources {
                for key in keys {
                    if let value = source[key] as? String, !value.isEmpty { return value }
                }
            }
            return nil
        }
        var mime = field("mediaType", "mimeType", "media_type", "mime")?.lowercased()
        var path = field("url", "uri", "path", "filePath", "image_url", "href", "downloadUrl", "imageUrl")
        var payload = field("data", "base64", "image", "fileData", "b64_json")
        if let raw = payload, raw.hasPrefix("https://") || raw.hasPrefix("file://") || raw.hasPrefix("/root/workspace/") {
            path = raw
            payload = nil
        }
        if let uri = payload ?? path, uri.hasPrefix("data:"), let comma = uri.firstIndex(of: ",") {
            let header = uri[..<comma].dropFirst(5).split(separator: ";")
            mime = header.first.map(String.init) ?? mime
            payload = header.contains("base64") ? String(uri[uri.index(after: comma)...]) : nil
            path = nil
        }
        encoded = payload
        location = path
        let suggested = field("name", "filename", "fileName", "title") ?? path.map { URL(string: $0)?.lastPathComponent ?? ($0 as NSString).lastPathComponent }
        let leaf = ((suggested ?? "") as NSString).lastPathComponent
        let ext = (leaf as NSString).pathExtension
        let type = mime.flatMap { UTType(mimeType: $0) } ?? UTType(filenameExtension: ext)
        let isPicture = kind.contains("image") || mime?.hasPrefix("image/") == true || type?.conforms(to: .image) == true
        image = isPicture
        let base = ["", ".", "..", "/"].contains(leaf) ? (isPicture ? "图片" : "文件") : leaf
        let suffix = type?.preferredFilenameExtension ?? (isPicture ? "png" : nil)
        name = ext.isEmpty ? base + (suffix.map { "." + $0 } ?? "") : base
    }

    var webURL: URL? {
        guard let location, let url = URL(string: location),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }

    func localURL(workspace: URL) throws -> URL {
        if let encoded {
            guard let bytes = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), !bytes.isEmpty
            else { throw CocoaError(.fileReadCorruptFile) }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(name)
            try bytes.write(to: url, options: .atomic)
            return url
        }
        guard var path = location else { throw CocoaError(.fileNoSuchFile) }
        if path.hasPrefix("file://"), let url = URL(string: path) { path = url.path }
        if path.hasPrefix("sandbox:") { path.removeFirst("sandbox:".count) }
        let prefix = "/root/workspace/"
        if let marker = path.range(of: prefix) { path = String(path[marker.upperBound...]) }
        let root = workspace.standardizedFileURL.resolvingSymlinksInPath()
        let url = URL(fileURLWithPath: path, relativeTo: root).standardizedFileURL.resolvingSymlinksInPath()
        guard url.path.hasPrefix(root.path + "/"),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw CocoaError(.fileNoSuchFile) }
        return url
    }
}

extension ChatMessage {
    mutating func addReplyFiles(_ incoming: [ReplyFile]) {
        for file in incoming + ReplyFile.links(in: text) {
            // 同一步可能先到 stream，再到完整 message。
            if replyFiles.contains(where: {
                if let data = file.encoded { return $0.encoded == data }
                if let path = file.location { return $0.location == path }
                return $0.name == file.name
            }) { continue }
            replyFiles.removeAll { $0.name == file.name && $0.encoded == nil && $0.location == nil }
            replyFiles.append(file)
        }
    }
}
