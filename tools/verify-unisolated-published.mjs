// 反向验证：`非隔离函数里直接写 @Published` 这条有没有牙齿。
//
// `NearBrowser` 整个类**故意不标 `@MainActor`**（`WKNavigationDelegate` 是
// 非隔离协议，标了就是编译错）。代价是：它的 delegate 回调里写
// `title` / `url` 这两个 `@Published` 属于跨 actor —— 必须绕 `onMain`。
//
// 这条盯的就是那类退化：把 `onMain { self.title = x }` 改成
// `title = x`（代码看着更顺，但严格并发下编不过 / 或者运行期在后台线程
// 改了 UI 状态）。
//
// 只查这几个「明确不标 @MainActor 但有 @Published」的类。

import { readFileSync } from "node:fs";

const BROWSER = readFileSync("ios/Near/NearBrowser.swift", "utf8");

/// 不标 @MainActor、但带 @Published 的类（目前只有 NearBrowser 一个）
const UNISOLATED_PUBLISHED = ["NearBrowser"];

function scan(text) {
  const hits = [];
  const lines = text.split("\n");
  // **`@MainActor` 方法内部是安全的** —— 那本来就是主线程。
  // 先算出这些方法的行区间，跳过它们
  const mainRanges = [];
  for (let i = 0; i < lines.length; i++) {
    if (!/^\s*@MainActor\s*$/.test(lines[i])) continue;
    const m = lines.slice(i + 1, i + 3).join("\n").match(/func\s+[A-Za-z_]/);
    if (!m) continue;
    let d = 0, started = false, end = lines.length - 1;
    for (let k = i; k < lines.length; k++) {
      d += (lines[k].match(/{/g) || []).length - (lines[k].match(/}/g) || []).length;
      if (d > 0) started = true;
      if (started && d === 0) { end = k; break; }
    }
    mainRanges.push([i, end]);
  }

  let depth = 0;
  let onMainDepth = -1;
  lines.forEach((line, i) => {
    const t = line.trim();
    const isComment = /^(\/\/|\*|\/\*)/.test(t);
    const code = line.replace(/\/\/.*$/, "");
    // 进 onMain 块
    if (/\bonMain\s*\{/.test(code)) onMainDepth = depth;
    // **这一行本身带 onMain 的，整行都算被包住** ——
    // `onMain { self.title = t; self.url = now }` 是单行写法，
    // 深度还没变就已经赋完值了
    const inlineOnMain = /\bonMain\s*\{/.test(code);
    if (!isComment && !inlineOnMain && !mainRanges.some(([a, b]) => i >= a && i <= b)) {
      // **只查赋值，不查读取**：读取跨 actor 在 Swift 5.9 只是警告，
      // 写才是硬错（而且运行期真的会在后台线程改 UI 状态）
      for (const m of code.matchAll(/\b(self\.)?(title|url)\s*=(?!=)/g)) {
        // 在 onMain 块里（depth 比进入时深）算安全
        if (onMainDepth >= 0 && depth > onMainDepth) continue;
        hits.push(`${i + 1}: ${t.slice(0, 70)}`);
      }
    }
    depth += (code.match(/{/g) || []).length - (code.match(/}/g) || []).length;
    if (onMainDepth >= 0 && depth <= onMainDepth) onMainDepth = -1;
  });
  return hits;
}

let bad = 0;

// ① 现状
const now = scan(BROWSER);
if (now.length) {
  bad++;
  console.log("FAIL  ① 现状就有裸赋值：" + now.join(" | "));
} else {
  console.log("PASS  ① 现状没有裸赋值（" + UNISOLATED_PUBLISHED.join(",") + "）");
}

// ② 注入：把 onMain 包裹换成裸赋值，必须抓到
// 2026-12-18：didFinish 里多带了 desktopMode，替换目标跟着改
const injected = BROWSER.replace(
  "onMain { self.title = t; self.url = now; self.desktopMode = d }",
  "self.title = t; self.url = now; self.desktopMode = d");
if (injected === BROWSER) {
  bad++;
  console.log("FAIL  ② 替换目标不在（判据失效）");
} else {
  const got = scan(injected);
  if (got.length >= 1) console.log("PASS  ② 裸赋值被抓到");
  else { bad++; console.log("FAIL  ② 裸赋值没抓到"); }
}

// ③ onMain 里的赋值不该误报
const ok = "func f() {\n    onMain {\n        self.title = \"a\"\n        self.url = \"b\"\n    }\n}\n";
if (scan(ok).length === 0) console.log("PASS  ③ onMain 里不误报");
else { bad++; console.log("FAIL  ③ onMain 里被误报：" + scan(ok).join(" | ")); }

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：非隔离类里裸写 @Published 会被抓到");
