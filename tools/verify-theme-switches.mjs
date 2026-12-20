// 反向验证：`主题两个开关真生效` 这条有没有牙齿。
//
// 路线图第⑤段「外观 · 主题」原来只有明暗有、主色/玻璃/动效是空的。
// 这次接了两个能真生效的：
//   · `glassOn` → `GlassSurface.glassEnabled`：关了就不做模糊采样，
//     平涂一块卡片底。一屏四五块玻璃每块都在采样，弱机型上是真开销
//   · `animOn`  → `Motion.animEnabled`：关了所有动画走「直接到位」
//
// 三件事要证：
//   ① 两个开关都接到「唯一入口」上（`GlassSurface.body` / `Motion.spring`）
//   ② 开关从 `AppStore.binding(toggle:)` 同步进 UserDefaults（否则非隔离代码读不到）
//   ③ 明暗那行不撒谎 —— 代码里是 `.light` 写死，页面就标「只有浅色」

import { readFileSync } from "node:fs";

const theme = readFileSync("ios/Near/Theme.swift", "utf8");
const store = readFileSync("ios/Near/AppStore.swift", "utf8");
const data = readFileSync("ios/Near/SettingsData.swift", "utf8");
const root = readFileSync("ios/Near/RootView.swift", "utf8");

const rules = {
  glassGate: (s) => s.includes("static var glassEnabled: Bool"),
  glassInBody: (s) => s.includes("if !Self.glassEnabled {"),
  flatVariant: (s) => s.includes("private var cardFlat: some View"),
  animGate: (s) => s.includes("static var animEnabled: Bool"),
  animInSpring: (s) => /if reduceMotion \|\| !animEnabled/.test(s),
  // AppStore 那边要把这两个 key 也写进 UserDefaults。
  //
  // **两个条件都要**：判断里得含这两个 key（决定走哪条写盘路），
  // 而且得真有 `UserDefaults.standard.set(..., forKey: "near." + key)`。
  // 只看其中一条的话，删掉一条另一条还立着，就永远绿
  storeSyncs: (s) => s.includes('key == "animOn" || key == "glassOn"')
    && s.includes('UserDefaults.standard.set(v, forKey: "near." + key)'),
  // 明暗不撒谎：得说清「只有浅色」
  darkHonest: (s) => s.includes("现在只有浅色"),
  // 而且它**不许是可选的控件**（segment/radio/toggle 都会让人以为点了有用）
  darkReadonly: (s) => {
    const i = s.indexOf('SettingRow(label: "明暗"');
    if (i < 0) return false;
    const seg = s.slice(i, i + 400);
    return seg.includes(".readonly(") && !seg.includes(".segment(");
  },
  // 明暗确实还是写死浅色（这是「不撒谎」的事实依据，不能反过来悄悄改了）
  themeScheme: (s) => s.includes(".preferredColorScheme(visualTheme == VisualTheme.studio.rawValue ? .dark : .light)"),
};

const cases = [
  { name: "① 现状", theme, store, data, root, want: {
      glassGate: true, glassInBody: true, flatVariant: true,
      animGate: true, animInSpring: true, storeSyncs: true,
      darkHonest: true, darkReadonly: true, themeScheme: true } },
  { name: "② 玻璃开关没接（关了照样采样）",
    theme: theme.replace("if !Self.glassEnabled {", "if false {"),
    store, data, root, want: { glassInBody: false } },
  { name: "③ 玻璃开关没接到 UserDefaults（非隔离代码读不到）",
    theme,
    // 删掉**所有** `near.<key>` 的直写（不靠精确字符串 ——
    // 加了 tts 之后那一段的形状变了，写死的匹配会悄悄失效然后永远绿）
    store: store.split("\n").filter((l) =>
      !l.includes('UserDefaults.standard.set(v, forKey: "near." + key)')).join("\n"),
    data, root, want: { storeSyncs: false } },
  { name: "④ 动效开关没接进 Motion.spring",
    theme: theme.replace("if reduceMotion || !animEnabled {", "if reduceMotion {"),
    store, data, root, want: { animInSpring: false } },
  { name: "⑤ 明暗那行撒谎（说只有浅色，其实能选）",
    theme, store,
    // 把 readonly 那个声明换回 segment（就是「给了个选了不会变的控件」）
    data: data.replace('SettingRow(label: "明暗", kind: .readonly(value: "浅色"),',
                       'SettingRow(label: "明暗", kind: .segment(key: "themeMode", options: ["浅色"], pick: 0),'),
    root, want: { darkReadonly: false } },
  { name: "⑥ 明暗那行不说了（偷偷删掉说明）",
    theme, store,
    data: data.replace("现在只有浅色", "浅色"),
    root, want: { darkHonest: false } },
];

let bad = 0;
for (const c of cases) {
  const got = {
    glassGate: rules.glassGate(c.theme),
    glassInBody: rules.glassInBody(c.theme),
    flatVariant: rules.flatVariant(c.theme),
    animGate: rules.animGate(c.theme),
    animInSpring: rules.animInSpring(c.theme),
    storeSyncs: rules.storeSyncs(c.store),
    darkHonest: rules.darkHonest(c.data),
    darkReadonly: rules.darkReadonly(c.data),
    themeScheme: rules.themeScheme(c.root),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.theme !== theme || c.store !== store || c.data !== data || c.root !== root,
]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：不接入口/不同步 UserDefaults/撒谎都会红");
