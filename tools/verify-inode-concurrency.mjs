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
  // **判据行为化，不钉死具体数字。**
  //
  // 原来写的是 `let chunk: Int64 = 32768` —— 主人第三次报慢、块大小调到
  // 131072 之后这条判据就永红了，红的是断言不是代码。
  // 要守住的本质是「块别小到把锁和进度写刷爆」：至少 32768
  chunk: (s) => {
    const m = s.match(/let chunk: Int64 = ([\d_]+)/);
    return !!m && Number(m[1].replaceAll("_", "")) >= 32768;
  },
  // 同理：要守住的是「worker 数跟着核数缩放」，不是「必须是 cores - 2」
  workers: (s) => /let workers = max\(\d+, min\(\d+, cores/.test(s),
  locked: (s) => /let lock = NSLock\(\)[\s\S]{0,2000}?lock\.lock\(\)/.test(s),
  // ---- 下面四条是「扫描为什么不只是并发」的守卫（主人第三次报慢之后加的）----
  //
  // 全盘扫是千万次 `fsgetpath`，内核那边省不掉；能省的只有**用户态包装**。
  // 旧写法把 `withUnsafeMutableBufferPointer` 套在**每个 inode** 里、
  // 对三个根各跑一遍逐字节循环 —— 这两笔是纯浪费。改回去必须有人喊。
  lengthGate: (s) => /guard n >= minPathLen, n <= maxPathLen else \{ continue \}/.test(s),
  commonPrefix: (s) => /memcmp\(raw, cp, commonLen\) == 0/.test(s),
  headJump: (s) => /for nd in needles where nd\.first == head/.test(s),
  rawPointer: (s) =>
    /UnsafeMutablePointer<CChar>\.allocate\(capacity: 1200\)/.test(s) &&
    // 逐 inode 套闭包这件事不许回来。
    // **只认「带花括号的调用」**：注释里提到这个 API 名字是说明文字，不算实现
    !/withUnsafeMutableBufferPointer\s*\{/.test(s.match(/DispatchQueue\.concurrentPerform[\s\S]*$/) ?? ""),
  // 边扫边长：worker 要真的把半路成果交出去，主线程也要真的并进列表
  partials: (s, p) =>
    /Self\.scanPartial = snap/.test(s) && /NearWorseQuery\.scanPartial/.test(p),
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
            staticProgress: true, pumping: true,
            lengthGate: true, commonPrefix: true, headJump: true, rawPointer: true,
            partials: true },
  },
  {
    name: "② 退回单线程（删掉 concurrentPerform）",
    src: src0.replace("DispatchQueue.concurrentPerform(iterations: Int(workers)) { _ in",
                      "for _ in 0..<1 {"),
    page: scan0,
    want: { concurrent: false },
  },
  {
    name: "③ 块大小改小（小于 32768，锁与进度写会刷爆）",
    src: src0.replace(/let chunk: Int64 = [\d_]+/, "let chunk: Int64 = 1024"),
    page: scan0,
    want: { chunk: false },
  },
  {
    name: "④ worker 数写死 1（等于单线程）",
    src: src0.replace(/let workers = max\([^\n]*/, "let workers = 1"),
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
  {
    name: "⑦ 去掉长度预筛（每个 inode 都往下跑）",
    src: src0.replace("guard n >= minPathLen, n <= maxPathLen else { continue }", ""),
    page: scan0,
    want: { lengthGate: false },
  },
  {
    name: "⑧ 公共前缀改回逐 root 循环比（三次全比）",
    src: src0.replace("guard memcmp(raw, cp, commonLen) == 0 else { continue }", ""),
    page: scan0,
    want: { commonPrefix: false },
  },
  {
    name: "⑨ 分支分流改回轮三个根（去掉首字母跳）",
    src: src0.replace("for nd in needles where nd.first == head {", "for nd in needles {"),
    page: scan0,
    want: { headJump: false },
  },
  {
    name: "⑩ 缓冲区退回每个 inode 套一次 withUnsafeMutableBufferPointer",
    src: src0.replace("UnsafeMutablePointer<CChar>.allocate(capacity: 1200)",
                      "buf.withUnsafeMutableBufferPointer {"),
    page: scan0,
    want: { rawPointer: false },
  },
  {
    name: "⑪ 半路成果不交（扫完才一次性刷，看着像卡死）",
    src: src0.replace("Self.scanPartial = snap", "_ = snap"),
    page: scan0,
    want: { partials: false },
  },
  {
    name: "⑫ 主线程水泵不读半路成果（交了也没人接）",
    src: src0,
    page: scan0.replaceAll("NearWorseQuery.scanPartial", "NearWorseQuery.scanProgress"),
    want: { partials: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {};
  for (const k of Object.keys(rules)) {
    got[k] = (k === 'pumping') ? rules[k](c.page)
           : (k === 'partials') ? rules[k](c.src, c.page)
           : rules[k](c.src);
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
