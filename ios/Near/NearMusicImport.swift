import Foundation
import Darwin
import CryptoKit
import AVFoundation

struct MusicFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// 只接受工作区文件。逐级打开，拒绝链接、设备和管道；移动也只针对原目录里的同一份文件。
private final class WorkspaceAudio {
    let directory: FileHandle
    let file: FileHandle
    let name: String
    let original: stat

    init(_ input: String) throws {
        var path = input
        if path.hasPrefix("sandbox:") { path.removeFirst("sandbox:".count) }
        if path.hasPrefix("file://"), let url = URL(string: path), url.host?.isEmpty != false {
            path = url.path
        }
        let root = NearEngine.shared.workspacePath
        let aliases = [root + "/", "/root/workspace/"]
        for prefix in aliases where path.hasPrefix(prefix) {
            path.removeFirst(prefix.count)
            break
        }
        let parts = path.split(separator: "/").map(String.init)
        let invalid = MusicFailure("请传工作区内的普通音频文件，不支持越界路径、目录或符号链接")
        guard !path.hasPrefix("/"), !path.contains("\0"), !parts.contains(".."),
              let last = parts.last, last != "." else { throw invalid }
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW
        let rootFD = open(root, flags | O_DIRECTORY)
        guard rootFD >= 0 else { throw invalid }
        var parent = FileHandle(fileDescriptor: rootFD, closeOnDealloc: true)
        for part in parts.dropLast() {
            let fd = openat(parent.fileDescriptor, part, flags | O_DIRECTORY)
            guard fd >= 0 else { throw invalid }
            parent = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        let fd = openat(parent.fileDescriptor, last, flags | O_NONBLOCK)
        guard fd >= 0 else { throw MusicFailure("工作区没有这个文件或无法读取") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw invalid }
        directory = parent
        file = handle
        name = last
        original = info
    }

    func removeIfUnchanged() -> Bool {
        var now = stat()
        let fd = directory.fileDescriptor
        guard fstatat(fd, name, &now, AT_SYMLINK_NOFOLLOW) == 0,
              now.st_dev == original.st_dev, now.st_ino == original.st_ino,
              now.st_size == original.st_size,
              now.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
              now.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec else { return false }
        return unlinkat(fd, name, 0) == 0
    }
}

/// 单次导入的暂存文件。只有解码检查和目录写入都成功后，才允许移走原件。
struct NearMusicImport {
    static let maxBytes: Int64 = 128 * 1024 * 1024
    static let formats = ["mp3", "m4a", "aac", "wav", "flac"]
    static let tooLarge = MusicFailure("音频超过单首 128 MiB 限制")
    private let source: WorkspaceAudio?
    let url: URL
    let name: String

