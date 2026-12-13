// 断流回归自检：把「时不时断联」的每一条成因都钉成断言。
//
// 这一整轮查下来的成因（都有源码证据）：
//
//   ① HTTP 空闲连接：引擎是 Node 的 http.createServer，keepAliveTimeout 默认
//      5000ms（响应头 `Keep-Alive: timeout=5`），而 URLSession 池子留 5 分钟。
//      实测空闲 5.5s 能复用、6.5s 起一律 WinError 10053。
//      → rpc 必须能识别「连接级失败」并换新连接重发
//
//   ② 正文订阅（session/observeEvent）是纯被动无限流：
//      Host 侧 `HistoryController.observeEvent` 只有三行，靠 signal 中止才结束，
//      **没有任何「按 sessionId 自动恢复订阅」的机制**。
//      socket 一断，Host 把上面所有逻辑流一起 stop（stream-server.ts 的 run()）
//      → 重连时必须重新 open，否则界面还在、消息永远不来
//
//   ③ `$events` 天生自愈（挂在 connection generation source 上），
//      裸 observeEvent 不自愈 —— 两者待遇不同，不能只补一个
//
//   ④ socket 是**流的锚**，不该跟轮次绑：轮末关 socket 等于把所有流一起处死
//
// 用法：node tools/stream-check.mjs
import { readFileSync } from 'node:fs';

const svc = readFileSync('ios/Near/EngineChatService.swift', 'utf8');

let ok = true;
function check(name, cond) {
  console.log((cond ? 'PASS ' : 'FAIL ') + name);
  if (!cond) ok = false;
}

function seg(from, to) {
  const a = svc.indexOf(from);
  if (a < 0) return '';
  const b = to ? svc.indexOf(to, a) : svc.length;
  return svc.slice(a, b < 0 ? svc.length : b);
}

console.log('— ① HTTP 空闲连接（keep-alive 只有 5 秒）—');
check('存在 postWithRetry', svc.includes('private func postWithRetry'));
check('能识别连接级失败', svc.includes('private static func isCarrierFailure'));
const carrier = seg('private static func isCarrierFailure');
check('认 NetworkConnectionLost', carrier.includes('NSURLErrorNetworkConnectionLost'));
check('认 CannotConnectToHost', carrier.includes('NSURLErrorCannotConnectToHost'));
check('认 TimedOut', carrier.includes('NSURLErrorTimedOut'));
const retry = seg('private func postWithRetry', 'private func retryOnce');
check('rpc 走 postWithRetry（不是裸 session.data）', svc.includes('postWithRetry(req, endpoint: endpoint)'));
check('200 但空 body 也当连接级失败', retry.includes('rpc/emptyBody'));

console.log('\n— ② 正文订阅断了要能补 —');
check('有 syncObserveStream', svc.includes('private func syncObserveStream'));
const sync = seg('private func syncObserveStream', 'func disconnect');
check('syncObserveStream 会补 observeEvent', sync.includes('self.observe(t, sessionId: sid)'));
// **「两条都补」的职责在 `ensureFollowing`，不在 `syncObserveStream`。**
//
// 口径改过：原来要求在 `syncObserveStream` 里也补 `$events`，
// 但那样跟 `ensureFollowing` 重复了一份 —— 而 `syncObserveStream` 被
// `ensureFollowing` 无条件调用，补两遍就可能是两条 `$events` 流抢帧。
// 现在 `syncObserveStream`只管正文，`$events` 归 `ensureFollowing`。
// 断言改成盯 `ensureFollowing`：两条都要有。
const ensure = seg('func ensureFollowing', 'private func syncObserveStream');
check('ensureFollowing 两条都补（正文 + $events）',
      ensure.includes('syncObserveStream()') && ensure.includes('openEventStream'));
const reconn = seg('private func reconnectOnce', 'private func startIdlePump');
check('reconnectOnce 会补正文订阅（以前只补 $events）',
      reconn.includes('try await observe(t, sessionId: sid)'));
check('reconnectOnce 两个都补', reconn.includes('openEventStream') && reconn.includes('observe('));

console.log('\n— ③ 订阅结束要清标记，否则永远不补 —');
const loop = seg('private func readLoop', 'private func handle(event');
check('readLoop 收到 end 清 observeStreamId', loop.includes('observeStreamId = nil'));
check('readLoop 收到 error 也清', /observeStreamId = nil[\s\S]{0,600}throw EngineChatError\.remote/.test(loop));
// 发帧统一走 `sendFrame`（它在失败时会把 socket 和 cookie 一起作废），
// 所以断言改成「先 sendFrame 成功、再记 streamId」—— 顺序反了就是假标记
check('observe 先发后记 streamId（失败不留假标记）',
      /try await sendFrame\(frame\)\s*\n\s*observeStreamId = streamId/.test(svc));
