// 反向验证：`压缩要说一句` 这条有没有牙齿。
//
// 上下文压缩会把历史删掉一截换成摘要 —— **主人的历史被改动了**。
// 以前 `compaction/*` 四个事件全躺在 `silentTypes` 里当「故意不画」，
// 等于把她失忆这件事藏起来：主人只会觉得「她怎么忘了我刚说过什么」。
//
// 引擎真给了「删了多少」（`shadowedTokenCount`）和「删的哪一段」
// （`shadowedRange`），照它说就行 —— 自己加等于编。

import { readFileSync } from "node:fs";

const reducer = readFileSync("ios/Near/EngineEventReducer.swift", "utf8");
const store = readFileSync("ios/Near/AppStore.swift", "utf8");

const rules = {
  // delta 上要有这个字段
  hasNote: (s) => /var compactNote: String\?/.test(s),
  // 三个结果事件都要接
  onSummary: (s) => /case "compaction\/summary":/.test(s),
  onEnd: (s) => /case "compaction\/end":/.test(s),
  onPrune: (s) => /case "compaction\/prune":/.test(s),
  // 删多少要照引擎给的，不许自己数
  usesShadowed: (s) => /EngineJSON\.int\(event\.data\["shadowedTokenCount"\]\)/.test(s),
  // **不许把结果事件留在 silentTypes 里**（留在那儿就是接了也白接）
  notSilent: (s) => {
    const m = s.match(/static let silentTypes: Set<String> = \[([\s\S]*?)\n    \]/);
    if (!m) return false;
    const body = m[1];
    return !/"compaction\/summary"/.test(body)
      && !/"compaction\/end"/.test(body)
      && !/"compaction\/prune"/.test(body);
  },
  // start 留着是对的（那只是「要压了」，没结果可说）
  startStillSilent: (s) => {
    const m = s.match(/static let silentTypes: Set<String> = \[([\s\S]*?)\n    \]/);
    return !!m && /"compaction\/start"/.test(m[1]);
  },
  // 提示要真的送到界面（否则等于没接）
  reachesUI: (s) => /if let note = collectedNote \{\s*\n\s*approvalNotice = note/.test(s),
  // 压缩也要算作 changed，否则上层那条判空的闸会把它当没事发生
  countsChanged: (s) => /state != previousState \|\| delta\.compactNote != nil/.test(s),
};

const cases = [
  {
    name: "① 现状",
    reducer, store,
    want: { hasNote: true, onSummary: true, onEnd: true, onPrune: true,
            usesShadowed: true, notSilent: true, startStillSilent: true,
            reachesUI: true, countsChanged: true },
  },
  {
    name: "② 三个结果事件没接（回到静默）",
    reducer: reducer.replace(/case "compaction\/summary":/g, 'case "x-summary":')
                    .replace(/case "compaction\/end":/g, 'case "x-end":')
                    .replace(/case "compaction\/prune":/g, 'case "x-prune":'),
    store,
    want: { onSummary: false, onEnd: false, onPrune: false },
  },
  {
    name: "③ 自己数删了多少（不读引擎给的）",
    reducer: reducer.replace(/EngineJSON\.int\(event\.data\["shadowedTokenCount"\]\)/g, "Int(0)"),
    store,
    want: { usesShadowed: false },
  },
  {
    name: "④ 结果事件又塞回 silentTypes（接了也白接）",
    reducer: reducer.replace('"compaction/start",',
                             '"compaction/start", "compaction/summary", "compaction/end", "compaction/prune",'),
    store,
    want: { notSilent: false },
  },
  {
    name: "⑤ 连 start 也一起从 silentTypes 删掉（未知类型表会长一条垃圾）",
    reducer: reducer.replace('"compaction/start",\n', ""),
    store,
    want: { startStillSilent: false },
  },
  {
    name: "⑥ 接了但没送到界面",
    reducer,
    store: store.replace("approvalNotice = note", "// 吞掉"),
    want: { reachesUI: false },
  },
  {
    name: "⑦ 不算作 changed（上层判空的闸把它当没事）",
    reducer: reducer.replace(" || delta.compactNote != nil", ""),
    store,
    want: { countsChanged: false },
  },
];

let bad = 0;
for (const c of cases) {
  const got = {
    hasNote: rules.hasNote(c.reducer),
    onSummary: rules.onSummary(c.reducer),
    onEnd: rules.onEnd(c.reducer),
    onPrune: rules.onPrune(c.reducer),
    usesShadowed: rules.usesShadowed(c.reducer),
    notSilent: rules.notSilent(c.reducer),
    startStillSilent: rules.startStillSilent(c.reducer),
    reachesUI: rules.reachesUI(c.store),
    countsChanged: rules.countsChanged(c.reducer),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.reducer !== reducer || c.store !== store,
]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：静默/自己数/送不到界面都会红");
