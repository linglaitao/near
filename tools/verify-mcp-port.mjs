// 反向验证：wq-check 里新加的三条端口断言有没有牙齿。
//
// 每条都只改一处、可唯一归因：
//   ① 把「无条件排第一」改回原来写反的 `!candidates.contains(last)` → 必须红
//   ② 把 `?? .any` 加回去 → 必须红
//   ③ 把 ready 后那次登记删掉 → 必须红
//
// 全绿加反向红过，才说明这三条不是摆设。

import { readFileSync } from "node:fs";

const src = readFileSync("ios/Near/NearMCPServer.swift", "utf8");

// 跟 wq-check.mjs:270 之后那三条同一套正则。
// **不在这里放宽** —— 放宽等于自己给自己发通行证
const rules = {
  sortedFirst: (t) =>
    /if last > 0 \{\s*\n\s*candidates\.removeAll \{ \$0 == last \}\s*\n\s*candidates\.insert\(last, at: 0\)/
      .test(t),
  noAny: (t) => !/Port\(rawValue: wanted\) \?\? \.any/.test(t),
  reRegister: (t) =>
    /self\.port = p[\s\S]{0,1200}?NearMCPRegister\.(sync\(port: p\)|ensureRegistered\(\))/.test(t),
};

const cases = [
  {
    name: "① 现状",
    text: src,
    want: { sortedFirst: true, noAny: true, reRegister: true },
  },
  {
    name: "② 改回写反的排序（!candidates.contains(last)）",
    text: src.replace(
      /if last > 0 \{\s*\n\s*candidates\.removeAll \{ \$0 == last \}\s*\n\s*candidates\.insert\(last, at: 0\)\s*\n\s*\}/,
      "if last > 0, !candidates.contains(last) { candidates.insert(last, at: 0) }"
    ),
    want: { sortedFirst: false, noAny: true, reRegister: true },
  },
  {
    name: "③ 把 ?? .any 兜底加回去",
    text: src.replace("port: endpointPort", "port: NWEndpoint.Port(rawValue: wanted) ?? .any"),
    want: { sortedFirst: true, noAny: false, reRegister: true },
  },
  {
    name: "④ 删掉 ready 后那次登记",
    text: src.replace(/await NearMCPRegister\.ensureRegistered\(\)/, "// 删掉了"),
    want: { sortedFirst: true, noAny: true, reRegister: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {
    sortedFirst: rules.sortedFirst(c.text),
    noAny: rules.noAny(c.text),
    reRegister: rules.reRegister(c.text),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 这三条断言不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：三条端口断言会真的红");