    static func prepare(path: String?, link: String?, reply: NearReply) async throws -> NearMusicImport {
        if let path, link == nil {
            let source = try WorkspaceAudio(path)
            guard source.original.st_size <= maxBytes else { throw tooLarge }
            let url = try temporaryURL(name: source.name, mime: nil)
            do {
                try Data().write(to: url, options: .withoutOverwriting)
                let output = try FileHandle(forWritingTo: url)
                var size: Int64 = 0
                while let data = try source.file.read(upToCount: 256 * 1024), !data.isEmpty {
                    try check(reply)
                    size += Int64(data.count)
                    guard size <= maxBytes else { throw tooLarge }
                    try output.write(contentsOf: data)
                }
                try output.close()
                guard size == source.original.st_size else { throw MusicFailure("导入期间文件有变动，请重试") }
                return NearMusicImport(source: source, url: url, name: source.name)
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
        guard path == nil, let link, let remote = URL(string: link), AudioDownload.allowed(remote) else {
            throw MusicFailure("path 和 url 二选一，仅支持无账号密码的 HTTPS 音频直链")
        }
        let (url, name) = try await AudioDownload.fetch(remote)
        return NearMusicImport(source: nil, url: url, name: name)
    }

    static func temporaryURL(name: String, mime: String?) throws -> URL {
        let ext = (name as NSString).pathExtension.lowercased()
        let types = ["audio/mpeg": "mp3", "audio/mp3": "mp3", "audio/mp4": "m4a",
                     "audio/x-m4a": "m4a", "audio/aac": "aac", "audio/x-aac": "aac",
                     "audio/wav": "wav", "audio/x-wav": "wav", "audio/flac": "flac", "audio/x-flac": "flac"]
        guard let format = formats.contains(ext) ? ext : types[mime ?? ""] else {
            throw MusicFailure("无法识别格式，请提供 mp3、m4a、aac、wav 或 flac 音频文件")
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(format)
    }

    static func check(_ reply: NearReply) throws {
        try Task.checkCancellation()
        guard reply.isPending else { throw CancellationError() }
    }

    func inspect(title: String?, artist: String?, reply: NearReply) throws -> NearLocalTrack {
        let invalid = MusicFailure("文件为空、损坏或无法解码，请使用可播放的音频原件，网页和受保护的歌曲不能导入")
        guard let audio = try? AVAudioFile(forReading: url),
              let pcm = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 1024) else { throw invalid }
        do { try audio.read(into: pcm, frameCount: 1024) } catch { throw invalid }
        let duration = Double(audio.length) / audio.processingFormat.sampleRate
        guard pcm.frameLength > 0, duration.isFinite, duration > 0 else { throw invalid }

        // 按内容去重，不持久化直链（可能有临时签名）和原始路径。
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Self.check(reply)
            hash.update(data: chunk)
        }
        let id = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let base = (name as NSString).deletingPathExtension
        return NearLocalTrack(id: id, title: String((title ?? (base.isEmpty ? "未命名" : base)).prefix(160)),
                              artist: String((artist ?? "").prefix(120)), format: url.pathExtension,
                              seconds: NearMusicLibrary.safeInt(duration))
    }

    func removeSource() -> Bool { source?.removeIfUnchanged() == true }
}

/// 一个请求一个串行 delegate。限制重定向、下载过程和最终大小，不把整首歌载入内存。
private final class AudioDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var completion: CheckedContinuation<(URL, String), Error>?
    private var cancelled = false
    private var failure: Error?
    private var result: (URL, String)?

    static func allowed(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil
    }

    static func fetch(_ url: URL) async throws -> (URL, String) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 16 // MCP 单轮 20 秒，留出校验和写盘时间
        let handler = AudioDownload()
        let session = URLSession(configuration: config, delegate: handler, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler(operation: {
            return try await withCheckedThrowingContinuation { continuation in
                session.delegateQueue.addOperation {
                    guard !handler.cancelled else { continuation.resume(throwing: CancellationError()); return }
                    handler.completion = continuation
                    session.downloadTask(with: url).resume()
                }
            }
        }, onCancel: {
            session.delegateQueue.addOperation {
                handler.cancelled = true
                session.invalidateAndCancel()
            }
        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, Self.allowed(url) else {
            failure = MusicFailure("音频重定向目标必须是 HTTPS 直链")
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if max(totalBytesWritten, totalBytesExpectedToWrite) > NearMusicImport.maxBytes {
            failure = NearMusicImport.tooLarge
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard failure == nil, let response = downloadTask.response as? HTTPURLResponse else { return }
        do {
            guard response.statusCode == 200 else { throw MusicFailure("音频下载失败（HTTP \(response.statusCode)）") }
            let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= NearMusicImport.maxBytes else { throw NearMusicImport.tooLarge }
            let name = response.suggestedFilename ?? response.url?.lastPathComponent ?? "音频"
            let url = try NearMusicImport.temporaryURL(name: name, mime: response.mimeType)
            try FileManager.default.moveItem(at: location, to: url)
            result = (url, name)
        } catch { failure = error }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let completion else { return }
        self.completion = nil
        if let result, error == nil, failure == nil {
            completion.resume(returning: result)
        } else {
            if let result { try? FileManager.default.removeItem(at: result.0) }
            completion.resume(throwing: failure ?? MusicFailure("音频下载失败或超时，请检查直链和网络"))
        }
    }
}