check('openEventStream 同样先发后记',
      /try await sendFrame\(frame\)\s*\n\s*eventsStreamId = streamId/.test(svc));
check('所有 socket.send 都收进 sendFrame 了',
      (svc.match(/try await socket\.send\(/g) || []).length === 1);

console.log('\n— ④ socket 不该跟轮次绑 —');
const term = seg('continuation.onTermination', 'private func openSocket');
check('收尾不关 socket', term.length > 0 && !term.includes('closeSocket'));
check('收尾释放 streaming 标记', term.includes('self.streaming = false'));
const openBlock = seg('// 接管 socket：重连泵可能正占着它', 'try await observe(t, sessionId: sid)');
check('stream() 不再无条件关 socket', !openBlock.includes('await closeSocket()'));
check('stream() 只在没连接时才新开', openBlock.includes('if socket == nil || socket?.state != .running'));
check('stream() 不会重复订阅（已在就不再开）', openBlock.includes('if observeStreamId == nil'));

console.log('\n— ⑤ 空闲泵也要吃正文帧 —');
const pump = seg('private func startIdlePump', 'private func stopIdlePump');
check('pump 处理 observeStreamId 的帧', pump.includes('observeStreamId'));
check('pump 处理 $events 的帧', pump.includes('eventsStreamId'));
check('有 handleBackgroundItem', svc.includes('private func handleBackgroundItem'));

console.log('\n— ⑥ 握手与 socket 同命（-1011 / 401 那一族）—');
// 引擎侧：一条 cookie 的 peer 和一条 socket 同生共死
// （dsh-client-connection/src/rpc-host.ts 的 admitConnection → release()）
// 所以「关 socket 但留着 cookie」＝ 拿废凭证去 upgrade ＝ 401 → URLSession 报 -1011
const stampLine = svc.split('\n').find(l => l.includes('let stamp =')) || '';
check('握手认 token 不认 base',
      stampLine.includes('t.base') && stampLine.includes('t.token'));
check('关 socket 时把 cookie 一起作废', /closeSocket[\s\S]{0,900}authCookie = ""/.test(svc));
check('stopIdlePump 也作废 cookie', /stopIdlePump[\s\S]{0,700}authCookie = ""/.test(svc));
check('openSocket 里自己握一次手（不许分家）',
      /openSocket[\s\S]{0,900}handshake\(t, force: true\)/.test(svc));
check('有 RedirectBlocker（挡住 302 自动跳转）', svc.includes('class RedirectBlocker'));
check('session 挂了 delegate', svc.includes('delegate: RedirectBlocker.shared'));
check('握手要求 302/303，不接受跟走后的 404',
      svc.includes('http.statusCode == 302 || http.statusCode == 303'));
check('cookie 从这一条响应的 Set-Cookie 里取',
      svc.includes('firstCookiePair'));

console.log('\n— ⑦ 长轮询兜底（dsh 网页端的读法）—');
// 只靠 websocket 那条被动无限流会静默半死：帧计数在涨、界面不动。
// dsh 网页端靠 session/wait + afterSeq 排他游标「补课」，我们照做
check('有 waitForOutput（session/wait）', svc.includes('func waitForOutput('));
check('用 afterSeq 排他游标', svc.includes('req["afterSeq"] = afterSeq'));
check('兜底轮询有 startPollBackup', svc.includes('func startPollBackup('));
check('见过 running 才认收工（否则一上来就退出）', svc.includes('var seenRunning = false'));
check('兜底记录走同一个 emitEngineEvent', /waitForOutput[\s\S]{0,2200}emitEngineEvent\(wire\)/.test(svc));
check('兜底里的握手不强制（别换掉 socket 正用的 cookie）',
      /waitForOutput[\s\S]{0,2000}try await handshake\(t\)\s*\n/.test(svc) &&
      !/waitForOutput[\s\S]{0,2000}handshake\(t, force: true\)/.test(svc));

const storeSrc = readFileSync('ios/Near/AppStore.swift', 'utf8');
check('send() 里起了兜底轮询', storeSrc.includes('startPollBackupIfReady()'));
check('空 sessionId 不发给 session/wait（引擎会报 empty path segment）',
      svc.includes('guard !sid.isEmpty else { return (0, false) }'));
check('sessionId 落定后由 onSessionReady 起兜底',
      svc.includes('var onSessionReady') &&
      storeSrc.includes('svc.onSessionReady = {'));
check('busy 卡死时会自动松开', storeSrc.includes('if busy, !runState.isRunning, !runState.blocksInput'));
// 主人原话「别一直数秒按时间来」：本地秒表已经整个删了，
// elapsed 只跟引擎给的 delta.elapsedMs 走。
// 判的时候剥掉注释 —— 解释「为什么删」的注释里本来就要提这些名字
const storeCode = storeSrc.split('\n')
  .filter((l) => !/^\s*(\/\/|\/\*|\*)/.test(l))
  .join('\n');
check('不再有本地秒表', !storeCode.includes('tickElapsed') && !storeCode.includes('tickBase'));
check('每发一条消息用时清零', /func send\(\)[\s\S]{0,1200}elapsed = 0/.test(storeCode));
check('引擎给了值才写 elapsed', /applyRunState[\s\S]{0,2600}if let ms = elapsedMs/.test(storeCode));
check('游标跟着 reducer 走', storeSrc.includes('seqCursor.store(reducer.maxSeq)'));
// 只数真实调用，注释里出现的不算（以前这条被注释混过去过）
//
// **这条的口径改过，原因记清楚：**
// 原来要求「取消时也要 stopPollBackup」，即 >= 2 处。
// 后来发现那是错的 —— 按停止之后正是最需要兜底轮询的时候：
// 那一轮的尾巴（被打断前吐的字、`turn/end(aborted)`）只能靠它补。
// 停了就永远补不回来，界面停在半句。
// 现在只要求 **换会话时** 停（`resetEngineSession`）+ `disconnect` 里停，
// 取消那条交给收尾自己认（`turn/end` 之后它自己停）。
const pollStops = (storeSrc.match(/^\s*EngineChatService\.shared\.stopPollBackup\(\)/gm) || []).length;
check('换会话会停兜底（取消时不停，交给收尾自己认）', pollStops >= 1);
// **剔注释再查** —— cancel() 的注释里就写着「原来这里就 stopPollBackup()」，
// 直接搜字会把那句注释当违规（同一类误判今晚栽过三次）
const cancelBody = (() => {
  const i = storeSrc.indexOf('func cancel()');
  if (i < 0) return '';
  let depth = 0, end = storeSrc.length;
  for (let k = storeSrc.indexOf('{', i); k < storeSrc.length; k++) {
    if (storeSrc[k] === '{') depth++;
    else if (storeSrc[k] === '}') { depth--; if (depth === 0) { end = k; break; } }
  }
  return storeSrc.slice(i, end).split('\n')
    .filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l))
    .join('\n');
})();
check('取消不再提前停兜底（尾巴要靠它补）',
      cancelBody.length > 0 && !cancelBody.includes('stopPollBackup()'));
