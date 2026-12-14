// 反向验证：`computed property 当函数调` 这条有没有牙齿。
//
// 这次云端编挂的三种错之一：
//   PluginPage.swift:32:17: error: cannot call value of non-function type 'some View'
// 我写了 `errorCard(err)` —— 而 `errorCard` 是 `private var errorCard: some View`
// （无参数）。本地没有 swiftc，那条错只有云端跑二十分钟才看得到。
//
// 这条扫子在 `swift-types.mjs` 里。反向验证要证三件事：
//   ① 真仓现在没命中
//   ② 把 `errorCard(err)` 注入回去 → 必须抓到
//   ③ 闭包属性（`var toast: (String) -> Void`）与同名方法 / enum case 不误报

import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const DIR = "ios/Near";
const files = readdirSync(DIR).filter((f) => f.endsWith(".swift"));

/** 照抄 swift-types.mjs 里那一段的判据 */
function scan(fileMap) {
  const hits = [];
  for (const [f, text] of Object.entries(fileMap)) {
    const lines = text.split("\n");
    const props = new Set();
    lines.forEach((raw) => {
      const t = raw.replace(/\/\/.*$/, "");
      const m = t.match(/\bvar\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+?)\s*\{\s*$/);
      if (!m) return;
      if (m[2].includes("->")) return;
      if (m[2].includes("=")) return;
      props.add(m[1]);
    });
    for (const p of [...props]) {
      if (new RegExp("\\bfunc\\s+" + p + "\\s*\\(").test(text)) { props.delete(p); continue; }
      if (new RegExp("\\bcase\\s+" + p + "\\s*\\(").test(text)) { props.delete(p); continue; }
      if (["max", "min", "abs", "print", "zip"].includes(p)) props.delete(p);
      if (new RegExp("[(,]\\s*(?:[A-Za-z_][A-Za-z0-9_]*\\s+)?" + p + "\\s*:").test(text)) props.delete(p);
    }
    lines.forEach((raw, i) => {
      const t = raw.trim();
      if (t.startsWith("//") || t.startsWith("*") || t.startsWith("/*")) return;
      const code = raw.replace(/"(?:[^"\\]|\\.)*"/g, '""');
      for (const p of props) {
        const re = new RegExp("(?<![A-Za-z0-9_.])" + p + "\\s*\\(");
        if (!re.test(code)) continue;
        if (new RegExp("\\bfunc\\s+" + p + "\\s*\\(").test(code)) continue;
        hits.push(`${f}:${i + 1} ${p}(…)`);
      }
    });
  }
  return hits;
}

const real = {};
for (const f of files) real[f] = readFileSync(join(DIR, f), "utf8");

let bad = 0;

// ① 现状
const now = scan(real);
if (now.length) {
  bad++;
  console.log("FAIL  ① 现状就有命中：" + now.slice(0, 3).join(" | "));
} else {
  console.log("PASS  ① 现状没命中");
}

// ② 注入 `errorCard(err)`
const injected = { ...real };
injected["PluginPage.swift"] = real["PluginPage.swift"].replace(
  "                errorCard\n",
  "                errorCard(err)\n");
const got2 = scan(injected);
if (got2.length === 1 && got2[0].startsWith("PluginPage.swift")) {
  console.log("PASS  ② 注入 errorCard(err) 被抓到");
} else {
  bad++;
  console.log("FAIL  ② 注入没抓到（实得 " + got2.length + " 条）");
}

// ③ 闭包属性不误报（`var toast: (String) -> Void`）
const closureTest = {
  "Fake.swift": `
struct S {
  var toast: (String) -> Void
  var body: some View {
    toast("hi")
  }
}
`,
};
if (scan(closureTest).length === 0) {
  console.log("PASS  ③ 闭包属性不误报");
} else {
  bad++;
  console.log("FAIL  ③ 闭包属性被误报");
}

// ④ 同名 func 不误报
const funcTest = {
  "Fake.swift": `
struct S {
  var mediaType: String? { nil }
  static func mediaType(ofBase64 s: String) -> String? { mediaType(ofBase64: s) }
}
`,
};
if (scan(funcTest).length === 0) {
  console.log("PASS  ④ 同名 func 不误报");
} else {
  bad++;
  console.log("FAIL  ④ 同名 func 被误报：" + scan(funcTest).join(" | "));
}

// ⑤ enum case 不误报
const caseTest = {
  "Fake.swift": `
enum Fallible<T> {
  case ok(T)
  case no(String)
  func f() -> Fallible<Int> { .ok(1) }
}
`,
};
if (scan(caseTest).length === 0) {
  console.log("PASS  ⑤ enum case 不误报");
} else {
  bad++;
  console.log("FAIL  ⑤ enum case 被误报");
}

if (bad) {
  console.log("\n反向验证没过 —— 判据不可信");
  process.exit(1);
}
console.log("\n反向验证通过：computed property 当函数调会被抓到");
