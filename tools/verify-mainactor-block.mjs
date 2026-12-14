// 反向验证：`主线程上没跑同步重活` 这条有没有牙齿。
//
// 这条断言是照配平花括号扫 `Task { @MainActor in … }` 块，块里有
// `data.write(to:)` / `events(matching:)` 这类同步重活就红。
//
// **它原来不会红，是因为块边界算错了。** 扫描起点写的是
// `m.index + m[0].length - 1` —— 那是 `in` 的结尾，而 `{` 在它**前面**，
// 于是漏掉左括号、先吃一个右括号把深度打到 -1，再也回不到 0，
// 一直吃到文件末尾。撞出来的"块"有几十万字符，把后半段全算进主线程。
// 单行写法一多就必然假红（`PluginPage` 的 `Task { @MainActor in await toggle(…) }`
// 就是这么把 preflight 弄红的）。
//
// 反过来也要证：**真的把重活写进主线程块时它必须红**。

import { readFileSync } from "node:fs";

const SRC = readFileSync("tools/system-ability-check.mjs", "utf8");

// 把那条断言的两段逻辑照抄出来（不 import，因为这个脚本跑的是全仓扫描）
function blocksOf(all) {
  const mainBlocks = [];
  for (const m of all.matchAll(/Task\s*\{\s*@MainActor in/g)) {
    let i = all.indexOf("{", m.index);
    if (i < 0 || i > m.index + m[0].length) continue;
    let depth = 0, end = all.length;
    for (; i < all.length; i++) {
      if (all[i] === "{") depth++;
      else if (all[i] === "}") { depth--; if (depth === 0) { end = i; break; } }
    }
    mainBlocks.push(all.slice(m.index, end));
  }
  return mainBlocks;
}

function heavyOf(all) {
  const heavy = [];
  for (const body of blocksOf(all)) {
    const guarded = /Task\.detached/.test(body);
    if (/data\.write\(to:/.test(body) && !guarded) heavy.push("data.write(to:)");
  }
  return heavy;
}

const cases = [
  {
    name: "① 现状：真仓扫出来是干净的",
    // 真仓那一趟由 system-ability-check 自己跑，这里只证「单行写法不再撑大块」
    text: 'Task { @MainActor in foo() }\nlet a = 1\n',
    want: [],
  },
  {
    name: "② 单行写法之后的重活不该算进来",
    // 这正是原来的 bug：单行 `Task {…}` 之后深藏在文件里的 data.write
    // 被误判成「在主线程块里」
    text: 'Task { @MainActor in foo() }\n'
        + 'func unrelated() {\n  let data = Data()\n  try data.write(to: url)\n}\n',
    want: [],
  },
  {
    name: "③ 真的写进主线程块必须红",
    text: 'Task { @MainActor in\n  let data = Data()\n  try data.write(to: url)\n}\n',
    want: ["data.write(to:)"],
  },
  {
    name: "④ 包了 Task.detached 就不红（本来就是这么修的）",
    text: 'Task { @MainActor in\n  Task.detached {\n    let data = Data()\n    try data.write(to: url)\n  }\n}\n',
    want: [],
  },
  {
    name: "⑤ 嵌套两层块也要配平对",
    text: 'Task { @MainActor in\n  if x {\n    foo()\n  }\n}\n'
        + 'func other() {\n  try data.write(to: u)\n}\n',
    want: [],
  },
];

let bad = 0;
for (const c of cases) {
  const got = heavyOf(c.text);
  const ok = JSON.stringify(got) === JSON.stringify(c.want);
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} —— 期望 [${c.want}]，实得 [${got}]`);
}

// **判据本身也得证**：`mainBlocks` 那段必须真是「跳到 `{`」，不是 `length - 1`。
//
// 只看 `mainBlocks` 那一小段，不能全文件搜 —— 上面 `extension` 那段的
// `m.index + m[0].length - 1` 是对的（那里 `m[0]` 以 `{` 结尾），
// 全文件搜会误伤
const seg = SRC.slice(SRC.indexOf("const mainBlocks = []"),
                      SRC.indexOf("const heavy = []"));
const usesBrace = /all\.indexOf\('\{',\s*m\.index\)/.test(seg);
const oldStyle = /m\.index \+ m\[0\]\.length - 1/.test(seg);
if (!usesBrace || oldStyle) bad++;
console.log(`${usesBrace && !oldStyle ? "PASS" : "FAIL"}  ⑥ 块起点真的指向 \`{\`（不是 in 的结尾）`);

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：单行写法不再撑大块，真重活仍会红");
