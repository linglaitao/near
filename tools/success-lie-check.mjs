// 「回了成功但其实没做」的回归检查。
//
// 为什么单开一条：这类 bug 在界面上**看不出来**。工具回 isError=false，
// 模型就敢跟主人说「设好了」「换好了」，而手机一声没响、脸一动没动。
// 比崩溃难查一百倍 —— 崩溃至少有堆栈。
//
// 判据都是「声明了要查，就必须真的查了」：
//   ① `NearReply` 一次性闸门（多回一次 = 往已关闭的 conn 写第二份）
//   ② `tools/call` 有超时（卡住的工具会把引擎和 UI 一起拖死）
//   ③ `notify` 等系统真结果再回（别再说「交给系统了」）
//   ④ `character_state` 查 Live2D 挂没挂（与同组另外三条对齐）
//
// 用法：node tools/success-lie-check.mjs
import { readFileSync } from 'node:fs';

const ability = readFileSync('ios/Near/NearAbility.swift', 'utf8');
const server = readFileSync('ios/Near/NearMCPServer.swift', 'utf8');
const tools = readFileSync('ios/Near/NearSystemTools.swift', 'utf8');
const notifier = readFileSync('ios/Near/Notifier.swift', 'utf8');

let ok = true;
function check(name, cond, detail) {
  console.log((cond ? 'PASS ' : 'FAIL ') + name + (cond || !detail ? '' : '\n     ' + detail));
  if (!cond) ok = false;
}
function seg(src, from, len = 1600) {
  const i = src.indexOf(from);
  return i < 0 ? '' : src.slice(i, i + len);
}

// ---------- ① NearReply 一次性 ----------
console.log('— 工具只许回一次 —');
const reply = seg(ability, 'final class NearReply', 1800);
check('NearReply 有一次性闸门',
      /didFire/.test(reply) && /if didFire \{ fired\.unlock\(\); return \}/.test(reply),
      '没有闸门 = 超时抢答和真结果会双回，往已关闭的连接写第二份');
check('NearReply 有 isPending（超时包装要用它决定抢不抢答）',
      /var isPending: Bool/.test(reply));
// **不许给 NearReply 标 @unchecked Sendable。**
// 它会同时被两个 Task 抓，标了等于承诺「这整个类跨线程安全」，
// 而里面包的 handler 可以捕获任意 UI 对象 —— 锁只保护 didFire 那个 Bool。
// 这是审出来的：标了是撒谎，会 Data Race 藏起来
check('NearReply 没有标 @unchecked Sendable（那是假承诺）',
      !/final class NearReply[^\n]*@unchecked Sendable/.test(ability),
      '标了意思是「整个类跨线程安全」，但 handler 能捕获任意对象，锁管不到');

// ---------- ② tools/call 有超时 ----------
console.log('\n— 工具调用不许无限等 —');
check('有 callTimeout 常量', /static let callTimeout/.test(server));
check('工具跑起来之后起了抢答器',
      /ability\.run\(a, reply\)[\s\S]{0,600}?Task\.sleep\(nanoseconds: UInt64\(callTimeout/.test(server),
      '没有超时包装 = 卡住的工具会一直占着 conn，引擎先超时、UI 永远转圈');
check('抢答之前先看 isPending（别和真结果抢）',
      /guard reply\.isPending else \{ return \}/.test(server));

// ---------- ③ notify 等真结果 ----------
console.log('\n— notify 不许再「交给系统了」 —');
const notifyTool = seg(tools, 'name: "notify"', 1400);
check('notify 等 await post 的结果',
      /let sent = await Notifier\.shared\.post/.test(notifyTool),
      '无条件回成功 = 通知静默不发，模型却很确定地跟主人说「设好了」');
check('notify 失败时回 isError=true',
      /done\([\s\S]{0,200}?, true\)/.test(notifyTool));
check('notify 不再无条件 done(..., false)',
      !/Notifier\.shared\.post\(title: t, body: a\.str\("body"\) \?\? ""\)\s*\n\s*\/\/[\s\S]{0,200}?done\("交给系统了/.test(notifyTool));

const postFn = seg(notifier, '@discardableResult', 1500);
check('Notifier.post 返回 Bool',
      /func post\(title: String, body: String, id: String = UUID\(\)\.uuidString\) async -> Bool/.test(postFn),
      '不返回结果，调用方只能猜');
check('Notifier.post 当场重读授权状态（缓存可能是启动时的旧值）',
      /let ok = await checkAuthorization\(\)/.test(postFn));
check('Notifier.post 等 center.add 的回调再返回',
      /center\.add\(req\) \{ err in c\.resume\(returning: err == nil\) \}/.test(postFn));

// ---------- ④ character_state 查 Live2D ----------
console.log('\n— character_state 与同组对齐 —');
const charState = seg(ability, 'name: "character_state"', 1400);
check('character_state 查了 Live2DBridge',
      /guard Live2DBridge\.shared != nil else/.test(charState),
      '不查的话 Live2D 没挂上也回「状态切成 xx」，模型以为脸动了');
// 同组别外三条也必须还在查（防止有人把口径又拆开）
for (const k of ['character_express', 'character_motion', 'character_emotion']) {
  const s = seg(ability, `name: "${k}"`, 1400);
  check(`${k} 也查了 Live2DBridge`, /Live2DBridge\.shared/.test(s));
}

// ---------- ⑤ 「停止没送出去」要能到界面 ----------
//
// 只写进诊断页的环形缓冲等于没记：主人看不见，那还是「她装没听见」。
// 必须 服务端字段 → AppStore 中转 → ChatView 显示，三段都在
console.log('\n— 中断失败必须到界面 —');
const storeSrc = readFileSync('ios/Near/AppStore.swift', 'utf8');
const chatSrc = readFileSync('ios/Near/ChatView.swift', 'utf8');
check('EngineChatService 有 lastCancelFailure',
      /var lastCancelFailure: String\?/.test(svc2()));
function svc2() { return readFileSync('ios/Near/EngineChatService.swift', 'utf8'); }
check('AppStore 中转成 cancelFailure',
      /@Published var cancelFailure: String\?/.test(storeSrc) &&
      /svc\.\$lastCancelFailure[\s\S]{0,300}?self\?\.cancelFailure = why/.test(storeSrc),
      '不中转的话 ChatView 观察不到（它只观察 store）');
check('ChatView 真的显示出来',
      /cancelFail = store\.cancelFailure/.test(chatSrc) &&
      /停止没送出去/.test(chatSrc),
      '字段有了但没人读 = 白记');
check('interrupt 不再用 _ = try? 吞掉',
      !/private func interrupt\(\) async \{[\s\S]{0,300}?_ = try\? await rpc\("session\/cancel"/.test(svc2()),
      '吞掉的话界面说已停、引擎还在跑');

console.log(ok ? '\n全部通过' : '\n有失败项');
process.exit(ok ? 0 : 1);
