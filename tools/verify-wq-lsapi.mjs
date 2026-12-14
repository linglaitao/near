// 反向验证：wq-check 里「MCM 空时降级 LaunchServices」那七条有没有牙齿。
//
// 主人 27.2.1 实测 `class none` —— MCM 一个都不回。这个降级路径是
// 这次唯一的实际出路，所以每条断言都得证它真的会红。

import { readFileSync } from "node:fs";

const src0 = readFileSync("ios/Near/NearWorseQuery.swift", "utf8");
const page0 = readFileSync("ios/Near/SandboxPage.swift", "utf8");

const rules = {
  hasLsapi: (s) => /private static func lsapiList\(\)/.test(s),
  selectors: (s) =>
    s.includes('NSSelectorFromString("allInstalledApplications")') &&
    s.includes('NSSelectorFromString("dataContainerURL")'),
  msgSend: (s) =>
    /dlsym\(h, "objc_msgSend"\)/.test(s) && /unsafeBitCast\(p, to: SendNoArg\.self\)/.test(s),
  responds: (s) =>
    /responds\(to: selApps\)/.test(s) &&
    /responds\(to: selURL\), o\.responds\(to: selBID\)/.test(s) &&
    /responds\(to: selPlugins\)/.test(s),
  wiredIn: (s) => /let m = mcmList\(\)[\s\S]{0,900}?let l = lsapiList\(\)/.test(s),
  refOnly: (s) => /systemAreasReachable[\s\S]{0,300}?只能当参考/.test(s),
  // **判到「真的画进 body」**，不是「文件里出现过这个名字」
  pageInBody: (p) => {
    const i = p.indexOf("var body: some View");
    if (i < 0) return false;
    return /\bprereqCard\b/.test(p.slice(i, i + 600));
  },
  // **判到 `measure()` 在 prereqCard 那一段里**，不是全文件任意位置
  prereqMeasures: (p) => {
    const i = p.indexOf("private var prereqCard");
    if (i < 0) return false;
    return /NearSandboxProbe\.measure\(\)/.test(p.slice(i, i + 400));
  },
};

const cases = [
  {
    name: "① 现状",
    src: src0, page: page0,
    want: { hasLsapi: true, selectors: true, msgSend: true, responds: true,
            wiredIn: true, refOnly: true, pageInBody: true, prereqMeasures: true },
  },
  {
    name: "② 删掉 lsapiList 整个函数",
    src: src0.replace("private static func lsapiList()", "private static func lsQuery()"),
    page: page0,
    want: { hasLsapi: false },
  },
  {
    name: "③ 把 dataContainerURL 换成不存在的方法名",
    src: src0.replace('NSSelectorFromString("dataContainerURL")', 'NSSelectorFromString("dataContainer")'),
    page: page0,
    want: { selectors: false },
  },
  {
    name: "④ objc_msgSend 改成直接调用（Swift 编不过的写法）",
    src: src0.replace(/dlsym\(h, "objc_msgSend"\)/, 'dlsym(h, "msgSend")'),
    page: page0,
    want: { msgSend: false },
  },
  {
    name: "⑤ 删掉 plugInKitPlugins 那处 responds 判断",
    src: src0.replace("guard let o = app as? NSObject, o.responds(to: selPlugins) else { continue }",
                      "guard let o = app as? NSObject else { continue }"),
    page: page0,
    want: { responds: false },
  },
  {
    name: "⑥ 写了 lsapiList 但降级那儿不调（等于没写）",
    src: src0.replace("let l = lsapiList()", "let l = (list: [Container](), note: \"未接\")"),
    page: page0,
    want: { wiredIn: false },
  },
  {
    name: "⑦ iOS 27 上直接采信 lsapi（不标参考）",
    src: src0.replace("只能当参考", "就用它"),
    page: page0,
    want: { refOnly: false },
  },
  {
    name: "⑧ body 里不画前提卡（只留定义）",
    src: src0,
    // **只删 body 里那一行**，留着 `private var prereqCard` 的定义 ——
    // 上一版我把整个名字都替换了，`measure()` 还在文件里，判据照样绿
    page: page0.replace("            prereqCard\n", ""),
    want: { pageInBody: false },
  },
  {
    name: "⑨ 前提卡里不量（空卡）",
    src: src0,
    page: page0.replace("let r = NearSandboxProbe.measure()\n        let rows: [(ok:", "let rows: [(ok:"),
    want: { prereqMeasures: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {};
  for (const k of Object.keys(rules)) {
    // **页面那两条要拿到 page。** 原来一律传 src，两个判据永远 false ——
    // 反向验证自己传错参数，等于验了个不存在的东西
    got[k] = (k === 'pageInBody' || k === 'prereqMeasures')
      ? rules[k](c.page)
      : rules[k](c.src);
  }
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

// 替换真的生效了吗
const sanity = [
  ["② 替换真的改了", cases[1].src !== src0],
  ["③ 替换真的改了", cases[2].src !== src0],
  ["④ 替换真的改了", cases[3].src !== src0],
  ["⑤ 替换真的改了", cases[4].src !== src0],
  ["⑥ 替换真的改了", cases[5].src !== src0],
  ["⑦ 替换真的改了", cases[6].src !== src0],
  ["⑧ 替换真的改了", cases[7].page !== page0],
  ["⑨ 替换真的改了", cases[8].page !== page0],
];
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 这些断言不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：LaunchServices 降级那七条会真的红");
