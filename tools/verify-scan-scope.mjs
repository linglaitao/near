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
  // instructions 列名单
  roster: (m) =>
    /NearAbilityRegistry\.all\.map\(\\\.name\)/.test(m) && /You have \\\(names\.count\) tools/.test(m),
};

const cases = [
  {
    name: "① 现状",
    page: page0, scan: scan0, mcp: mcp0, view: view0,
    want: { outOfView: true, pumpInSingleton: true, pageShows: true, mainActor: true, roster: true },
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
    name: "⑥ instructions 不列名单（模型又不知道自己能用）",
    page: page0, scan: scan0, view: view0,
    mcp: mcp0.replace("You have \\(names.count) tools", "You have tools"),
    want: { roster: false },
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
];
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：五条判据会真的红");
