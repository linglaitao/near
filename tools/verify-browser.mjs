// 反向验证：`内置浏览器` 与 `delegate 撞名不误报` 有没有牙齿。
//
// 路线图 3.3。以前 `NearBrowserCatalogBridge` 是空壳：catalog 恒 nil、
// invoke 恒回「没接」—— 于是 `NearBrowserAbility.all` 是空数组，模型看不见浏览器。
//
// 现在真接了常驻 WKWebView + 注入脚本。这一层最容易踩的坑：
//   ① 每次调用新开 WebView（丢登录态、丢 SPA 路由）
//   ② 用 `el.click()`（对 React/Vue 常常不生效，要完整指针事件链）
//   ③ 直接 `el.value = x`（受控组件收不到，要走原型上的 setter + input 事件）
//   ④ 离屏 WebView 不给视口（innerWidth = 0 → 所有元素被跳过 → 空清单）
//   ⑤ 只许 http/https（`file://` 能读本地文件、`javascript:` 能执行任意脚本）
//
// 另外：`swift-actor` 那条判据把 `func webView(_:didFinish:)` 的定义
// 当成「直调 @MainActor 方法」了 —— 名字跟 `NearBrowser.webView()` 撞，
// 纯误报。这里一并证它修掉了。

import { readFileSync } from "node:fs";

const browser = readFileSync("ios/Near/NearBrowser.swift", "utf8");
const ability = readFileSync("ios/Near/NearBrowserAbility.swift", "utf8");
const actorTool = readFileSync("tools/swift-actor.mjs", "utf8");

const rules = {
  // 常驻：`webView()` 里先看有没有现成的。
  // **用字符串包含，别用正则** —— 正则里 `{` 和 `(` 都要转义，
  // 转义一多判据自己就出错了（这一条我第一版就写歪了）
  persistentWebView: (s) => s.includes("if let web { return web }"),
  // 完整指针事件链
  pointerChain: (s) =>
    s.includes("new PointerEvent('pointerdown'") && s.includes("new MouseEvent('mousedown'")
    && s.includes("new MouseEvent('click'"),
  // 受控组件要走原型 setter
  nativeSetter: (s) =>
    s.includes("Object.getOwnPropertyDescriptor(proto, 'value')")
    && s.includes("new Event('input', { bubbles: true })"),
  // 注入脚本要在 documentStart（SPA 等 finished 时 DOM 还是空）
  atDocumentStart: (s) => s.includes("injectionTime: .atDocumentStart"),
  // 离屏 WebView 要给视口（否则 innerWidth=0，全被跳过）
  viewport: (s) => s.includes("w.frame = CGRect(x: 0, y: 0, width: 390, height: 844)"),
  // 看不见的元素不编号
  skipInvisible: (s) => s.includes("r.width <= 0 || r.height <= 0"),
  // 只许 http/https
  schemeGate: (s) =>
    s.includes('scheme == "http" || scheme == "https"') && s.includes("decisionHandler(.cancel)"),
  // bridge 不再是空的
  bridgeLive: (s) => s.includes("var catalog: NearBrowserCatalog? {")
    && s.includes("NearBrowserCatalog(actions: ["),
  // catalog 里那四个动作都在
  fourActions: (s) =>
    s.includes('"browser_open"') && s.includes('"browser_read"')
    && s.includes('"browser_click"') && s.includes('"browser_type"'),
  // 没登记的动作不执行
  rejectsUnknown: (s) => s.includes('done("没有这个动作：'),
  // **没打开过页面时别白建 WebView** —— `index` 返回空、`click`/`type` 说「先 open」。
  // 一进页面就白建一个几十 MB 的实例，而主人可能只是点开看一眼
  noLazyBuild: (s) => {
    const i = s.indexOf("func index() async -> [[String: Any]]");
    if (i < 0) return false;
    const seg = s.slice(i, i + 900);
    return seg.includes("if let existing = web") && seg.includes("return []");
  },
  clickGuardsWeb: (s) => {
    const i = s.indexOf("func click(idx: Int)");
    if (i < 0) return false;
    return s.slice(i, i + 500).includes("guard let w = web else");
  },
  typeGuardsWeb: (s) => {
    const i = s.indexOf("func type(idx: Int, text: String)");
    if (i < 0) return false;
    return s.slice(i, i + 500).includes("guard let w = web else");
  },
  // **判据本身**：定义行要跳过。
  //
  // 用「有没有那么一行」来判，**不去匹配那行里的正则转义** ——
  // 原文是 `if (new RegExp('(?:^|\\\\s)func\\\\s+' + name + '\\\\s*[(<]').test(line)) continue;`，
  // 反斜杠在两套语言里各转义一次，写正则去套必然转错（这条我自己栽过两回）
  skipsDefinition: (s) => s.split("\n").some((l) =>
    l.includes("new RegExp(") && l.includes("func") && l.includes("continue;")
    && l.includes("test(line)")),
};

