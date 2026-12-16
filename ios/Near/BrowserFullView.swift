import SwiftUI

// MARK: - 全屏内置浏览器（不是设置那一页）
//
// 主人原话：
//   · 「内置浏览器要 ai 自己打开」→ AI 调 `browser_open` 之后界面自己切到这一页
//   · 「在小窗点开别直接进设置」→ 小窗点开也是这一页，不经过设置风格那张卡片页
//   · 「浏览器页面显示不全」→ 页面拿满剩下的整块空间，不再写死 420 高度
//
// **和 `BrowserPage` 的区别**：那一页是设置里给主人看「她看到什么元素」的
// 诊断页（卡片堆叠）；这一页就是网页本身 —— 顶上一行地址栏，下面全是页面。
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
            Divider().overlay(Palette.hairline.opacity(0.2))
            // **拿满剩下的整块。** 以前 `BrowserPage` 里写死 420，
            // 一屏就只看见上半截 —— 这就是「显示不全」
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

    private var bar: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.tap()
                close()
            } label: {
                Text("完成")
                    .font(.system(.subheadline, weight: .medium))
                    .foregroundStyle(Palette.ink)
            }
            .buttonStyle(.plain)

            TextField("https://…", text: $address)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(Palette.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Palette.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Palette.hairline.opacity(0.2), lineWidth: 1)
                )
                .onSubmit { Task { @MainActor in await openAddress() } }

            Button {
                Haptics.tap()
                Task { @MainActor in await openAddress() }
            } label: {
                Image(systemName: "arrow.forward.circle.fill")
                    .font(.system(.title3))
                    .foregroundStyle(Palette.ink)
            }
            .buttonStyle(.plain)
            .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
            .accessibilityLabel("打开地址")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .padding(.top, Screen.top)
        .background(Palette.wash)
    }

    private func openAddress() async {
        let line = await browser.open(address)
        _ = line
    }
}
