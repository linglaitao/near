// 反向验证：ui-check 里「前端慢（缓存与滚动）」那七条断言有没有牙齿。
//
// 这一组对应主人报的「有时候会卡住什么都点不了」「模型思考时间有时候会卡住」。
// 上一版这几条是照旧实现写的（查 `refreshCacheIfNeeded` 里的赋值顺序），
// 实现一换形态全部失效 —— 而失效的检查比没有检查更糟：它绿着，让人以为验过了。

import { readFileSync } from "node:fs";

const chat0 = readFileSync("ios/Near/ChatView.swift", "utf8");

/** 取 RichText 这个 struct 的正文（剥注释） */
function richTextBody(chat) {
  const i = chat.indexOf("struct RichText: View");
  if (i < 0) return "";
  let depth = 0, end = chat.length;
  for (let k = chat.indexOf("{", i); k < chat.length; k++) {
    if (chat[k] === "{") depth++;
    else if (chat[k] === "}") { depth--; if (depth === 0) { end = k; break; } }
  }
  return chat.slice(i, end)
    .split("\n").filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join("\n");
}

/** 流式滚动那一段（剥注释）。**判据必须落在这一段里** ——
 *  `guard followBottom` 在 `items.count` 那处也有一句，只查文件里有没有，
 *  把流式这处的删掉照样绿（这一轮反向验证就是抓到它） */
function streamScrollBody(c) {
  const i = c.indexOf("onChange(of: streamTailLength)");
  if (i < 0) return "";
  return c.slice(i, i + 400)
    .split("\n").filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join("\n");
}

const rules = {
  // 走进程级缓存
  processCache: (c) =>
    /final class RichTextCache/.test(c) &&
    /static let shared = RichTextCache\(\)/.test(c) &&
    /RichTextCache\.shared\.blocks\(for: text\)/.test(c) &&
    /RichTextCache\.shared\.attributed\(for:/.test(c),
  // 视图里没有旧的 @State 缓存
  noStaleCache: (c) => !/@State private var cache(Key|Blocks|Text)/.test(richTextBody(c)),
  // 有容量上限
  bounded: (c) => /private static let capacity = \d+/.test(c) && /evict\(\)/.test(c),
  // 切块是外部可达纯函数
  splitPublic: (c) =>
    /static func splitBlocks\(_ text: String\)/.test(c) && !/private static func splitBlocks/.test(c),
  // 滚动位置不是 @State
  scrollRef: (c) =>
    /final class ScrollYRef/.test(c) &&
    /@State private var scrollYRef = ScrollYRef\(\)/.test(c) &&
    !/@State private var lastScrollY/.test(c),
  // 流式滚动前判底部（只在这一段里查）
  followGate: (c) => /guard followBottom else \{ return \}/.test(streamScrollBody(c)),
  // 流式滚动不开动画（只在这一段里查）
  noSpring: (c) => {
    const seg = streamScrollBody(c);
    return /proxy\.scrollTo\("bottom"/.test(seg) &&
           !/withAnimation/.test(seg.split("\n").slice(1, 6).join("\n"));
  },
};

const cases = [
  {
    name: "① 现状",
    chat: chat0,
    want: { processCache: true, noStaleCache: true, bounded: true, splitPublic: true,
            scrollRef: true, followGate: true, noSpring: true },
  },
  {
    name: "② 缓存搬回视图 @State（上一版的写法）",
    chat: chat0.replace("    private var blocks: [(table: Bool, body: String)] {\n        RichTextCache.shared.blocks(for: text)\n    }",
      "    @State private var cacheBlocks: [(table: Bool, body: String)] = []\n    private var blocks: [(table: Bool, body: String)] {\n        cacheBlocks\n    }"),
    want: { noStaleCache: false },
  },
  {
    name: "③ 删掉容量上限与淘汰",
    chat: chat0.replace("private static let capacity = 160", "private static let capacityLimit = 160")
                   .replace("evict()\n", ""),
    want: { bounded: false },
  },
  {
    name: "④ splitBlocks 改回 private",
    chat: chat0.replace("    static func splitBlocks(_ text: String)", "    private static func splitBlocks(_ text: String)"),
    want: { splitPublic: false },
  },
  {
    name: "⑤ 滚动位置改回 @State（每帧写）",
    chat: chat0.replace("@State private var scrollYRef = ScrollYRef()", "@State private var lastScrollY: CGFloat = 0"),
    want: { scrollRef: false },
  },
  {
    name: "⑥ 流式滚动去掉「还在底部」判据",
    // **必须连上下文一起替换。** `guard followBottom else { return }` 在
    // `items.count` 那处也有一句，裸 `replace` 只打第一个 —— 被测那处原样没动，
    // 断言照旧绿。这一轮反向验证第一次就是栽在这儿（上一轮的 breakArgs 同款）
    chat: chat0.replace(
      '判据用滚动位置：离底部超过一屏就不跟（`followBottom`）\n                guard followBottom else { return }',
      "判据用滚动位置：离底部超过一屏就不跟（`followBottom`）"),
    want: { followGate: false },
  },
  {
    name: "⑦ 流式滚动包一层弹簧动画",
    chat: chat0.replace(
      'guard followBottom else { return }\n                proxy.scrollTo("bottom", anchor: .bottom)\n            }\n            // 键盘一起来就得贴回底部',
      'guard followBottom else { return }\n                withAnimation(Motion.spring(response: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }\n            }\n            // 键盘一起来就得贴回底部'),
    want: { noSpring: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {};
  for (const k of Object.keys(rules)) got[k] = rules[k](c.chat);
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

// **替换真的生效了吗。** 这一关上一轮救过我两次
const sanity = [
  ["② 的替换真的改了", cases[1].chat !== chat0],
  ["③ 的替换真的改了", cases[2].chat !== chat0],
  ["④ 的替换真的改了", cases[3].chat !== chat0],
  ["⑤ 的替换真的改了", cases[4].chat !== chat0],
  ["⑥ 的替换真的改了", cases[5].chat !== chat0],
  ["⑦ 的替换真的改了", cases[6].chat !== chat0],
];
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 这些断言不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：七条性能断言会真的红");
