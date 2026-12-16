// 反向验证：MCP 登记真的走 profile patch，不再问死活不存在的
// `mcp-manager` settings 域。
//
// 背景（已知问题 F5）：0.2.2-rc.1 的引擎包里搜 `mcp-manager` 0 命中，
// `dsh-mcp-client` 的 README 写明每个 server 一个插件实例、写在 profile
// patch 里。原来 `NearMCPRegister.sync` 里 `settings.namespace("mcp-manager")`
// 永远 nil → 登记静默失败 → 模型手上一条工具都没有。

import { readFileSync } from "node:fs";

const reg = readFileSync("ios/Near/NearMCPRegister.swift", "utf8");
const patch = readFileSync("ios/Near/NearMCPPatch.swift", "utf8");
const app = readFileSync("ios/Near/NearApp.swift", "utf8");
const engine = readFileSync("ios/Near/NearEngine.swift", "utf8");

/** 剥掉 `//` 行注释里那些"解释文字" —— 注释里提到 mcp-manager / dsh-mcp-client
 *  不代表实现里在用。不剥的话把代码删掉这条还绿（这项目栽过好几次） */
function stripComments(s) {
  return s.split("\n")
    .filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l))
    .join("\n");
}

const rules = {
  // 登记不再走那个不存在的 settings 域
  noSettingsDomain: (s) => !/update\(ns: "mcp-manager"/.test(stripComments(s)),
  // 改成调 NearMCPPatch
  usesPatch: (s) => /NearMCPPatch\.ensure\(port:/.test(stripComments(s)),
  // patch 文件是 home 级（profile 级会被 --from-default-profile 重建掉）
  homeLevel: (p) =>
    /DSH_HOME\/cordis\.patch\.yml/.test(p) &&
    /appendingPathComponent\("cordis\.patch\.yml"\)/.test(stripComments(p)) &&
    /dshHomePath/.test(stripComments(p)),
  // 写的插件必须是 0.2.2-rc.1 里真实存在的那个包名
  pluginName: (p) => /dsh-mcp-client/.test(stripComments(p)) && /streamable-http/.test(stripComments(p)),
  // 合并而不是覆盖：有 begin/end 标记、按标记块替换（不是整份覆盖）、有备份。
  // **判据只认 ensure 里那个 `if let a = ...`** —— remove() 里也有一行
  // `let a = old.range(of: beginMark)`，不限定会把"删掉合并逻辑"的替换漏掉
  mergeSafe: (p) => {
    const t = stripComments(p);
    const i = t.indexOf("static func ensure(");
    const j = t.indexOf("static func remove(");
    const seg = (i >= 0 && j > i) ? t.slice(i, j) : t;
    return /if let a = old\.range\(of: beginMark\)/.test(seg) &&
      /old\.range\(of: endMark, range:/.test(seg) &&
      /replacingCharacters\(in:/.test(seg) &&
      /cordis\.patch\.yml\.near-/.test(seg);
  },
  // 引擎 prepareDirs 里、native.begin 之前要落一次（boot 只读一次）
  beforeBoot: (e) => /NearMCPPatch\.ensure\(port:/.test(stripComments(e)),
  // reannounceTools 不再假装「推动引擎重拉」：日志必须说重启引擎后才生效，
  // 且不再靠清 registeredPortKey 做假短路（WorkBuddy 审查 ②：
  // 以前 removeObject + ensureRegistered 是空动作，日志却写「已推动引擎重拉」）
  reannounceHonest: (s) => {
    const t = stripComments(s);
    const i = t.indexOf("static func reannounceTools(");
    if (i < 0) return false;
    const seg = t.slice(i);
    return /重启引擎后/.test(seg) &&
      !/推动引擎重拉/.test(seg) &&
      !/removeObject\(forKey: registeredPortKey\)/.test(seg) &&
      /NearMCPPatch\.ensure\(port: port\)/.test(seg);
  },
};

const cases = [
  {
    name: "① 现状",
    reg, patch, app, engine,
    want: {
      noSettingsDomain: true, usesPatch: true, homeLevel: true,
      pluginName: true, mergeSafe: true, beforeBoot: true,
      reannounceHonest: true,
    },
  },
  {
    name: "② 退回 settings.update(ns: \"mcp-manager\")（那个域不存在）",
    reg: reg.replace(
      "let changed = NearMCPPatch.ensure(port: port)",
      'let changed = false; _ = await EngineSettings.shared.update(ns: "mcp-manager", patch: [:])'
    ),
    patch, app, engine,
    want: { noSettingsDomain: false },
  },
  {
    name: "③ 改成写 profile 级（会被 --from-default-profile 重建掉）",
    patch: patch.replace('appendingPathComponent("cordis.patch.yml")',
                         'appendingPathComponent("profiles/web/cordis.patch.yml")'),
    reg, app, engine,
    want: { homeLevel: false },
  },
  {
    name: "④ 插件包名写错（引擎里没有这个包）",
    patch: patch.replace('"@deepseek-ai/dsh-mcp-client"', '"@deepseek-ai/dsh-mcp-manager"'),
    reg, app, engine,
    want: { pluginName: false },
  },
  {
    name: "⑤ 覆盖用户原有 patch（不再按标记块合并）",
    patch: patch.replace(
      /if let a = old\.range\(of: beginMark\),[\s\S]*?\n        \} else \{/,
      "if false {"
    ),
    reg, app, engine,
    want: { mergeSafe: false },
  },
  {
    name: "⑥ 引擎启动前不落盘（boot 时读不到这条）",
    engine: engine.replace(/NearMCPPatch\.ensure\(port: port\)/, "// 删掉了"),
    reg, patch, app,
    want: { beforeBoot: false },
  },
  {
    name: "⑦ reannounceTools 退回假做法（清标记 + 日志说推动引擎重拉）",
    reg: reg.replace("static func reannounceTools() async -> Bool {",
        "static func reannounceTools() async -> Bool {\n        UserDefaults.standard.removeObject(forKey: registeredPortKey)\n        await ensureRegistered()\n        NSLog(\"已重写登记推动引擎重拉\")")
      .replace(/重启引擎后/g, "立即"),
    patch, app, engine,
    want: { reannounceHonest: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {
    noSettingsDomain: rules.noSettingsDomain(c.reg),
    usesPatch: rules.usesPatch(c.reg),
    homeLevel: rules.homeLevel(c.patch),
    pluginName: rules.pluginName(c.patch),
    mergeSafe: rules.mergeSafe(c.patch),
    beforeBoot: rules.beforeBoot(c.engine),
    reannounceHonest: rules.reannounceHonest(c.reg),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = [
  ["② 的替换真的改了", cases[1].reg !== reg],
  ["③ 的替换真的改了", cases[2].patch !== patch],
  ["④ 的替换真的改了", cases[3].patch !== patch],
  ["⑤ 的替换真的改了", cases[4].patch !== patch],
  ["⑥ 的替换真的改了", cases[5].engine !== engine],
  ["⑦ 的替换真的改了", cases[6].reg !== reg],
];
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：退回 mcp-manager / 写错位置 / 覆盖用户配置都会红");
