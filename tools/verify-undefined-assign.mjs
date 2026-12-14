// 反向验证：`赋值给本文件不存在的属性` 这条判据有没有牙齿。
//
// 这个错误刚真实发生过：删了 `@State private var inodeProgress` 的声明，
// 忘了删两处 `inodeProgress = 0` / `= nil`，编译报
//   `cannot find 'inodeProgress' in scope`
// 而我原来那两条判据（`Self.x(` / 命名空间成员）都抓不到它。

import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const DIR = "ios/Near";

function scanAssign(fileText) {
  const known = new Set();
  for (const m of fileText.matchAll(/\b(?:var|let)\s+([A-Za-z_][A-Za-z0-9_]*)/g)) known.add(m[1]);
  for (const m of fileText.matchAll(/\bfunc\s+[A-Za-z_][A-Za-z0-9_]*\s*(?:<[^>]*>)?\s*\(([^)]*)\)/g)) {
    for (const p of m[1].split(",")) {
      const n = p.split(":")[0].trim().replace(/^_+\s*/, "");
      if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(n)) known.add(n);
    }
  }
  for (const m of fileText.matchAll(/\{([^{}\n]*?)\bin\b/g)) {
    for (const p of m[1].replace(/\[[^\]]*\]/g, "").split(",")) {
      const n = p.trim().split(/[:\s]/)[0];
      if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(n)) known.add(n);
    }
  }
  for (const m of fileText.matchAll(/\b(?:for|if let|guard let|if var|guard var)\s+([A-Za-z_][A-Za-z0-9_]*)/g)) {
    known.add(m[1]);
  }
  const lines = fileText.split("\n");
  const bad = [];
  lines.forEach((line, i) => {
    const t = line.trim();
    if (/^\s*(\/\/|\/\*|\*)/.test(t)) return;
    const before = lines.slice(0, i).join("\n");
    if ((before.match(/"""/g) || []).length % 2 === 1) return;
    const code = line.replace(/\/\/.*$/, "");
    const m = code.match(/^\s*([a-z][A-Za-z0-9_]*)\s*=(?!=)\s*\S/);
    if (!m) return;
    const name = m[1];
    if (known.has(name)) return;
    if (["return", "case", "throw", "default", "break", "continue"].includes(name)) return;
    // `self = xxx` 是 mutating 方法里合法写法（NearICTRL.swift:409）
    if (name === "self") return;
    bad.push({ line: i + 1, name });
  });
  return bad;
}

let bad = 0;
function expect(name, text, want) {
  const hits = scanAssign(text);
  const got = hits.length > 0;
  const ok = got === want;
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name} —— 期望${want ? "有" : "无"}命中，实得${got ? "有 " + hits.map(h => h.name).join(",") : "无"}`);
}

// ① 现状：全仓不该有
for (const f of readdirSync(DIR).filter((x) => x.endsWith(".swift"))) {
  const hits = scanAssign(readFileSync(join(DIR, f), "utf8"));
  if (hits.length) {
    bad++;
    console.log(`FAIL  现状 ${f} 有命中：` + hits.map((h) => h.line + ":" + h.name).join(", "));
  }
}
if (!bad) console.log("PASS  ① 现状全仓无命中");

// ② 故意注入 `inodeProgress = 0`（删了声明但忘删赋值）
const page = readFileSync(join(DIR, "SandboxPage.swift"), "utf8");
expect("② 注入 inodeProgress = 0（必须抓到）",
       page.replace("scanning = true\n", "scanning = true\n        inodeProgress = 0\n"),
       true);

// ③ 多行字符串里的 JS 赋值（不该算）
expect("③ 三引号里的 `h = h || {}`（不该算）",
       'let js = """\n(function () {\n  h = h || {};\n})();\n"""\nlet ok = true\n',
       false);

// ④ 单行注释里的赋值（不该算）
expect("④ 注释里的赋值（不该算）", "// foo = 1\nlet ok = true\n", false);

// ⑤ 合法赋值（已被声明）不该算
expect("⑤ 已声明的属性赋值（不该算）",
       "var counter = 0\ncounter = 1\n", false);

// ⑥ 闭包参数赋值不该算
expect("⑥ 闭包参数赋值（不该算）",
       "let f = { item in\n  item = 1\n}\n", false);

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：不存在的属性赋值会红，字符串/注释/已声明不红");
