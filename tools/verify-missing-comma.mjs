// 反向验证：`相邻两个调用之间必须有逗号` 这条有没有牙齿。
//
// 今晚真栽了：`SettingsData.swift:131` 少了逗号 ——
//   SettingRow(label: "字号", … value: "跟系统走")      ← 这行少 ,
//   SettingRow(label: "状态条", …)
// 编译报 `Expected ',' separator`。而括号是平衡的、缩进也正常，
// 所有现有检查一条都没抓到，白等一趟云构建。
//
// 判据：**上一行以 `)` / `]` / `}` 结尾，下一行以 `SettingRow(` / `NearParam(`
// 这类调用开头，中间没有逗号、也没有运算符** → 缺逗号。
//
// 只查「数组字面量里连续塞调用」这一种形状 —— 那是这个项目最常见的写法，
// 也是唯一容易漏逗号的地方。expression 内部的换行（`+` 拼字符串）不查。

import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const DIR = "ios/Near";

/** 会「以调用结尾」的行：`)` `]` `}` 结尾 */
const ENDS_CALL = /[)\]}],?\s*$/;
/** 会「以调用开头」的行 */
const STARTS_CALL = /^\s*(?:\w+\.)?[A-Za-z_][A-Za-z0-9_]*\s*\(/;

function missingComma(text) {
  const hits = [];
  const lines = text.split("\n");
  // **用「构造器名字」当判据，不猜括号深度。**
  //
  // 深度法试过两种都不准：语句块里连续调用是合法的（不隔逗号）；
  // 方括号深度会被字典字面量 `[...]` 带偏（`switch` 里的 `case` 分支被当成数组元素）。
  //
  // 真正容易漏逗号的地方只有一处：**数组字面量里连续塞同一个构造器**。
  // 所以判据收窄成：上一行以 `)` 结尾（不是 `}`），下一行以
  // `SettingRow(` / `NearParam(` / `SettingGroup(` 开头 —— 那就必须有逗号
  //
  // **`AppShortcut(` 不列。** `AppShortcutsProvider.appShortcuts` 是个
  // @resultBuilder（`@AppShortcutBuilder`），里面多个 `AppShortcut(...)`
  // **挨着写、不加逗号**才是对的。我加逗号那次反而编挂：
  //   `Intents.swift:148:10: error: Consecutive statements on a line must be
  //    separated by ';'`
  // —— 那正是这条判据「以为该加逗号」加出来的。
  const CTORS = ["SettingRow(", "NearParam(", "SettingGroup("];
  for (let i = 1; i < lines.length; i++) {
    const a = lines[i - 1].replace(/\/\/.*$/, "").trimEnd();
    const b = lines[i].replace(/\/\/.*$/, "");
    if (!a.trim() || !b.trim()) continue;
    if (/^\s*(\/\/|\*|\/\*)/.test(b)) continue;
    // 上一行必须以 `)` 收尾（`}` 结尾是块，不是元素）
    if (!/\)\s*$/.test(a)) continue;
    // 已经带逗号了
    if (/,\s*$/.test(a)) continue;
    // 下一行必须是这几个构造器之一
    const hitCtor = CTORS.find((c) => new RegExp("^\\s*(?:\\w+\\.)?" + c.replace("(", "\\s*\\(")).test(b));
    if (!hitCtor) continue;
    hits.push(`${i}→${i + 1}  ${a.trim().slice(-38)}  ⏎  ${b.trim().slice(0, 38)}`);
  }
  return hits;
}

const files = readdirSync(DIR).filter((f) => f.endsWith(".swift"));
const real = Object.fromEntries(files.map((f) => [f, readFileSync(join(DIR, f), "utf8")]));

let bad = 0;

// ① 现状
const allHits = [];
for (const [f, t] of Object.entries(real)) {
  for (const h of missingComma(t)) allHits.push(f + ": " + h);
}
if (allHits.length) {
  bad++;
  console.log("FAIL  ① 现状就有缺逗号：");
  for (const h of allHits.slice(0, 6)) console.log("     " + h);
} else {
  console.log("PASS  ① 现状没有缺逗号");
}

// ② 注入：复现今晚那个错
const fake = [
  "let rows = [",
  '    SettingRow(label: "字号", kind: .readonly(value: "跟系统走"),',
  '               value: "跟系统走")',
  '    SettingRow(label: "状态条", kind: .toggle(key: "statusBar", on: true), value: "开")',
  "]",
].join("\n");
const got2 = missingComma(fake);
if (got2.length === 1) console.log("PASS  ② 复现今晚那个错被抓到");
else { bad++; console.log("FAIL  ② 没抓到（实得 " + got2.length + " 条）"); }

// ③ 有逗号的不该误报
const ok = [
  "let rows = [",
  '    SettingRow(label: "a", kind: .readonly(value: "x")),',
  '    SettingRow(label: "b", kind: .readonly(value: "y"))',
  "]",
].join("\n");
if (missingComma(ok).length === 0) console.log("PASS  ③ 有逗号不误报");
else { bad++; console.log("FAIL  ③ 有逗号被误报：" + missingComma(ok).join(" | ")); }

// ④ 字符串拼接换行不误报（`+ "..."` 那种）
const concat = [
  '    SettingRow(label: "a",',
  '               desc: "第一段"',
  '                   + "第二段",',
  '               value: "x")',
].join("\n");
if (missingComma(concat).length === 0) console.log("PASS  ④ 字符串拼接换行不误报");
else { bad++; console.log("FAIL  ④ 拼接被误报：" + missingComma(concat).join(" | ")); }

// ⑤ **@resultBuilder 里那种挨着写、不加逗号的写法不许误报。**
//
// `AppShortcutsProvider.appShortcuts` 就是这种：多个 `AppShortcut(...)`
// 连着写才对。我给它加逗号那次反而编挂
// （`Consecutive statements on a line must be separated by ';'`）。
// 判据把 `AppShortcut(` 剔出去了，这条证它真的不报
const builder = [
  "static var appShortcuts: [AppShortcut] {",
  "    AppShortcut(",
  "        intent: A(),",
  '        shortTitle: "a"',
  "    )",
  "    AppShortcut(",
  "        intent: B(),",
  '        shortTitle: "b"',
  "    )",
  "}",
].join("\n");
if (missingComma(builder).length === 0) console.log("PASS  ⑤ result builder 里不加逗号不误报");
else { bad++; console.log("FAIL  ⑤ result builder 被误报：" + missingComma(builder).join(" | ")); }

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：缺逗号会被抓到");
