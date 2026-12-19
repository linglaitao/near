// 反向验证：`每个 sub(go:) 都指向真实存在的页面` 这条有没有牙齿。
//
// 今晚加了四个自绘页面（PluginPage / PhoneControlPage / BrowserPage / VoicePage），
// 每个都在 `SettingsData` 里留了一个 `static let xxxPage` 兜底常量 +
// 一个 `pages` 字典键 + `SettingsView.content` 里一个 `current == "xxx"` 分支。
// **三处必须一致** —— 漏一处就是「点进去显示的还是首页」，而且不报错。
//
// 这次真踩过：`themePage` 的「音色」那行写 `go: "voice"`，而
// `SettingsView` 里一开始没有 `current == "voice"` 分支，点进去是空的。

import { readFileSync } from "node:fs";

const data = readFileSync("ios/Near/SettingsData.swift", "utf8");
const view = readFileSync("ios/Near/SettingsView.swift", "utf8");

/** `SettingsData` 里所有 `sub(go: "x")` 指到的 key */
function subKeys(text) {
  const out = new Set();
  for (const m of text.matchAll(/\.sub\(go:\s*"([a-z0-9_]+)"/g)) out.add(m[1]);
  return out;
}

/** `pages` 字典里的键 */
function pageKeys(text) {
  const seg = text.match(/static let pages:\s*\[String:\s*SettingPage\]\s*=\s*\[([\s\S]*?)\n    \]/);
  if (!seg) return new Set();
  const out = new Set();
  for (const m of seg[1].matchAll(/"([a-z0-9_]+)"\s*:/g)) out.add(m[1]);
  return out;
}

/** `SettingsView.content` 里 `current == "x"` 的分支 */
function branchKeys(text) {
  const out = new Set();
  for (const m of text.matchAll(/current == "([a-z0-9_]+)"/g)) out.add(m[1]);
  // `home` 走 else 分支，不用写
  out.add("home");
  return out;
}

/** 自绘页面文件（这几个不走静态行） */
const SELF_DRAWN = new Set(["character", "engine", "model", "engineconfig", "system",
                            "tools", "plugins", "phone", "browser", "voice", "sandbox", "schedule"]);

let bad = 0;

const subs = subKeys(data);
const pages = pageKeys(data);
const branches = branchKeys(view);

// ① 每个 sub 目标都得在 pages 里（或者是有分支的自绘页）
const missingPage = [...subs].filter((k) => !pages.has(k) && !branches.has(k));
if (missingPage.length) {
  bad++;
  console.log("FAIL  ① sub 指向的 key 不在 pages 也不在分支里：" + missingPage.join(", "));
} else {
  console.log("PASS  ① 每个 sub 目标都有落点（" + subs.size + " 个）");
}

// ② 每个 pages 键都得有分支或走静态渲染 —— 静态渲染的（不是自绘页）不需要分支，
//    但自绘页必须有。判据：`SelfDrawn` 那些必须有分支
const selfDrawnMissing = [...SELF_DRAWN].filter((k) => pages.has(k) && !branches.has(k));
if (selfDrawnMissing.length) {
  bad++;
  console.log("FAIL  ② 自绘页没有 SettingsView 分支：" + selfDrawnMissing.join(", "));
} else {
  console.log("PASS  ② 自绘页都有分支（" + SELF_DRAWN.size + " 个）");
}

// ③ 每个分支都得在 pages 里有对应键（否则那页的 title 拿不到）
const branchNoPage = [...branches].filter((k) => k !== "home" && !pages.has(k));
if (branchNoPage.length) {
  bad++;
  console.log("FAIL  ③ 有分支但 pages 里没这个键（标题拿不到）：" + branchNoPage.join(", "));
} else {
  console.log("PASS  ③ 每个分支都有 pages 键");
}

// ④ 反向：注入一个指向不存在 key 的 sub，必须被抓
const fake = data.replace('go: "voice"', 'go: "no_such_page"');
const fakeSubs = subKeys(fake);
const fakeMissing = [...fakeSubs].filter((k) => !pages.has(k) && !branches.has(k));
if (fakeMissing.length === 1 && fakeMissing[0] === "no_such_page") {
  console.log("PASS  ④ 注入不存在的 sub 目标被抓到");
} else {
  bad++;
  console.log("FAIL  ④ 注入没抓到（实得 " + fakeMissing.length + " 条）");
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：sub / pages / 分支三处对不齐都会红");
