import SwiftUI

/// 设置 → 角色：这一页是真能用的，滑块直接驱动 Live2D
struct CharacterSettingsPage: View {

    @ObservedObject var store: AppStore
    var push: (String) -> Void
    var toast: (String) -> Void

    @StateObject private var bridge = Live2DBridge()
    /// 推配置的请求序号，用来压掉拖动滑杆时那一串高频推送
    @State private var pushToken: Int = 0

    // 预览尺寸：圆圈是方的，全身是竖的
    private var isFacePreview: Bool { !store.role.fullBody }
    private var previewW: CGFloat { isFacePreview ? 148 : 200 }
    private var previewH: CGFloat { isFacePreview ? 148 : 268 }
    private var previewR: CGFloat { isFacePreview ? 74 : 26 }

    var body: some View {
        VStack(spacing: 0) {

            // 预览和「圆圈 / 全身」钉在顶上，滚到哪儿都能切形态看效果
            VStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : previewR,
                                     style: isFacePreview ? .circular : .continuous)
                        .fill(LinearGradient(colors: [Palette.orbTop, Palette.orbBottom],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        // 尺寸要和圆角对得上：圆脸时边长 148、半径 74 才是正圆。
                        // 之前这里多加了 2，圆角撑不满，四个角就会漏出来一点，看着像个方块
                        .frame(width: previewW, height: previewH)

                    Live2DView(
                        character: store.role.character,
                        settings: store.role,
                        command: store.command,
                        faceMode: isFacePreview,
                        bridge: bridge,
                        onReady: { _ in },
                        onTap: { part, _ in
                            store.pump(.emotion(part == "head" ? "shy" : "happy"))
                        },
                        onError: { _ in }
                    )
                    .frame(width: previewW, height: previewH)
                    .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : previewR,
                                                style: isFacePreview ? .circular : .continuous))
                }
                .shadow(color: Palette.shadow.opacity(0.14), radius: 17, x: 0, y: 12)
                .animation(Motion.spring(response: 0.38, dampingFraction: 0.86), value: isFacePreview)

