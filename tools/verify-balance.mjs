// 反向验证：`余额` 这几条有没有牙齿。
//
// 以前概览卡上写死「本机引擎 · 不记账」—— 半对：
// token 是引擎报的，但**钱在账户平台那边有真账**（`account/getBalance`）。
//
// 这一层最容易踩的坑，引擎自己的注释原话就写了：
//   「failure never becomes a zero balance」
// 读失败摆一个「¥0.00」，主人会以为钱没了 —— 比不显示危险得多。
//
// 另外 `balance` 在平台 schema 里是**字符串**（`z.string()`，还带数字正则），
// 转成 Double 再格式化会把 0.1+0.2 那类误差带出来。

import { readFileSync } from "node:fs";

const src = readFileSync("ios/Near/NearBalance.swift", "utf8");
const view = readFileSync("ios/Near/SettingsView.swift", "utf8");

const rules = {
  // 真打这个接口
  callsBalance: (s) => /endpoint: "account\/getBalance"/.test(s),
  // **client 三个字段都得给**（引擎 schema 里是 required）
  clientComplete: (s) =>
    /"version":/.test(s) && /"locale":/.test(s) && /"timezoneOffsetSeconds":/.test(s),
  // balance 保持字符串
  keepString: (s) => /if let s = row\["balance"\] as\? String \{ bal = s \}/.test(s),
  // **读失败不许变成零余额**
  noZeroOnFail: (s) => !/balance = NearBalance\(\)/.test(s),
  // 失败要把原因说出来
  errorSurfaced: (s) => /lastError = Self\.describe\(error\)/.test(s),
  // 没读到时兜底那句，不摆数字
  fallbackNotZero: (v) =>
    /if let err = r\.lastError \{ return "余额读不到 · " \+ err \}/.test(v),
  // 赠送钱要单独标出来（它不是你的钱）
  bonusSeparate: (s) => /另有赠送/.test(s),
  // 两种币种都要带符号。**光有 `case "USD"` 不算** —— 返回值写成裸数字
  // 一样是错（美元账户显示成「12.34」，分不清是哪种钱）
  currencySwitch: (s) => /case "CNY": return "¥" \+ balance/.test(s)
    && /case "USD": return "\$" \+ balance/.test(s),
};

const cases = [
  { name: "① 现状", text: src, view, want: {
      callsBalance: true, clientComplete: true, keepString: true,
      noZeroOnFail: true, errorSurfaced: true, fallbackNotZero: true,
      bonusSeparate: true, currencySwitch: true } },
  { name: "② 不打这个接口（回到「不记账」）",
    text: src.replace('endpoint: "account/getBalance"', 'endpoint: "x"'), view,
    want: { callsBalance: false } },
  { name: "③ client 少给 timezoneOffsetSeconds（gateway 直接拒）",
    text: src.replace('"timezoneOffsetSeconds": offset', '"tz": offset'), view,
    want: { clientComplete: false } },
  { name: "④ 把 balance 转成 Double 再格式化（掉精度）",
    text: src.replace('if let s = row["balance"] as? String { bal = s }',
                      'if let d = row["balance"] as? Double { bal = String(d) }'),
    view,
    want: { keepString: false } },
  { name: "⑤ 读失败就置零（主人以为钱没了）",
    text: src.replace('lastError = Self.describe(error)',
                      'balance = NearBalance()\n            lastError = Self.describe(error)'),
    view,
    want: { noZeroOnFail: false } },
  { name: "⑥ 失败不说原因（界面只能显示读不到）",
    text: src.replace('lastError = Self.describe(error)', '// 吞掉'), view,
    want: { errorSurfaced: false } },
  { name: "⑦ 读不到也摆数字",
    text: src,
    view: view.replace(/if let err = r\.lastError \{ return "余额读不到 · " \+ err \}/,
                       'if r.lastError != nil { return "¥0.00" }'),
    want: { fallbackNotZero: false } },
  { name: "⑧ 赠送钱包混进充值里（看着比实际多）",
    text: src.replace('parts.append("（另有赠送 \\(b)）")', 'parts.append(b)'), view,
    want: { bonusSeparate: false } },
  { name: "⑨ 只认 CNY（USD 账户显示成裸数字）",
    text: src.replace('case "USD": return "$" + balance', 'case "USD": return balance'), view,
    want: { currencySwitch: false } },
];

let bad = 0;
for (const c of cases) {
  const got = {
    callsBalance: rules.callsBalance(c.text),
    clientComplete: rules.clientComplete(c.text),
    keepString: rules.keepString(c.text),
    noZeroOnFail: rules.noZeroOnFail(c.text),
    errorSurfaced: rules.errorSurfaced(c.text),
    fallbackNotZero: rules.fallbackNotZero(c.view),
    bonusSeparate: rules.bonusSeparate(c.text),
    currencySwitch: rules.currencySwitch(c.text),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.text !== src || c.view !== view,
]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：失败置零/掉精度/少字段/只认一种币都会红");
