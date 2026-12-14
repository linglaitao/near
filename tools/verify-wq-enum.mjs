// 反向验证：wq-check 里新加的六条枚举口径断言有没有牙齿。
//
// 上一版是「自检全绿、装上 0 个容器」—— 因为这个文件里根本没有
// 「class 扫 1..14 / 三根 / norm」这三条断言。现在补了，就得证它们会红。

import { readFileSync } from "node:fs";

const src = readFileSync("ios/Near/NearWorseQuery.swift", "utf8");
const page = readFileSync("ios/Near/SandboxPage.swift", "utf8");

const rules = {
  classes: (t) => /for cls in UInt64\(1\)\.\.\.UInt64\(14\)/.test(t),
  roots: (t) =>
    /rootApplication\s*=/.test(t) && /rootPluginKit\s*=/.test(t) && /rootDaemon\s*=/.test(t) &&
    /roots\.contains\(parent\)/.test(t),
  norm: (t) => /p\.hasPrefix\("\/var\/"\) \{ p = "\/private" \+ p \}/.test(t),
  rootForm: (t) => /rootApplication = "\/private\/var/.test(t),
  gate: (t) => /mcmApps > 1/.test(t),
  trail: (t, p) => /listContainersReport/.test(t) && /trail\.append\(/.test(t) && /trail/.test(p),
};

const cases = [
  {
    name: "① 现状",
    text: src, page,
    want: { classes: true, roots: true, norm: true, rootForm: true, gate: true, trail: true },
  },
  {
    name: "② class 改回只扫 1、2（上一版的写法）",
    text: src.replace("for cls in UInt64(1)...UInt64(14)", "for cls in [UInt64(1), UInt64(2)]"),
    page, want: { classes: false },
  },
  {
    name: "③ 去掉 norm 的 /var → /private/var 分支",
    text: src.replace(/if p\.hasPrefix\("\/var\/"\) \{ p = "\/private" \+ p \}/, "// 去掉了"),
    page, want: { norm: false },
  },
  {
    name: "④ 根改回 /var（跟 norm 后的路径对不上）",
    text: src.replace(/"\/private\/var\/mobile\/Containers\/Data\/Application"/, "\"/var/mobile/Containers/Data/Application\""),
    page, want: { rootForm: false },
  },
  {
    name: "⑤ 判据改成 >= 1（只回自己那一个也当成功）",
    text: src.replace("mcmApps > 1", "mcmApps >= 1"),
    page, want: { gate: false },
  },
  {
    name: "⑥ 去掉三根过滤",
    // **必须换掉全部两处。** `String.replace` 只动第一处，
    // 而 `roots` 判据查的是「还有没有 `roots.contains(parent)`」——
    // 留一处就仍然 true，这条反向验证就永远红，看着像断言没牙齿。
    text: src.replace(/roots\.contains\(parent\)/g, "true"),
    page, want: { roots: false },
  },
  {
    name: "⑦ 只留一句「不生效」，不交过程记录",
    text: src.replace(/listContainersReport/g, "listContainers"),
    page: page.replace(/trail/g, "unusedVar"),
    want: { trail: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {
    classes: rules.classes(c.text),
    roots: rules.roots(c.text),
    norm: rules.norm(c.text),
    rootForm: rules.rootForm(c.text),
    gate: rules.gate(c.text),
    trail: rules.trail(c.text, c.page),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 这六条断言不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：六条枚举口径断言会真的红");
