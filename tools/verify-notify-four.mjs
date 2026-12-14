// 反向验证：`通知四类」这条有没有牙齿。
//
// 路线图第④段：本地通知分四类（完成 / 失败 / 需确认 / 有新问题）。
// 以前只有三类（reply / failed / engineReady）——
// **缺的正是「卡住了必须叫人」那两类**：
//   · 审批卡（想跑命令 / 改文件）：不回就永远卡在那儿，UI 看着像死机
//   · 提问卡（选项 / 填字）：同样卡住，但它是另一个入口（`userQuestion`）
//
// 这三件事最容易错：
//   ① 只在「刚进等待态」那一下发 —— 一条流里 running↔waitingApproval 可能来回
//      好几次，每次都发就是刷屏
//   ② 审批和提问 id 要分开 —— 同 id 的本地通知会被后一条顶掉
//   ③ 前台不推 —— 人看着屏幕，弹通知是打扰

import { readFileSync } from "node:fs";

const notifier = readFileSync("ios/Near/Notifier.swift", "utf8");
const store = readFileSync("ios/Near/AppStore.swift", "utf8");

const rules = {
  // 六种通知都在（原三类 + 新两类 + post 通用入口）
  hasApproval: (s) => /func needsApproval\(/.test(s),
  hasQuestion: (s) => /func hasQuestion\(/.test(s),
  hasReply: (s) => /func reply\(/.test(s),
  hasFailed: (s) => /func failed\(/.test(s),
  hasEngine: (s) => /func engineReady\(/.test(s),
  // **审批和提问 id 不同**（同 id 会被顶掉）
  separateIds: (s) =>
    /id: "near\.approval"/.test(s) && /id: "near\.question"/.test(s),
  // 前台不推
  quietInForeground: (s) => {
    const a = s.indexOf("func needsApproval");
    const b = s.indexOf("func hasQuestion");
    const c = s.indexOf("func hasQuestion") + 1;
    const seg1 = s.slice(a, b);
    const seg2 = s.slice(b, s.indexOf("}", b) + 1);
    return /guard !AppVisibility\.isForeground else \{ return \}/.test(seg1)
      && /guard !AppVisibility\.isForeground else \{ return \}/.test(seg2);
  },
  // **只在状态真变的那一下发**（不刷屏）
  onlyOnChange: (s) => /if state != runState \{/.test(s),
  // 审批要说出工具名和原因（不是一句「等你确认」）
  //
  // 参数名是 `tool` / `reason`（调用方 `AppStore` 传的是 `a?.toolName`，
  // 字段名不一样 —— 别拿 `toolName` 去查通知这一侧）
  carriesTool: (s) => /tool: String\?/.test(s) && /reason: String\?/.test(s)
    && s.includes("她要跑「") ,
  // 真的接进了状态写入点
  wired: (s) => /case \.waitingApproval:[\s\S]{0,300}?needsApproval\(/.test(s)
    && /case \.waitingQuestion:[\s\S]{0,300}?hasQuestion\(/.test(s),
  // **四类开关要真生效**：每类发之前都要过 `allows(NearNotifyPrefs.xxxKey)`
  // 只看调用点 —— 常量的声明（`static let doneKey = …`）本身就含这个串，
  // 拿 `includes` 去查全会是 true（这条第一版就栽了）
  gatedDone: (s) => s.includes("NearNotifyPrefs.allows(NearNotifyPrefs.doneKey)"),
  gatedFour: (s) =>
    ["doneKey", "failKey", "approvalKey", "questionKey"]
      .filter((k) => s.includes("NearNotifyPrefs.allows(NearNotifyPrefs." + k + ")")).length === 4,
  allowsMaster: (s) => /guard isOn\(masterKey\)/.test(s),
};

const cases = [
  { name: "① 现状", notifier, store, want: {
      hasApproval: true, hasQuestion: true, hasReply: true, hasFailed: true,
      hasEngine: true, separateIds: true, quietInForeground: true,
      onlyOnChange: true, carriesTool: true, wired: true,
      gatedDone: true, gatedFour: true, allowsMaster: true } },
  { name: "② 审批通知没写（卡住了不叫人）",
    notifier: notifier.replace("func needsApproval(", "func needsApprovalX("),
    store, want: { hasApproval: false } },
  { name: "③ 提问通知没写",
    notifier: notifier.replace("func hasQuestion(", "func hasQuestionX("),
    store, want: { hasQuestion: false } },
  { name: "④ 两条用同一个 id（互相顶掉）",
    notifier: notifier.replace('id: "near.question"', 'id: "near.approval"'),
    store, want: { separateIds: false } },
  { name: "⑤ 前台也推（打扰）",
    notifier: notifier.replace(
      /func hasQuestion\(text: String\) \{\n        guard !AppVisibility\.isForeground else \{ return \}/,
      "func hasQuestion(text: String) {"),
    store, want: { quietInForeground: false } },
  { name: "⑥ 每一条状态都发（审批来回切换就刷屏）",
    notifier, store: store.replace("if state != runState {", "if true {"),
    want: { onlyOnChange: false } },
  { name: "⑦ 审批只写「等你确认」不带工具名和原因",
    notifier: notifier.replace(/if let tool, !tool\.isEmpty \{ bits\.append\("她要跑「\\\(tool\)」"\) \}/, "")
                   .replace(/if let reason, !reason\.isEmpty \{[\s\S]{0,120}?\}/, ""),
    store, want: { carriesTool: false } },
  { name: "⑧ 写了但没接进状态写入点",
    notifier, store: store.replace("needsApproval(tool: a?.toolName, reason: a?.reason)", "// 没接"),
    want: { wired: false } },
  { name: "⑨ 四类开关少接一类（那一类永远发）",
    notifier: notifier.replace("NearNotifyPrefs.allows(NearNotifyPrefs.questionKey)", "true"),
    store, want: { gatedFour: false } },
  { name: "⑩ 总开关没接（关了一类别的还在推）",
    // 把 allows 里那行总开关闸去掉 —— 就是「只看分类、不看总开关」的退化写法
    notifier: notifier.replace("guard isOn(masterKey) else { return false }", "// 不看总开关"),
    store, want: { allowsMaster: false } },
];

let bad = 0;
for (const c of cases) {
  const got = {};
  // 分发：读**通知侧正文**的判据给 notifier（四类、id、前台闸、工具名、四类开关），
  // 读**调用点**的给 store（onlyOnChange、wired）。
  // 原来只列了 has/separate/quiet/carries —— 后来加的 gated/allows 全被派给了 store，
  // 于是永远 false。按「看哪一边」显式写，别靠前缀猜
  const fromNotifier = new Set([
    "hasApproval", "hasQuestion", "hasReply", "hasFailed", "hasEngine",
    "separateIds", "quietInForeground", "carriesTool",
    "gatedDone", "gatedFour", "allowsMaster",
  ]);
  for (const k of Object.keys(rules)) {
    got[k] = rules[k](fromNotifier.has(k) ? c.notifier : c.store);
  }
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.notifier !== notifier || c.store !== store,
]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：缺类/id 混/前台推/刷屏/不带工具名都会红");