check('disconnect 会停兜底（引擎停了不该继续轮询）',
      /func disconnect\(\) \{[\s\S]{0,600}?stopPollBackup\(\)/.test(
        readFileSync('ios/Near/EngineChatService.swift', 'utf8')));
check('finishRound 不再提前停兜底（第二条没反应就是这么来的）',
      !/private func finishRound\(\) async \{[\s\S]{0,260}?stopPollBackup\(\)/.test(storeSrc));
check('有 SeqCursor 这个加锁盒子', readFileSync('ios/Near/Models.swift', 'utf8').includes('final class SeqCursor'));

// ---------- streaming 锁必须有出口 ----------
//
// `streaming` 只有 `onTermination` 一个地方置回 false，而它要 continuation
// 先 finish；`readLoop` 的 receive 没有空闲超时。三个条件凑成一个没有出口
// 的死锁：界面「已连接」、发消息没反应、点重连也被拦。
console.log('\n— streaming 锁不能锁死 —');
check('connect() 遇到残留 streaming 会验 socket 后清掉',
      /if streaming \{[\s\S]{0,400}?s\.state == \.running \{ return \}[\s\S]{0,400}?streaming = false/.test(svc));
check('retryConnect 先清 streaming（主人动作优先于守卫）',
      /func retryConnect\(\) \{[\s\S]{0,200}?streaming = false/.test(svc));

console.log(ok ? '\n全部通过' : '\n有失败项');
process.exit(ok ? 0 : 1);
