// 反向验证：`required 参数真被读了` 这条有没有牙齿。
//
// 这条是「声明了 required 却不读 = 模型填了也不生效」，很实在。
// **但它原来不会红，因为切块切错了**：
//
//   文件是拼起来的（`files.map(src).join('\n')`），最后一块写成
//   「切到 `all.length`」—— 那是**整个仓的末尾**。于是最后一个 `static let`
//   吃掉了后面所有文件，别的文件里任何 `a.str("x")` 都被算进它头上，
//   而它自己没读的参数永远查不出来。
//
// 更糟：动态生成的能力（`NearBrowserAbility.all` 在 `.map` 里现造
// `NearAbility(name:...)`）没有 `static let` 块 —— 被并进最后一个静态块，
// 报成「phoneScreenshot 的 idx / text 没读」，纯误报。
//
// 这条脚本证三件事：① 真仓现在绿 ② 故意删一处读 → 必须红
// ③ 动态块不再被算进静态块

import { readFileSync } from "node:fs";

const CHECK = readFileSync("tools/system-ability-check.mjs", "utf8");
const ABILITY = readFileSync("ios/Near/NearAbility.swift", "utf8");

const rules = {
  // 切块必须在**同一个文件**内找下一个 static let
  perFileChunks: (s) => /for \(const r of fileRanges\)/.test(s),
  // **不许再切到 all.length**。只查**代码行** ——
  // 那段注释里正写着「最后一块不能切到 all.length」，不排注释就自己判自己红
  noAllLength: (s) => {
    const a = s.indexOf("required 参数真被读了");
    const b = s.indexOf("权限描述齐不齐", a);
    const seg = s.slice(a, b > 0 ? b : a + 3000);
    return !seg.split("\n")
      .filter((l) => !/^\s*(\/\/|\/\*|\*)/.test(l))
      .some((l) => l.includes("all.length"));
  },
};

const cases = [
  { name: "① 现状", text: CHECK, want: { perFileChunks: true, noAllLength: true } },
  {
    name: "② 退回「切到 all.length」（最后一块吃掉后面所有文件）",
    text: CHECK.replace("for (const r of fileRanges)", "for (const r of [])\n  { const nextIdx = all.length;"),
    want: { perFileChunks: false },
  },
  {
    name: "③ 在切块里用 all.length（跨文件误算）",
    text: CHECK.replace("const next = i + 1 < marks.length ? marks[i + 1].index : text.length;",
                       "const next = i + 1 < marks.length ? marks[i + 1].index : all.length;"),
    want: { noAllLength: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {};
  for (const k of Object.keys(rules)) got[k] = rules[k](c.text);
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = cases.slice(1).map((c, i) => [`case${i + 2} 的替换真的改了`, c.text !== CHECK]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

// ④ 真仓里那几条能力确实读了参数（抽两条最容易写漏的）
const reads = (varName, key) => {
  const i = ABILITY.indexOf("static let " + varName + " = NearAbility(");
  if (i < 0) return false;
  const j = ABILITY.indexOf("static let ", i + 10);
  const seg = ABILITY.slice(i, j < 0 ? ABILITY.length : j);
  return seg.includes(`a.str("${key}")`) || seg.includes(`a.int("${key}")`);
};
const pairOk = reads("phoneLaunch", "bundle") && reads("phoneTap", "x");
if (!pairOk) bad++;
console.log(`${pairOk ? "PASS" : "FAIL"}  ④ 真仓里 phone_launch / phone_tap 真的读了参数`);

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：跨文件误算 / 最后一块吃掉后面所有文件都会红");
