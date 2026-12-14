// 反向验证：inode 扫的并发判据有没有牙齿。
//
// 主人实测「WQManager 一分钟扫完，near 跟卡住了一样」—— 差异就是并发。
// 这六条判据必须真的能抓住「退回单线程」这件事。

import { readFileSync } from "node:fs";

const src0 = readFileSync("ios/Near/NearWorseQuery.swift", "utf8");
const page0 = readFileSync("ios/Near/SandboxPage.swift", "utf8");

const rules = {
  concurrent: (s) => /DispatchQueue\.concurrentPerform\(iterations:/.test(s),
  chunk: (s) => /let chunk: Int64 = 32768/.test(s),
  workers: (s) => /cores > 2 \? cores - 2 : 1/.test(s),
  locked: (s) => /let lock = NSLock\(\)[\s\S]{0,2000}?lock\.lock\(\)/.test(s),
  staticProgress: (s) =>
    /private static var progressValue: Double\?/.test(s) &&
    /static var scanProgress: Double\?/.test(s) &&
    /progressLock\.lock\(\)/.test(s),
  pumping: (p) =>
    /NearWorseQuery\.scanProgress/.test(p) && /Task\.sleep\(nanoseconds: 300_000_000\)/.test(p),
};

const cases = [
  {
    name: "① 现状",
    src: src0, page: page0,
    want: { concurrent: true, chunk: true, workers: true, locked: true,
            staticProgress: true, pumping: true },
  },
  {
    name: "② 退回单线程（删掉 concurrentPerform）",
    src: src0.replace("DispatchQueue.concurrentPerform(iterations: Int(workers)) { _ in",
                      "for _ in 0..<1 {"),
    page: page0,
    want: { concurrent: false },
  },
  {
    name: "③ 块大小改掉（不是 32768）",
    src: src0.replace("let chunk: Int64 = 32768", "let chunk: Int64 = 1024"),
    page: page0,
    want: { chunk: false },
  },
  {
    name: "④ worker 数写死 1（等于单线程）",
    src: src0.replace("let workers = max(1, min(8, cores > 2 ? cores - 2 : 1))",
                      "let workers = 1"),
    page: page0,
    want: { workers: false },
  },
  {
    name: "⑤ 去掉锁（数据竞争）",
    src: src0.replace("let lock = NSLock()", "let lockUnused = 0"),
    page: page0,
    want: { locked: false },
  },
  {
    name: "⑥ 进度改成直接写 @State（跨线程改状态）",
    src: src0,
    page: page0.replace(/NearWorseQuery\.scanProgress/g, "inodeProgress")
                .replace(/Task\.sleep\(nanoseconds: 300_000_000\)/g, "Task.sleep(nanoseconds: 1)"),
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
const sanity = cases.slice(1).map((c, i) => [`case${i + 2} 的替换真的改了`, c.src !== src0 || c.page !== page0]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：退回单线程会红");
