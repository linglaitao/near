// 反向验证：`Set<AnyObject>` 那条判据有没有牙齿。
//
// 这个错刚刚真实发生过一次：`as? Set<AnyObject>` 编不过，云端排队二十分钟
// 才在日志里看到一句 `type 'AnyObject' does not conform to protocol 'Hashable'`。
// 判据必须能当场抓住它。

import { readFileSync, writeFileSync, copyFileSync, unlinkSync } from "node:fs";

const FILE = "ios/Near/NearWorseQuery.swift";
const BAK = FILE + ".verify-bak";

// 判据逻辑（跟 swift-types.mjs 里那段同一套）
const BAD = [/Set<AnyObject>/, /\bSet<Any\b/, /Dictionary<AnyObject,/, /\[AnyObject:\s*AnyObject\]/];
function hits(src) {
  const out = [];
  src.split("\n").forEach((raw, i) => {
    const t = raw.trim();
    if (t.startsWith("//") || t.startsWith("*") || t.startsWith("/*")) return;
    for (const re of BAD) if (re.test(raw)) out.push(i + 1);
  });
  return out;
}

const orig = readFileSync(FILE, "utf8");
let bad = 0;

function expect(name, text, wantHit) {
  const h = hits(text);
  const got = h.length > 0;
  const ok = got === wantHit;
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name} —— 期望${wantHit ? "有" : "无"}命中，实得${got ? "有" : "无"}`);
}

// **注入点用 `var out: [Container] = picked`。**
// 上一版我写的是 `let out: [Container]`，而源码里是 `var` ——
// 替换没命中、被测文本原样没变，断言就「绿」着骗过去了。
// 反向验证的第一步永远是「确认替换真的发生了」
const INJECT = "var out: [Container] = picked";
if (!orig.includes(INJECT)) {
  console.log("FAIL  找不到注入点，反证本身失效：" + INJECT);
  process.exit(1);
}

expect("① 现状（应该没有）", orig, false);
expect("② 加一句坏写法（必须抓到）",
       orig.replace(INJECT, "let _: Set<AnyObject> = []\n        " + INJECT),
       true);
expect("③ 注释里提到它（不该算）",
       orig + "\n// 别写 Set<AnyObject>，编不过\n",
       false);
expect("④ 块注释里提到它（不该算）",
       orig + "\n/* Set<AnyObject> 是坏的 */\n",
       false);
expect("⑤ 字典那个变体", "let d: [AnyObject: AnyObject] = [:]", true);

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：泛型约束判决据会真的红，注释不算");
