// 反向验证：`instructions 三个要点齐` 那条断言有没有牙齿。
//
// 正着跑一遍（现状必须 PASS），再故意把文案改坏跑一遍（必须 FAIL）。
// 两条都对，才说明这条检查是真的在查东西 —— 而不是恰好绿着。
//
// 自检绿了却什么都没查，是这个项目栽过最多次的坑
// （`refreshCacheIfNeeded` 顺序写反那次：气泡壳在、字一个没有，自检全绿）。

import { readFileSync } from "node:fs";

const path = process.argv[2]
  ?? new URL("../ios/Near/NearMCPServer.swift", import.meta.url).pathname.replace(/^\/([A-Za-z]:)/, "$1");

const src = readFileSync(path, "utf8");

// 跟 system-ability-check.mjs 里那条断言同一套逻辑。
// **不许在这里改宽松** —— 那等于自己给自己发通行证
function pointsPresent(text) {
  // **判据跟着实现走。** 原来查的是 `Call them as tools` 这个整句，
  // 而实现里那句是 `Call them as \`mcp__near-local__<name>\`.` ——
  // 中间夹了反引号里的工具名，整句根本不存在，于是「现状」这条永远是红的，
  // `No → no` 那条也跟着红（它依赖前一条先成立）。
  // 改成查真正在的那半句：`Call them as`。
  return /Call them as/.test(text)
    && text.includes("not in PATH")
    && text.includes("mcp__near-local__")
    && /no permission/i.test(text);
}

const cases = [
  { name: "现状（同名句正好用句首大写 No permission）", text: src, want: true },
  {
    name: "把「No permission」整句删掉",
    text: src.replace(/No permission/g, "Denied"),
    want: false,
  },
  {
    name: "把 mcp__near-local__ 前缀写错一个字母",
    text: src.replace(/mcp__near-local__/g, "mcp__near_local__"),
    want: false,
  },
  {
    name: "只把大小写换掉（No → no）应当仍然 PASS",
    text: src.replace(/No permission/g, "no permission"),
    want: true,
  },
];

let bad = 0;
for (const c of cases) {
  const got = pointsPresent(c.text);
  const ok = got === c.want;
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} —— 期望 ${c.want}，实得 ${got}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 这条断言不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：断言会真的红，不是摆设");
