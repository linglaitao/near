// 反向验证：`用量全部来自引擎、本地一个字都不算` 这几条有没有牙齿。
//
// 路线图第②段的「上下文用量」以前写的是「引擎不支持」——
// **那是错的**。引擎自带三个投影（`dsh-token-meter`）：
//   · tokenUsage       累计四桶
//   · contextBreakdown 留存上下文按性质拆开
//   · contextPressure  窗口压力（pressure / projected / contextWindow）
// 打到 `session/projections` 一次全回。
//
// 这一层最容易踩的坑是「自己按字数估 token」——
// 估出来的数字跟引擎的账单对不上，比不显示更糟。
// 所以断言要同时证明：① 真的读了那三个投影 ② 没有本地估算 ③ 分母只认引擎给的。

import { readFileSync } from "node:fs";

const usage = readFileSync("ios/Near/NearTokenUsage.swift", "utf8");
const perm = readFileSync("ios/Near/EnginePermission.swift", "utf8");
const store = readFileSync("ios/Near/AppStore.swift", "utf8");
const view = readFileSync("ios/Near/ChatView.swift", "utf8");
const data = readFileSync("ios/Near/SettingsData.swift", "utf8");

const rules = {
  // 三个投影都得读
  readsTokenUsage: (s) => /values\["tokenUsage"\]/.test(s),
  readsBreakdown: (s) => /values\["contextBreakdown"\]/.test(s),
  readsPressure: (s) => /values\["contextPressure"\]/.test(s),
  // 累计取的是 totals，不是 last（混用会让数字看着倒退）
  totalsNotLast: (s) => /u\["totals"\]/.test(s) && !/u\["last"\]/.test(s),
  // **不许自己按字数估 token**：典型的错写法是 len/4 之类
  noLocalEstimate: (s) =>
    !/\.count\s*\/\s*4/.test(s) && !/\/\s*CHARS_PER_TOKEN/.test(s) && !/estimateTokens/.test(s),
  // 分母只认引擎给的 contextWindow，没有就不算
  windowFromEngineOnly: (s) => /guard let w = contextWindow, w > 0 else \{ return nil \}/.test(s),
  // 同一次回包里解析（不为了用量再发一次请求）
  sameRoundTrip: (p) => /usage = NearTokenUsageReader\.parse\(values\)/.test(p),
  // 空会话要归零，不残留上一条会话的数字。
  //
  // **替换要钉在整段上**，不能只删一行 —— 空会话分支现在有两件事
  // （`usage = NearTokenUsage()` 和 `app.usagePercent = nil`），
  // 删掉后一句前一句还在，「归零」这条断言仍然绿（今晚就吃到了）
  zeroOnEmpty: (p) =>
    /guard !sessionId\.isEmpty else \{[\s\S]{0,500}?usage = NearTokenUsage\(\)[\s\S]{0,200}?usagePercent = nil/.test(p),
  // 设置页不许再写「引擎不支持」
  pageFixed: (d) => !/用量接口[^]{0,120}引擎不支持/.test(d),
  // 算不出来就不显示（不许写死 0%）
  noFakePct: (v) => /if let frac = store\.usageFraction/.test(v),
};

const cases = [
  {
    name: "① 现状",
    usage, perm, store, view, data,
    want: { readsTokenUsage: true, readsBreakdown: true, readsPressure: true,
            totalsNotLast: true, noLocalEstimate: true, windowFromEngineOnly: true,
            sameRoundTrip: true, zeroOnEmpty: true, pageFixed: true, noFakePct: true },
  },
  {
    name: "② 回到只读 tokenUsage（丢掉拆解）",
    usage: usage.replace(/values\["contextBreakdown"\]/g, 'values["x"]'),
    perm, store, view, data,
    want: { readsBreakdown: false },
  },
  {
    name: "③ 回到只读 tokenUsage（丢掉窗口压力）",
    usage: usage.replace(/values\["contextPressure"\]/g, 'values["x"]'),
    perm, store, view, data,
    want: { readsPressure: false },
  },
  {
    name: "④ 拿 last 顶替 totals（数字会倒退）",
    usage: usage.replace('let src = (u["totals"] as? [String: Any]) ?? u',
                         'let src = (u["last"] as? [String: Any]) ?? u'),
    perm, store, view, data,
    want: { totalsNotLast: false },
  },
  {
    name: "⑤ 自己按字数估 token（数字跟账单对不上）",
    usage: usage + "\n// let est = text.count / 4\n",
    perm, store, view, data,
    want: { noLocalEstimate: false },
  },
  {
    name: "⑥ 没有窗口也硬算百分比（分母编一个）",
    usage: usage.replace("guard let w = contextWindow, w > 0 else { return nil }",
                         "let w = contextWindow ?? 128000"),
    perm, store, view, data,
    want: { windowFromEngineOnly: false },
  },
  {
    name: "⑦ 用量再单独发一次请求（多一次往返）",
    usage,
    perm: perm.replace("usage = NearTokenUsageReader.parse(values)", "// 不解析"),
    store, view, data,
    want: { sameRoundTrip: false },
  },
  {
    name: "⑧ 空会话不归零（残留上一条会话的数）",
    usage,
    // 把空会话分支里**三行归零**都删掉（只删一行别的还在，断言会假绿）
    perm: perm.replace(/usage = NearTokenUsage\(\)\n\s*if let app = AppStore\.shared \{\n\s*app\.usagePercent = nil\n\s*app\.usageDetail = NearTokenUsage\(\)\n\s*\}\n\s*return/,
                       "return"),
    store, view, data,
    want: { zeroOnEmpty: false },
  },
  {
    name: "⑨ 设置页回到「引擎不支持」",
    usage, perm, store, view,
    data: data + "\n// 用量接口 引擎不支持\n",
    want: { pageFixed: false },
  },
  {
    name: "⑩ 算不出来也写死一个百分比",
    usage, perm, store,
    // **两处都要换掉**：圆脸那行 + 顶栏胶囊各有一处 `if let frac = store.usageFraction`，
    // 只换第一处第二处还立着，判据就永远绿（刚加顶栏胶囊时栽过）
    view: view.split("if let frac = store.usageFraction").join("if true"),
    data,
    want: { noFakePct: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {
    readsTokenUsage: rules.readsTokenUsage(c.usage),
    readsBreakdown: rules.readsBreakdown(c.usage),
    readsPressure: rules.readsPressure(c.usage),
    totalsNotLast: rules.totalsNotLast(c.usage),
    noLocalEstimate: rules.noLocalEstimate(c.usage),
    windowFromEngineOnly: rules.windowFromEngineOnly(c.usage),
    sameRoundTrip: rules.sameRoundTrip(c.perm),
    zeroOnEmpty: rules.zeroOnEmpty(c.perm),
    pageFixed: rules.pageFixed(c.data),
    noFakePct: rules.noFakePct(c.view),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const orig = { usage, perm, view, data };
const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.usage !== orig.usage || c.perm !== orig.perm || c.view !== orig.view || c.data !== orig.data,
]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：少读投影/本地估算/编分母/多一次请求都会红");
