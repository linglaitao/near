import SwiftUI

// MARK: - 「内置浏览器」页
//
// 路线图 3.3。以前这页两行都写「App 未实现」—— 现在 `NearBrowser` 真做了：
// 一个常驻 WKWebView + 注入脚本给元素编号。
//
// 这一页给主人看三件事：
//   · 现在开着哪个页面（标题 / 地址）
//   · 页面上有哪些可点的元素（就是模型看到的同一份清单）
//   · 把工具开关关掉的能力 —— **常驻 WebView 不该背着他一直开着**
//
// 规矩同上：只报真的。`NearBrowser` 没打开过页面就是「还没打开」，
// 不摆一个空白浏览器冒充。

struct BrowserPage: View {

    var toast: (String) -> Void

    @ObservedObject private var browser = NearBrowser.shared
    @State private var rows: [[String: Any]] = []
    @State private var reading = false
    @State private var address: String = ""

    var body: some View {
        VStack(spacing: 18) {
            Color.clear.frame(height: 8)

            whatItIs
            addressCard
            // **真页面**（主人：「内置浏览器看不到画面」）。
            //
            // 以前这一页只有三张文字卡，没有任何 WebView —— 模型在后台
            // 用同一实例点来点去，主人什么也看不到。现在这块是同一个
            // `WKWebView`（`NearBrowser.shared.currentWebView`），
            // 大小跟着容器走，能看、能滚、能点。
            //
            // 给固定高度：ScrollView 里没有固有高度的 WKWebView 会被压成 0
            pageSurface
            pageCard
            // **小窗被关了的话，在这儿能重新打开**（主人原话：关掉预览可在浏览器里开回来）
            if browser.hasPage && !browser.previewShown {
                Button {
                    browser.showPreview()
                    toast("聊天页右下角的小窗又开回来了")
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "rectangle.on.rectangle")
                            .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                        Text("在聊天页显示预览小窗")
                            .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .medium))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Palette.ink)
                    .padding(14)
                    .contentCard(radius: 18)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
            }
            elementsCard

            Text("这个 WebView 是常驻的：模型在这个会话里打开过的页面会一直留着，"
                 + "登录态和滚动位置都不会丢。元素编号是一次性的 —— 页面一改就作废。")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 2)
        }
        .task {
            // 进页面读一次现有清单（没打开过就是空的）
            await read()
        }
        .onAppear {
            // 页面一出来就把 web 接管走（不能等它自己 `didMoveToWindow` 之后
            // 再看快照——那之间小窗拍到的会是空的）
            NearBrowser.shared.attachIfDetached()
        }
    }

    private var whatItIs: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "safari")
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                    .foregroundStyle(Palette.inkSoft)
                Text("她手上的浏览器")
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Spacer(minLength: 0)
            }
            bullet("browser_open", "打开一个网址（只认 http / https）")
            bullet("browser_read", "读页面：标题、地址、所有可点和看得见的元素（带编号）")
            bullet("browser_click", "点一个编号。走完整指针事件链，不是 el.click()")
            bullet("browser_type", "往输入框填字。走原生 value setter，受控组件也收得到")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    private func bullet(_ name: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(name)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(Palette.dimSoft)
                .frame(width: 118, alignment: .leading)
            Text(text)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dim)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: 地址

    private var addressCard: some View {
        HStack(spacing: 10) {
            TextField("https://…", text: $address)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(Palette.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit { Task { @MainActor in await go() } }

            Button {
                Task { @MainActor in await go() }
            } label: {
                Text("打开")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.ink)
            }
            .buttonStyle(.plain)
            .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(14)
        .contentCard(radius: 18)
        .padding(.horizontal, 16)
    }

    private func go() async {
        let line = await browser.open(address)
        toast(line.split(separator: "\n").first.map(String.init) ?? line)
        await read()
    }

    // MARK: 真页面（那个 WKWebView）

    /// 这一块是**同一个** `WKWebView`，不是副本。
    ///
    /// 高度写死 420：`ScrollView` 里的 `UIViewRepresentable` 没有固有高度，
    /// 不给就是 0 —— 页面「在但看不见」，又跟以前一样了
    private var pageSurface: some View {
        // **高度跟着屏幕走。** 原来写死 420：小屏上能看一点，大屏上就剩上半截
        // —— 主人说的「浏览器页面显示不全」有一半是这来的。
        // 下面仍是 ScrollView，所以只给「至少 60% 屏高」的下限，内容多了照样能滚
        NearBrowserSurface()
            .frame(height: max(420, Screen.height * 0.6))
            .background(Palette.card)
            .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                    .strokeBorder(Palette.hairline.opacity(0.2), lineWidth: 1)
            )
            .padding(.horizontal, 16)
    }

    // MARK: 当前页

    private var pageCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(browser.title.isEmpty ? "还没打开页面" : browser.title)
                .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .medium))
                .foregroundStyle(Palette.ink)
                .lineLimit(2)
            Text(browser.url.isEmpty ? "—" : browser.url)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(Palette.dim)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentCard(radius: 18)
        .padding(.horizontal, 16)
    }

    // MARK: 元素清单

    private var elementsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("她看到的元素")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .tracking(0.6)
                    .foregroundStyle(Palette.dim)
                Text("\(rows.count)")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dimFaint)
                Spacer()
                if reading {
                    ProgressView().scaleEffect(0.5).frame(width: 12, height: 12)
                }
                Button {
                    Task { @MainActor in await read() }
                } label: {
                    Text("重读")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                        .foregroundStyle(Palette.ink)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 6)

            VStack(spacing: 0) {
                if rows.isEmpty {
                    Text(browser.url.isEmpty
                         ? "还没打开页面 —— 打开一个才有清单"
                         : "这个页面上没有可点的元素（或者编号脚本还没跑）")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dimFaint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    ForEach(Array(rows.indices), id: \.self) { i in
                        rowView(rows[i])
                        if i < rows.count - 1 {
                            Divider()
                                .overlay(Palette.hairline.opacity(0.14))
                                .padding(.leading, 14)
                        }
                    }
                }
            }
            .contentCard(radius: 20)
            .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous))
        }
        .padding(.horizontal, 16)
    }

    private func rowView(_ r: [String: Any]) -> some View {
        let idx = (r["idx"] as? NSNumber)?.intValue ?? -1
        let tag = (r["tag"] as? String) ?? ""
        let text = (r["text"] as? String) ?? ""
        let x = (r["x"] as? NSNumber)?.intValue ?? 0
        let y = (r["y"] as? NSNumber)?.intValue ?? 0
        return HStack(alignment: .top, spacing: 8) {
            Text("\(idx)")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(Palette.dimFaint)
                .frame(width: 26, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                Text(text.isEmpty ? "（没有文字）" : text)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.inkSoft)
                    .lineLimit(1)
                Text("\(tag) · \(x),\(y)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Palette.dimFaint)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func read() async {
        guard !reading else { return }
        reading = true
        defer { reading = false }
        rows = await browser.index()
    }
}
