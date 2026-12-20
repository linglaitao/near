import SwiftUI

struct StudioShortcut: View {
    let icon: String
    let title: String
    let fill: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 15, weight: .medium))
                    .frame(width: 30, height: 26).background(StudioPanel(fill: fill))
                Text(title).font(.studio(12, relativeTo: .caption2)).lineLimit(1)
            }
            .foregroundStyle(StudioPalette.ink).frame(minWidth: 44, minHeight: 48)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct StudioActivityBanner: View {
    let phase: String
    let busy: Bool
    let tool: Bool
    let browsing: Bool
    @State private var finished = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var bannerColor: Color {
        if phase == "fail" { return StudioPalette.chat[0] }
        if phase == "waiting" { return StudioPalette.chat[5] }
        if browsing { return StudioPalette.chat[2] }
        if finished { return StudioPalette.chat[3] }
        if tool { return StudioPalette.chat[4] }
        return busy ? StudioPalette.chat[6] : StudioPalette.chat[1]
    }

    private var caption: String {
        if phase == "fail" { return "执行出错" }
        if phase == "waiting" { return "等待回应" }
        if browsing { return "浏览器操作中" }
        if busy { return tool ? "工具执行中" : "正在思考" }
        return finished && phase == "idle" ? "本轮结束" : ""
    }

    var body: some View {
        ZStack {
            if !caption.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: phase == "fail" ? "exclamationmark.triangle" : "waveform")
                        .font(.system(size: 16))
                    Text(caption).font(.studio(14, relativeTo: .caption)).lineLimit(1)
                        .foregroundStyle(StudioPalette.edge).padding(.horizontal, 3)
                        .background(phase == "fail" ? StudioPalette.paper : Color.clear)
                }
                .foregroundStyle(StudioPalette.ink)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(StudioPanel(fill: bannerColor))
                .id(caption)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(reduceMotion || !Motion.animEnabled ? nil : .easeOut(duration: 0.25), value: caption)
        .onChange(of: busy) { running in finished = !running && phase == "idle" }
        .task(id: finished) {
            guard finished else { return }
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if !Task.isCancelled { finished = false }
        }
    }
}

struct StudioBoot: View {
    var body: some View {
        ZStack {
            StudioWallpaper().ignoresSafeArea()
            VStack(spacing: 0) {
                StudioTitleBar(title: "NEAR.EXE", symbol: "desktopcomputer", trailing: "LIVE")
                VStack(spacing: 12) {
                    Image(systemName: "heart.text.square.fill")
                        .font(.system(size: 44)).foregroundStyle(StudioPalette.pink)
                    Text("心动直播间").font(.studio(26, relativeTo: .title))
                    HStack(spacing: 3) {
                        ForEach(0..<12, id: \.self) { index in
                            Rectangle().fill(index < 6 ? StudioPalette.pink : StudioPalette.raised)
                                .frame(width: 11, height: 8)
                        }
                    }.accessibilityHidden(true)
                }.padding(28)
            }
            .frame(maxWidth: 286)
            .modifier(StudioWindow())
            .foregroundStyle(StudioPalette.ink)
        }
    }
}

struct StudioEditWindow: ViewModifier {
    let title: String
    let prompt: String
    @Binding var presented: Bool
    @Binding var value: String
    var message: String = ""
    var secret: Bool = false
    var save: () -> Void

    func body(content: Content) -> some View {
        if VisualTheme.isStudio {
            content.disabled(presented).accessibilityHidden(presented)
                .overlay {
                    if presented {
                        ZStack {
                            Color.black.opacity(0.65).ignoresSafeArea()
                                .onTapGesture { presented = false }
                            VStack(spacing: 0) {
                                StudioTitleBar(title: title, symbol: "pencil", trailing: "EDIT")
                                VStack(alignment: .leading, spacing: 12) {
                                    if !message.isEmpty { Text(message).font(.studio(14)) }
                                    Group {
                                        if secret { SecureField(prompt, text: $value) }
                                        else { TextField(prompt, text: $value) }
                                    }
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .padding(12).background(StudioPalette.inset)
                                    .overlay(Rectangle().strokeBorder(StudioPalette.ink))
                                    .onSubmit { commit() }
                                    HStack(spacing: 12) {
                                        Button { presented = false } label: {
                                            Text("取消").frame(maxWidth: .infinity, minHeight: 44)
                                                .background(StudioPanel(fill: StudioPalette.inset))
                                        }
                                        Button(action: commit) {
                                            Text("保存").frame(maxWidth: .infinity, minHeight: 44)
                                                .background(StudioPanel(fill: StudioPalette.ocean))
                                        }
                                    }.buttonStyle(.plain)
                                }.padding(16)
                            }
                            .font(.studio()).foregroundStyle(StudioPalette.ink)
                            .frame(maxWidth: 344).modifier(StudioWindow()).padding(20)
                            .accessibilityAddTraits(.isModal)
                            .accessibilityAction(.escape) { presented = false }
                        }
                    }
                }
        } else {
            content.alert(title, isPresented: $presented) {
                TextField(prompt, text: $value)
                Button("取消", role: .cancel) {}
                Button(message.isEmpty ? "好" : "保存", action: save)
            } message: {
                if !message.isEmpty { Text(message) }
            }
        }
    }

