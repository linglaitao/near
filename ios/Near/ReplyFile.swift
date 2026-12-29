import Foundation
import UniformTypeIdentifiers

/// 保留引擎给的原始引用，历史翻页时不在主线程解码整页图片。
struct ReplyFile: Identifiable, Equatable {
    var id = UUID()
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

// 只生成气泡副本。RPC 去重、历史重建、转交给引擎的原文仍使用原始 text。
extension ChatMessage {
    var forDisplay: ChatMessage {
        guard text.contains("【文件：") || text.contains("/workspace/") else { return self }
        var copy = self
        // 老版本的回放偶尔把路径放在空文件块之后，先恢复为统一的块结构。
        let normalized = Self.displacedLocation?.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text),
            withTemplate: "$1\n$2\n【文件结束】") ?? text
        let files = NSMutableString(string: normalized)
        func collect(_ pattern: NSRegularExpression?, block: Bool) {
            guard let pattern else { return }
            let source = files as String
            let ns = source as NSString
            let matches = pattern.matches(in: source, range: NSRange(location: 0, length: ns.length))
            var additions: [ReplyFile] = []
            for match in matches.reversed() {
                let file: ReplyFile
                if block {
                    let name = ns.substring(with: match.range(at: 1))
                    guard ![".", ".."].contains(name) else { continue }
                    let body = ns.substring(with: match.range(at: 2))
                    let marker = "本机工作区文件，请从以下路径读取：\n"
                    if body.hasPrefix(marker) {
                        let path = String(body.dropFirst(marker.count))
                        guard path.hasPrefix("/"), !path.contains("\n") else { continue }
                        file = ReplyFile(name: name, image: false, encoded: nil, location: path)
                    } else {
                        guard role == .me, !body.isEmpty else { continue }
                        file = ReplyFile(name: name, image: false, encoded: Data(body.utf8).base64EncodedString(), location: nil)
                    }
                } else {
                    let raw = ns.substring(with: match.range(at: 1))
                    let path = raw.removingPercentEncoding ?? raw
                    guard let parsed = ReplyFile(["type": "file", "path": path]) else { continue }
                    file = parsed
                }
                files.replaceCharacters(in: match.range, with: block ? "" : "「\(file.name)」")
                additions.append(file)
            }
            for var file in additions.reversed() {
                if let path = file.location, copy.replyFiles.contains(where: { $0.location == path }) { continue }
                // 视图重算不能分配新的行身份，否则 Quick Look 会关闭、附件会反复读取。
                var key = id.uuid
                let index = UInt16(truncatingIfNeeded: copy.replyFiles.count)
                key.14 ^= UInt8(truncatingIfNeeded: index >> 8)
                key.15 ^= UInt8(truncatingIfNeeded: index)
                file.id = UUID(uuid: key)
                copy.replyFiles.append(file)
            }
        }
        collect(Self.fileBlockPattern, block: true)
        if role == .her { collect(Self.workspaceReference, block: false) }
        copy.text = (files as String).trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    private static let displacedLocation = try? NSRegularExpression(
        pattern: #"(?m)^(【文件：[^/\n】]+】)\n+【文件结束】\n(本机工作区文件，请从以下路径读取：\n/[^\n]+)$"#)
    private static let fileBlockPattern = try? NSRegularExpression(
        pattern: #"(?m)^【文件：([^/\n】]+)】\n([\s\S]*?)\n【文件结束】(?=\n|$)"#)
    private static let workspaceReference = try? NSRegularExpression(
        pattern: #"(?:!?\[[^\]\n]*\]\(|\x60)?((?:file://|sandbox:)?(?:(?:/private)?/var/mobile/Containers/[^\n]*?/guest)?/root/workspace/(?:imports/[A-Fa-f0-9-]{36}/[^\n\x60/<>，。！？；）)」\x22]+?|[^\s\x60<>，。！？；）)」\x22]+)\.[A-Za-z0-9]{1,12})(?=[\s\x60<>，。！？；）)」\x22,!?]|\.(?![A-Za-z0-9])|$)[\x60)]?"#)
}
