import SwiftUI
import Foundation
import UIKit
import UniformTypeIdentifiers

enum NearFileImport {
    static func read(_ url: URL, workspace: URL) async throws -> Attachment {
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let fm = FileManager.default
                if fm.isUbiquitousItem(at: url) {
                    do { try fm.startDownloadingUbiquitousItem(at: url) }
                    catch { continuation.resume(throwing: error); return }
                }
                // 协调读取会等待 iCloud 或第三方文件提供程序把文件交付到本机。
                var error: NSError?
                var result: Result<Attachment, Error>?
                NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { local in
                    result = Result { try importLocal(local, name: url.lastPathComponent, workspace: workspace) }
                }
                if let error { continuation.resume(throwing: error) }
                else if let result { continuation.resume(with: result) }
                else { continuation.resume(throwing: CocoaError(.fileReadUnknown)) }
            }
        }
    }

    private static func importLocal(_ url: URL, name: String, workspace: URL) throws -> Attachment {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey])
        guard info.isRegularFile == true else { throw CocoaError(.fileReadUnsupportedScheme) }
        if let size = info.fileSize, size <= 20 * 1024 * 1024 {
            let data = try Data(contentsOf: url)
            if info.contentType?.conforms(to: .image) == true, UIImage(data: data) != nil {
                return Attachment(name: name, imageData: data)
            }
            if !data.contains(0), let text = String(data: data, encoding: .utf8),
               !text.isEmpty, text.utf8.count <= 8000 {
                return Attachment(name: name, text: text)
            }
        }
        // PDF、压缩包及长文档保留原文件，避免转成乱码或只发送前 8000 字。
        let directory = workspace.appendingPathComponent("imports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: url, to: file)
        return Attachment(name: name, text: "本机工作区文件，请从以下路径读取：\n\(file.path)")
    }
}

struct AttachmentPicker: UIViewControllerRepresentable {
    let types: [UTType]
    var asCopy = true
    var multiple = true
    let finish: ([URL]) -> Void

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finish: ([URL]) -> Void
        init(_ finish: @escaping ([URL]) -> Void) { self.finish = finish }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish([]) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: asCopy)
        picker.allowsMultipleSelection = multiple
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

extension View {
    func fileImporter(isPresented: Binding<Bool>, documentTypes: [UTType],
                      onCompletion: @escaping (Result<[URL], Error>) -> Void) -> some View {
        sheet(isPresented: isPresented) {
            AttachmentPicker(types: documentTypes) { urls in
                isPresented.wrappedValue = false
                if !urls.isEmpty { onCompletion(.success(urls)) }
            }.ignoresSafeArea()
        }
    }
}
