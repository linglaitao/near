// 反向验证：`流式缺片自愈` 这几条有没有牙齿。
//
// 路线图第①段最后一件。`session/follow` 的增量帧 seq 正常是 +1，
// 跳号 = 中间那几条**丢了**。丢掉的可能正好是她那句回复的正文，
// 界面上是「说话说到一半断掉」，而且看着不像报错，像她不理人。
//
// 回补手段只有 `session/page` —— 而且它**只认 `beforeSeq`（排他）+ `throughSeq`（含）**，
// 没有 `afterSeq`（`dsh-api-session-controller/lib/typert.host.js` 里的 page 参数 schema
// 实证）。所以不能幻想「按 from 往后取一页」，必须 `beforeSeq = to + 1`。
//
// 这一层最容易踩：
//   ① 首帧就判缺口（`followCursor` 初值 -1，第一帧前面本来没上一条）
//   ② 缺口连发时每帧都打一页（把引擎打爆）
//   ③ 用错游标（拿 `afterSeq` 去问 page，接口根本不认）

import { readFileSync } from "node:fs";

const svc = readFileSync("ios/Near/EngineChatService.swift", "utf8");
const host = readFileSync("ios/Resources/fixtures/session-page-records.real.json", "utf8");
const h = host;

const rules = {
  // 真检测跳号
  detectsGap: (s) => /seq > followCursor \+ 1/.test(s),
  // **首帧不判**（followCursor >= 0 才判）
  firstFrameSafe: (s) =>
    /if followCursor >= 0, seq > followCursor \+ 1/.test(s),
  // 有回补函数
  hasRepair: (s) => /private func repairGap\(/.test(s),
  // **游标用对**：beforeSeq = to + 1（不是 afterSeq）。
  // 只查 `repairGap` 那一段 —— 全文件搜 `"afterSeq":` 会命中注释里
  // `session/wait` 的示例（那个接口确实有 afterSeq，但不是这条路的）
  rightCursor: (s) => {
    const i = s.indexOf("private func repairGap(");
    if (i < 0) return false;
    // 到下一个 `// MARK` 或者文件尾就算这一段
    let j = s.indexOf("// MARK", i + 10);
    if (j < 0) j = s.length;
    const seg = s.slice(i, j);
    return /"beforeSeq": to \+ 1/.test(seg) && !/"afterSeq":/.test(seg);
  },
  // 同时只允许一条回补
  singleFlight: (s) => /guard !gapRepairing else \{ return \}/.test(s),
  // 补回来的要去重（喂同一个 reducer / emit 走同一路）
  dedupBySeq: (s) => /seq >= from, seq <= to/.test(s) && /emitEngineEvent\(wire\)/.test(s),
  // 补不上要留痕，不许静默
  noSilentFail: (s) => /recordUnknown\("stream\/gap-unrepaired"/.test(s),
  // 诊断要能看见补过几次
  counters: (s) => /gapRepairedCount \+= 1/.test(s) && /lastGapFrom = from/.test(s),
};

const cases = [
  { name: "① 现状", text: svc, want: {
      detectsGap: true, firstFrameSafe: true, hasRepair: true, rightCursor: true,
      singleFlight: true, dedupBySeq: true, noSilentFail: true, counters: true } },
  { name: "② 不检测跳号（回到「缺了就缺了」）",
    text: svc.replace("seq > followCursor + 1", "false"), want: { detectsGap: false } },
  { name: "③ 首帧也判（每进一次会话先误报一次缺口）",
    text: svc.replace("if followCursor >= 0, seq > followCursor + 1",
                      "if seq > followCursor + 1"),
    want: { firstFrameSafe: false } },
  { name: "④ 游标用错：拿 afterSeq 问 page（接口不认这个字段）",
    text: svc.replace('"beforeSeq": to + 1', '"afterSeq": from'),
    want: { rightCursor: false } },
  { name: "⑤ 不防重入（缺口连发时每帧打一页，把引擎打爆）",
    text: svc.replace("guard !gapRepairing else { return }", "// 不防"),
    want: { singleFlight: false } },
  { name: "⑥ 补回来的不过 seq 闸（重叠那几条上两遍屏）",
    text: svc.replace("guard let seq = wire.seq, seq >= from, seq <= to else { continue }",
                      "_ = record"),
    want: { dedupBySeq: false } },
  { name: "⑦ 补不上静默（界面上少一段，看不出来）",
    text: svc.replace('recordUnknown("stream/gap-unrepaired",', "// 吞掉"),
    want: { noSilentFail: false } },
  { name: "⑧ 不记数（诊断页看不出链路在丢帧）",
    text: svc.replace("gapRepairedCount += 1", "// 不记"), want: { counters: false } },
];

let bad = 0;
for (const c of cases) {
  const got = {};
  for (const k of Object.keys(rules)) got[k] = rules[k](c.text);
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = cases.slice(1).map((c, i) => [`case${i + 2} 的替换真的改了`, c.text !== svc]);
for (const [name, ok] of sanity) {
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
}

// **判据的依据也得在库里**：这条 fixture 是本轮实测回包（按 seq 挑出 8 条），
// 有它才能断言「接口形状没变」。它只存了 records，**没有 `cursor`** ——
// 原回包的 cursor 是整条日志末尾 seq，挑出来之后就没意义了，所以刻意没存
const pageShape = h.includes('"records"') && h.includes('"sessionId"') && h.includes('"seq"');
if (!pageShape) bad++;
console.log(`${pageShape ? "PASS" : "FAIL"}  ⑨ 实测回包还在（判据有据可依）`);
if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：不检测/首帧误报/游标错/不防重入/静默都会红");
