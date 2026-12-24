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

    private func selectionMark(_ selected: Bool) -> some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.body)
            .foregroundStyle(Color.accentColor)
            .opacity(selected ? 1 : 0)
            .accessibilityHidden(true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("选择 Siri 和快捷指令使用的会话。默认发送到当前会话。")
                .font(.system(.footnote))
                .foregroundStyle(Palette.dim)
                .padding(.bottom, 12)

            Button {
                picked = ""
                UserDefaults.standard.set("", forKey: ShortcutSessionStore.key)
                toast("快捷指令 → 当前会话")
            } label: {
                HStack {
                    Image(systemName: "bubble.left.and.bubble.right").accessibilityHidden(true)
                    Text("当前会话（不固定）").foregroundStyle(Palette.ink)
                    Spacer()
                    selectionMark(picked.isEmpty)
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(picked.isEmpty ? .isSelected : [])
            Divider()

            if let error = state.lastError {
                VStack(alignment: .leading, spacing: 6) {
                    Text(error).font(.footnote).foregroundStyle(Palette.dim)
                    Button("重试") {
                        Task { await state.refreshSessions() }
                    }
                    .disabled(state.loading)
                    .frame(minHeight: 44)
                }
                .padding(.top, 12)
            } else if state.sessions.isEmpty {
                if state.loading {
                    ProgressView("正在加载会话…").padding(.top, 16)
                } else {
                    Text("暂无可固定的会话")
                        .font(.subheadline)
                        .foregroundStyle(Palette.dim)
                        .padding(.top, 16)
                }
            }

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
                                .lineLimit(2)
                            Text(row.id)
                                .font(.system(.caption, design: .monospaced))
                                .truncationMode(.middle)
                                .foregroundStyle(Palette.dimFaint)
                                .lineLimit(1)
                        }
                        Spacer()
                        selectionMark(picked == row.id)
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(picked == row.id ? .isSelected : [])
                Divider()
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .task { await state.refreshSessions() }
    }
}