                NearSegment(
                    options: ["圆圈", "全身"],
                    pick: Binding(
                        get: { store.role.fullBody ? 1 : 0 },
                        set: { store.setFullBody($0 == 1) }
                    )
                )
            }
            .padding(.top, 12)
            .padding(.bottom, 10)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 18) {

            // 模型与形态
            group("模型与形态") {
                VStack(spacing: 0) {
                    modelStrip
                        .padding(.top, 12)
                    Divider().overlay(Palette.hairline.opacity(0.14)).padding(.horizontal, 16)

                    HStack(spacing: 12) {
                        Text("默认形态")
                            .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                            .foregroundStyle(Palette.ink)
                        Spacer()
                        NearSegment(
                            options: ["圆圈", "全身"],
                            pick: Binding(
                                get: { store.role.fullBody ? 1 : 0 },
                                set: { store.setFullBody($0 == 1) }
                            )
                        )
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                }
            }

            // 外观调整
            group("外观调整") {
                VStack(spacing: 0) {
                    switchLine("显示角色", desc: "关掉就只剩聊天，Live2D 整个不加载",
                               on: $store.showCharacter)
                    divider
                    sliderRow("角色大小", value: $store.role.scale, range: 10...300, unit: "%")
                    divider
                    sliderRow("垂直位置", value: $store.role.offsetY, range: -200...450, unit: "%")
                    divider
                    sliderRow("透明度", value: $store.role.opacity, range: 20...100, unit: "%")
                    divider
                    switchLine("待机动画", desc: "角色在空闲时播放待机动作",
                               on: $store.role.idleAnim)
                    divider
                    // 只对大鱼有意义：这两个部件在小鱼身上是脸蛋，开了就把脸藏没了
                    if store.role.character == .big {
                        switchLine("隐藏鼻子部件", desc: "大鱼模型里那两块会被画成黑矩形，关掉就会露出来",
                                   on: $store.role.hideNose)
                    }
                }
            }

            // 圆脸取景
            group("圆脸取景") {
                VStack(spacing: 0) {
                    Text("上面两根管取景（框住哪一块），下面两根管那个圈本身。都是「圆圈」形态下才看得到效果。")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.dim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .padding(.bottom, 4)

                    sliderRowF("脸的位置",
                               value: Binding(
                                   get: { store.role.faceCenter },
                                   set: { store.role.faceCenter = $0 }
                               ),
                               range: 0.02...0.24, unit: "", decimals: 2)
                    divider
                    sliderRowF("放大倍数",
                               value: Binding(
                                   get: { store.role.faceZoom },
                                   set: { store.role.faceZoom = $0 }
                               ),
                               range: 2.8...6.5, unit: "×", decimals: 1)
                    divider
                    sliderRow("圆圈大小",
                              value: Binding(
                                  get: { store.role.faceSize },
                                  set: { store.role.faceSize = $0 }
                              ),
                              range: 80...280, unit: "")
                    divider
                    sliderRow("离顶距离",
                              value: Binding(
                                  get: { store.role.faceTop },
                                  set: { store.role.faceTop = $0 }
                              ),
                              range: 0...320, unit: "")
                }
            }

            // 交互行为
            group("交互行为") {
                VStack(spacing: 0) {
                    switchLine("跟随手指", desc: "角色是否跟随手指移动",
                               on: $store.role.followFinger)
                    divider
                    navLine("点击角色时", value: "轻微动作") { push("tapAction") }
                    divider
                    switchLine("跟随会话状态切换表情", desc: "根据对话内容自动切换表情",
                               on: $store.role.followMood)
                    divider
                    navLine("状态表情映射", value: "") { push("moodMap") }
                }
            }

            // 底部快捷栏
            group("底部快捷栏") {
                VStack(spacing: 0) {
                    switchLine("显示形态切换按钮", desc: "在底部快捷栏显示形态切换按钮",
                               on: $store.role.quickSwitch)
                }
            }

            Text("模型授权：CC BY-NC-SA 4.0 · 上善无形 / ZipZipPipe / 氵六青")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.faint)
                .multilineTextAlignment(.center)
                .padding(.top, 4)
                .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 190 + Screen.bottom)
            }
        }
        .onChange(of: store.role) { _ in
            pushRoleSoon()
        }
    }

    /// 拖滑杆的时候 role 每帧都变，每帧推一次等于一秒六十次跨进程 evaluateJavaScript。
    /// 攒 120 毫秒推一次，只推最后那一下，松手之后的值一定推得到
    private func pushRoleSoon() {
        pushToken &+= 1
        let mine = pushToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard mine == pushToken else { return }
            store.pushRoleConfig()
        }
    }

    // MARK: - 组件

    private var divider: some View {
        Divider().overlay(Palette.hairline.opacity(0.14)).padding(.horizontal, 16)
    }

    private var modelStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                modelCard(.big, emoji: "🐟")
                modelCard(.small, emoji: "🐠")
                addCard
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
    }

    private func modelCard(_ id: CharacterID, emoji: String) -> some View {
        let on = store.role.character == id
        return Button {
            store.switchCharacter(id)
            toast("换成\(id.title)了")
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    NearPill(round: true)
                        .fill(LinearGradient(colors: [Palette.orbTop, Palette.orbBottom],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 64, height: 64)
                    Text(emoji).font(.system(size: 27))
                }
                Text(id.title)
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .medium))
                    .foregroundStyle(Palette.ink)
                Text(id.desc)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dim)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(width: 108)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                    .fill(on ? Palette.blue.opacity(0.05) : Color.white.opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                    .strokeBorder(on ? Palette.blue : Palette.hairline.opacity(0.18), lineWidth: 1.5)
            )
            .overlay(alignment: .topTrailing) {
                if on {
                    ZStack {
                        NearPill(round: true).fill(Palette.blue).frame(width: 18, height: 18)
                        Image(systemName: "checkmark")
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .padding(6)
                }
            }
        }
        .buttonStyle(RowPressStyle())
    }

    private var addCard: some View {
        Button {
            push("live2dAdd")
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    NearPill(round: true)
                        .fill(Palette.wash)
                        .frame(width: 64, height: 64)
                    Image(systemName: "plus")
                        .font(VisualTheme.isStudio ? .studio() : .system(.title2, weight: .light))
                        .foregroundStyle(Palette.placeholder)
                }
                Text("添加")
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .medium))
                    .foregroundStyle(Palette.ink)
                Text("导入 .model3.json")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dim)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(width: 108)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                    .fill(Color.white.opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                    .strokeBorder(Palette.hairline.opacity(0.18), lineWidth: 1.5)
            )
        }
        .buttonStyle(RowPressStyle())
    }

    private func sliderRow(_ title: String, value: Binding<Double>,
                           range: ClosedRange<Double>, unit: String) -> some View {
        VStack(spacing: 6) {
            HStack {
                Text(title)
                    .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                    .foregroundStyle(Palette.ink)
                Spacer()
                Text("\(Int(value.wrappedValue))\(unit)")
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                    .foregroundStyle(Palette.dim)
            }
            Slider(value: value, in: range)
                .tint(Palette.blue)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func sliderRowF(_ title: String, value: Binding<Double>,
                            range: ClosedRange<Double>, unit: String,
                            decimals: Int) -> some View {
        VStack(spacing: 6) {
            HStack {
                Text(title)
                    .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                    .foregroundStyle(Palette.ink)
                Spacer()
                Text(String(format: "%.\(decimals)f%@", value.wrappedValue, unit))
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                    .foregroundStyle(Palette.dim)
            }
            Slider(value: value, in: range)
                .tint(Palette.blue)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func switchLine(_ title: String, desc: String? = nil,
                            on: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                    .foregroundStyle(Palette.ink)
                if let d = desc {
                    Text(d)
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            NearSwitch(on: on)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(minHeight: 52)
    }

    private func navLine(_ title: String, value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                    .foregroundStyle(Palette.ink)
                Spacer()
                if !value.isEmpty {
                    Text(value)
                        .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                        .foregroundStyle(Palette.dim)
                }
                Image(systemName: VisualTheme.isStudio ? "square" : "chevron.right")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .semibold))
                    .foregroundStyle(Palette.chevron)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
    }

    private func group<Content: View>(_ title: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
                .padding(.horizontal, 6)

            content()
                .contentCard(radius: 20)
                .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous))
        }
    }
}
