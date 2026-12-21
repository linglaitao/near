import SwiftUI

// MARK: - 全屏内置浏览器（不是设置那一页）
//
// 主人原话：
//   · 「内置浏览器要 ai 自己打开」→ AI 调 `browser_open` 之后**只出右下角小窗**，
//     不弹全屏（2026-12-18 改：之前一开就整页糊上来，主人不要）
//   · 「在小窗点开别直接进设置」→ 小窗点开才是这一页
//   · 「浏览器没有鱼袋的好用」→ 这一版补上鱼袋的几样：
//       - 菜单里「请求电脑版 / 请求移动版」（按站点记住，重载生效）
//       - 刷新 / 返回上一页
//       - AI 正在操控时的顶部提示条（照鱼袋 presence）
//
// WebView 仍然是 `NearBrowser.shared.currentWebView` 那**同一个实例**：
// 不是副本，登录态、滚动位置、AI 正在点的元素全在这一个里。

struct BrowserFullView: View {

    var close: () -> Void

    @ObservedObject private var browser = NearBrowser.shared
    @State private var address: String = ""

    var body: some View {
        VStack(spacing: 0) {
            bar
            if browser.agentBusy {
                agentStrip
            }
            Divider().overlay(Palette.hairline.opacity(0.2))
            NearBrowserSurface()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Palette.wash)
        .onAppear {
            if address.isEmpty { address = browser.url }
        }
        .onChange(of: browser.url) { v in
            // **只有主人没在改地址栏时才跟随**。正在打字时被跳走会让人烦
            if address.isEmpty || address == v { address = v }
        }
    }

    /// AI 正在操作页面时的那条提示（鱼袋的「Agent 在操作」）
    private var agentStrip: some View {
        HStack(spacing: 6) {
            ProgressView().scaleEffect(0.55).frame(width: 12, height: 12)
            Text("AI 正在操作浏览器" + (browser.agentAction.map { " · \($0)" } ?? ""))
                .font(.system(.caption2, weight: .medium))
                .foregroundStyle(Palette.ink)
            Spacer(minLength: 0)
            Text(browser.title.isEmpty ? "…" : browser.title)
                .font(.system(.caption2))
                .foregroundStyle(Palette.dim)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(Palette.okText.opacity(0.10))
    }

    private var bar: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.tap()
                close()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(.subheadline, weight: .semibold))
                    .foregroundStyle(Palette.ink)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起浏览器")

            TextField("https://…", text: $address)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(Palette.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 10, style: .continuous)
                        .fill(Palette.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 10, style: .continuous)
                        .strokeBorder(Palette.hairline.opacity(0.2), lineWidth: 1)
                )
                .onSubmit { Task { @MainActor in await openAddress() } }

            Button {
                Haptics.tap()
                Task { @MainActor in await browser.reload() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(.subheadline, weight: .medium))
                    .foregroundStyle(Palette.ink)
            }
            .buttonStyle(.plain)
            .disabled(browser.url.isEmpty)
            .accessibilityLabel("刷新")

            // **更多的菜单**：跟 Safari / 鱼袋一样，能切「电脑版 / 移动版」
            StudioMenu {
                Button {
                    Task { @MainActor in await browser.switchContentMode(desktop: !browser.desktopMode) }
                } label: {
                    Label(browser.desktopMode ? "请求移动版网站" : "请求电脑版网站",
                          systemImage: browser.desktopMode ? "iphone" : "desktopcomputer")
                }
                Button {
                    Haptics.tap()
                    Task { @MainActor in await browser.goBack() }
                } label: {
                    Label("返回上一页", systemImage: "chevron.backward")
                }
                Button {
                    Haptics.tap()
                    Task { @MainActor in await browser.reload() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(.subheadline, weight: .medium))
                    .foregroundStyle(Palette.ink)
            }
            .accessibilityLabel("更多")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .padding(.top, Screen.top)
        .background(VisualTheme.isStudio ? StudioPalette.raised : Palette.wash)
    }

    private func openAddress() async {
        let line = await browser.open(address)
        _ = line
    }
}
