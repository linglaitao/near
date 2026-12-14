// 反向验证：`新加的类里那些静态成员调用都真有定义` 这条有没有牙齿。
//
// 今晚一口气加了六个单例类（NearTokenUsageReader / NearBalanceReader /
// NearPluginList / NearBrowser / NearICTRLPairing / NearVision），
// 几十处跨文件调用 `NearXxx.shared.yyy` / `NearXxx.zzz`。
// 本地没有 swiftc，写错一个成员名就是又一趟二十分钟。
//
// `swift-undef.mjs` 只查 `Palette` / `Metrics` / `Icon` 三个命名空间 ——
// 理由是「泛化到所有类型误报太多」（成员可能在 extension 或协议里）。
// 但**这几个新类没有 extension**，可以精确查。
//
// 这条专门查它们：被调用的静态成员必须在那个类里真有定义。

import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const DIR = "ios/Near";
const files = readdirSync(DIR).filter((f) => f.endsWith(".swift"));

/** 这几个新类：没有 extension、没有协议实现，静态成员可以精确查 */
const WATCHED = [
  "NearTokenUsageReader",
  "NearBalanceReader",
  "NearPluginList",
  "NearBrowser",
  "NearICTRLPairing",
  "NearVision",
  "NearTokenUsage",
  "NearPlugin",
  "NearWallet",
  "NearBalance",
];

const src = Object.fromEntries(files.map((f) => [f, readFileSync(join(DIR, f), "utf8")]));
const all = Object.values(src).join("\n");

/** 从某个类型的块里收静态成员（含 `static let/var/func`，也收实例成员作为属性） */
function membersOf(name) {
  const out = new Set();
  for (const text of Object.values(src)) {
    const lines = text.split("\n");
    for (let i = 0; i < lines.length; i++) {
      const t = lines[i].trim();
      if (!new RegExp("^(?:public |internal |private |fileprivate )?(?:final )?(?:enum|struct|class)\\s+" + name + "\\b").test(t)) continue;
      // 从这个类型声明往后扫到顶格 }
      for (let k = i + 1; k < lines.length; k++) {
        if (/^\}/.test(lines[k])) break;
        // 静态和实例都收（`shared.xxx` 查的是实例成员）
        for (const m of lines[k].matchAll(/(?:static\s+)?(?:let|var|func)\s+([A-Za-z_][A-Za-z0-9_]*)/g)) out.add(m[1]);
        for (const m of lines[k].matchAll(/^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)/g)) out.add(m[1]);
      }
      break;      // 一个文件里同名类型只算一次（这几个类都不重名）
    }
  }
  return out;
}

const memberMap = new Map();
for (const w of WATCHED) memberMap.set(w, membersOf(w));

/** 扫所有调用点 */
function scan(textMap) {
  const hits = [];
  for (const [f, text] of Object.entries(textMap)) {
    text.split("\n").forEach((line, i) => {
      if (/^\s*(\/\/|\/\*|\*)/.test(line)) return;
      const code = line.replace(/\/\/.*$/, "");
      for (const w of WATCHED) {
        // `NearX.shared.member` 或 `NearX.member`
        const re = new RegExp("\\b" + w + "(?:\\.shared)?\\.([A-Za-z_][A-Za-z0-9_]*)", "g");
        let m;
        while ((m = re.exec(code))) {
          const mem = m[1];
          // `init` / `self` 这种不算成员
          if (["init", "self", "Type"].includes(mem)) continue;
          const have = memberMap.get(w);
          if (!have || have.size === 0) continue;   // 这个类不在这批文件里
          if (have.has(mem)) continue;
          hits.push(`${f}:${i + 1}  ${w}.${mem}`);
        }
      }
    });
  }
  return hits;
}

let bad = 0;

// ① 现状
const now = scan(src);
if (now.length) {
  bad++;
  console.log("FAIL  ① 现状就有找不到的成员：" + now.slice(0, 5).join(" | "));
} else {
  console.log("PASS  ① 现状没命中（" + WATCHED.length + " 个类）");
}

// ② 注入一个不存在的成员，必须抓到
const injected = { ...src };
injected["NearBrowser.swift"] = src["NearBrowser.swift"] +
  "\n// probe\nlet _probe = NearBrowser.shared.noSuchMemberEver\n";
const got2 = scan(injected);
if (got2.length === 1 && got2[0].includes("noSuchMemberEver")) {
  console.log("PASS  ② 注入不存在的成员被抓到");
} else {
  bad++;
  console.log("FAIL  ② 注入没抓到（实得 " + got2.length + " 条）");
}

// ③ 真存在的成员不该误报
const injected3 = { ...src };
injected3["NearBrowser.swift"] = src["NearBrowser.swift"] +
  "\n// probe\nlet _probe = NearBrowser.shared.clearData\n";
const got3 = scan(injected3);
if (got3.length === 0) {
  console.log("PASS  ③ 真存在的成员不误报");
} else {
  bad++;
  console.log("FAIL  ③ 真成员被误报：" + got3.join(" | "));
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：新类里写错成员名会被抓到");
