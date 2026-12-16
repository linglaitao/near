// 反向验证：`inode 增量扫 + 合并旧结果` 这几条有没有牙齿。
//
// 主人报的「还是好慢」：千万级 id 每次从头扫。inode 只增不减，
// 记住上次扫到哪、从那儿往后扫就够了。但这么一改有**两个必踩的坑**：
//   ① 增量扫只回「新增」那一截 → 直接覆盖等于把老容器全删了
//   ② 关开关时清空了内存，但上界还留着 → 再打开只有几个 App
// 这两条都要有断言守着，不然改回去没人发现。

import { readFileSync } from "node:fs";

const wq = readFileSync("ios/Near/NearWorseQuery.swift", "utf8");
const scan = readFileSync("ios/Near/NearSandboxScan.swift", "utf8");

const rules = {
  // 起点从记录里来，不是写死 1
  resume: (s) => /let resumeFrom = inodeHighWater\(fsid: fsid\) \?\? 1/.test(s),
  // 真的用了这个起点
  usesResume: (s) => /let first = scanFrom \+ mine \* chunk/.test(s),
  // total 按剩下的那段算（进度条才对）。
  // **要夹到至少 1**：上次扫到 maxInode 时 `maxInode - scanFrom + 1` 是 0，
  // 进度 `d / total` 就是除以 0 → NaN，界面上是个永远填不满的进度条
  totalSpan: (s) => /let total = max\(1, maxInode - scanFrom \+ 1\)/.test(s),
  // 真没得扫就早退（不然区间是反的，白跑一块）
  earlyOut: (s) => /if scanFrom > maxInode \{/.test(s),
  // 扫完写回上界
  saves: (s) => /saveInodeHighWater\(maxInode, fsid: fsid\)/.test(s),
  // **只有这趟真扫完（没被取消、也还是当前趟）才写上界。**
  // 取消时 `break worker` 退出、concurrentPerform 正常返回，函数照走下来 ——
  // 不挡住的话把 `maxInode` 写上去，下一趟从 maxInode 起扫，
  // 没扫到的那段（30% 就停剩 70%）被永久跳过，秒回 0 个容器。
  // 判据查「guard 直接包住写回」，不是查「那行字在不在」。
  // **认趟号**（WorkBuddy 审查 ①）：全局 bool 会被下一趟清回 false，
  // 老趟的 concurrentPerform 还在跑着就照样写上界了
  cancelGuard: (s) =>
    /if Self\.scanLive\(scanGen\) \{[^}]*saveInodeHighWater\(maxInode, fsid: fsid\)/.test(s),
  // 换卷不复用旧下界
  fsidBound: (s) =>
    /inodeHighWaterFsidKey/.test(s) && /saved == fsidString\(fsid\)/.test(s),
  // 关开关要清上界
  resets: (s) => /NearWorseQuery\.resetInodeHighWater\(\)/.test(s),
  // **增量结果必须跟旧的合并**，不许直接覆盖
  merges: (s) =>
    /let usedInode = result\.trail\.contains \{ \$0\.hasPrefix\("inode:"\) \}/.test(s) &&
    /merged\.append\(c\)/.test(s),
  // 失败不许抹掉上一次的结果
  keepsOnFail: (s) =>
    /case \.no\(let why\):[\s\S]{0,600}?if self\.containers\.isEmpty \{\s*\n\s*self\.scanError = why/.test(s),
  // 有旧结果时失败也要说出来（不能装没事）
  failStillReported: (s) =>
    /上面还是上一次的结果/.test(s),
};

const cases = [
  {
    name: "① 现状",
    wq, scan,
    want: { resume: true, usesResume: true, totalSpan: true, saves: true,
            cancelGuard: true, fsidBound: true, resets: true, merges: true,
            keepsOnFail: true, earlyOut: true, failStillReported: true },
  },
  {
    name: "② 退回每次从头扫（下界写死 1）",
    wq: wq.replace("let resumeFrom = inodeHighWater(fsid: fsid) ?? 1", "let resumeFrom: Int64 = 1"),
    scan,
    want: { resume: false },
  },
  {
    name: "③ 记了起点但不用（还是从 1 扫）",
    wq: wq.replace("let first = scanFrom + mine * chunk", "let first = 1 + mine * chunk"),
    scan,
    want: { usesResume: false },
  },
  {
    name: "④ 进度按全量算（百分比永远跑不满）",
    wq: wq.replace("let total = max(1, maxInode - scanFrom + 1)", "let total = maxInode"),
    scan,
    want: { totalSpan: false },
  },
  {
    name: "⑤ 扫完不写回上界（每次都全扫）",
    wq: wq.replace("saveInodeHighWater(maxInode, fsid: fsid)", "// 不写"),
    scan,
    want: { saves: false },
  },
  {
    name: "⑥ 不绑卷（换卷拿旧下界，漏一整段）",
    wq: wq.replace("saved == fsidString(fsid)", "true"),
    scan,
    want: { fsidBound: false },
  },
  {
    name: "⑦ 关开关不清上界（再打开只剩几个 App）",
    wq,
    scan: scan.replace("NearWorseQuery.resetInodeHighWater()", "// 不清"),
    want: { resets: false },
  },
  {
    name: "⑧ 增量结果直接覆盖（老容器全没了）",
    wq,
    scan: scan.replace("merged.append(c)", "// 不合并"),
    want: { merges: false },
  },
  {
    name: "⑨ 失败就清空（一次失败换掉一份可用数据）",
    wq,
    // 把整个 .no 分支换成「一律清空」—— 就是退化写法
    scan: scan.replace(
      /if self\.containers\.isEmpty \{\s*\n\s*self\.scanError = why\s*\n\s*\} else \{[\s\S]*?\n                \}/,
      "self.containers = []\n                self.scanError = why"),
    want: { keepsOnFail: false },
  },
  {
    name: "⑩ 有旧结果时失败装没事（不说这次没扫到）",
    wq,
    scan: scan.replace("上面还是上一次的结果", ""),
    want: { failStillReported: false },
  },
  {
    name: "⑪ 取消后照写上界（没扫完的段被永久跳过）",
    wq: wq.replace(
      /if Self\.scanLive\(scanGen\) \{\s*\n\s*saveInodeHighWater\(maxInode, fsid: fsid\)\s*\n\s*\}/,
      "saveInodeHighWater(maxInode, fsid: fsid)"),
    scan,
    want: { cancelGuard: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {
    resume: rules.resume(c.wq),
    usesResume: rules.usesResume(c.wq),
    totalSpan: rules.totalSpan(c.wq),
    saves: rules.saves(c.wq),
    cancelGuard: rules.cancelGuard(c.wq),
    fsidBound: rules.fsidBound(c.wq),
    resets: rules.resets(c.scan),
    merges: rules.merges(c.scan),
    keepsOnFail: rules.keepsOnFail(c.scan),
    earlyOut: rules.earlyOut(c.wq),
    failStillReported: rules.failStillReported(c.scan),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.wq !== wq || c.scan !== scan,
]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：从头扫/不合并/清空/不绑卷都会红");
