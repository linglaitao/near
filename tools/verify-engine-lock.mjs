// 反向验证：引擎 profile 写锁（package.json.lock）卡死这条的防复发判据。
//
// 真机（2026-12-17）：
//   settings/update 回 `settings/rejected: atomic-write: timed out waiting
//   for the writer lock at .../profiles/web/package.json.lock` → 所有设置写入失败。
// 根因：上一轮进程被 iOS 杀掉留下的 lock（`wx` 独占文件），引擎判定「持有者还活着」
// 靠 kill(pid,0) 只认 ESRCH —— iOS 沙盒里常回 EPERM → 永远接管不了。
//
// 两道保险都得在：
//   ① 引擎启动前清残留锁（NearEngineLocks.clearAll）
//   ② update 失败看到那句文案 → 删锁重试一次（updateRecoveringLock）
//
// 反向验证：把对应那一行删掉，判据必须红。

import { readFileSync } from "node:fs";

const engine = readFileSync("ios/Near/NearEngine.swift", "utf8");
const settings = readFileSync("ios/Near/EngineSettings.swift", "utf8");
const locks = readFileSync("ios/Near/NearEngineLocks.swift", "utf8");
const view = readFileSync("ios/Near/EngineSettingsView.swift", "utf8");

const rules = {
  // 锁工具本体在
  locksFile: (l) => /enum NearEngineLocks/.test(l) &&
    /static func clearAll\(dshHome: String\) -> Int/.test(l) &&
    /static func clearLock\(namedIn message: String\) -> Bool/.test(l),
  // 启动前清残留锁
  clearsOnStart: (e) => /NearEngineLocks\.clearAll\(dshHome:/.test(e),
  // 失败文案里的锁路径被拿来删
  recoversFromMessage: (s) =>
    /func updateRecoveringLock\(ns: String, patch: \[String: Any\]\) async -> String\?/.test(s) &&
    /timed out waiting for the writer lock at /.test(s) &&
    /NearEngineLocks\.clearLock\(namedIn:/.test(s) &&
    /return await update\(ns: ns, patch: patch\)/.test(s),
  // 界面走的是会自愈的那个入口，不是裸 update
  usesRecovering: (v) => /updateRecoveringLock\(ns:/.test(v),
};

const cases = [
  { name: "① 现状", engine, settings, locks, view,
    want: { locksFile: true, clearsOnStart: true, recoversFromMessage: true, usesRecovering: true } },
  { name: "② 去掉启动前清锁",
    engine: engine.replace(/NearEngineLocks\.clearAll\(dshHome:.*\)/, "0"), settings, locks, view,
    want: { clearsOnStart: false } },
  { name: "③ 去掉 update 的删锁重试",
    engine, settings: settings.replace("NearEngineLocks.clearLock(namedIn:", "Bool(false) // "), locks, view,
    want: { recoversFromMessage: false } },
  { name: "④ 界面改回裸 update（不自愈）",
    engine, settings, locks, view: view.replace(/updateRecoveringLock\(ns:/g, "update(ns:"),
    want: { usesRecovering: false } },
  { name: "⑤ 锁工具被整个删掉",
    engine, settings, locks: "// gone\n", view,
    want: { locksFile: false } },
];

let bad = 0;
for (const c of cases) {
  const got = {
    locksFile: rules.locksFile(c.locks),
    clearsOnStart: rules.clearsOnStart(c.engine),
    recoversFromMessage: rules.recoversFromMessage(c.settings),
    usesRecovering: rules.usesRecovering(c.view),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = [
  ["② 的替换真的改了", cases[1].engine !== engine],
  ["③ 的替换真的改了", cases[2].settings !== settings],
  ["④ 的替换真的改了", cases[3].view !== view],
  ["⑤ 的替换真的改了", cases[4].locks !== locks],
];
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：去掉清锁/重试/入口任一条都会红");
