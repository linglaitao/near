import SwiftUI

struct SessionsView: View {

    @ObservedObject var store: AppStore
    var openSettings: (String) -> Void
    var close: () -> Void

    @State private var showMenu = false
    @State private var showNew = false
    @State private var sortBy = 1
    @State private var pickedWS = "默认工作区"
    @State private var pickedMode = "无限制模式"
    @State private var newModel = "flash"
    @State private var wsExpanded = false
    @State private var modeExpanded = false
    @State private var showAll = false

    var body: some View {
        ZStack(alignment: .top) {
            AppBackground()

            VStack(spacing: 0) {
                navBar
                list
            }

            if showMenu { menu }

            DockBar(store: store, active: .chat, onChat: close, openSettings: openSettings)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 16 + Screen.bottom)

            if showNew {
                newSessionSheet
            }
        }
        .ignoresSafeArea()
    }

    private var navBar: some View {
        ZStack {
            Text("会话")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(Palette.ink)

            HStack {
                Button {
                    close()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(Color(hex: 0x9AA3AE))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 14)

                Spacer()

                HStack(spacing: 2) {
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) { showMenu.toggle() }
                    } label: {
                        Image(systemName: Icon.filter)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(Palette.inkSoft)
                            .frame(width: 38, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) { showNew = true }
                    } label: {
                        Image(systemName: Icon.newChat)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(Palette.inkSoft)
                            .frame(width: 38, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(4)
                .background(
                    Capsule().fill(Color.white.opacity(0.75))
                        .shadow(color: Palette.shadow.opacity(0.07), radius: 6, x: 0, y: 2)
                )
                .padding(.trailing, 14)
            }
        }
        .frame(height: 56)
        .padding(.top, Screen.top)
    }

    private var list: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    Image(systemName: "folder")
                        .font(.system(size: 15))
                        .foregroundColor(Color(hex: 0x6E7885))
                    Text("默认工作区")
                        .font(.system(size: 15.5))
                        .foregroundColor(Palette.inkSoft)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Color(hex: 0xC2C8D1))
                    Spacer()
                }
                .padding(.horizontal, 22)
                .padding(.top, 14)
                .padding(.bottom, 10)

                if store.sessions.isEmpty {
                    Text("还没有会话，点右上角那个笔新建一个")
                        .font(.system(size: 14))
                        .foregroundColor(Palette.faint)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else {
                    ForEach(store.sessions) { s in
                        Button {
                            store.showSessions = false
                        } label: {
                            HStack(spacing: 10) {
                                Text(s.name)
                                    .font(.system(size: 16.5))
                                    .foregroundColor(Palette.ink)
                                    .lineLimit(1)
                                Spacer()
                                if s.pinned {
                                    Image(systemName: Icon.pin)
                                        .font(.system(size: 11))
                                        .foregroundColor(Color(hex: 0xB8BFC8))
                                }
                                Text(s.time)
                                    .font(.system(size: 13.5))
                                    .foregroundColor(Palette.faint)
                                    .frame(minWidth: 44, alignment: .trailing)
                            }
                            .padding(.horizontal, 22)
                            .padding(.vertical, 15)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        showAll = true
                    } label: {
                        Text(showAll ? "已经到底了" : "展开其余会话")
                            .font(.system(size: 15))
                            .foregroundColor(Palette.dim)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 16)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 110 + Screen.bottom)
        }
    }

    private var menu: some View {
        VStack {
            Spacer().frame(height: Screen.top + 96)
            HStack {
                Spacer()
                VStack(spacing: 0) {
                    menuItem(icon: "clock", title: "按时间", checked: sortBy == 0) { sortBy = 0 }
                    menuItem(icon: "folder", title: "按工作区", checked: sortBy == 1) { sortBy = 1 }

                    Rectangle()
                        .fill(Color(hex: 0x8C9BAF).opacity(0.18))
                        .frame(height: 1)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 2)

                    menuItem(icon: "folder.badge.plus", title: "添加工作区", checked: false) {
                        openSettings("home")
                    }
                }
                .frame(width: 220)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color.white.opacity(0.97))
                        .shadow(color: Palette.shadow.opacity(0.2), radius: 23, x: 0, y: 12)
                )
                .padding(.trailing, 14)
            }
            Spacer()
        }
        .background(Color.black.opacity(0.001).onTapGesture { showMenu = false })
    }

    private func menuItem(icon: String, title: String, checked: Bool,
                          action: @escaping () -> Void) -> some View {
        Button {
            action()
            withAnimation(.easeOut(duration: 0.16)) { showMenu = false }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: checked ? "checkmark" : "square.dashed")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(checked ? Palette.ink : .clear)
                    .frame(width: 16)
                Image(systemName: icon)
                    .font(.system(size: 17))
                    .foregroundColor(Palette.inkSoft)
                Text(title)
                    .font(.system(size: 16))
                    .foregroundColor(Palette.ink)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 15)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 新会话

    private var newSessionSheet: some View {
        ZStack(alignment: .bottom) {
            Color(hex: 0x141E2D).opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.24)) { showNew = false }
                }

            VStack(spacing: 12) {
                Capsule()
                    .fill(Color(hex: 0xCDD3DB))
                    .frame(width: 38, height: 5)
                    .padding(.top, 10)

                Text("新会话")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Palette.ink)
                    .padding(.bottom, 2)

                VStack(spacing: 0) {
                    modelRow("DeepSeek V4.1 Flash", sub: "快，日常够用", id: "flash")
                    Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.12)).padding(.leading, 16)
                    modelRow("DeepSeek V4", sub: "想得更久，写长东西用", id: "v4")
                    Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.12)).padding(.leading, 16)
                    Button {
                        openSettings("model")
                    } label: {
                        HStack {
                            Text("自定义渠道")
                                .font(.system(size: 15.5))
                                .foregroundColor(Palette.inkSoft)
                            Spacer()
                            Text("未配置")
                                .font(.system(size: 14))
                                .foregroundColor(Palette.dim)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .background(cardBG)

                VStack(spacing: 0) {
                    expandRow(icon: "folder", title: "工作区", value: pickedWS, expanded: $wsExpanded)
                    if wsExpanded {
                        VStack(spacing: 0) {
                            ForEach(["DS Bot", "默认工作区"], id: \.self) { name in
                                optionLine(name, on: pickedWS == name) {
                                    pickedWS = name
                                    wsExpanded = false
                                }
                            }
                            optionLine("＋ 添加工作区", on: false) {
                                openSettings("home")
                            }
                        }
                        .background(Color(hex: 0xF8FAFD).opacity(0.6))
                    }

                    Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.12)).padding(.leading, 16)

                    expandRow(icon: "cpu", title: "模式", value: pickedMode, expanded: $modeExpanded)
                    if modeExpanded {
                        VStack(spacing: 0) {
                            ForEach(AgentMode.all.map { $0.name }, id: \.self) { name in
                                optionLine(name, on: pickedMode == name) {
                                    pickedMode = name
                                    modeExpanded = false
                                }
                            }
                        }
                        .background(Color(hex: 0xF8FAFD).opacity(0.6))
                    }
                }
                .background(cardBG)

                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Image(systemName: "shield")
                            .font(.system(size: 17))
                            .foregroundColor(Palette.inkSoft)
                        Text("完全权限")
                            .font(.system(size: 15.5))
                            .foregroundColor(Palette.inkSoft)
                        Spacer()
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(Palette.ink)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .background(cardBG)

                Button {
                    store.currentMode = AgentMode.all.first { $0.name == pickedMode } ?? AgentMode.all[6]
                    store.currentWorkspace = pickedWS
                    store.startNewSession()
                    withAnimation(.easeOut(duration: 0.24)) { showNew = false }
                    close()
                } label: {
                    Text("开始")
                        .font(.system(size: 16.5, weight: .medium))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Capsule().fill(Color(hex: 0x111418)))
                }
                .buttonStyle(.plain)
                .padding(.top, 4)

                Spacer().frame(height: 24 + Screen.bottom)
            }
            .padding(.horizontal, 16)
            .background(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(Color(hex: 0xF8FAFD).opacity(0.97))
                    .shadow(color: Palette.shadow.opacity(0.14), radius: 20, x: 0, y: -6)
            )
            .transition(.move(edge: .bottom))
        }
    }

    private var cardBG: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color.white)
            .shadow(color: Palette.shadow.opacity(0.05), radius: 5, x: 0, y: 2)
    }

    private func modelRow(_ title: String, sub: String, id: String) -> some View {
        Button {
            newModel = id
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 15.5))
                        .foregroundColor(newModel == id ? Palette.blue : Palette.inkSoft)
                    Text(sub)
                        .font(.system(size: 12))
                        .foregroundColor(Color(hex: 0x98A2AE))
                }
                Spacer()
                if newModel == id {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Palette.blue)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func expandRow(icon: String, title: String, value: String,
                           expanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { expanded.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 17))
                    .foregroundColor(Palette.inkSoft)
                Text(title)
                    .font(.system(size: 15.5))
                    .foregroundColor(Palette.inkSoft)
                Spacer()
                Text(value)
                    .font(.system(size: 14))
                    .foregroundColor(Palette.dim)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(hex: 0xC9CFD8))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func optionLine(_ name: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if on {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(Palette.blue)
                }
                Text(name)
                    .font(.system(size: 15, weight: on ? .medium : .regular))
                    .foregroundColor(on ? Palette.blue : Palette.inkSoft)
                Spacer()
            }
            .padding(.leading, 48)
            .padding(.trailing, 16)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
