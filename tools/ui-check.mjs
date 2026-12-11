// 核这两件事：摸头不再抖、不再黑脸；「模式」来自引擎 preset 而不是硬编码。
//
// 背景（主人报的）：
//   ① 摸 live2d 角色她一直抖，跟点她一样；摸一会儿就黑脸
//      → 上一版把「摸」写成了反复触发「点」：每揉一下走一遍 react()，
//        连带 bumpTouch() 计数，揉四下正好撞上「别摸啦」的阈值 4；
//        每次还重设 touchedAt，而 tick 里 dip<200 会算位移，
//        于是位置在「下沉 3pt → 弹回」之间以揉的频率抖
//   ② 新会话的模式应该是后端有什么预设就显示什么
//      → 之前 selector 用的是 AgentMode.all（权限档，只有三档），
//        不是 agent preset（`agentPresets/list`，引擎声明几套就几套）
//
// 用法：node tools/ui-check.mjs
import { readFileSync } from 'node:fs';

const js = readFileSync('ios/Resources/web/live2d.js', 'utf8');
const store = readFileSync('ios/Near/AppStore.swift', 'utf8');
const chat = readFileSync('ios/Near/ChatView.swift', 'utf8');
const sessions = readFileSync('ios/Near/SessionsView.swift', 'utf8');
const presets = readFileSync('ios/Near/EnginePresets.swift', 'utf8');
const svc = readFileSync('ios/Near/EngineChatService.swift', 'utf8');

let ok = true;
function check(name, cond) {
  console.log((cond ? 'PASS ' : 'FAIL ') + name);
  if (!cond) ok = false;
}

// ---------- ① 摸头 ----------
console.log('— 摸头 —');
check('摸是持续状态（stroke.on），不是反复调 react',
      js.includes('var stroke = {') && js.includes('function beginStroke'));
check('beginStroke 不调 bumpTouch（不会摸黑脸）',
      (() => {
        const i = js.indexOf('function beginStroke');
        const body = js.slice(i, js.indexOf('function endStroke'));
        return !body.includes('bumpTouch(');
      })());
check('整段按住只判一次（decided 闸门）', js.includes('var decided = false') && js.includes('if (decided || !downPart) return'));
check('移动里不再调 react（St上一版的抖源）',
      (() => {
        const i = js.indexOf('function move(clientX, clientY)');
        const body = js.slice(i, js.indexOf('function up(clientX'));
        return !body.includes('react(');
      })());
check('摸着时位置走按压，不走 dip<200', js.includes('if (stroke.on && stroke.part === "head")'));

// ---------- ② 模式 = 引擎 preset ----------
console.log('\n— 模式（agent preset）—');
check('agentPresets/list 被调用', presets.includes('"agentPresets/list"'));
check('读的是 session/projections 里的 agentPreset', presets.includes('values["agentPreset"]'));
check('session/create 会带 agentPreset', svc.includes('req["agentPreset"] = wantedPreset'));
check('没走 agentPresets/select（那个会 locked）',
      !presets.includes('"agentPresets/select"'));
/** 去掉注释行，只留代码 —— 注释里会提到「以前这里是 ForEach(AgentMode.all)」 */
function stripComments(s) {
  return s.split('\n')
    .filter((l) => {
      const t = l.trim();
      return !t.startsWith('//') && !t.startsWith('///');
    })
    .join('\n');
}

check('ChatView 的 inline selector 不再用 AgentMode.all',
      (() => {
        const i = chat.indexOf('if expandModes {');
        const body = stripComments(chat.slice(i, i + 2000));
        return !body.includes('ForEach(AgentMode.all');
      })());
check('ChatView 的模式面板不再用 AgentMode.all',
      (() => {
        const i = chat.indexOf('ForEach(store.agentPresets) { preset in');
        return i > 0 && !stripComments(chat.slice(i, i + 1500)).includes('ForEach(AgentMode.all');
      })());
check('SessionsView 新会话对话框读 store.agentPresets',
      sessions.includes('private var presets: [AgentPreset] { store.agentPresets }'));
check('SessionsView 不再用 pickedMode', !sessions.includes('pickedMode'));
check('AppStore 暴露 agentPresets / agentPresetName',
      store.includes('var agentPresets: [AgentPreset]') && store.includes('var agentPresetName: String'));
check('引擎起来时拉 preset 清单', store.includes('EnginePresets.shared.refreshList()'));

// ---------- ③ 别把没读到的当有 ----------
console.log('\n— 读不到时老实说 —');
check('preset 清单空时显示「未读到」而非假选项',
      chat.includes('预设未读到') && sessions.includes('引擎没给预设清单'));
check('broken 的 preset 点不动', chat.includes('disabled(!p.isUsable)'));

console.log('\n— 实时事件不能丢 —');
// 主人报的：「后端都开始了，前端连个屁都不显示，退出会话刷新一次才有」。
// 根因是 onEngineEvent 只在 send() 里挂、finishRound() 里摘 ——
// 收尾到下一轮之间没人接帧，emitEngineEvent 拿 nil sink 直接 return
check('事件回调在 bindEngineChannel 里常驻',
      /private func bindEngineChannel\(\)[\s\S]{0,600}svc\.onEngineEvent = \{/.test(store));
check('send() 里不再挂回调（避免和收尾抢着摘）',
      !/func send\(\)[\s\S]{0,2500}EngineChatService\.shared\.onEngineEvent = \{/.test(store));
check('finishRound 不再摘回调',
      !/private func finishRound\(\) async \{[\s\S]{0,300}onEngineEvent = nil/.test(store));
check('cancel 不再摘回调',
      !/func cancel\(\)[\s\S]{0,300}onEngineEvent = nil/.test(store));

console.log('\n— 思考块别堆着 —');
check('一轮跑完自动全部折叠',
      /onChange\(of: store\.busy\)[\s\S]{0,700}openThinking\.removeAll\(\)/.test(chat));

console.log('\n— 工具行 —');
check('只有一条工具时直接铺开，不套「跑了 1 个」',
      chat.includes('if g.lines.count == 1, let only = g.lines.first'));
check('折叠组拆成独立的 toolGroupStack（ViewBuilder 不写 return）',
      chat.includes('private func toolGroupStack(_ g: ToolGroup) -> some View'));
check('聊天页没有 AnyView', !stripComments(chat).includes('AnyView'));

console.log(ok ? '\n全部通过' : '\n有失败项');
process.exit(ok ? 0 : 1);