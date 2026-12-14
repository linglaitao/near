// 反向验证：`冷启动读回落盘快照` 这条有没有牙齿。
//
// 主人报过两回：
//   ·「每次重新进软件端口都会换，ai 还要扫描才行」
//   ·「每次都要我引导」
// 落盘那一步早就有（`persistSnapshot` 写完 `near-containers.json`），
// 可**只有 MCP 工具读盘，界面这一侧从来不读** ——
// 重进 App 这页永远是「0 个容器，扫一遍吧」。
//
// 这条断言查三件事：
//   ① `NearSandboxScan.init()` 里真的调了 `loadSnapshot()`
//   ② 读回来的值真的写进了 `containers` / `scannedAt`
//   ③ `NearApp` 启动时开关开着会自己铺一份（AI 一开口就能用）

import { readFileSync } from "node:fs";

const scanSrc = readFileSync("ios/Near/NearSandboxScan.swift", "utf8");
const appSrc = readFileSync("ios/Near/NearApp.swift", "utf8");

const rules = {
  // init 里读盘
  readsDisk: (s) => /private init\(\)\s*\{[\s\S]{0,1600}?NearWorseQuery\.loadSnapshot\(\)/.test(s),
  // 读回来真的用上了
  appliesList: (s) => /if let snap = NearWorseQuery\.loadSnapshot\(\)[\s\S]{0,300}?containers = snap\.list/.test(s),
  appliesStamp: (s) => /if let snap = NearWorseQuery\.loadSnapshot\(\)[\s\S]{0,300}?scannedAt = snap\.at/.test(s),
  // **不许顺手把 scanning 设成 true** —— 那只是"上次的结果"，不是"正在扫"
  notScanning: (s) => !/if let snap = NearWorseQuery\.loadSnapshot\(\)[\s\S]{0,400}?scanning = true/.test(s),
  // 启动自铺
  bootScan: (s) => /NearSandboxAbilities\.isEnabled/.test(s) && /NearSandboxScan\.shared\.start\(\)/.test(s),
  // 启动那一步必须跳主线程（`NearSandboxScan` 是 @MainActor）
  bootMainActor: (s) => /NearSandboxScan\.shared\.start\(\)[\s\S]{0,200}?/.test(s) &&
    /Task \{ @MainActor in[\s\S]{0,300}?NearSandboxScan\.shared/.test(s),
};

const cases = [
  {
    name: "① 现状",
    scan: scanSrc, app: appSrc,
    want: { readsDisk: true, appliesList: true, appliesStamp: true,
            notScanning: true, bootScan: true, bootMainActor: true },
  },
  {
    name: "② 退回「init 里什么都不读」",
    scan: scanSrc.replace("if let snap = NearWorseQuery.loadSnapshot(), !snap.list.isEmpty {",
                          "if false, let snap = NearWorseQuery.loadSnapshot(), !snap.list.isEmpty {")
              .replace(/NearWorseQuery\.loadSnapshot\(\)/g, "nil as (at: Date, list: [NearWorseQuery.Container])?"),
    app: appSrc,
    want: { readsDisk: false, appliesList: false, appliesStamp: false },
  },
  {
    name: "③ 只读了但不赋值（白读）",
    scan: scanSrc.replace("containers = snap.list", "_ = snap.list")
                 .replace("scannedAt = snap.at", "_ = snap.at"),
    app: appSrc,
    want: { appliesList: false, appliesStamp: false },
  },
  {
    name: "④ 顺手把 scanning 设成 true（界面永远转圈）",
    scan: scanSrc.replace("containers = snap.list", "containers = snap.list\n            scanning = true"),
    app: appSrc,
    want: { notScanning: false },
  },
  {
    name: "⑤ 启动不铺（AI 一开口还是没货）",
    scan: scanSrc,
    app: appSrc.replace(/if NearSandboxAbilities\.isEnabled \{/, "if false {"),
    want: { bootScan: false },
  },
  {
    name: "⑥ 启动铺那一步不跳主线程（@MainActor 编不过）",
    scan: scanSrc,
    app: appSrc.replace("Task { @MainActor in", "Task { in"),
    want: { bootMainActor: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {
    readsDisk: rules.readsDisk(c.scan),
    appliesList: rules.appliesList(c.scan),
    appliesStamp: rules.appliesStamp(c.scan),
    notScanning: rules.notScanning(c.scan),
    bootScan: rules.bootScan(c.app),
    bootMainActor: rules.bootMainActor(c.scan + "\n@@\n" + c.app),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

// **替换真的生效了吗。** 每一条都必须证明自己改动了原文，
// 否则「期望 false 实得 false」可能只是原文本来就不匹配
const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.scan !== scanSrc || c.app !== appSrc,
]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：不读盘/白读/永远转圈/不铺/不跳主线程都会红");
