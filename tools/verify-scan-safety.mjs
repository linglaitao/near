// 反向验证：这轮「扫描别再白烧 CPU / 别再叠两趟」的判据有没有牙齿。
//
//   ① 全盘扫前先采样（fsgetpath 只解析自己的文件 → 当场收工）
//   ② 取消按「趟」记：每趟一个趟号（beginScan 自增），worker 查自己的趟号，
//      取消/被新一趟顶掉都算「不活了」—— 一个全局 bool 会被新一趟清回 false，
//      老趟的 concurrentPerform 还在跑着 → 收尾照样写上界 → 永久漏扫（WorkBuddy 审查 ①）
//   ③ 取消后 concurrentPerform 还在跑 → runId 作废那一趟，别叠两趟

import { readFileSync } from "node:fs";

const wq = readFileSync("ios/Near/NearWorseQuery.swift", "utf8");
const scan = readFileSync("ios/Near/NearSandboxScan.swift", "utf8");

const rules = {
  sample: (w) => /private static func sampleFsgetpath/.test(w) &&
    /sample\.seesOthers/.test(w) && /没有一条解到自己容器外面/.test(w),
  // 趟号：每趟 +1 且清旗标；worker 认自己那个号
  // 2026-12-17：取消检查挪进 `if (ino & 127) == 0 {` 块里（顺带查时间预算）
  genFlag: (w) => /static func beginScan\(\) -> Int64/.test(w) &&
    /genValue &\+= 1/.test(w) &&
    /let scanGen = beginScan\(\)/.test(w) &&
    /if !Self\.scanLive\(scanGen\) \{ break worker \}/.test(w),
  // 收尾也认趟号（不只是「旗标没被置」）
  genGuard: (w) => /if unfinished, Self\.scanLive\(scanGen\) \{[\s\S]{0,200}?saveInodeHighWater\(resume, fsid: fsid\)/.test(w) &&
    /else if Self\.scanLive\(scanGen\) \{\s*\n\s*saveInodeHighWater\(scanTo, fsid: fsid\)/.test(w),
  // 进度写入也认趟号
  genProgress: (w) => /if pct != lastPct, Self\.scanLive\(scanGen\)/.test(w),
  // 不再有会被新一趟清回 false 的全局 bool 读写
  noGlobalBool: (w) => !/scanCancelled = false/.test(w) && !/scanCancelled = true/.test(w),
  runId: (s) => /private var runId = 0/.test(s) &&
    /runId &\+= 1/.test(s) &&
    /guard myRun == self\.runId else \{ return \}/.test(s),
  cancelSets: (s) => /NearWorseQuery\.cancelScan\(\)/.test(s),
  dirList: (w) => /private static func dirListViaToken/.test(w) &&
    /contentsOfDirectory\(atPath: root\)/.test(w),
};

const cases = [
  {
    name: "① 现状", wq, scan,
    want: {
      sample: true, genFlag: true, genGuard: true, genProgress: true,
      noGlobalBool: true, runId: true, cancelSets: true, dirList: true,
    },
  },
  {
    name: "② 去掉采样（fsgetpath 只解析自己时也硬扫）",
    wq: wq.replace("if !sample.seesOthers {", "if false {"),
    scan,
    want: { sample: false },
  },
  {
    name: "③ 去掉取消检查（按了停还跑几十分钟）",
    wq: wq.replace("if !Self.scanLive(scanGen) { break worker }", "if false { break worker }"),
    scan,
    want: { genFlag: false },
  },
  {
    name: "④ cancel 不置取消旗标",
    wq, scan: scan.replace("NearWorseQuery.cancelScan()", ""),
    want: { cancelSets: false },
  },
  {
    name: "⑤ 去掉 runId 守卫（取消后再按一次就叠两趟）",
    wq,
    scan: scan.replace("guard myRun == self.runId else { return }", ""),
    want: { runId: false },
  },
  {
    name: "⑥ 去掉目录枚举快路",
    wq: wq.replace(/private static func dirListViaToken/, "private static func dirListGone"),
    scan,
    want: { dirList: false },
  },
  {
    name: "⑦ 收尾改回「只看旗标」（老趟被新趟清了旗标就写上界 → 永久漏扫）",
    wq: wq.replace("else if Self.scanLive(scanGen) {", "else if true {"),
    scan,
    want: { genGuard: false },
  },
  {
    name: "⑧ 退回复用同一个全局 bool（会被下一趟清回去）",
    wq: wq.replace("let scanGen = beginScan()", "scanCancelled = false\n        let scanGen = beginScan()"),
    scan,
    want: { noGlobalBool: false },
  },
  {
    name: "⑨ 进度写入不看趟号（老趟盖掉新一趟的进度条）",
    wq: wq.replace("if pct != lastPct, Self.scanLive(scanGen) {", "if pct != lastPct {"),
    scan,
    want: { genProgress: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {
    sample: rules.sample(c.wq),
    genFlag: rules.genFlag(c.wq),
    genGuard: rules.genGuard(c.wq),
    genProgress: rules.genProgress(c.wq),
    noGlobalBool: rules.noGlobalBool(c.wq),
    runId: rules.runId(c.scan),
    cancelSets: rules.cancelSets(c.scan),
    dirList: rules.dirList(c.wq),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = [
  ["② 的替换真的改了", cases[1].wq !== wq],
  ["③ 的替换真的改了", cases[2].wq !== wq],
  ["④ 的替换真的改了", cases[3].scan !== scan],
  ["⑤ 的替换真的改了", cases[4].scan !== scan],
  ["⑥ 的替换真的改了", cases[5].wq !== wq],
  ["⑦ 的替换真的改了", cases[6].wq !== wq],
  ["⑧ 的替换真的改了", cases[7].wq !== wq],
  ["⑨ 的替换真的改了", cases[8].wq !== wq],
];
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：去掉采样/取消/趟号守卫都会红");
