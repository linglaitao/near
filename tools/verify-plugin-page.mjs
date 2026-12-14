// 反向验证：`插件清单页` 这几条有没有牙齿。
//
// 这页以前写「引擎不支持」—— 半对：
//   · 装 / 卸在 iOS 上真不行（引擎原话 ERR_OHOS_PLUGIN_INSTALL_UNAVAILABLE，
//     要 fork pnpm）
//   · 列清单能行（pluginManager/listPlugins），启停也能行
//
// 最容易踩的两个坑：
//   ① `listPlugins` 的 descriptor 是 `parameters: []` —— 严格字段匹配，
//      多塞一个 `_request` 会被 gateway/arguments-invalid 挡掉
//      （`session/modelCatalog` 上栽过一模一样的，结果清单永远是空）
//   ② `setPluginEnabled` 的参数名是 `id` 不是 `entryId`，而且**扁平**传，
//      不包 `request` —— 跟 `session/projections` 那种不一样

import { readFileSync } from "node:fs";

const list = readFileSync("ios/Near/NearPluginList.swift", "utf8");
const page = readFileSync("ios/Near/PluginPage.swift", "utf8");
const view = readFileSync("ios/Near/SettingsView.swift", "utf8");

const rules = {
  // 真打了这个接口
  callsList: (s) => /endpoint: "pluginManager\/listPlugins"/.test(s),
  // **args 必须是空对象**（不许照 session/list 抄 _request）
  emptyArgs: (s) => {
    const m = s.match(/endpoint: "pluginManager\/listPlugins",\s*\n\s*args: ([^\n]+)/);
    return !!m && /^\[:\s*\]$|^\[\]$/.test(m[1].trim().replace(/,$/, ""));
  },
  // 启停的参数名是 id，扁平传
  toggleShape: (p) =>
    /endpoint: "pluginManager\/setPluginEnabled"/.test(p) &&
    /args: \["id": .*"enabled":/.test(p),
  // **不许包一层 request**
  notWrapped: (p) => !/args: \["request": \["entryId":/.test(p),
  // enabled 缺省当 false（显示成已启用比显示成停用更危险）
  enabledDefaultFalse: (s) => /enabled: \(row\["enabled"\] as\? Bool\) \?\? false/.test(s),
  // 状态照 fiberPhase 翻，失败要带引擎原话
  stateFromPhase: (s) => /fiberPhase == "failed"/.test(s) && /diagnostic\?\./.test(s),
  // 写的是 patch，要提醒重启后生效
  rebootHint: (p) => /重启引擎后生效/.test(p),
  // 页面真的接进路由
  routed: (v) => /current == "plugins"[\s\S]{0,300}?PluginPage\(/.test(v),
  // 静态页那几句假话删干净
  noFakeUnsupported: (s) => !/从文件安装[^]{0,80}引擎不支持/.test(s),
};

const cases = [
  {
    name: "① 现状",
    list, page, view,
    want: { callsList: true, emptyArgs: true, toggleShape: true, notWrapped: true,
            enabledDefaultFalse: true, stateFromPhase: true, rebootHint: true,
            routed: true, noFakeUnsupported: true },
  },
  {
    name: "② 没打这个接口（回到「引擎不支持」）",
    list: list.replace('endpoint: "pluginManager/listPlugins"', 'endpoint: "x/listPlugins"'),
    page, view,
    want: { callsList: false },
  },
  {
    name: "③ 照 session/list 抄了 _request（清单永远空）",
    list: list.replace(/endpoint: "pluginManager\/listPlugins",\s*\n(\s*)args: \[:\]/,
                       'endpoint: "pluginManager/listPlugins",\n$1args: ["_request": [String: Any]()]'),
    page, view,
    want: { emptyArgs: false },
  },
  {
    name: "④ 启停写成 entryId（引擎会拒）",
    list,
    page: page.replace('args: ["id": p.entryId, "enabled": on]',
                       'args: ["entryId": p.entryId, "enabled": on]'),
    view,
    want: { toggleShape: false },
  },
  {
    name: "⑤ 启停包了一层 request（跟 projections 混了）",
    list,
    page: page.replace('args: ["id": p.entryId, "enabled": on]',
                       'args: ["request": ["entryId": p.entryId, "enabled": on]]'),
    view,
    want: { notWrapped: false },
  },
  {
    name: "⑥ enabled 缺省当 true（把读不到的当已启用）",
    list: list.replace('enabled: (row["enabled"] as? Bool) ?? false',
                       'enabled: (row["enabled"] as? Bool) ?? true'),
    page, view,
    want: { enabledDefaultFalse: false },
  },
  {
    name: "⑦ 不看 fiberPhase（坏了的看不出坏）",
    list: list.replace(/fiberPhase == "failed"/g, "false"),
    page, view,
    want: { stateFromPhase: false },
  },
  {
    name: "⑧ 不提醒重启（点了没反应）",
    list, page: page.replace(/重启引擎后生效/g, "已生效"),
    view,
    want: { rebootHint: false },
  },
  {
    name: "⑨ 页面没接进路由（写了也看不到）",
    list, page,
    view: view.replace(/current == "plugins"[\s\S]{0,300}?PluginPage\(toast: showToast\)/, ""),
    want: { routed: false },
  },
  {
    name: "⑩ 静态页那几句假话还在",
    list, page,
    view: view + '\n// 从文件安装 引擎不支持\n',
    want: { noFakeUnsupported: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {
    callsList: rules.callsList(c.list),
    emptyArgs: rules.emptyArgs(c.list),
    toggleShape: rules.toggleShape(c.page),
    notWrapped: rules.notWrapped(c.page),
    enabledDefaultFalse: rules.enabledDefaultFalse(c.list),
    stateFromPhase: rules.stateFromPhase(c.list),
    rebootHint: rules.rebootHint(c.page),
    routed: rules.routed(c.view),
    noFakeUnsupported: rules.noFakeUnsupported(c.view),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.list !== list || c.page !== page || c.view !== view,
]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：_request 抄错/参数名错/包错层/看不出坏都会红");