    private func commit() {
        guard presented else { return }
        presented = false
        save()
    }
}

struct StudioContext<Items: View, Preview: View>: ViewModifier {
    let items: () -> Items
    let preview: () -> Preview
    @State private var presented = false

    func body(content: Content) -> some View {
        if VisualTheme.isStudio {
            content
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                    Haptics.select()
                    presented = true
                })
                .accessibilityAction(named: "操作菜单") { presented = true }
                .sheet(isPresented: $presented) {
                    StudioMenuSheet(presented: $presented, items: items)
                }
        } else if Preview.self == EmptyView.self {
            content.contextMenu(menuItems: items)
        } else {
            content.contextMenu(menuItems: items, preview: preview)
        }
    }
}

extension View {
    func studioContext<Items: View, Preview: View>(
        @ViewBuilder _ items: @escaping () -> Items,
        @ViewBuilder preview: @escaping () -> Preview
    ) -> some View {
        modifier(StudioContext(items: items, preview: preview))
    }
    func studioContext<Items: View>(@ViewBuilder _ items: @escaping () -> Items) -> some View {
        modifier(StudioContext(items: items, preview: { EmptyView() }))
    }
}

struct StudioMenuButtonStyle: PrimitiveButtonStyle {
    @Binding var presented: Bool
    @Binding var pending: (() -> Void)?
    func makeBody(configuration: Configuration) -> some View {
        Button {
            pending = { configuration.trigger() }
            presented = false
        } label: {
            configuration.label
                .font(.studio(16)).foregroundStyle(configuration.role == .destructive ? Palette.fail : StudioPalette.ink)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 14)
                .background(StudioPanel(fill: StudioPalette.inset))
        }.buttonStyle(.plain)
    }
}

struct StudioMenuSheet<Items: View>: View {
    @Binding var presented: Bool
    let items: () -> Items
    @State private var pending: (() -> Void)?

    var body: some View {
        ZStack {
            StudioWallpaper().ignoresSafeArea()
            ScrollView {
                VStack(spacing: 10) {
                    StudioTitleBar(title: "操作菜单", symbol: "list.bullet", trailing: "MENU")
                    items().buttonStyle(StudioMenuButtonStyle(presented: $presented, pending: $pending))
                    Button { presented = false } label: {
                        Text("关闭").font(.studio()).foregroundStyle(StudioPalette.ink)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(StudioPanel(fill: StudioPalette.ocean))
                    }.buttonStyle(.plain)
                }.padding(20)
            }
        }
        .presentationDetents([.medium, .large])
        .onDisappear {
            let action = pending
            pending = nil
            action?()
        }
    }
}

struct StudioMenu<Items: View, Trigger: View>: View {
    @ViewBuilder var items: () -> Items
    @ViewBuilder var label: () -> Trigger
    @State private var presented = false
    var body: some View {
        if VisualTheme.isStudio {
            Button { presented = true } label: { label() }
                .buttonStyle(.plain)
                .sheet(isPresented: $presented) {
                    StudioMenuSheet(presented: $presented, items: items)
                }
        } else {
            Menu(content: items, label: label)
        }
    }
}

extension View {
    @ViewBuilder
    func studioToast() -> some View {
        if VisualTheme.isStudio {
            self.background(StudioPanel(fill: StudioPalette.edge))
        } else {
            self.background(Capsule().fill(Palette.ink.opacity(0.9)))
        }
    }
}
