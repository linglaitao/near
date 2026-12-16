// 反向验证：这轮「扫描别再白烧 CPU / 别再叠两趟」的三条判据有没有牙齿。
//
//   ① 全盘扫前先采样（fsgetpath 只解析自己的文件 → 当场收工）
//   ② 取消旗标：worker 每 128 个 inode 检查一次
//   ③ 取消后 concurrentPerform 还在跑 → runId 作废那一趟，别叠两趟

import { readFileSync } from "node:fs";

const wq = readFileSync("ios/Near/NearWorseQuery.swift", "utf8");
const scan = readFileSync("ios/Near/NearSandboxScan.swift", "utf8");

const rules = {
  sample: (w) => /private static func sampleFsgetpath/.test(w) &&
    /sample\.seesOthers/.test(w) && /没有一条解到自己容器外面/.test(w),
  cancelFlag: (w) => /static var scanCancelled/.test(w) &&
    /if \(ino & 127\) == 0, Self\.scanCancelled/.test(w),
  runId: (s) => /private var runId = 0/.test(s) &&
    /runId &\+= 1/.test(s) &&
    /guard myRun == self\.runId else \{ return \}/.test(s),
  cancelSets: (s) => /NearWorseQuery\.scanCancelled = true/.test(s),
  dirList: (w) => /private static func dirListViaToken/.test(w) &&
    /contentsOfDirectory\(atPath: root\)/.test(w),
};

const cases = [
  {
    name: "① 现状", wq, scan,
    want: { sample: true, cancelFlag: true, runId: true, cancelSets: true, dirList: true },
  },
  {
    name: "② 去掉采样（fsgetpath 只解析自己时也硬扫）",
    wq: wq.replace("if !sample.seesOthers {", "if false {"),
    scan,
    want: { sample: false },
  },
  {
    name: "③ 去掉取消检查（按了停还跑几十分钟）",
    wq: wq.replace("if (ino & 127) == 0, Self.scanCancelled {", "if false {"),
    scan,
    want: { cancelFlag: false },
  },
  {
    name: "④ cancel 不置取消旗标",
    wq, scan: scan.replace("NearWorseQuery.scanCancelled = true", ""),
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
];

let bad = 0;
for (const c of cases) {
  const got = {
    sample: rules.sample(c.wq),
    cancelFlag: rules.cancelFlag(c.wq),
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
];
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：去掉采样/取消/runId 守卫都会红");
