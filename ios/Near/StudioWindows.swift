import SwiftUI

struct StudioBoot: View {
    var body: some View {
        ZStack {
            StudioWallpaper().ignoresSafeArea()
            VStack(spacing: 0) {
                StudioTitleBar(title: "NEAR.EXE", symbol: "desktopcomputer", trailing: "LIVE")
                VStack(spacing: 12) {
                    Image(systemName: "heart.text.square.fill")
                        .font(.system(size: 44)).foregroundStyle(StudioPalette.accent)
                    Text("心动直播间").font(.studio(26, relativeTo: .title))
                    HStack(spacing: 3) {
                        ForEach(0..<12, id: \.self) { index in
                            Rectangle().fill(index < 6 ? StudioPalette.pink : StudioPalette.lilac)
                                .frame(width: 11, height: 8)
                        }
                    }.accessibilityHidden(true)
                }.padding(28)
            }
            .frame(maxWidth: 286)
            .background(StudioPanel())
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
                            StudioPalette.ink.opacity(0.36).ignoresSafeArea()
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
                                    .padding(12).background(StudioPalette.white)
                                    .overlay(Rectangle().strokeBorder(StudioPalette.ink))
                                    .onSubmit { commit() }
                                    HStack(spacing: 12) {
                                        Button { presented = false } label: {
                                            Text("取消").frame(maxWidth: .infinity, minHeight: 44)
                                                .background(StudioPanel(fill: StudioPalette.white))
                                        }
                                        Button(action: commit) {
                                            Text("保存").frame(maxWidth: .infinity, minHeight: 44)
                                                .background(StudioPanel(fill: StudioPalette.mint))
                                        }
                                    }.buttonStyle(.plain)
                                }.padding(16)
                            }
                            .font(.studio()).foregroundStyle(StudioPalette.ink)
                            .frame(maxWidth: 344).background(StudioPanel()).padding(20)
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

struct StudioMenuButtonStyle: PrimitiveButtonStyle {
    @Binding var presented: Bool
    func makeBody(configuration: Configuration) -> some View {
        Button {
            presented = false
            configuration.trigger()
        } label: {
            configuration.label
                .font(.studio(16)).foregroundStyle(configuration.role == .destructive ? Palette.fail : StudioPalette.ink)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 14)
                .background(StudioPanel(fill: StudioPalette.white))
        }.buttonStyle(.plain)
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
                    ZStack {
                        StudioWallpaper().ignoresSafeArea()
                        ScrollView {
                            VStack(spacing: 10) {
                                StudioTitleBar(title: "操作菜单", symbol: "list.bullet", trailing: "MENU")
                                items().buttonStyle(StudioMenuButtonStyle(presented: $presented))
                                Button { presented = false } label: {
                                    Text("关闭").font(.studio()).foregroundStyle(StudioPalette.ink)
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                        .background(StudioPanel(fill: StudioPalette.mint))
                                }.buttonStyle(.plain)
                            }.padding(20)
                        }
                    }
                    .presentationDetents([.medium, .large])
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
            self.background(StudioPanel(fill: StudioPalette.accent))
        } else {
            self.background(Capsule().fill(Palette.ink.opacity(0.9)))
        }
    }
}
