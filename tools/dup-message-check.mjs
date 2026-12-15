// 「退出会话重进，自己那条消息显示两遍」的回归检查。
//
// 为什么单开一条：这个 bug 是**三条路各建一个身份**叠加出来的，任何一条
// 单独坏掉都会复发，而复发时的现象（屏幕上两条一样的蓝气泡）看起来像
// 「发消息发了两次」，会把人往完全错的方向带 —— 上一轮就为这个查了半天
// `optimistic` 去重。
//
// 三条路：
//   ① 历史页 `session/page` → `HistoryParser`（曾经用独立 reducer 实例）
//   ② 实时 `session/follow` 首帧 snapshot（曾经不看 seq，整片重放）
//   ③ 兜底轮询 `session/wait`（afterSeq 为 nil 时等于从头重放）
//
// 用法：node tools/dup-message-check.mjs
import { readFileSync } from 'node:fs';

const svc = readFileSync('ios/Near/EngineChatService.swift', 'utf8');
const store = readFileSync('ios/Near/AppStore.swift', 'utf8');
const hist = readFileSync('ios/Near/EngineHistory.swift', 'utf8');
const reducer = readFileSync('ios/Near/EngineEventReducer.swift', 'utf8');
const models = readFileSync('ios/Near/Models.swift', 'utf8');

let ok = true;
function check(name, cond, detail) {
  console.log((cond ? 'PASS ' : 'FAIL ') + name + (cond || !detail ? '' : '\n     ' + detail));
  if (!cond) ok = false;
}

// 剥掉注释再查。解释「为什么这么做」的注释里本来就会出现这些名字，
// 不剥的话注释能把违规挡成通过（这一夜栽过三次）
function codeOnly(s) {
  return s.split('\n')
    .filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l))
    .join('\n');
}
// 从某个锚点往后切一段（够用就行，不求精确到函数尾）
function seg(from, len = 1400) {
  const i = from.indexOf ? from.indexOf(from) : -1;
  return i < 0 ? '' : from.slice(i, i + len);
}

// ---------- ① 历史必须重放给主 reducer，不是独立实例 ----------

check('EngineHistoryPage 带上了原始 records',
      /var records: \[\[String: Any\]\]/.test(hist),
      '没有 records 字段，主 reducer 无从重放');

check('HistoryParser.parse 把 records 一并带出',
      /page\.records = records/.test(hist),
      'parse 里没赋值 page.records');

