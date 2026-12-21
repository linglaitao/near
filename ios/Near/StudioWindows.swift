import SwiftUI

struct StudioActivityBanner: View {
    let phase: String
    let busy: Bool
    let tool: Bool
    let browsing: Bool
    @State private var finished = false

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
        Group {
            if !caption.isEmpty {
                HStack(spacing: 3) {
                    StudioIcon(glyph: .star, size: 16)
                    Text(caption).font(.studio(12))
                }
                .padding(4).foregroundStyle(StudioPalette.ink)
                .background(bannerColor)
                .overlay(Rectangle().strokeBorder(StudioPalette.edge))
            }
        }
        .onChange(of: busy) { active in finished = !active && phase == "idle" }
        .task(id: finished) {
            guard finished else { return }
            do { try await Task.sleep(nanoseconds: 2_500_000_000) } catch { return }
            finished = false
        }
    }
}

struct StudioBoot: View {
    var body: some View {
        ZStack {
            StudioWallpaper().ignoresSafeArea()
            VStack(spacing: 0) {
                StudioTitleBar(title: "NEAR.EXE", trailing: "START")
                StudioArt.room.aspectRatio(348.0 / 227, contentMode: .fit)
                    .overlay { StudioCast(activity: .idle) }
                HStack {
                    Text("心动直播间")
                    Spacer()
                    Text("点击跳过 >>")
                }.padding(8).font(.studio(12)).foregroundStyle(StudioPalette.ink)
            }.modifier(StudioWindow()).frame(maxWidth: 348).padding(14)
        }.contentShape(Rectangle())
    }
}

private struct StudioDialog<BodyContent: View>: View {
    let title: String
    @Binding var presented: Bool
    @ViewBuilder var contents: () -> BodyContent

    private var dialogBody: some View {
        VStack(alignment: .leading, spacing: 4) { contents() }
            .frame(maxWidth: .infinity).padding(7)
    }

    var body: some View {
        ZStack {
            StudioPalette.edge.opacity(0.32).ignoresSafeArea()
                .onTapGesture { presented = false }
            VStack(spacing: 0) {
                StudioTitleBar(title: title, close: { presented = false })
                ViewThatFits(in: .vertical) {
                    dialogBody.fixedSize(horizontal: false, vertical: true)
                    ScrollView { dialogBody }
                }
            }
            .font(.studio(12)).foregroundStyle(StudioPalette.ink)
            .buttonStyle(StudioPress())
            .modifier(StudioWindow()).frame(maxWidth: 338).padding(12)
            .accessibilityAddTraits(.isModal)
        }
        .accessibilityAction(.escape) { presented = false }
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
                        StudioDialog(title: title, presented: $presented) {
                            if !message.isEmpty { Text(message).padding(4) }
                            Group {
                                if secret { SecureField(prompt, text: $value) }
                                else { TextField(prompt, text: $value) }
                            }
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .padding(10).background(StudioPanel(recessed: true))
                            .onSubmit { commit() }
                            HStack(spacing: 4) {
                                Button { presented = false } label: {
                                    Text("取消").frame(maxWidth: .infinity, minHeight: 40)
                                        .background(StudioPanel(fill: StudioPalette.title))
                                }
                                Button(action: commit) {
                                    Text("保存").frame(maxWidth: .infinity, minHeight: 40)
                                        .background(StudioPanel(fill: StudioPalette.accent))
                                }
                            }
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
                .modifier(StudioActions(presented: $presented, items: items))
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
                .font(.studio(12)).foregroundStyle(configuration.role == .destructive ? Palette.fail : StudioPalette.ink)
                .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                .padding(.horizontal, 14)
                .background(StudioPanel(fill: StudioPalette.inset))
        }.buttonStyle(StudioPress())
    }
}

// Invoke the action after dismissal so it can safely present another window.
private struct StudioActions<Items: View>: ViewModifier {
    @Binding var presented: Bool
    let items: () -> Items
    @State private var pending: (() -> Void)?

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: $presented, onDismiss: {
            let action = pending
            pending = nil
            action?()
        }) {
            ZStack {
                StudioWallpaper().ignoresSafeArea()
                StudioDialog(title: "操作菜单", presented: $presented) {
                    items().buttonStyle(StudioMenuButtonStyle(presented: $presented, pending: $pending))
                }
            }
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
                .buttonStyle(StudioPress())
                .modifier(StudioActions(presented: $presented, items: items))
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
            self.background(NearPill().fill(Palette.ink.opacity(0.9)))
        }
    }
}
