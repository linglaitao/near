// 反向验证：`model-catalog-rules.mjs` 那五条判据有没有牙齿。
//
// **它跟 ui-check.mjs 取的是同一份判据**（同一份 import），
// 所以这里红了就是 ui-check 里那几条真的在查东西；
// 两边各抄一份正则的话，反向验证只是在验它自己的影子。
//
// 这一组对应主人报的：「在前端换不了模型」「前端显示模型 引擎没报」。
// 上一版这几处全是「看着能选、选了没用」，而自检那时候根本没查它们。

import { readFileSync } from "node:fs";
import * as rules from "./model-catalog-rules.mjs";

const settings = readFileSync("ios/Near/EngineSettings.swift", "utf8");
const view = readFileSync("ios/Near/EngineSettingsView.swift", "utf8");
const store = readFileSync("ios/Near/AppStore.swift", "utf8");
const chat = readFileSync("ios/Near/ChatView.swift", "utf8");

// 把**那一个** modelCatalog 调用的 `args: [:]` 换成带 `_request` 的写法。
//
// **不许用全局 `replace(/args: \[:\]/, ...)`** —— 这个文件里不止一处
// `args: [:]`（别的接口也是空对象），第一个不在 modelCatalog 上。
// 我第一次就是这么写的：替换打在别人身上，被测那一处原样没动，
// 断言照旧绿 —— 又是一次「假反向验证」
function breakArgs(src) {
  const i = src.indexOf('endpoint: "session/modelCatalog"');
  if (i < 0) return src;
  const j = src.indexOf("args: [:]", i);
  if (j < 0) return src;
  return src.slice(0, j) + 'args: ["_request": [String: Any]()]' + src.slice(j + "args: [:]".length);
}

const cases = [
  {
    name: "① 现状（五条全绿）",
    settings, view, store, chat,
    want: { args: true, writes: true, reads: true, identity: true, reload: true },
  },
  {
    name: "② 把抄错的 _request 加回去（上一版的写法）",
    settings: breakArgs(settings), view, store, chat,
    want: { args: false },
  },
  {
    name: "③ 失败改回静默 return（不写 modelCatalogError）",
    settings: settings.replace(/^\s*modelCatalogError = .*$/gm, "                // 不写了"),
    view, store, chat,
    // **只该影响 `writes`。** 界面那边 `store.modelCatalogError` 的读还在 ——
    // 我第一次把 `reads: false` 也写进期望，那是测试设计错了：
    // 删掉赋值不该顺手把读取也当成没了（那两件事是分开的，各有各的断言）
    want: { writes: false },
  },
  {
    name: "③b 界面也不再读 modelCatalogError",
    settings, store,
    // **读点在 ChatView，不在 EngineSettingsView** —— 判据是「任一界面读」，
    // 所以要破的那一处得是真正有读的那份文件
    view,
    chat: chat.replace(/store\.modelCatalogError/g, "store.unusedX"),
    want: { reads: false },
  },
  {
    name: "④ 设置页改回复合 id 比裸 id",
    settings, store, chat,
    view: view.replace(
      /model\.modelId == settings\.currentModelId[\s\S]{0,160}?model\.provider == \(settings\.currentProvider \?\? ""\)/,
      "model.id == settings.currentModelId"
    ),
    want: { identity: false },
  },
  {
    name: "⑤ 删掉 reloadModelCatalog（只留 refreshModelCatalog）",
    settings, view,
    store: store.replace(/func reloadModelCatalog/, "func refreshModelCatalogX"),
    chat: chat.replace(/store\.reloadModelCatalog\(\)/g, "store.reloadModelCatalogX()"),
    want: { reload: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {
    args: rules.modelCatalogArgsOk(c.settings),
    writes: rules.writesCatalogError(c.settings),
    reads: rules.readsCatalogError(c.view, c.chat),
    identity: rules.identityOk(c.view),
    reload: rules.hasReload(c.store, c.chat),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

// **额外一道：替换真的生效了吗。**
// 反向上最常见的假绿是「替换没命中、源码原样、断言还绿着」——
// 我第一次写 case ④ 就是这个：`\s*\n\s*` 要求两个换行，替换根本没发生
// **额外一道：替换真的生效了吗。**
// 反向上最常见的假绿是「替换没命中、源码原样、断言还绿着」——
// 我第一次写 case ④ 是 `\s*\n\s*` 要求两个换行；写 breakArgs 是替换打在了别人身上。
// 两条都出过，所以这一步不是可选。
//
// **按名字取 case，不按数组下标。** 上面加一条 case 就会把后面的下标全挪位，
// 而 `cases[3].view !== view` 这种断言还是绿的（它拿错了对象去比）——
// 反向验证里用下标，等于让验证自己静默错位
const byName = (n) => cases.find((c) => c.name.startsWith(n));
const sanity = [
  ["breakArgs 真的改了", breakArgs(settings) !== settings],
  ["case③ 的替换真的改了", byName("③").settings !== settings],
  ["case③b 的替换真的改了", byName("③b").chat !== chat],
  ["case④ 的替换真的改了", byName("④").view !== view],
  ["case⑤ 的替换真的改了", byName("⑤").store !== store],
];
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：五条判据会真的红，且替换确实生效");
