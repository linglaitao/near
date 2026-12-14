// 反向验证：`字符串不许直接拼结构体` 这条有没有牙齿。
//
// 今晚栽的（`EnginePage.swift:277`）：
//   for e in store.unknownEvents { lines.append("· " + e) }
// `unknownEvents` 里是 `UnknownEvent`（`at` / `type` / `summary`），不是字符串 ——
// 编译报 `binary operator '+' cannot be applied to operands of type
// 'String' and 'EngineChatService.UnknownEvent'`。
//
// 这类错本地没有 swiftc 看不到，靠扫：
// 判据 = 本文件里有 `var 名字: [某个本地结构体]`，
// 又有 `"…" + 名字的元素` 这种拼接。只查最明显的形状，不做类型推断。

import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const DIR = "ios/Near";

/** 本文件里定义的 struct 名（排除已知能拼的 String / Int 那些） */
function structsIn(text) {
  const out = new Set();
  for (const m of text.matchAll(/(?:^|\n)\s*(?:public |internal |private |fileprivate )?struct\s+([A-Z][A-Za-z0-9_]*)/g)) {
    out.add(m[1]);
  }
  return out;
}

/** `var x: [Type]` / `let x: [Type]` 的映射 */
function arrayProps(text) {
  const out = new Map();
  for (const m of text.matchAll(/(?:var|let)\s+([a-z][A-Za-z0-9_]*)\s*:\s*\[([A-Z][A-Za-z0-9_]*)\]/g)) {
    out.set(m[1], m[2]);
  }
  return out;
}

function scan(text) {
  const hits = [];
  const structs = structsIn(text);
  const arrays = arrayProps(text);
  const lines = text.split("\n");
  lines.forEach((line, i) => {
    if (/^\s*(\/\/|\*|\/\*)/.test(line)) return;
    const code = line.replace(/\/\/.*$/, "");
    // `"…" + x` 或 `x + "…"` 里的 x 是不是某个结构体数组的元素
    for (const m of code.matchAll(/"[^"]*"\s*\+\s*([a-z][A-Za-z0-9_]*)\b/g)) {
      const v = m[1];
      // v 本身是字符串数组的元素？判不出来 —— 只查「v 与某个结构体数组同名或明显是它的元素」
      if (arrays.has(v) && structs.has(arrays.get(v))) {
        hits.push(`${i + 1}: ${code.trim().slice(0, 70)}  → ${v} 是 [${arrays.get(v)}]`);
      }
    }
    // `for e in xxx { … "…" + e }` 这种最常见的形状：
    // 先记下循环变量，同一行里拼它就报
    const loop = code.match(/for\s+([a-z][A-Za-z0-9_]*)\s+in\s+([a-z][A-Za-z0-9_]*)\s*\{/);
    if (loop) {
      const [, item, coll] = loop;
      if (arrays.has(coll) && structs.has(arrays.get(coll))) {
        // 同一行里拼了 item（**但 `e.type` 这种拼字段是对的**）——
        // 判据是「`+ item` 后面紧跟的不是 `.` 也不是 `(`」
        const re = new RegExp('"[^"]*"\\s*\\+\\s*' + item + '\\b(?!\\s*[.(])');
        if (re.test(code)) {
          hits.push(`${i + 1}: ${code.trim().slice(0, 70)}  → ${coll} 是 [${arrays.get(coll)}]`);
        }
      }
    }
  });
  return hits;
}

const files = readdirSync(DIR).filter((f) => f.endsWith(".swift"));
const real = Object.fromEntries(files.map((f) => [f, readFileSync(join(DIR, f), "utf8")]));

let bad = 0;

// ① 现状
const all = [];
for (const [f, t] of Object.entries(real)) for (const h of scan(t)) all.push(f + ": " + h);
if (all.length) {
  bad++;
  console.log("FAIL  ① 现状就有字符串拼结构体：");
  for (const h of all.slice(0, 5)) console.log("     " + h);
} else {
  console.log("PASS  ① 现状没有字符串拼结构体");
}

// ② 注入今晚那个错
const fake = `
struct UnknownEvent { let type: String }
let unknownEvents: [UnknownEvent] = []
func f() {
    for e in unknownEvents { lines.append("· " + e) }
}
`;
if (scan(fake).length >= 1) console.log("PASS  ② 复现今晚那个错被抓到");
else { bad++; console.log("FAIL  ② 没抓到"); }

// ③ 拼字符串元素不该误报
const ok = `
let names: [String] = []
func f() {
    for n in names { lines.append("· " + n) }
}
`;
if (scan(ok).length === 0) console.log("PASS  ③ 拼 [String] 元素不误报");
else { bad++; console.log("FAIL  ③ 误报：" + scan(ok).join(" | ")); }

// ④ 拼结构体的某个字段（e.type）是对的，不该报
const field = `
struct UnknownEvent { let type: String }
let unknownEvents: [UnknownEvent] = []
func f() {
    for e in unknownEvents { lines.append("· " + e.type) }
}
`;
if (scan(field).length === 0) console.log("PASS  ④ 拼 e.type 不误报");
else { bad++; console.log("FAIL  ④ 拼字段被误报：" + scan(field).join(" | ")); }

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：字符串拼结构体会被抓到");
