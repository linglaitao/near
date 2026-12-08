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

            if showNew {
                newSessionSheet
            }
        }
        .ignoresSafeArea()
        // 每次打开都从磁盘刷一遍，不然删了、改了还是旧列表
        .onAppear { store.reloadSessions() }
    }

    private var navBar: some View {
        ZStack {
            Text("会话")
                .font(.system(.body, weight: .semibold))
                .foregroundStyle(Palette.ink)

            HStack {
                Button {
                    close()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(.callout, weight: .medium))
                        .foregroundStyle(Palette.dotGray)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(RowPressStyle())
                .padding(.leading, 14)

                Spacer()

                HStack(spacing: 2) {
                    Button {
                        withAnimation(.spring(response: 0.16, dampingFraction: 0.86)) { showMenu.toggle() }
                    } label: {
                        Image(systemName: Icon.filter)
                            .font(.system(.callout, weight: .medium))
                            .foregroundStyle(Palette.inkSoft)
                            .frame(width: 38, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())

                    Button {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) { showNew = true }
                    } label: {
                        Image(systemName: Icon.newChat)
                            .font(.system(.callout, weight: .medium))
                            .foregroundStyle(Palette.inkSoft)
                            .frame(width: 38, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())
                }
                .padding(4)
                .background(GlassSurface(radius: 22, strength: 0.9))
                .padding(.trailing, 14)
            }
        }
        .frame(height: 56)
        .padding(.top, Screen.top + 6)
    }

    private var list: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    Image(systemName: "folder")
                        .font(.system(.callout))
                        .foregroundStyle(Palette.iconGray)
                    Text("默认工作区")
                        .font(.system(.callout))
                        .foregroundStyle(Palette.inkSoft)
                    Image(systemName: "chevron.down")
                        .font(.system(.caption2, weight: .semibold))
                        .foregroundStyle(Color(hex: 0xC2C8D1))
                    Spacer()
                }
                .padding(.horizontal, 22)
                .padding(.top, 14)
                .padding(.bottom, 10)

                if store.sessions.isEmpty {
                    Text("还没有会话，点右上角那个笔新建一个")
                        .font(.system(.subheadline))
                        .foregroundStyle(Palette.faint)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else {
                    ForEach(store.sessions) { s in
                        Button {
                            store.selectSession(s)
                            store.showSessions = false
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(s.name)
                                        .font(.system(.callout))
                                        .foregroundStyle(Palette.ink)
                                        .lineLimit(1)
                                    if !s.preview.isEmpty {
                                        Text(s.preview)
                                            .font(.system(.caption))
                                            .foregroundStyle(Palette.dim)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                if s.pinned {
                                    Image(systemName: Icon.pin)
                                        .font(.system(.caption2))
                                        .foregroundStyle(Palette.faint)
                                }
                                Text(s.time)
                                    .font(.system(.footnote))
                                    .foregroundStyle(Palette.faint)
                                    .frame(minWidth: 44, alignment: .trailing)
                            }
                            .padding(.horizontal, 22)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RowPressStyle())
                        .contextMenu {
                            Button(role: .destructive) {
                                store.deleteSession(s)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }

                    Button {
                        showAll = true
                    } label: {
                        Text(showAll ? "已经到底了" : "展开其余会话")
                            .font(.system(.callout))
                            .foregroundStyle(Palette.dim)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 16)
                    }
                    .buttonStyle(RowPressStyle())
                }
            }
            .padding(.bottom, 190 + Screen.bottom)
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
                        .fill(Palette.hairline.opacity(0.18))
                        .frame(height: 1)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 2)

                    menuItem(icon: "folder.badge.plus", title: "添加工作区", checked: false) {
                        openSettings("home")
                    }
                }
                .frame(width: 220)
                .padding(.vertical, 4)
                .background(GlassSurface(radius: 22, strength: 1.25))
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
            withAnimation(.spring(response: 0.16, dampingFraction: 0.86)) { showMenu = false }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: checked ? "checkmark" : "square.dashed")
                    .font(.system(.caption2, weight: .bold))
                    .foregroundStyle(checked ? Palette.ink : .clear)
                    .frame(width: 16)
                Image(systemName: icon)
                    .font(.system(.body))
                    .foregroundStyle(Palette.inkSoft)
                Text(title)
                    .font(.system(.callout))
                    .foregroundStyle(Palette.ink)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 15)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
    }

    // MARK: - 新会话

    private var newSessionSheet: some View {
        ZStack(alignment: .bottom) {
            Palette.knob.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) { showNew = false }
                }

            VStack(spacing: 12) {
                Capsule()
                    .fill(Palette.knobOff)
                    .frame(width: 38, height: 5)
                    .padding(.top, 10)

                Text("新会话")
                    .font(.system(.callout, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                    .padding(.bottom, 2)

                VStack(spacing: 0) {
                    modelRow("DeepSeek V4.1 Flash", sub: "快，日常够用", id: "flash")
                    Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
                    modelRow("DeepSeek V4", sub: "想得更久，写长东西用", id: "v4")
                    Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
                    Button {
                        openSettings("model")
                    } label: {
                        HStack {
                            Text("自定义渠道")
                                .font(.system(.callout))
                                .foregroundStyle(Palette.inkSoft)
                            Spacer()
                            Text("未配置")
                                .font(.system(.subheadline))
                                .foregroundStyle(Palette.dim)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())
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
                        .background(Palette.cardSoft.opacity(0.6))
                    }

                    Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)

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
                        .background(Palette.cardSoft.opacity(0.6))
                    }
                }
                .background(cardBG)

                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Image(systemName: "shield")
                            .font(.system(.body))
                            .foregroundStyle(Palette.inkSoft)
                        Text("完全权限")
                            .font(.system(.callout))
                            .foregroundStyle(Palette.inkSoft)
                        Spacer()
                        Image(systemName: "checkmark")
                            .font(.system(.footnote, weight: .bold))
                            .foregroundStyle(Palette.ink)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .background(cardBG)

                Button {
                    store.currentMode = AgentMode.all.first { $0.name == pickedMode } ?? AgentMode.all[6]
                    store.currentWorkspace = pickedWS
                    store.startNewSession()
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) { showNew = false }
                    close()
                } label: {
                    Text("开始")
                        .font(.system(.callout, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Capsule().fill(Palette.iconDeep))
                }
                .buttonStyle(RowPressStyle())
                .padding(.top, 4)

                Spacer().frame(height: 24 + Screen.bottom)
            }
            .padding(.horizontal, 16)
            .background(GlassSurface(radius: 26, strength: 1.15))
            .transition(.move(edge: .bottom))
        }
    }

    private var cardBG: some View {
        GlassSurface(radius: 18, strength: 0.7)
    }

    private func modelRow(_ title: String, sub: String, id: String) -> some View {
        Button {
            newModel = id
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(.callout))
                        .foregroundStyle(newModel == id ? Palette.blue : Palette.inkSoft)
                    Text(sub)
                        .font(.system(.caption))
                        .foregroundStyle(Palette.tagText)
                }
                Spacer()
                if newModel == id {
                    Image(systemName: "checkmark")
                        .font(.system(.footnote, weight: .bold))
                        .foregroundStyle(Palette.blue)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
    }

    private func expandRow(icon: String, title: String, value: String,
                           expanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(.spring(response: 0.2, dampingFraction: 0.82)) { expanded.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(.body))
                    .foregroundStyle(Palette.inkSoft)
                Text(title)
                    .font(.system(.callout))
                    .foregroundStyle(Palette.inkSoft)
                Spacer()
                Text(value)
                    .font(.system(.subheadline))
                    .foregroundStyle(Palette.dim)
                Image(systemName: "chevron.right")
                    .font(.system(.caption, weight: .semibold))
                    .foregroundStyle(Palette.chevron)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
    }

    private func optionLine(_ name: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if on {
                    Image(systemName: "checkmark")
                        .font(.system(.caption2, weight: .bold))
                        .foregroundStyle(Palette.blue)
                }
                Text(name)
                    .font(.system(size: 15, weight: on ? .medium : .regular))
                    .foregroundStyle(on ? Palette.blue : Palette.inkSoft)
                Spacer()
            }
            .padding(.leading, 48)
            .padding(.trailing, 16)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
    }
}
