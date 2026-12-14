// 反向验证：`写权限只出现在 inode 探测里` 有没有牙齿。
//
// 这条判据是「一刀切」换成「按位置判」之后的版本。要证两件事：
//   ① 把 O_WRONLY 挪到容器路径那一段（真危险）→ 必须红
//   ② inode 探测里那个 O_CREAT|O_WRONLY（给自己建临时文件）→ 必须不红
//
// 只证 ① 不够：那样谁是坏的都看不出来，等于把判据改成恒红或恒绿

import { readFileSync } from "node:fs";

const src = readFileSync("ios/Near/NearWorseQuery.swift", "utf8");

function writeFlagsOutsideProbe(code) {
  const lines = code.split("\n");
  const bad = [];
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (!/\bO_WRONLY\b|\bO_RDWR\b/.test(line)) continue;
    if (/^\s*(\/\/|\*|\/\*)/.test(line.trim())) continue;
    const before = lines.slice(Math.max(0, i - 80), i).join("\n");
    if (!/func volumeMaxInode/.test(before)) bad.push(i + 1);
  }
  return bad;
}

const cases = [
  { name: "① 现状（不该有越界写）", text: src, wantBad: false },
  {
    name: "② inode 探测里那个 O_CREAT|O_WRONLY（合法，不该红）",
    text: src,
    wantBad: false,
  },
  {
    name: "③ 往容器读取那一段塞一个 O_WRONLY（必须抓到）",
    text: src.replace(
      "let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)",
      "let fd = open(path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)"
    ),
    wantBad: true,
  },
  {
    name: "④ 注释里提到 O_WRONLY（不该算）",
    text: src + "\n// 这里不许 O_WRONLY，也不许 O_RDWR\n",
    wantBad: false,
  },
];

let bad = 0;
for (const c of cases) {
  const hits = writeFlagsOutsideProbe(c.text);
  const got = hits.length > 0;
  const ok = got === c.wantBad;
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} —— 期望${c.wantBad ? "有" : "无"}越界，实得${got ? "有 " + hits.join(",") : "无"}`);
}

// 替换真的生效（case ③）
const replaced = cases[2].text !== src;
if (!replaced) bad++;
console.log(`${replaced ? "PASS" : "FAIL"}  case③ 的替换真的改了`);

// **还有一条底线：探测那一行必须真的存在。** 否则「没有越界」是真空绿 ——
// 整个 inode 功能被删掉时，这条判据也会绿
const hasProbe = /O_CREAT \| O_EXCL \| O_WRONLY/.test(src);
if (!hasProbe) bad++;
console.log(`${hasProbe ? "PASS" : "FAIL"}  inode 探测那行还在（不然「不越界」是空话）`);

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项`);
  process.exit(1);
}
console.log("\n反向验证通过：越界写会红，自己探测不红");
