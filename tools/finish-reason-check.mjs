// 检查「错误原因」两条路有没有接对字段名。
//
// 背景（两个坑，都真踩过）：
//   ① `turn/end` 的 reason 是 TurnEndReasonMap → error 里是 `reason.error`
//      chunk 的 finish 的 reason 是 FinishReasonMap → error 里是 `reason.failure`
//      两个类型长得像、字段名不一样。混用就全捞不到，界面上只剩
//      「这一轮引擎出错了」
//   ② chunk 的 `finish` kind=error **不代表这一轮完了** —— 那是引擎自己
//      重试前的信号（llm-retry 会接着 append llm/retry 再重试）。
//      拿它抛错 = 把引擎自救当成人死，界面立刻显示断开
//
// 用法：node tools/finish-reason-check.mjs
import { readFileSync } from 'node:fs';

const svc = readFileSync('ios/Near/EngineChatService.swift', 'utf8');
const reducer = readFileSync('ios/Near/EngineEventReducer.swift', 'utf8');
const store = readFileSync('ios/Near/AppStore.swift', 'utf8');
const chat = readFileSync('ios/Near/ChatView.swift', 'utf8');

let ok = true;
function check(name, cond) {
  console.log((cond ? 'PASS ' : 'FAIL ') + name);
  if (!cond) ok = false;
}

function fnBody(src, header) {
  const i = src.indexOf(header);
  if (i < 0) return '';
  const j = src.indexOf('\n    }', i);
  return src.slice(i, j < 0 ? i + 2000 : j);
}

// ---- ① 两个类型各读各的字段 ----
const turnEnd = fnBody(svc, 'static func turnEndReason');
const finish = fnBody(svc, 'static func finishFailure');

check('turnEndReason 读 reason["error"]', turnEnd.includes('reason["error"]'));
check('turnEndReason 不读 failure', !turnEnd.includes('reason["failure"]'));
check('turnEndReason 只认 kind==error', turnEnd.includes('== "error"') && !turnEnd.includes('aborted'));

check('finishFailure 读 reason["failure"]', finish.includes('reason["failure"]'));
check('finishFailure 不读 reason.error', !finish.includes('reason["error"]'));

// ---- ② finish 分片不许结束流 ----
const emit = fnBody(svc, 'private func emitChunk');
const finishCase = emit.slice(emit.indexOf('case "finish"'), emit.indexOf('case "usage"'));
check('finish 分支存在', emit.includes('case "finish"'));
check('finish 分支不 finish(throwing:)', !finishCase.includes('finish(throwing'));
check('finish 只记 lastAttemptFailure', finishCase.includes('lastAttemptFailure'));
check('usage 是已知分片，不进未知', emit.includes('case "usage"'));

// ---- ③ turn/end 用对函数 ----
const turnEndCase = svc.slice(svc.indexOf('case "turn/end":'), svc.indexOf('case "turn/cancel":'));
check('turn/end 调 turnEndReason', turnEndCase.includes('Self.turnEndReason'));
check('turn/end 不调 finishFailure', !turnEndCase.includes('finishFailure'));

// ---- ④ reducer 也用 turnEndReason ----
const state = fnBody(reducer, 'private static func stateAfterTurnEnd');
check('reducer 调 EngineChatService.turnEndReason', state.includes('EngineChatService.turnEndReason'));
check('reducer 不调 failureFrom', !reducer.includes('failureFrom'));

// ---- ⑤ 别的老结论还在 ----
check('AppStore 不再二次拼 code', !store.includes('msg += "（\\(code)）"'));
check('存在 socketGen', svc.includes('private var socketGen = 0'));
// **这一条从「收尾只关自己那条」改成了「收尾根本不关 socket」。**
// 理由：socket 是流的锚，一断 Host 就把上面所有逻辑流 stop 掉，
// 正文订阅跟着死。所以判据反过来 —— 收尾那段里不许出现 closeSocket
const termBlock = svc.slice(svc.indexOf('continuation.onTermination'),
                            svc.indexOf('private func openSocket'));
check('收尾不关 socket（socket 生命周期归引擎状态，不跟轮次绑）',
      termBlock.length > 0 && !termBlock.includes('closeSocket'));
check('收尾会补正文订阅',
      termBlock.length > 0 && termBlock.includes('syncObserveStream'));
// 键盘：以前那套「量底边 → 比键盘顶 → 补差」的自反馈垫片已经删了。
// 它会和 safeAreaInset 的键盘避让叠成两遍（输入条飞高），而且自己跟自己
// 打架会抖。现在只认 keyboardWillChangeFrame 给的高度。
//
// 判的时候要把注释剥掉 —— 解释「为什么删」的注释里本来就要提这两个名字
const chatCode = chat.split('\n')
  .filter((l) => !/^\s*(\/\/|\/\*|\*)/.test(l))
  .join('\n');
check('不再有自反馈垫片（kbPad / composerBottomOnScreen）',
      !chatCode.includes('kbPad') && !chatCode.includes('composerBottomOnScreen'));
check('底部缝跟键盘走（有键盘贴 0）',
      chatCode.includes('.padding(.bottom, kbHeight > 0 ? 0 : composerBottom)'));

// ---- ⑥ 用真实 fixture 的两种形状跑一遍 ----
// 直接对着 fixture 里的字段名断言，防止以后又被「我以为」改回去
const fx = JSON.parse(readFileSync('ios/Resources/fixtures/session-page-records.real.json', 'utf8'));
const recs = fx.records;
const finishChunk = recs
  .filter((r) => r.event && r.event.type === 'assistant/attempt')
  .flatMap((r) => (r.event.data.stream || []))
  .map((e) => e.chunk)
  .find((c) => c && c.type === 'finish');
const turnEndRec = recs.find((r) => r.event && r.event.type === 'turn/end');

check('fixture: chunk.finish.reason 用 failure', !!(finishChunk && finishChunk.reason && finishChunk.reason.failure));
check('fixture: chunk.finish.reason 没有 error', !!(finishChunk && finishChunk.reason && !finishChunk.reason.error));
check('fixture: turn/end.reason 用 error', !!(turnEndRec && turnEndRec.event.data.reason.error));
check('fixture: turn/end.reason 没有 failure', !!(turnEndRec && !turnEndRec.event.data.reason.failure));

// 复刻两套取值，确认都能落出人话
function describe(f) {
  const m = (f && f.message ? String(f.message) : '').trim();
  const c = (f && f.code ? String(f.code) : '').trim();
  if (m && c) return m + '（' + c + '）';
  if (m) return m;
  if (c) return c;
  return '这一轮引擎出错了';
}
const fromTurnEnd = describe(turnEndRec.event.data.reason.error);
const fromFinish = describe(finishChunk.reason.failure);
console.log('\nturn/end 捞出：' + fromTurnEnd.slice(0, 60) + '…');
console.log('finish   捞出：' + fromFinish.slice(0, 60) + '…');
check('turn/end 原因带引擎原话', fromTurnEnd.includes('no API key'));
check('finish 原因带引擎原话', fromFinish.includes('no API key'));

console.log(ok ? '\n全部通过' : '\n有失败项');
process.exit(ok ? 0 : 1);
