import SwiftUI
import UIKit

extension NearWorseQuery.Container {
    var isHome: Bool { path == NearWorseQuery.currentContainerPath }

    var displayTitle: String {
        if isHome { return NearWorseQuery.currentAppName }
        if !appName.isEmpty && appName != bundleID { return appName }
        if !bundleID.isEmpty { return bundleID }
        return "未识别的" + kind
    }

    var kind: String {
        switch parent {
        case NearWorseQuery.rootApplication: return "App"
        case NearWorseQuery.rootPluginKit: return "插件"
        case NearWorseQuery.rootDaemon: return "系统服务"
        default: return "容器"
        }
    }

    var isOtherInstallation: Bool {
        !isHome && !bundleID.isEmpty && bundleID == NearWorseQuery.currentBundleID
    }
}

// 仅在用户打开联网补全后按当前页查询。用精确的 bundle ID 匹配，不上传 UUID 或路径。
actor NearStoreCatalog {
    struct Listing: Sendable {
        let title: String
        let artwork: URL?
    }
    private struct Lookup: Decodable {
        struct Item: Decodable {
            let bundleId: String
            let trackName: String
            let artworkUrl100: URL?
        }
        let results: [Item]
    }

    static let shared = NearStoreCatalog()
    private let session = URLSession(configuration: .ephemeral)
    private var cache: [String: Listing] = [:]
    private var nextRequest = Date.distantPast

    func lookup(_ id: String) async -> Listing? {
        guard id.count <= 255, id.contains("."),
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                      || (97...122).contains($0) || $0 == 45 || $0 == 46 }) else { return nil }
        if let listing = cache[id] { return listing }
        do {
            while nextRequest > Date() {
                try await Task.sleep(nanoseconds: UInt64(min(3.1, max(0.01, nextRequest.timeIntervalSinceNow)) * 1e9))
                if let listing = cache[id] { return listing }
            }
            try Task.checkCancellation()
            guard UserDefaults.standard.bool(forKey: "near.sandbox.storeArtwork"),
                  var components = URLComponents(string: "https://itunes.apple.com/lookup") else { return nil }
            components.queryItems = [URLQueryItem(name: "bundleId", value: id),
                                     URLQueryItem(name: "country", value: Locale.current.region?.identifier ?? "US")]
            guard let url = components.url else { return nil }
            nextRequest = Date().addingTimeInterval(3.1)
            let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 10))
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 2_000_000,
                  let item = try JSONDecoder().decode(Lookup.self, from: data).results.first(where: { $0.bundleId == id })
            else { return nil }
            try Task.checkCancellation()
            let artwork = item.artworkUrl100.flatMap { image in
                image.scheme == "https" && image.host?.hasSuffix(".mzstatic.com") == true ? image : nil
            }
            let listing = Listing(title: item.trackName, artwork: artwork)
            if cache.count >= 512 { cache.removeAll(keepingCapacity: true) }
            cache[id] = listing
            return listing
        } catch {
            return nil
        }
    }
}

struct NearContainerIcon: View {
    let title: String
    let own: Bool
    var artwork: URL?

    private static let local: UIImage? = {
        let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        let filenames = primary?["CFBundleIconFiles"] as? [String]
        return UIImage(named: filenames?.last ?? "AppIcon60x60")
    }()

    var body: some View {
        Group {
            if own, let image = Self.local {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let artwork {
                AsyncImage(url: artwork) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                    else { fallback }
                }
            } else {
                fallback
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 9, style: .continuous))
        .accessibilityHidden(true)
    }

    private var fallback: some View {
        ZStack {
            Palette.ink.opacity(0.08)
            if title.hasPrefix("未识别") {
                Image(systemName: "app.dashed").foregroundStyle(Palette.inkMuted)
            } else {
                let label = title.split(separator: ".").last.map(String.init) ?? title
                Text(String(label.prefix(1)).uppercased())
                    .font(VisualTheme.isStudio ? .studio() : .headline)
                    .foregroundStyle(Palette.ink)
            }
        }
    }
}