const resetBranch = (() => {
  const i = store.indexOf('func loadHistoryPage');
  if (i < 0) return '';
  // **按大括号配平切到函数尾。** 这里栽过两次：
  // 先是固定长度被注释吃光（现在这个函数加了大量注释，3000 字只到一半），
  // 后来按配平切又因为先剥注释把 `}` 吃掉 ——
  // 正确顺序是**先在原文上配平切块，再剥注释**
  let depth = 0, started = false;
  for (let k = i; k < store.length; k++) {
    if (store[k] === '{') { depth++; started = true; }
    else if (store[k] === '}') {
      depth--;
      if (started && depth === 0) return store.slice(i, k + 1);
    }
  }
  return store.slice(i);
})();
// 判「还在用 page.items」时必须剥注释 —— 上面那段解释正是靠
// 「以前是 items = page.items」这句话讲清楚问题，注释会把检查变成假 FAIL
const resetCode = codeOnly(resetBranch);
check('reset 分支走主 reducer 重放',
      /if reset \{[\s\S]{0,1600}?reducer\.rebuild\(inserting:/.test(resetCode)
        || /if reset \{[\s\S]{0,1600}?reducer\.feed\(event\)/.test(resetCode),
      'reset 分支没把 records 喂给主 reducer —— 账本又分裂了');

check('reset 分支不再直接 items = page.items',
      !/items = page\.items\s*$/m.test(resetCode),
      'reset 仍用独立 reducer 的解结果，身份与主账本不同源');

// **翻旧页那条也必须过主 reducer。**
// 只修 reset 是修一半：往更早翻的页同样是 HistoryParser 用临时 reducer 造的，
// UUID 跟主账本不同源。之后 follow 快照/重连重放那段旧记录时，
// 主 reducer「没见过这些 seq」就用另一套 UUID 再建一遍 —— 同一个问题问两遍。
// 这条晚一步发作，比 reset 那条更难查
const elseBranch = (() => {
  const i = resetCode.indexOf('} else if !page.items.isEmpty {');
  if (i < 0) return '';
  // 从锚点往后取一小段就够判：**别按大括号配平** ——
  // 剥过注释的代码里那个 `}` 位置不可靠，配平会切到别处。
  // 只判「后面 400 字内有没有 reducer.feed」
  return resetCode.slice(i, i + 400);
})();
check('往更早翻页的分支也走主 reducer 重放',
      elseBranch.length > 0
        && (/reducer\.rebuild\(inserting:/.test(elseBranch)
            || /reducer\.feed\(event\)/.test(elseBranch)),
      '翻页还在用 page.items 拼 → 旧页身份跟主账本不同源，重复会晚一步发作');
check('翻页分支不再 items = page.items + items',
      !/items = page\.items \+ items/.test(resetCode),
      '手工拼两套不同源的 id');

// **reset 请求不许被 historyLoading 挡掉。**
// 触发：上滑翻旧页在飞时切会话、点开就要拉第一页 —— 这次直接返回，
// 上一发又因 sid 不符被丢，新会话一页都没有
check('reset 不被 historyLoading 挡住',
      /if !reset, historyLoading \{ return \}/.test(resetCode),
      '无条件 guard 会把换屏请求一起挡掉，切会话后界面空着');
check('有 historyEpoch 防「先发的回来覆盖后发的」',
      /historyEpoch/.test(store),
      '同一条会话重拉第一页时，只靠 sid 判不出先后');

check('reset 分支存了 seqCursor（否则兜底 afterSeq 为 nil = 从头重放）',
      /if reset \{[\s\S]{0,1400}?seqCursor\.store\(reducer\.maxSeq\)/.test(resetCode));

// ---------- ② follow 快照必须过 seq 闸 ----------

const snapshot = (() => {
  const i = svc.indexOf('case "snapshot"');
  return i < 0 ? '' : svc.slice(i, i + 2000);
})();
check('snapshot 分支存在', snapshot.length > 0);
check('snapshot 逐条 emit 前过了 seq 闸',
      /\[\[String: Any\]\][\s\S]{0,500}?seq <= base/.test(snapshot),
      'snapshot 又整片重放了 —— 历史 + 快照会各建一条 .me');
check('snapshot 用局部 base 兜住（挪 followCursor 到循环前会把整片快照丢掉）',
      /let base = followCursor/.test(snapshot));

// ---------- ③ .me 必须有跨路径稳定的去重键 ----------

const userMsg = (() => {
  const i = reducer.indexOf('static func userMessage');
  if (i < 0) return '';
  const j = reducer.indexOf('// MARK: - assistant/attempt', i);
  return reducer.slice(i, j < 0 ? i + 4000 : j);
})();
check('userMessage 给 .me 赋了 engineSeq',
      /if let seq = event\.seq \{ msg\.engineSeq = seq \}/.test(userMsg),
      '.me 没有 seq，历史与快照两条路永远认不出是同一条');
check('userMessage 给 .me 赋了 engineId',
      /msg\.engineId = event\.data\["id"\]/.test(userMsg));
check('ChatMessage 有 engineId 字段', /var engineId: String\?/.test(models));
check('ChatMessage.== 比了 engineId',
      /if a\.engineId != b\.engineId \{ return false \}/.test(models));

// ---------- ④ upsert 必须按稳定键合并，不能只按 UUID ----------

check('有 sameOwnerMessage 判定函数',
      /private static func sameOwnerMessage/.test(store));
check('sameOwnerMessage 不比文本（比文本会把真的第二条吃掉）',
      !/func sameOwnerMessage[\s\S]{0,900}?\.text ==/.test(store));

// **判定顺序：engineId → rpcId → engineSeq。**
// `engineSeq` 只是「这条会话日志里的第几条」，**引擎重启会从 0 再来**，
// 换会话后老的 `.me` 可能还留在 `items` 里 —— 单靠 seq 相等就合并，
// 会把「上一条会话的第 8 条」和「这条会话的第 8 条」当成同一条，
// 直接吃掉主人真说的一句话。所以 id 必须排在 seq 前面
check('sameOwnerMessage 先比 engineId、后比 engineSeq',
      (() => {
        const i = store.indexOf('private static func sameOwnerMessage');
        if (i < 0) return false;
        const body = store.slice(i, i + 1200);
        const idAt = body.indexOf('old.engineId');
        const seqAt = body.indexOf('old.engineSeq');
        return idAt > 0 && seqAt > idAt;
      })(),
      'seq 排在 id 前面 —— 跨会话/重启后 seq 会重复，会误合并');

const upsertStatic = (() => {
  const i = store.indexOf('private static func upsert(');
  return i < 0 ? '' : store.slice(i, i + 1200);
})();
check('批量 upsert 用了 sameOwnerMessage',
      /sameOwnerMessage/.test(upsertStatic),
      '批量路径仍然只按 UUID 比，同一句话还是两条');

const upsertInst = (() => {
  const i = store.indexOf('private func upsert(_ item: ChatItem)');
  return i < 0 ? '' : store.slice(i, i + 1200);
})();
check('实例 upsert 用了 sameOwnerMessage',
      /sameOwnerMessage/.test(upsertInst),
      '单条路径仍然只按 UUID 比，同一句话还是两条');

check('合并时保住旧 id（视图不重建、动画不弹第二下）',
      /kept\.id = (list|items)\[i\]\.id/.test(store));

// ---------- ⑤ 重发判定必须白名单 ----------

const idem = (() => {
  const i = svc.indexOf('private static func isIdempotent');
  return i < 0 ? '' : svc.slice(i, i + 900);
})();
check('isIdempotent 用白名单', /let safe: Set<String>/.test(idem),
      '还是黑名单 —— session/create 和 $events/result 会被误判成可重发');
// **声明了白名单不等于用了它。** 上一版这里只查 `let safe` 在不在，
// 把 `return safe.contains(e)` 改成 `return true` 照样全绿 —— 空转
check('isIdempotent 真的按白名单判定（不是声明完就不管）',
      /return safe\.contains\(e\)/.test(idem),
      '声明了 safe 但没拿它做返回，等于还是「全部都可重发」');
check('session/create 不在可重发名单里',
      !/safe[\s\S]{0,600}?"session\/create"/.test(idem),
      'session/create 可重发 = 会建出孤儿会话');
check('$events/result 不在可重发名单里',
      !/safe[\s\S]{0,600}?"\$events\/result"/.test(idem),
      '审批结果可重发 = 同一个 eventId 回两次，第二次必被拒');

console.log(ok ? '\n全部通过' : '\n有失败项');
process.exit(ok ? 0 : 1);