const cases = [
  { name: "① 现状", browser, ability, tool: actorTool, want: {
      persistentWebView: true, pointerChain: true, nativeSetter: true,
      atDocumentStart: true, viewport: true, skipInvisible: true,
      schemeGate: true, bridgeLive: true, fourActions: true,
      rejectsUnknown: true, skipsDefinition: true,
      noLazyBuild: true, clickGuardsWeb: true, typeGuardsWeb: true } },
  { name: "② 每次新开 WebView（丢登录态 / 丢路由）",
    browser: browser.replace("if let web { return web }", "// 不复用"),
    ability, tool: actorTool,
    want: { persistentWebView: false } },
  { name: "③ 只用 el.click()（React/Vue 不生效）",
    browser: browser.replace(/el\.dispatchEvent\(new PointerEvent\('pointerdown', opts\)\);/, "")
                   .replace(/el\.dispatchEvent\(new MouseEvent\('mousedown', opts\)\);/, ""),
    ability, tool: actorTool,
    want: { pointerChain: false } },
  { name: "④ 直接 el.value = x（受控组件收不到）",
    browser: browser.replace(/var desc = Object\.getOwnPropertyDescriptor\(proto, 'value'\);/, "var desc = null;")
                   .replace(/el\.dispatchEvent\(new Event\('input', \{ bubbles: true \}\)\);/, ""),
    ability, tool: actorTool,
    want: { nativeSetter: false } },
  { name: "⑤ 注入等到 documentEnd（SPA 时 DOM 还是空）",
    // 2026-12-18：现在有两处 atDocumentStart（元素脚本 + 桌面视口修正脚本），
    // 反向例要**全换**才测得出「注入时机退化了」
    browser: browser.split("injectionTime: .atDocumentStart").join("injectionTime: .atDocumentEnd"),
    ability, tool: actorTool,
    want: { atDocumentStart: false } },
  { name: "⑥ 离屏 WebView 不给视口（innerWidth=0，全被跳过）",
    browser: browser.replace("w.frame = CGRect(x: 0, y: 0, width: 390, height: 844)", "// 不给大小"),
    ability, tool: actorTool,
    want: { viewport: false } },
  { name: "⑦ 不跳不可见元素（模型对着点不中的号瞎点）",
    browser: browser.replace("if (r.width <= 0 || r.height <= 0) { continue; }", "// 不跳"),
    ability, tool: actorTool,
    want: { skipInvisible: false } },
  { name: "⑧ 什么 scheme 都放（file:// 能读本地文件）",
    // **两处都要换。** 源码里 scheme 判断有两处（`open` 里那道前置闸、
    // delegate 里那道导航闸），只换一处另一处仍然成立 —— 判据就永远绿
    browser: browser.split('scheme == "http" || scheme == "https"').join("true"),
    ability, tool: actorTool,
    want: { schemeGate: false } },
  { name: "⑨ bridge 退回空壳",
    browser,
    ability: ability.replace("NearBrowserCatalog(actions: [", "nil as NearBrowserCatalog?\n        _ = NearBrowserCatalogPlaceholder("),
    tool: actorTool,
    want: { bridgeLive: false } },
  { name: "⑩ catalog 少一个动作（模型少一条路）",
    browser,
    // `browser_type` 出现两次（工具定义 + switch 分支），两处都要换
    ability: ability.split('"browser_type"').join('"browser_typo"'),
    tool: actorTool,
    want: { fourActions: false } },
  { name: "⑪ 未登记的动作也执行",
    browser,
    ability: ability.replace('done("没有这个动作：\\(action)", true)', 'done("ok", false)'),
    tool: actorTool,
    want: { rejectsUnknown: false } },
  { name: "⑬ index 里白建 WebView（一进页面就吃几十 MB）",
    browser: browser.replace(
      "if let existing = web {\n            w = existing\n        } else {\n            return []\n        }",
      "w = webView()"),
    ability, tool: actorTool,
    want: { noLazyBuild: false } },
  { name: "⑭ click 不判「有没有页面」（为一次错调用白建实例）",
    browser: browser.replace(
      'guard let w = web else {\n            return "还没打开任何页面。先用 browser_open 打开一个网址"\n        }',
      "let w = webView()"),
    ability, tool: actorTool,
    want: { clickGuardsWeb: false } },
  { name: "⑫ 判据不再跳过定义行（delegate 撞名会误报）",
    browser, ability,
    // 把「跳过定义行」那句删掉。**按行首关键字切片，不拼正则** ——
    // 原文里是 `\\\\s`（源码字符串里的双反斜杠），自己拼转义层数必错
    tool: (() => {
      const lines = actorTool.split("\n");
      const i = lines.findIndex((l) =>
        l.includes("new RegExp(") && l.includes("func") && l.includes("continue;")
        && l.includes("test(line)"));
      if (i < 0) return actorTool;
      const copy = lines.slice();
      copy.splice(i, 1);
      return copy.join("\n");
    })(),
    want: { skipsDefinition: false } },
];

let bad = 0;
for (const c of cases) {
  const got = {
    persistentWebView: rules.persistentWebView(c.browser),
    pointerChain: rules.pointerChain(c.browser),
    nativeSetter: rules.nativeSetter(c.browser),
    atDocumentStart: rules.atDocumentStart(c.browser),
    viewport: rules.viewport(c.browser),
    skipInvisible: rules.skipInvisible(c.browser),
    schemeGate: rules.schemeGate(c.browser),
    bridgeLive: rules.bridgeLive(c.ability),
    fourActions: rules.fourActions(c.ability),
    rejectsUnknown: rules.rejectsUnknown(c.ability),
    noLazyBuild: rules.noLazyBuild(c.browser),
    clickGuardsWeb: rules.clickGuardsWeb(c.browser),
    typeGuardsWeb: rules.typeGuardsWeb(c.browser),
    skipsDefinition: rules.skipsDefinition(c.tool),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.browser !== browser || c.ability !== ability || c.tool !== actorTool,
]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：不常驻/半条事件链/不走 setter/无视口/不卡 scheme 都会红");
