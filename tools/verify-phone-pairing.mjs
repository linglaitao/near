// 反向验证：`iCTRL 配对页` 这几条有没有牙齿。
//
// 路线图第③段的硬骨头：**没有配对界面，四个 `phone_*` 全是摆设**。
// 协议层（X25519 + HMAC 信封）一直写好了，缺的是「怎么把钥匙换回来」。
//
// 这一层最容易踩的坑，全在「状态要说实话」上：
//   ① 把「服务连不上」和「没配对」混成一句（主人根本不知道该去开服务还是点配对）
//   ② 配对卡 90 秒不给秒数（看着跟卡死一样）
//   ③ 有钥匙但服务没起，显示成「没配对」（会让人以为钥匙丢了）
//   ④ 配完不把设备身份显示出来（主人不知道配的是哪台）

import { readFileSync } from "node:fs";

const page = readFileSync("ios/Near/PhoneControlPage.swift", "utf8");
const view = readFileSync("ios/Near/SettingsView.swift", "utf8");
const data = readFileSync("ios/Near/SettingsData.swift", "utf8");

const rules = {
  // 四种状态分开，不是一句「未配对」
  fourPhases: (s) =>
    /case unreachable\(/.test(s) && /case ready\(/.test(s)
    && /case pairing/.test(s) && /case paired\(/.test(s),
  // **有钥匙 + 服务不通 ≠ 没配对**
  keyButNoService: (s) =>
    /if ICTRLClient\.hasKey\(host\) \{[\s\S]{0,220}?unreachable\("连不上/.test(s),
  // 配对要显示等了几秒
  showsWait: (s) => /waitedSeconds \+= 1/.test(s) && /已经等了 \\\(pairing\.waitedSeconds\) 秒/.test(s),
  // 真的调 pair（不是只写个按钮）
  realPair: (s) => /ICTRLClient\.pair\(/.test(s),
  // 配对超时要单独说（不是笼统的连不上）
  timeoutHint: (s) =>
    /urlError\.code == \.timedOut/.test(s) && /没点「允许」/.test(s),
  // 显示设备身份
  showsIdentity: (s) => /设备：/.test(s) && /ID：/.test(s),
  // 能删钥匙（换设备时必须有）
  canForget: (s) => /ICTRLClient\.forget\(/.test(s),
  // 页面接进路由
  routed: (v) => /current == "phone"[\s\S]{0,300}?PhoneControlPage\(/.test(v),
  // 静态页那四句「App 未实现」删干净（**只看 `phonePage` 那一段** ——
  // 通知 / 朗读 / 语音输入 / 后台运行 那几页的「App 未实现」是真的没做，
  // 全文件搜会误伤）
  noFakeUnimplemented: (d) => {
    const i = d.indexOf("static let phonePage");
    if (i < 0) return false;
    const j = d.indexOf("static let applistPage", i);
    const seg = d.slice(i, j < 0 ? i + 2000 : j);
    return !/App 未实现/.test(seg);
  },
  // 首页那个入口也得指着真页面（不能还写「App 未实现」）
  homeEntryFixed: (d) => /label: "操控手机", kind: \.sub\(go: "phone"\), value: ""/.test(d),
  // 默认地址就是回环（服务跟 App 同一台手机）
  loopback: (s) => /ICTRLClient\.defaultHost/.test(s),
};

const cases = [
  { name: "① 现状", page, view, data, want: {
      fourPhases: true, keyButNoService: true, showsWait: true, realPair: true,
      timeoutHint: true, showsIdentity: true, canForget: true, routed: true,
      noFakeUnimplemented: true, loopback: true } },
  { name: "② 状态混成一句（分不清该开服务还是点配对）",
    page: page.replace(/case unreachable\(/, "case unreachableX("), view, data,
    want: { fourPhases: false } },
  { name: "③ 有钥匙但服务不通也说「没配对」（以为钥匙丢了）",
    // 把那段「有钥匙 → unreachable」整块换成一律 ready
    page: page.replace(
      /if ICTRLClient\.hasKey\(host\) \{[\s\S]*?phase = \.unreachable\("连不上 \\\(host\) 的 \/whoami"\)\n            \}/,
      'phase = .ready(device: nil, id: nil)'),
    view, data,
    want: { keyButNoService: false } },
  { name: "④ 配对不给秒数（干等 90 秒像卡死）",
    page: page.replace("waitedSeconds += 1", "// 不记"), view, data,
    want: { showsWait: false } },
  { name: "⑤ 按钮不真调 pair（点了没发生）",
    page: page.replace("let creds = try await ICTRLClient.pair(", "let creds = ICTRLClient.ICTRLCredentials(key: Data(), tok: Data(), host: host)\n            _ = ("),
    view, data,
    want: { realPair: false } },
  { name: "⑥ 超时跟普通连不上一样说（不知道是没点允许）",
    page: page.replace(/urlError\.code == \.timedOut/, "false"), view, data,
    want: { timeoutHint: false } },
  { name: "⑦ 不显示设备身份（不知道配的是哪台）",
    page: page.replace("设备：", "设备X：").replace("ID：", "IDX："), view, data,
    want: { showsIdentity: false } },
  { name: "⑧ 不能删钥匙（换设备就卡住）",
    page: page.replace("ICTRLClient.forget(host)", "// 不删"), view, data,
    want: { canForget: false } },
  { name: "⑨ 页面没接进路由（写了也看不到）",
    page, view: view.replace(/current == "phone"[\s\S]{0,300}?PhoneControlPage\(toast: showToast\)/, ""),
    data,
    want: { routed: false } },
  { name: "⑩ 静态页那几句「App 未实现」还在",
    page, view,
    // **注入到 `phonePage` 那一段里面**（往文件尾部追加是碰不到它的 ——
    // 判据只看那一段，追加到别处等于没改）
    data: data.replace("static let phonePage = SettingPage(title: \"操控手机\", groups: [\n        SettingGroup(rows: [",
                       "static let phonePage = SettingPage(title: \"操控手机\", groups: [\n        SettingGroup(rows: [\n            SettingRow(label: \"总开关\", kind: .readonly(value: \"App 未实现\"), value: \"App 未实现\"),"),
    want: { noFakeUnimplemented: false } },
];

let bad = 0;
for (const c of cases) {
  const got = {
    fourPhases: rules.fourPhases(c.page),
    keyButNoService: rules.keyButNoService(c.page),
    showsWait: rules.showsWait(c.page),
    realPair: rules.realPair(c.page),
    timeoutHint: rules.timeoutHint(c.page),
    showsIdentity: rules.showsIdentity(c.page),
    canForget: rules.canForget(c.page),
    routed: rules.routed(c.view),
    noFakeUnimplemented: rules.noFakeUnimplemented(c.data),
    homeEntryFixed: rules.homeEntryFixed(c.data),
    loopback: rules.loopback(c.page),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.page !== page || c.view !== view || c.data !== data,
]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：状态混淆/不给秒数/不真配对/不显示身份都会红");
