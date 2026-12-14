// 反向验证：`SettingRow 的 desc 必须在 value 之前` 这条有没有牙齿。
//
// 这次云端编挂的三种错之一：
//   SettingsData.swift:220:24: error: argument 'desc' must precede argument 'value'
//
// 为什么会踩：`SettingRow.init` 的签名是 `(label, kind, desc, value)` ——
// 但实际写法里经常是 `SettingRow(label:…, kind:…, value:…, desc:…)`。
// 那个 init 里特意把「desc 和 value 的顺序换了一下」好让两种写法都能用 ——
// 可 memberwise init 的规则是**标了默认值的参数也得按声明顺序**，
// 于是 `value:` 写在 `desc:` 前面就报上面那句。
//
// 这一类错本地完全看不到（没有 swiftc，静态检查也抓不到参数顺序），
// 只能靠这条扫。同类的还有 `SettingRow(label:…, kind:…, value:…)`。

import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const DIR = "ios/Near";

/** 扫 `SettingRow(` 调用里 `value:` 出现在 `desc:` 之前的情况 */
function badOrder(text) {
  const hits = [];
  // 参数可能跨行。取每个 `SettingRow(` 起的那个括号区间
  for (const m of text.matchAll(/SettingRow\(/g)) {
    let i = m.index + m[0].length;
    let depth = 1, end = i;
    for (; i < text.length && depth > 0; i++) {
      if (text[i] === "(") depth++;
      else if (text[i] === ")") depth--;
      end = i;
    }
    const args = text.slice(m.index, end + 1);
    // 只看**顶层参数**：`kind: .readonly(value: "…")` 里那个 value 不算
    // 处理：把 `(` … `)` 里的内容整体换掉，再找 `value:` / `desc:`
    // 要先跳过第一个 `(`（它是 `SettingRow(` 那个），后面的才数
    let flat = "";
    let d = 0;
    let started = false;
    for (const ch of args) {
      if (ch === "(") {
        if (!started) { started = true; continue; }   // 跳过外层那个
        d++;
        continue;
      }
      if (ch === ")") {
        if (d === 0) break;                            // 外层收尾
        d--;
        continue;
      }
      if (d === 0) flat += ch;
    }
    const v = flat.indexOf("value:");
    const de = flat.indexOf("desc:");
    if (v >= 0 && de >= 0 && v < de) {
      hits.push(args.split("\n")[0].trim().slice(0, 70));
    }
  }
  return hits;
}

const files = readdirSync(DIR).filter((f) => f.endsWith(".swift"));
const hits = [];
for (const f of files) {
  const t = readFileSync(join(DIR, f), "utf8");
  for (const h of badOrder(t)) hits.push(f + ": " + h);
}

let bad = 0;
if (hits.length) {
  bad++;
  console.log("FAIL  现状就有标错顺序的：" + hits.join(" | "));
} else {
  console.log("PASS  ① 现状全仓没有 desc 写在 value 后面");
}

// ② 故意造一个错的，必须抓到
const fake = `
SettingRow(label: "输入", kind: .readonly(value: "读引擎"), value: "读引擎",
           desc: "说明")
`;
const got = badOrder(fake);
if (got.length === 1) {
  console.log("PASS  ② 注入错误顺序被抓到");
} else {
  bad++;
  console.log("FAIL  ② 注入错误顺序没抓到（实得 " + got.length + " 条）");
}

// ③ 正确顺序不该报
const right = `
SettingRow(label: "输入", kind: .readonly(value: "读引擎"), desc: "说明", value: "读引擎")
`;
if (badOrder(right).length === 0) {
  console.log("PASS  ③ 正确顺序不误报");
} else {
  bad++;
  console.log("FAIL  ③ 正确顺序被误报了");
}

if (bad) {
  console.log("\n反向验证没过 —— 判据不可信");
  process.exit(1);
}
console.log("\n反向验证通过：desc 写在 value 后面会被抓到");
