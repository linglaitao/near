// 反向验证：这轮三条新判据有没有牙齿。
//
// 对应主人两个抱怨：
//   ① 「我退出那个页面扫描直接断了」→ 扫描状态必须离开视图
//   ② 「ai 知不知道自己能用？每次都要我引导」→ instructions 必须列名单

import { readFileSync } from "node:fs";

const page0 = readFileSync("ios/Near/SandboxPage.swift", "utf8");
const scan0 = readFileSync("ios/Near/NearSandboxScan.swift", "utf8");
const mcp0 = readFileSync("ios/Near/NearMCPServer.swift", "utf8");
const view0 = readFileSync("ios/Near/SettingsView.swift", "utf8");

const rules = {
  // 扫描状态不在视图里
  outOfView: (p) =>
    /@ObservedObject private var scanState = NearSandboxScan\.shared/.test(p) &&
    !/@State private var scanning/.test(p) &&
    !/private func scan\(allowInode/.test(p),
  // 进度轮询在单例里
  pumpInSingleton: (s) =>
    /NearWorseQuery\.scanProgress/.test(s) && /Task\.sleep\(nanoseconds:/.test(s),
  // 设置页显示进度（剥注释 —— 解释里也有这个名字）
  pageShows: (v) =>
    /NearSandboxScan\.shared\.summary/.test(
      v.split("\n").filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join("\n")
    ),
  // liveValue 标了 @MainActor
  mainActor: (v) => /@MainActor\s*\n\s*private func liveValue/.test(v),
  // instructions 告诉模型「只有一个 device 入口」（12-21 按鱼袋改：不再列 37 条名单）
  roster: (m) =>
    /You have one MCP tool/.test(m) && /mcp__near-local__device/.test(m)
    && !/NearAbilityRegistry\.all\.map\(\\\.name\)/.test(m),
  // **前提卡只量一次**（主人报「运行起来卡卡的」时查出来的）
  //
  // `measure()` 里 `dlopen(RTLD_NOW)` + 8 个 dlsym + `dlclose` = 真加载一份
  // 私有 dylib 再卸掉。写在视图 body 里，就跟着 body 一起重算 ——
  // 而这个页面订阅着扫描单例，扫描期间每秒重算一次
  probeOnce: (p) => {
    if (!/NearSandboxProbe\.measure\(\)/.test(p)) return false;   // 量必须真的发生
    const i = p.indexOf("private var prereqCard");
    if (i < 0) return false;
    // 但**不许**出现在 prereqCard 里（那一段是 body 的一部分）
    const seg = p.slice(i, i + 1200);
    return !/NearSandboxProbe\.measure\(\)/.test(seg);
  },
};

const cases = [
  {
    name: "① 现状",
    page: page0, scan: scan0, mcp: mcp0, view: view0,
    want: { outOfView: true, pumpInSingleton: true, pageShows: true, mainActor: true,
            roster: true, probeOnce: true },
  },
  {
    name: "② 扫描状态搬回视图（退出就断，上一版的写法）",
    page: page0.replace("@ObservedObject private var scanState = NearSandboxScan.shared",
                        "@State private var scanning = false"),
    scan: scan0, mcp: mcp0, view: view0,
    want: { outOfView: false },
  },
  {
    name: "③ 进度轮询搬回视图",
    page: page0, mcp: mcp0, view: view0,
    // **两个锚点都换掉、而且要 replaceAll**（`replace` 只换第一个匹配，
    // 文件里 `NearWorseQuery.scanProgress` 出现不止一次，换完还有剩 → 假绿）
    scan: scan0
      .replaceAll("NearWorseQuery.scanProgress", "unusedProgress")
      .replaceAll("Task.sleep(nanoseconds:", "Task.pause(nanoseconds:"),
    want: { pumpInSingleton: false },
  },
  {
    name: "④ 设置页不显示进度",
    page: page0, scan: scan0, mcp: mcp0,
    // **要连那一整行代码一起删。** 上一版只把 `NearSandboxScan.shared.summary`
    // 换成 `nil`，可那行是 `let s = NearSandboxScan.shared.summary` ——
    // 换完变成 `let s = nil`，正则照样命中，反证就假绿了
    view: view0.replace(
      "let s = NearSandboxScan.shared.summary\n            return s.isEmpty ? nil : s",
      "return nil"
    ),
    want: { pageShows: false },
  },
  {
    name: "⑤ 去掉 @MainActor（跨隔离域读，编不过）",
    page: page0, scan: scan0, mcp: mcp0,
    view: view0.replace(/@MainActor\s*\n\s*private func liveValue/, "private func liveValue"),
    want: { mainActor: false },
  },
  {
    name: "⑥ instructions 不说是哪条入口（模型又不知道自己能用）",
    page: page0, scan: scan0, view: view0,
    mcp: mcp0.replace("You have one MCP tool", "You have tools"),
    want: { roster: false },
  },
  {
    name: "⑦ 前提卡又在 body 里直接 measure（扫描期间每秒重载一次 dylib）",
    page: page0.replace(
      "            if let probe {\n                prereqRows(probe)",
      "            if let probe {\n                let _ = NearSandboxProbe.measure()\n                prereqRows(probe)"
    ),
    scan: scan0, mcp: mcp0, view: view0,
    want: { probeOnce: false },
  },
  {
    name: "⑧ 前提根本不量（摆一屏假红叉）",
    page: page0.replaceAll("NearSandboxProbe.measure()", "NearSandboxProbe.Report()"),
    scan: scan0, mcp: mcp0, view: view0,
    want: { probeOnce: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {
    outOfView: rules.outOfView(c.page),
    pumpInSingleton: rules.pumpInSingleton(c.scan),
    pageShows: rules.pageShows(c.view),
    mainActor: rules.mainActor(c.view),
    roster: rules.roster(c.mcp),
    probeOnce: rules.probeOnce(c.page),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = [
  ["② 的替换真的改了", cases[1].page !== page0],
  ["③ 的替换真的改了", cases[2].scan !== scan0],
  ["④ 的替换真的改了", cases[3].view !== view0],
  ["⑤ 的替换真的改了", cases[4].view !== view0],
  ["⑥ 的替换真的改了", cases[5].mcp !== mcp0],
  ["⑦ 的替换真的改了", cases[6].page !== page0],
  ["⑧ 的替换真的改了", cases[7].page !== page0],
];
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：六条判据会真的红");
