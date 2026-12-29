#if NEAR_DIRECT
import Foundation
import CryptoKit

struct NearImageRequired: LocalizedError {
    var errorDescription: String? { "缺少开发者服务，可在本页安装开发者支持镜像后重连。" }
}

/// 只在用户确认后为 iOS 27 准备 Cryptex。固定版本与清单摘要，文件名不取自网络。
enum NearDeveloperImage {
    private static let mirror = "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/d35005adb77a9912fcacda65873cd7f08fb72f7f/PersonalizedImages/Xcode_iOS_DDI_Cryptex/"
    private static let manifestHash = "82dfaea6380c3c4e4c9f2d367b0f8524d3ccf3669ad5ce7d4a4f84b9daed61cb"
    private static let assets = [
        ("Cryptex1,GenericDmg", "Image.dmg"),
        ("Cryptex1,GenericTrustCache", "Image.dmg.trustcache"),
        ("Cryptex1,CryptexInfoPlist", "Image.dmg.cryptex_info"),
        ("Cryptex1,GenericVolume", "Image.dmg.root_hash")
    ]

    private static func file(_ name: String, in folder: URL, valid: (Data) -> Bool) async throws -> Data {
        try Task.checkCancellation()
        let target = folder.appendingPathComponent(name)
        if let cached = try? Data(contentsOf: target, options: .mappedIfSafe), valid(cached) {
            return cached
        }
        guard let url = URL(string: mirror + name) else { throw NearPhoneFailure("镜像下载地址无效。") }
        let (temp, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: temp) }
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let size = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...32 * 1024 * 1024).contains(size) else {
            throw NearPhoneFailure("下载开发者支持镜像失败（\(name)）。")
        }
        let bytes = try Data(contentsOf: temp, options: .mappedIfSafe)
        guard valid(bytes) else { throw NearPhoneFailure("开发者支持镜像校验失败（\(name)），安装已停止。") }
        try bytes.write(to: target, options: [.atomic, .completeFileProtection])
        return bytes
    }

    static func prepare() async throws -> URL {
        let fm = FileManager.default
        let root = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = root.appendingPathComponent("NearCryptex-27C47", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = try await file("BuildManifest.plist", in: folder) { data in
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == manifestHash
        }
        typealias Fields = [String: Any]
        let invalid = NearPhoneFailure("未找到匹配的 Cryptex 开发者支持镜像。")
        guard let plist = try PropertyListSerialization.propertyList(from: manifest, format: nil) as? Fields,
              let identities = plist["BuildIdentities"] as? [Fields],
              let identity = identities.first(where: {
                  let info = $0["Info"] as? Fields
                  return (info?["Variant"] as? String)?.hasSuffix("Developer Disk Image Cryptex") == true
              }), let entries = identity["Manifest"] as? Fields else { throw invalid }
        for (key, name) in assets {
            guard let row = entries[key] as? Fields, let info = row["Info"] as? Fields,
                  info["Path"] as? String == name, let digest = row["Digest"] as? Data else { throw invalid }
            _ = try await file(name, in: folder) { Data(SHA384.hash(data: $0)) == digest }
        }
        return folder
    }
}
#endif
