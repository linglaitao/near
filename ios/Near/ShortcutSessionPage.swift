import SwiftUI

/// 「快捷指令会话」：`设置 → 通用 → 快捷指令会话`。
/// 挑一条会话给「Ask Near」快捷指令 / Siri 用；不挑就用当前会话。
/// 存在 UserDefaults（`near.intent.session`），空串 = 当前会话。
enum ShortcutSessionStore {
    static let key = "near.intent.session"

    static var target: String {
        (UserDefaults.standard.string(forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ShortcutSessionPage: View {

    var toast: (String) -> Void

    @ObservedObject private var state = EngineState.shared
    @State private var picked: String = UserDefaults.standard.string(forKey: ShortcutSessionStore.key) ?? ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("快捷指令 / Siri 的「Ask Near」把话发到哪个会话。不选 = 当前会话。")
                .font(.system(.footnote))
                .foregroundStyle(Palette.dim)

            Button {
                picked = ""
                UserDefaults.standard.set("", forKey: ShortcutSessionStore.key)
                toast("快捷指令 → 当前会话")
            } label: {
                HStack {
                    Text("当前会话（不固定）").foregroundStyle(Palette.ink)
                    Spacer()
                    if picked.isEmpty { Image(systemName: "checkmark").foregroundStyle(Palette.ink) }
                }
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Divider()

            ForEach(state.sessions) { row in
                Button {
                    picked = row.id
                    UserDefaults.standard.set(row.id, forKey: ShortcutSessionStore.key)
                    toast("快捷指令 → \(row.displayTitle)")
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.displayTitle)
                                .foregroundStyle(Palette.ink)
                                .lineLimit(1)
                            Text(row.id)
                                .font(.system(.caption2))
                                .foregroundStyle(Palette.dimFaint)
                                .lineLimit(1)
                        }
                        Spacer()
                        if picked == row.id { Image(systemName: "checkmark").foregroundStyle(Palette.ink) }
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .task { await state.refreshSessions() }
    }
}
