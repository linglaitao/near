// 反向验证：inode 扫的并发判据有没有牙齿。
//
// 主人实测「WQManager 一分钟扫完，near 跟卡住了一样」—— 差异就是并发。
// 这六条判据必须真的能抓住「退回单线程」这件事。

import { readFileSync } from "node:fs";

const src0 = readFileSync("ios/Near/NearWorseQuery.swift", "utf8");
// **进度搬运住在 `NearSandboxScan` 里了**（主人要求「退出页面扫描不断」，
// 状态从视图搬到了进程级单例）。原来这里读的是 `SandboxPage.swift`，
// 里面早就没有 `scanProgress` 和 `Task.sleep`，替换匹配不到任何东西 ——
// 于是「现状」那条永红。判据要跟着实现走。
const scan0 = readFileSync("ios/Near/NearSandboxScan.swift", "utf8");

const rules = {
  concurrent: (s) => /DispatchQueue\.concurrentPerform\(iterations:/.test(s),
  chunk: (s) => /let chunk: Int64 = 32768/.test(s),
  workers: (s) => /cores > 2 \? cores - 2 : 1/.test(s),
  locked: (s) => /let lock = NSLock\(\)[\s\S]{0,2000}?lock\.lock\(\)/.test(s),
  staticProgress: (s) =>
    /private static var progressValue: Double\?/.test(s) &&
    /static var scanProgress: Double\?/.test(s) &&
    /progressLock\.lock\(\)/.test(s),
  // 进度由主线程轮询搬进 @Published（不是 worker 直接写 @State）。
  // **轮询间隔不再写死 250ms**：降到 1 秒一次、只在整数百分比变化时才写，
  // 因为 `@Published` 每写一次就整页重算（见 NearSandboxScan.pump 注释）
  pumping: (p) =>
    /NearWorseQuery\.scanProgress/.test(p) && /Task\.sleep\(nanoseconds:/.test(p),
};

const cases = [
  {
    name: "① 现状",
    src: src0, page: scan0,
    want: { concurrent: true, chunk: true, workers: true, locked: true,
            staticProgress: true, pumping: true },
  },
  {
    name: "② 退回单线程（删掉 concurrentPerform）",
    src: src0.replace("DispatchQueue.concurrentPerform(iterations: Int(workers)) { _ in",
                      "for _ in 0..<1 {"),
    page: scan0,
    want: { concurrent: false },
  },
  {
    name: "③ 块大小改掉（不是 32768）",
    src: src0.replace("let chunk: Int64 = 32768", "let chunk: Int64 = 1024"),
    page: scan0,
    want: { chunk: false },
  },
  {
    name: "④ worker 数写死 1（等于单线程）",
    src: src0.replace("let workers = max(1, min(8, cores > 2 ? cores - 2 : 1))",
                      "let workers = 1"),
    page: scan0,
    want: { workers: false },
  },
  {
    name: "⑤ 去掉锁（数据竞争）",
    src: src0.replace("let lock = NSLock()", "let lockUnused = 0"),
    page: scan0,
    want: { locked: false },
  },
  {
    name: "⑥ 进度改成直接写 @State（跨线程改状态）",
    src: src0,
    // 把「后台写带锁静态值、主线程轮询」改回「视图里直接改状态」
    page: scan0.replace(/NearWorseQuery\.scanProgress/g, "inodeProgress")
               .replace(/Task\.sleep\(nanoseconds: 250_000_000\)/g, "Task.sleep(nanoseconds: 1)"),
    want: { pumping: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {};
  for (const k of Object.keys(rules)) {
    got[k] = (k === 'pumping') ? rules[k](c.page) : rules[k](c.src);
  }
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

// 替换真的生效了吗
  // **不许拿两份原文比。** 原来写的是 `c.src !== src0 || c.page !== page0` ——
  // 可 `src0`/`page0` 本身就是原文，只要用例没改成功就退化成「原文 === 原文」→ false，
  // 于是宁可用 reference 相等来判；更稳的做法是跟原文逐字段比，
  // 顺手把 `page0` 这个改名后的残留一起清掉
  const sanity = cases.slice(1).map((c, i) => [`case${i + 2} 的替换真的改了`, c.src !== src0 || c.page !== scan0]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：退回单线程会红");
