import Foundation
import Combine

/// 置顶表。**按引擎的 `session-…` 存**。
///
/// 为什么不是沿用 `SessionStore.setPinned`：
///   那份是按 App 本地会话 uuid 存进本地 JSON 文件的。可列表行现在整个来自引擎
///   （`session/list` 的 `sessionId`），点「置顶」传进去的是引擎 id，
///   `SessionStore.load(引擎id)` 在磁盘上根本找不到那个文件，`setPinned`
///   直接 `guard` 返回 —— 界面看着点了没反应，pin 永远不亮。
///   两边唯一都对得上的身份只有引擎 sessionId，所以键换成它。
///
/// 为什么不用一张「本地 uuid ⇄ 引擎 id」映射表：
///   映射要跟着每次 `session/create` 一起维护，多一处可以失配的状态；
///   而置顶本身表达的是「这条会话我常看」，跟 App 本地那份消息缓存没关系。
///   直接拿引擎 id 当键，少一层能出错的地方。
///
/// 为什么是 `ObservableObject`：`@Published` 一变，列表自己重排 / 重画 pin，
/// 不用在视图里手动维护第二份"哪几行被置顶了"的状态
final class PinStore: ObservableObject {

    static let shared = PinStore()

    private let key = "near.pins.v1"

    @Published private(set) var pinned: Set<String>

    private init() {
        pinned = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    /// 全部置顶的引擎 sessionId
    func allPinned() -> Set<String> { pinned }

    func isPinned(_ engineSessionId: String) -> Bool {
        guard !engineSessionId.isEmpty else { return false }
        return pinned.contains(engineSessionId)
    }

    /// 返回改完之后是不是置顶状态，方便调用方做触感 / 重排
    @discardableResult
    func setPinned(_ engineSessionId: String, _ want: Bool) -> Bool {
        guard !engineSessionId.isEmpty else { return false }
        var next = pinned
        if want {
            next.insert(engineSessionId)
        } else {
            next.remove(engineSessionId)
        }
        guard next != pinned else { return want }
        pinned = next
        persist()
        return want
    }

    @discardableResult
    func toggle(_ engineSessionId: String) -> Bool {
        setPinned(engineSessionId, !isPinned(engineSessionId))
    }

    /// 会话在引擎里没了：把它的置顶也清掉，别留一堆指向不存在会话的 id
    func prune(keeping alive: Set<String>) {
        let kept = pinned.intersection(alive)
        guard kept != pinned else { return }
        pinned = kept
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(Array(pinned).sorted(), forKey: key)
    }
}
