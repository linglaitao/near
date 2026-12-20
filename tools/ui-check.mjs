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
import { readFileSync, readdirSync } from 'node:fs';
// 模型清单那几条判据住在单独一份模块里，反向验证取同一份 ——
// 两边各抄一遍就会分家，反向验证验的只是它自己的影子
import * as rules from './model-catalog-rules.mjs';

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

// **主人 12-13 纠正过两次，两处不一样：**
//   「我在里面选择的是 standard，退出来显示的居然是 danger-full-access」
//   「加号里面还是，权限设置别改成预设」
//   → **空会话页那颗胶囊** = agent preset（他在对话框选的那个）
//   → **加号面板里那一行** = 权限设置（read-only / workspace-write / danger-full-access）
check('空会话页胶囊读 agent preset',
      chat.includes('text: store.agentPresetName)'));
check('加号面板那行是权限设置（AgentMode.all）',
      (() => {
        const i = chat.indexOf('if expandModes {');
        const body = stripComments(chat.slice(i, i + 2000));
        return body.includes('ForEach(AgentMode.all');
      })());
check('加号面板那行不再列 agentPresets',
      (() => {
        const i = chat.indexOf('if expandModes {');
        const body = stripComments(chat.slice(i, i + 2000));
        return !body.includes('ForEach(store.agentPresets');
      })());
check('加号面板那行的标题写「权限设置」（别写「模式」，会跟 preset 混）',
      chat.includes('Text("权限设置")'));
check('SessionsView 新会话对话框读 store.agentPresets',
      sessions.includes('private var presets: [AgentPreset] { store.agentPresets }'));
check('SessionsView 不再用 pickedMode', !sessions.includes('pickedMode'));

// **假选择器：看着能选、选了没传出去。**
// 新会话面板以前是硬编码两条模型 + 一行「完全权限」静态文字，
// 主人点了「DeepSeek V4」也没用 —— `开始` 压根没读 `newModel`。
// 判据不是「有没有 modelRow」，而是「选中的值有没有真的交给引擎」
//
// **别用固定长度切**：`newSessionSheet` 好几千字，窗口短了会切到一半、
// 把后面的判据全判成 FAIL（这一版先栽了一次）。解剖到函数尾：按大括号配平
const newSheet = (() => {
  const i = sessions.indexOf('private var newSessionSheet');
  if (i < 0) return '';
  let depth = 0, started = false;
  for (let k = i; k < sessions.length; k++) {
    const c = sessions[k];
    if (c === '{') { depth++; started = true; }
    else if (c === '}') { depth--; if (started && depth === 0) return sessions.slice(i, k + 1); }
  }
  return sessions.slice(i);
})();
check('新会话面板的模型行读引擎真清单（不再写死两条）',
      !/modelRow\("DeepSeek V4\.1 Flash"/.test(newSheet)
      && !/modelRow\("DeepSeek V4"/.test(newSheet),
      '又写死模型名了 —— 引擎换模型就全错');
check('「开始」把选中的模型真的发出去',
      /store\.modelCatalog\.first \{ \$0\.id == newModel \}/.test(newSheet)
      && /selectModel\(picked\)/.test(newSheet),
      '选了不传 = 看着能选、选了没用');

// ---------- ②b 模型清单的 args 与身份（上一版「换不了模型」的真根因） ----------
//
// 主人报：「在前端换不了模型」「前端显示模型 引擎没报」。
// 两处都错在**照别的接口抄**：
//   · `session/modelCatalog` 的 args 抄成了 `["_request": [:]]`
//     —— 那是 `session/list` 的要求，这个接口 `parameters: []`，
//        多一个字段就是 `gateway/arguments-invalid: unexpected "_request"`，
//        清单永远空，面板只剩一行「引擎没给模型清单」
//   · 设置页拿复合 `id`（provider/model）比裸 `currentModelId`，永远不相等
console.log('\n— 模型清单的 args 与身份 —');
const settingsSrc = readFileSync('ios/Near/EngineSettings.swift', 'utf8');
const engineViewSrc = readFileSync('ios/Near/EngineSettingsView.swift', 'utf8');
// **判据住在 `model-catalog-rules.mjs`，不在这儿。**
//
// 上一版反向验证自己抄了一份正则，两边逐渐分家：ui-check 收紧了、
// 反向验证还在用宽松版，于是「把错抄回去」时一个说红一个说绿 ——
// 反向验证验的是真断言还是它自己的影子，就说不清了
check('session/modelCatalog 的 args 是空对象（不带 _request）',
      rules.modelCatalogArgsOk(settingsSrc),
      '`_request` 是 session/list 的要求；这个接口 parameters: []，'
        + '多一个字段就是 unexpected "_request" → 清单永远空');
check('清单失败不静默 return（要写进 modelCatalogError）',
      rules.writesCatalogError(settingsSrc),
      '原来 `guard ... else { return }` 连 lastWriteError 都不写');
check('界面读 modelCatalogError（不是只写不读）',
      rules.readsCatalogError(engineViewSrc, chat),
      'lastWriteError 就是这么变成死字段的：写进去，没人读');
check('设置页的选中态比的是 provider + modelId（不是复合 id 比裸 id）',
      rules.identityOk(engineViewSrc),
      '复合键比裸值永远不相等 → 勾选永不亮、当前项永不禁用');
check('清单空了有「重新拉一次」的自救入口',
      rules.hasReload(store, chat),
      '清单只在引擎 running 时拉一次，失败就再也没有第二次机会');
check('新会话面板的权限档读引擎真值（不再写死「完全权限」）',
      !/Text\("完全权限"\)/.test(newSheet) && /store\.currentMode\.shortName/.test(newSheet),
      '写死的「完全权限」在引擎是只读时就是假信息');
check('AppStore 暴露 agentPresets / agentPresetName / agentPresetId',
      store.includes('var agentPresets: [AgentPreset]') &&
      store.includes('var agentPresetName: String') &&
      store.includes('var agentPresetId: String'));
check('引擎起来时拉 preset 清单', store.includes('EnginePresets.shared.refreshList()'));

// ---------- ③ 别把没读到的当有 ----------
console.log('\n— 读不到时老实说 —');
check('preset 清单空时显示「未读到」而非假选项',
      chat.includes('预设未读到') && sessions.includes('引擎没给预设清单'));
check('权限档读不到时也说一句（Models 里的占位）',
      readFileSync('ios/Near/Models.swift', 'utf8').includes('档位未读到'));

// ---------- ④ 工作步骤三组（照 dsh） ----------
console.log('\n— 工作步骤三组 —');
const settingsData = readFileSync('ios/Near/SettingsData.swift', 'utf8');
check('有三档枚举（transcript / collapse / folded）',
      store.includes('enum TranscriptLevel') &&
      store.includes('enum CollapseTiming') &&
      store.includes('enum FoldedReplies'));
check('四档文案照 dsh：简洁/标准/详细/完全展开',
      store.includes('"简洁"') && store.includes('"标准"') &&
      store.includes('"详细"') && store.includes('"完全展开"'));
check('收起时机两档照 dsh', store.includes('"回答结束后"') && store.includes('"下次有新消息时"'));
check('保留哪些两档照 dsh', store.includes('"全部回复"') && store.includes('"仅最终回答"'));
check('设置页有这三组', settingsData.includes('static let transcriptPage'));
check('设置首页能进工作步骤页', settingsData.includes('go: "transcript"'));
check('三条都进路由表', settingsData.includes('"transcript": transcriptPage'));
check('简洁档不画工具行、完全展开档全摊',
      chat.includes('level == .compact') && chat.includes('level == .verbose'));
check('收起时机接进收尾', store.includes('autoCollapseIfNeeded()'));

console.log('\n— Siri 入口（照 App Intents 官方约束）—');
const intents = readFileSync('ios/Near/Intents.swift', 'utf8');
check('问一句带 ProvidesDialog（Siri 才念得出来）',
      /AskNearIntent[\s\S]{0,1200}ProvidesDialog/.test(intents));
// 动态字符串必须走 stringLiteral: 标签 —— `IntentDialog(line)` 会报
// missing argument label 'stringLiteral:' in call（编挂过一次）
check('IntentDialog 用 stringLiteral: 标签',
      intents.includes('IntentDialog(stringLiteral:') && !/IntentDialog\((?!stringLiteral:)/.test(intents));
check('supportedModes 全部带 @available(iOS 26.0, *)（部署目标 16.0）',
      (intents.match(/static var supportedModes/g) || []).length ===
      (intents.match(/@available\(iOS 26\.0, \*\)\s*\n\s*static var supportedModes/g) || []).length);
check('问一句用 .foreground(.immediate) 而不是 .dynamic（引擎在前台才活）',
      /supportedModes: IntentModes \{ \.foreground\(\.immediate\) \}/.test(intents));
check('老系统留 openAppWhenRun 兜底',
      (intents.match(/static var openAppWhenRun/g) || []).length >= 3);
check('有往返桥 AskBridge', intents.includes('final class AskBridge'));
check('超时返 nil 不抛错（抛错 Siri 会念错误码）',
      /func ask\(_ text: String, timeout: TimeInterval\) async -> String\?/.test(intents));
check('收尾会把回复交回去', store.includes('AskBridge.shared.deliver(last)'));
check('回前台也看一眼信箱（不是只有冷启动）',
      readFileSync('ios/Near/RootView.swift', 'utf8').includes('AskBridge.shared.takeQuestion()'));
check('工具组默认折叠（只判 openToolGroups）',
      /toolGroupStack[\s\S]{0,900}let open = openToolGroups\.contains/.test(chat));
check('不再有 closedToolGroups 第二套状态',
      !stripComments(chat).includes('closedToolGroups'));
check('右箭头展开时转 90°（照 fish-pocket 的 FoldRow）',
      /chevron\.right[\s\S]{0,200}rotationEffect\(\.degrees\(open \? 90 : 0\)\)/.test(chat));

console.log('\n— 用时要有分和小时 —');
check('有 durationText（秒/分秒/时分秒三档）',
      /static func durationText[\s\S]{0,700}total \/ 3600/.test(chat));
check('用时都走 durationText，不再只写「N 秒」',
      // 现在用它的有两处：圆脸下面那行（faceStatus）、跑完的轮摘要（turnSummary）
      (chat.match(/durationText\(/g) || []).length >= 3 &&
      !chat.includes('"用时 \\(elapsed) 秒"'));

console.log('\n— assistant-stream 的 index 不是片序号 —');
const svcSrc2 = readFileSync('ios/Near/EngineChatService.swift', 'utf8');
const svcCode2 = svcSrc2.split('\n')
  .filter((l) => !/^\s*(\/\/|\/\*|\*)/.test(l))
  .join('\n');
// **这条查的是「别拿 index 判跳号」，不是「别出现 gap 这个词」。**
//
// 原来判据是 `!includes('stream/gap')` —— 后来真加了按 **seq** 判缺口的
// 回补（`stream/gap-unrepaired` / `liveNextIndex` 都没关系），那个子串
// 一出现就假红。判据要钉在**判别依据**上：
//   · 不许出现 `liveNextIndex`（那是按块编号推片序号的变量）
//   · 不许出现 `expect: index` 这种拿 index 当期望值的写法
const usesIndexGap = /liveNextIndex/.test(svcCode2)
  || /expect["']?\s*:\s*[A-Za-z_.]*index\b/.test(svcCode2);
check('不再拿 index 判跳号（会误杀正常正文）', !usesIndexGap);
check('follow + assistantStream 还在', svcSrc2.includes('"session/follow"') &&
      svcSrc2.includes('"assistantStream": true'));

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

console.log('\n— 一整轮收一行（照 fish-pocket）—');
check('有 WorkTurn / WorkStep 结构', chat.includes('private struct WorkTurn') && chat.includes('private enum WorkStep'));
check('rows 按用户消息切轮', chat.includes('hasMe') && chat.includes('.turn(WorkTurn('));
check('turnView 有一行摘要 + 右箭头',
      /func turnView[\s\S]{0,2200}chevron\.right[\s\S]{0,200}rotationEffect\(\.degrees\(open \? 90 : 0\)\)/.test(chat));
check('跑着那一行写「思考中 / 工作中」',
      chat.includes('"思考中 · "') && chat.includes('"工作中 · "'));
check('跑完写「已完成，用时」（耗时可能为 nil，只写已完成）',
      chat.includes('已完成，用时 ') && /if let secs = t\.seconds, secs >= 1/.test(chat));
check('答案永远不折（在 turnView 里单独画）',
      /func turnView[\s\S]{0,3200}if let answer = t\.answer \{\s*\n\s*bubble\(answer\)/.test(chat));
check('点开能摊出思考+工具（workStepView）', chat.includes('private func workStepView('));
check('思考步骤点开弹 sheet', /func thoughtStep[\s\S]{0,900}inspectThinking = ThinkingSheetText/.test(chat));
check('旧的 thinkingBlock 已经删掉（不再一份两遍）', !stripComments(chat).includes('thinkingBlock('));
// ChatRow.id 撞了的话，ForEach 不崩也不报错，只是**静默跳过一行**：
// 引擎说跑完了、屏幕上什么都没有。退出会话重进又出现（重放路径的 rows 不同），
// 主人只会说「这踏马是 UI bug」。三个分支必须各带自己的后缀
const rowIDBlock = (chat.match(/private enum ChatRow: Identifiable \{[\s\S]*?\n    \}/) || [''])[0];
check('ChatRow.id 是 String 且三种行不撞 id',
      /var id: String/.test(rowIDBlock) &&
      /case \.msg\(let m\): return m\.id\.uuidString \+ "-m"/.test(rowIDBlock) &&
      /case \.tools\(let g\): return g\.id\.uuidString \+ "-g"/.test(rowIDBlock) &&
      /case \.turn\(let t\): return t\.id\.uuidString \+ "-t"/.test(rowIDBlock));
check('WorkStep 三种分支各有后缀（同一条消息的思考+正文不能共 id）',
      /case \.thought\(let id, _\): return id\.uuidString \+ "-t"/.test(chat) &&
      /case \.text\(let id, _\): return id\.uuidString \+ "-x"/.test(chat));
check('过渡正文用 .text 不用 .thought',
      /if let answer, m\.id != answer\.id, !m\.text\.isEmpty \{[\s\S]{0,120}steps\.append\(\.text\(/.test(chat));

console.log('\n— 空会话页的权限档（主人提了四遍）—');
// 「探索未至之境」这页**没有引擎会话**：`EnginePermission.currentValue` 是
// 上一条会话的投影，拿它当这页的档位就是错的。这页该显示引擎的 defaultPreset
// 上面已有的 `store` 就是 AppStore.swift 的内容，直接用它
const storeSrc = store;
check('空会话页读 defaultPreset 不读 currentValue',
      /sessionId\.isEmpty[\s\S]{0,600}defaultPreset/.test(storeSrc));
check('换回空会话时把 currentValue 清掉',
      /historyOldestSeq = nil[\s\S]{0,300}refreshSession\(""\)/.test(storeSrc));
check('比较整个 value 不是 name',
      /guard currentMode\.value != target\.value else \{ return \}/.test(storeSrc));
check('空会话: 写完重读 catalog，不误报「这一屏改不动」',
      /if self\.sessionId\.isEmpty \{[\s\S]{0,400}refreshCatalog\(\)/.test(storeSrc));
check('没有本地覆盖层（pickedModeValue 已删）',
      !storeSrc.includes('var pickedModeValue'));
check('有会话时引擎说什么就是什么（target = perm.mode）',
      /有会话：[\s\S]{0,600}target = perm\.mode/.test(storeSrc));
check('空会话读不到时不许退回 perm.mode（那会绕回旧会话的 currentValue）',
      !/defaultPreset\.isEmpty\s*\?\s*perm\.mode/.test(storeSrc));

console.log('\n— 圆脸下面那行字（主人口径）—');
check('有 faceStatus（上面会话名 / 下面状态）',
      /NamePill\(title: store\.sessionName,\s*\n\s*status: faceStatus/.test(chat));
check('平时不显示下面那行（不 busy 就空串）',
      /var faceStatus: String \{[\s\S]{0,200}guard store\.busy else \{ return "" \}/.test(chat));
check('两档：思考中 / 工作中',
      chat.includes('"工作中"') && chat.includes('"思考中"'));
// 这条原来盯的是 `statusLine` 里那串「running/thinking/writing... → nil」。
// 后来那个函数整个删了，改成调用处一行内联 —— 断言也跟着挪到调用处，
// 否则删掉死代码反而让自检红（**改代码就要改断言**，不然下次真删对了也过不去）。
//
// 判定必须是「真的有一行 `Text(\"正在跑…\")`」，不能只搜字面量：
// 说明这行为的注释里就写着「正在跑，用时 12 秒」，光搜字会误报
check('底部状态条只剩「等你回一句」，正在跑/用时交给圆脸那行',
      chat.includes('let line: String? = (store.busy && store.stateKey == "waiting")') &&
      !/Text\("正在跑/.test(chat));

console.log('\n— 加号面板（主人：思考开关是什么鬼 / 模型不能调）—');
// 那个「思考」开关绑的是本地 UserDefaults 的 think 键，引擎不认识 —— 点了什么都不发生
check('假的「思考」开关已删（不再有 key: "think"）',
      !chat.includes('key: "think"'));
check('死函数 switchRow 已删',
      !chat.includes('private func switchRow('));
// 走引擎时模型必须能在前端选，而不是甩一句「去引擎界面改」
// 视图不能直接碰 EngineSettings（@MainActor），清单镜像在 store 里
check('走引擎时模型列引擎真清单（store.modelCatalog）',
      /if engineMode \{[\s\S]{0,400}let catalog = store\.modelCatalog/.test(chat));
check('选模型真发 settings/update（provider + model 一起写）',
      /await store\.selectModel\(m\)/.test(chat) &&
      /func selectModel\(_ id: String, provider: String\) async/.test(settingsSrc) &&
      /patch\["provider"\] = provider/.test(settingsSrc));
// **模型清单只能走 `session/modelCatalog`。**
//
// 以前是自己扫 settings 里 `llm-*` 的 models / providers 字典，然后猜
// provider 名（命名空间 `llm-deepseek` 去掉前缀 → `deepseek`）——
// 猜错了，引擎回 `no adapter registered for provider "deepseek"`（NO_ADAPTER）。
// `session/modelCatalog` 的注释是 "Describe every currently routable model"，
// 它给的就是「引擎现在真能路由的」，还带 routableProviders 和 failures
check('模型清单走 session/modelCatalog（不再自己拼）',
      /endpoint: "session\/modelCatalog"/.test(settingsSrc) &&
      !settingsSrc.includes('ns.value["providers"]'));
check('provider 取自引擎的 group.id（不是从命名空间拼）',
      /e\.provider = gid/.test(settingsSrc));
check('自愈用引擎自己报的 default（一定路由得通）',
      /engineDefaultProvider[\s\S]{0,300}engineDefaultModel/.test(settingsSrc));
// 同名模型在两个 provider 下都有 → ForEach id 会撞（SwiftUI 静默跳过行）
check('EngineModelEntry 的 Identifiable.id 是复合键',
      /var id: String \{ uniqueId \}/.test(settingsSrc));
check('模型的「现在用它」和选中态同一个判据',
      /let isCurrent = m\.modelId == store\.currentModelId[\s\S]{0,80}m\.provider == store\.currentProvider/.test(chat));
// 三块各限高 320，同时展开就是 960 → 必然撑出屏幕
check('模型/思考/模式三块展开互斥',
      /if expandModels \{ expandModes = false; expandEffort = false \}/.test(chat) &&
      /if expandEffort \{ expandModels = false; expandModes = false \}/.test(chat) &&
      /if expandModes \{ expandModels = false; expandEffort = false \}/.test(chat));
check('模型清单限高可滚（不再撑满屏幕）',
      /\.frame\(maxHeight: 320\)/.test(chat));
// 主人原话：「模型思考程度不能调节」。它必须能在加号面板里调，
// 不是只在「设置 → 引擎」里 —— 聊天时随手要改的就是这儿
check('加号面板能调思考程度（reasoningEffort）',
      chat.includes('expandEffort') && chat.includes('"思考程度"') &&
      /await store\.setReasoningEffort\(opt\)/.test(chat));
check('思考程度落到引擎的 reasoningEffort',
      /func setReasoningEffort\(_ value: String\) async -> String\?/.test(settingsSrc));

console.log('\n— 默认值自愈（照鱼袋：只种一次，之后尊重用户）—');
// 鱼袋 permission-default.mjs 的注释原话：
//   "once per install… unless it already has one: then the user chose, and it stays"
// 每次启动都自愈 = 用户故意选的值每次都被改回去，等于他的选择永远不算数
check('模型自愈不每轮都跑（有标记就返回）',
      // 判据从「裸 bool 一辈子一次」改成「绑定 runtime 版本」：
      // provider 清单是 runtime 自带的，换 runtime 后默认模型可以又被写成不存在的东西。
      // 所以标记要跟着版本走 —— 但**仍然不是每轮都跑**，这层意思没变
      /if !force, Self\.alreadyHealed\(runtimeVersion: runtimeVersion\) \{ return nil \}/.test(settingsSrc)
      && /static func alreadyHealed\(runtimeVersion:/.test(settingsSrc)
      && /modelHealedStampKey/.test(settingsSrc));
check('模型自愈的标记跟着 runtime 版本失效',
      // 只写 bool 不写版本 = 换 runtime 后永久不核
      /markHealed\(runtimeVersion: runtimeVersion\)/.test(settingsSrc)
      && !/UserDefaults\.standard\.set\(true, forKey: Self\.modelHealedKey\)(?![\s\S]{0,200}modelHealedStampKey)/.test(settingsSrc));
check('建会话前那道闸用同一把尺子',
      // `prepareDefaultModelForNewSession` 里如果还读裸 bool，跟 heal 那边就分家了：
      // heal 认为「该重核」，这边提前 return，自愈永远调不到
      /if Self\.alreadyHealed\(runtimeVersion: NearEngine\.shared\.installedVersion\) \{ return \}/.test(settingsSrc));
check('权限档自愈只跑一次',
      /if !force, UserDefaults\.standard\.bool\(forKey: Self\.presetHealedKey\) \{ return nil \}/.test(
          readFileSync('ios/Near/EnginePermission.swift', 'utf8')));
// 关键时机：报错发生在 session/create 用 agent-default-model 那一刻，
// 只在「引擎起来后」自愈来不及 —— 主人手快，消息先到
check('建会话之前先等自愈跑完',
      /await Task \{ @MainActor in\s*\n\s*await EngineSettings\.shared\.prepareDefaultModelForNewSession\(\)/.test(
          readFileSync('ios/Near/EngineChatService.swift', 'utf8')));

console.log('\n— 应用名用英语（主人定的）—');
const plist = readFileSync('ios/Near/Info.plist', 'utf8');
// 桌面图标下面那个名字
check('CFBundleDisplayName 是英语',
      /<key>CFBundleDisplayName<\/key>\s*\n\s*<string>Near<\/string>/.test(plist));
// 系统弹的相机 / 相册授权说明里也会露出应用名，跟着写英语
check('相机 / 相册说明里不带中文应用名',
      !/<key>NS(Camera|PhotoLibrary)UsageDescription<\/key>\s*\n\s*<string>[^<]*在呢/.test(plist));
// Siri 意图名会说给用户听
const intentsSrc = readFileSync('ios/Near/Intents.swift', 'utf8');
check('Siri 意图名用英语',
      intentsSrc.includes('"Ask Near"') && !intentsSrc.includes('"问在呢一句"'));
// 通知标题没会话名时拿应用名兜底，不许写死
check('通知兜底标题读 Info.plist 不写死',
      /CFBundleDisplayName"\) as\? String \?\? "Near"/.test(
          readFileSync('ios/Near/Notifier.swift', 'utf8')));
// **她的台词不在此列**：「在呢」是她说的话，不是应用名
check('她的台词「在呢」还在（不是应用名）',
      storeSrc.includes('"在呢"'));
check('模型行显示引擎真在用的那个名字',
      /engineMode \? store\.modelTitle : ChatService\.shared\.displayName/.test(chat));

console.log('\n— 不要蓝色（主人明令：那种蓝有 ai 味）—');
// **这条是值级判据，不是名字级判据。**
// `Palette.blue` 这个名字被 40 多处引用（改名代价比名字不贴切更贵），
// 所以真正要守的是**它的值不许回到蓝**。同批的冷蓝（link / orb / borderCool /
// glowBlue）一起守 —— 主人看的是色，不是变量名
const themeSrc = readFileSync('ios/Near/Theme.swift', 'utf8');
// 只认 Palette 那一段（MapPalette 是深色独立界面，不在此列）
const paletteBlock = (() => {
  const i = themeSrc.indexOf('enum Palette {');
  const j = themeSrc.indexOf('enum MapPalette');
  return i < 0 ? '' : themeSrc.slice(i, j > i ? j : undefined);
})();
// 蓝的特征：B 明显高过 R（> 0x40 的差），且 B 本身偏亮
function isBluish(hex) {
  const r = (hex >> 16) & 0xFF, g = (hex >> 8) & 0xFF, b = hex & 0xFF;
  return b > 0x80 && (b - r) > 0x40 && (b - g) > 0x30;
}
const badColors = [];
for (const m of paletteBlock.matchAll(/static let (\w+)\s*=\s*Color\(hex:\s*0x([0-9A-Fa-f]{6})/g)) {
  const hex = parseInt(m[2], 16);
  if (isBluish(hex)) badColors.push(`${m[1]} 0x${m[2]}`);
}
check('Palette 里没有偏蓝的色值',
      badColors.length === 0,
      '仍是蓝：' + badColors.join(', ') + '（主人明令不要蓝色）');
// 强调色的具体落点：它现在是近黑，与主人气泡同一体系
check('Near 默认强调色保留近黑，直播间使用参考图的紫色',
      /static var blue: Color \{ VisualTheme\.isStudio \? Color\(hex: 0x76529B\) : Color\(hex: 0x0E1218\) \}/.test(paletteBlock));

console.log('\n— 减弱动态效果（Reduce Motion）—');
// 系统里开了「减弱动态效果」的人，弹簧动画会让人晕。iOS 无障碍审核也查这个。
// 判据不是「有没有 Motion 这个 enum」，而是「有没有人在用它」——
// 声明了不接，跟没有一样（这一夜栽过两次同类：白名单声明完没用它）
check('有 Motion 这个统一入口',
      /enum Motion \{/.test(themeSrc) && /static func spring\(response/.test(themeSrc));
check('Motion 真的读了 UIAccessibility.isReduceMotionEnabled',
      /UIAccessibility\.isReduceMotionEnabled/.test(themeSrc));
// 全项目不许再有裸 .spring（Motion 定义内部那一处除外）
const bareSpring = [];
for (const f of readdirSync('ios/Near').filter((n) => n.endsWith('.swift'))) {
  const src = readFileSync('ios/Near/' + f, 'utf8');
  src.split('\n').forEach((line, i) => {
    if (/^\s*(\/\/|\*|\/\*)/.test(line)) return;          // 剥注释
    // 匹配裸 .spring(response: 数字 ...)，排除 Motion.spring 与函数定义里的形参
    if (/(?<!Motion)(?<!return )\.spring\(response: [\d.]+/.test(line)) {
      bareSpring.push(`${f}:${i + 1}`);
    }
  });
}
check('全项目动画都走 Motion（不再有裸 .spring）',
      bareSpring.length === 0,
      '还在弹簧里硬写：' + bareSpring.slice(0, 6).join(', ')
        + '（reduce motion 时不会降级）');

console.log('\n— 死色 / 假尺寸不许复活 —');
// 这四个色是清掉的（0 引用、且值跟屏幕不一致），别再加回去
for (const dead of ['bg', 'inkNav', 'herBubble', 'glowBlue']) {
  check(`Palette.${dead} 没有再出现`, !new RegExp('static let ' + dead + ' =').test(paletteBlock),
        `又加回来了 —— 它 0 引用，且值跟屏幕上看到的不一致`);
}
// **把设备尺寸写死的常量最危险**：现在没人用所以没事，
// 哪天有人拿它当真尺寸，iPad / SE / Pro Max 上直接错
check('Metrics 里没有写死的设备尺寸',
      !/static let screenW/.test(themeSrc) && !/static let screenH/.test(themeSrc),
      'screenW/screenH 写死 390×844 —— 真尺寸要走 Screen.width/height 运行时读');
// 死 Icon 也不许回来
for (const dead of ['back', 'forward', 'plus', 'quote', 'command', 'plan', 'team']) {
  check(`Icon.${dead} 没再出现`, !new RegExp('static let ' + dead + ' = "').test(themeSrc),
        '它 0 引用，调用点各自直接写 SF Symbol 名了');
}

console.log('\n— 引擎说在跑就是在跑（退出重进也要对）—');
const svcSrc3 = readFileSync('ios/Near/EngineChatService.swift', 'utf8');
const stateSrc = readFileSync('ios/Near/EngineState.swift', 'utf8');
// 鱼袋同款：$events 的 api-session/status 是活的 running 判决，
// session/list 那份写盘快照在工具跑着时可能误报 idle
check('接住 api-session/status 的 running',
      /name == "api-session\/status"[\s\S]{0,400}noteRunning\(sessionId: sid, running: running\)/.test(svcSrc3));
check('live 判决盖掉列表快照',
      /if let live = liveRunning\[r\.id\] \{[\s\S]{0,200}?r\.running = live/.test(stateSrc));
check('在跑就把正文订阅补上',
      /if running \{[\s\S]{0,400}ensureFollowing\(\)/.test(storeSrc));

// **「在跑」只认 running。**
//
// 我一度把 agentAvailable 也并进来，理由是「它比 running 更像在干活」——
// 错的，引擎源码（`dsh-api-session-controller/lib/index.js:2754-2756`）写得很清楚：
//   agentAvailable: agents.get(id)?.session === session      ← 有没有活 Agent 实例
//   running:        agents.get(id)?.status === "running"     ← 有没有在跑
// 一条打开过的会话 agentAvailable 就是 true —— 拿它判「在跑」= 恒真 = 界面永远转圈。
// 而 running 也不是「写盘快照」，`agent/status` 一变引擎就 emit（`:3895`）。
check('在跑只认 running（agentAvailable 是「有活 Agent」，不是「在跑」）', (() => {
  const code = stateSrc.split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
  const i = code.indexOf('var looksRunning');
  if (i < 0) return false;
  const body = code.slice(i, i + 120);
  return body.includes('running') && !body.includes('agentAvailable');
})());
check('noteRunning 不做值相等短路（界面被拨错后还得能拨回来）', (() => {
  const i = stateSrc.indexOf('func noteRunning');
  if (i < 0) return false;
  // 按花括号配平切出函数体 —— 靠找下一个 func 会被中间的注释和属性隔断
  let depth = 0, end = stateSrc.length;
  for (let k = stateSrc.indexOf('{', i); k < stateSrc.length; k++) {
    if (stateSrc[k] === '{') depth++;
    else if (stateSrc[k] === '}') { depth--; if (depth === 0) { end = k; break; } }
  }
  // **剔掉注释再查**：说明「以前这么写过」的注释里就有那行短路，
  // 直接搜字会把它当违规（同一类误判今晚栽过两次）
  const body = stateSrc.slice(i, end).split('\n')
    .filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l))
    .join('\n');
  return !/if liveRunning\[sessionId\] == running \{ return \}/.test(body) &&
         body.includes('applyEngineRunning');
})());
check('进会话无条件重读列表（重进已有会话也要问）', (() => {
  const i = storeSrc.indexOf('func restoreRunningState');
  if (i < 0) return false;
  const body = storeSrc.slice(i, i + 1400);
  // 不许再有「列表里没有这条才刷新」那种前置条件
  if (/if state\.sessions\.first\(where: \{ \$0\.id == engineSessionId \}\) == nil \{/.test(body)) return false;
  // 必须 force —— 普通刷新会被在飞的那次挡掉
  return /await state\.refreshSessions\(force: true\)/.test(body);
})());
check('会话列表的转圈也走 looksRunning', /s\.running = row\.looksRunning/.test(sessions));

console.log('\n— 切会话（订阅必须跟着换）—');
// **同一个 socket 上只能有一条正文订阅，而它是全局单例上的一个字段。**
// 切会话只改 sessionId 的话，`syncObserveStream` 的 `guard observeStreamId == nil`
// 一看「已经挂着」就跳过 → 新会话永远不订阅 → 只有历史、正文一条不来。
// 这是 audit-msg 找出的最重一条。
//
// **而且光置 nil 不够**：那条 follow 是 socket 上的逻辑流，本地丢 id 之后
// 服务端还在跑，切几次积几条（Kimi 审出来的）。必须发 cancel 帧。
const bodyOf = (src, marker) => {
  const i = src.indexOf(marker);
  if (i < 0) return '';
  let depth = 0, end = src.length;
  for (let k = src.indexOf('{', i); k < src.length; k++) {
    if (src[k] === '{') depth++;
    else if (src[k] === '}') { depth--; if (depth === 0) { end = k; break; } }
  }
  return src.slice(i, end);
};
check('换会话时关掉旧订阅（要发 cancel，不只是置 nil）', (() => {
  const body = bodyOf(svcSrc3, 'func bindEngineSession');
  return body.includes('cancelObserveStream()') && body.includes('followCursor = -1');
})());
check('unbind 也要关掉旧订阅', (() => {
  const body = bodyOf(svcSrc3, 'func unbindEngineSession');
  return body.includes('cancelObserveStream()') && body.includes('followCursor = -1');
})());
check('cancelObserveStream 发的是 {type:"cancel", streamId}', (() => {
  const body = bodyOf(svcSrc3, 'private func cancelObserveStream');
  return body.includes('"type": "cancel"') &&
         body.includes('"streamId"') &&
         body.includes('observeStreamId = nil');  // 发不出去也要把标记清掉
})());
// **开新流前必须先关旧的。** 本地覆盖 streamId 不等于停服务端，
// 旧流会变成僵尸（帧落 other-stream、还推进 followCursor）。
// 每轮收尾都走一次重连，所以这个洞会让未知缓冲越堆越满。
check('openEventStream 先 cancel 旧的', (() => {
  const body = bodyOf(svcSrc3, 'private func openEventStream');
  const cancelAt = body.indexOf('"type": "cancel"');
  const openAt = body.indexOf('"type": "open"');
  return cancelAt > -1 && openAt > -1 && cancelAt < openAt;
})());
check('observe 先 await 关旧流再开新流', (() => {
  const body = bodyOf(svcSrc3, 'private func observe(');
  const cancelAt = body.indexOf('cancelObserveStreamNow()');
  const openAt = body.indexOf('"type": "open"');
  return cancelAt > -1 && openAt > -1 && cancelAt < openAt;
})());
// 活字缓冲也是全局单例字段，换会话不清会把上一条会话的尾巴拼进新气泡
check('换会话清活字缓冲（liveAttempt/Text/Reason）', (() => {
  const body = bodyOf(svcSrc3, 'func bindEngineSession');
  return body.includes('clearLiveAttempt()');
})());
check('清活字缓冲真的清了三样', (() => {
  const body = bodyOf(svcSrc3, 'private func clearLiveAttempt');
  return body.includes('liveAttempt = nil') &&
         body.includes('liveText.removeAll()') &&
         body.includes('liveReason.removeAll()');
})());
// `takeOptimistic` 走 rpcId 命中时也得清 loose 那份，
// 否则队列越堆越长，后来没 rpcId 的消息会配到早已删掉的 id
check('takeOptimistic 走 rpcId 时也清 loose',
      /map\.removeValue\(forKey: rid\)/.test(store) &&
      /loose\.removeValue\(forKey: k\)/.test(store));
// 会话边界三处都要把两本账清干净
check('resetEngineSession 清 loose',
      (() => {
        const i = store.indexOf('func resetEngineSession');
        if (i < 0) return false;
        let depth = 0, end = store.length;
        for (let k = store.indexOf('{', i); k < store.length; k++) {
          if (store[k] === '{') depth++;
          else if (store[k] === '}') { depth--; if (depth === 0) { end = k; break; } }
        }
        return store.slice(i, end).includes('optimisticLoose.removeAll()');
      })());
check('clearMessages 清 loose 且把游标归零',
      (() => {
        const i = store.indexOf('func clearMessages');
        if (i < 0) return false;
        let depth = 0, end = store.length;
        for (let k = store.indexOf('{', i); k < store.length; k++) {
          if (store[k] === '{') depth++;
          else if (store[k] === '}') { depth--; if (depth === 0) { end = k; break; } }
        }
        const body = store.slice(i, end);
        return body.includes('optimisticLoose.removeAll()') && body.includes('seqCursor.reset()');
      })());
check('fork 把游标归零', (() => {
  const i = store.indexOf('func fork(from');
  if (i < 0) return false;
  let depth = 0, end = store.length;
  for (let k = store.indexOf('{', i); k < store.length; k++) {
    if (store[k] === '{') depth++;
    else if (store[k] === '}') { depth--; if (depth === 0) { end = k; break; } }
  }
  return store.slice(i, end).includes('seqCursor.reset()');
})());

console.log('\n— 审计修的四条（主人点名的 1/3/5/6）—');
const reducerSrc = readFileSync('ios/Near/EngineEventReducer.swift', 'utf8');

// ① 重试不该把同一段拼两遍。判据：merge 的兜底必须是「取新的」，
//    不能是 old + new —— 后者在引擎 llm-retry 时会输出两份
check('merge 互不为前缀时取新的（重试不拼两遍）', (() => {
  const body = bodyOf(reducerSrc, 'static func merge(');
  if (!body) return false;
  return !/return old \+ new/.test(body) &&
         /互不为前缀|重试/.test(body);
})());

// ② 纯图片 / 纯附件消息不许整条消失
check('认不出的 part 给占位，别吞掉整条消息',
      reducerSrc.includes('unknownParts') &&
      reducerSrc.includes('【附件】'));

// ③ 取消要确认引擎真收到（原来 _ = try? 全吞）
check('cancel 会说出「停止没送出去」', (() => {
  const body = bodyOf(storeSrc, 'func cancel()');
  return body.includes('cancelTurn()') && body.includes('停止没送出去');
})());
check('cancelTurn 把失败原因带回来',
      /func cancelTurn\(\) async -> String\?/.test(svcSrc3));

// ④ 后台回前台要重连 + 重对齐状态
check('回前台会 connect 并重对齐运行态', (() => {
  const rv = readFileSync('ios/Near/RootView.swift', 'utf8');
  const body = bodyOf(rv, 'onChange(of: phase)');
  return body.includes('EngineChatService.shared.connect()') &&
         body.includes('restoreRunningState');
})());

console.log('\n— 前端慢（缓存与滚动的真实形态）—');
// **这一组断言随实现改过一次，判的是同一件事：缓存真的在起作用。**
//
// 演进：
//   ① 最初：`blocks` 计算属性里直接读 `@State cacheBlocks`
//      → 自检只查「有没有 cache 字段」，全绿，而正文整段不渲染
//   ② 后来：`refreshCacheIfNeeded()` 在 `body` 里调
//      → 缓存能用了，但**渲染期写状态**，流式时主线程被自己的循环打满
//   ③ 现在：缓存搬到进程级 `RichTextCache`
//      → 视图不再持有任何可写状态，也不随 `LazyVStack` 回收
//
// 所以断言从「查函数体里的赋值顺序」换成「查缓存不在视图状态里」——
// **不是放宽，是把判据从实现细节换成那个真正会出事的性质**
check('切块与解析走进程级缓存（不放在视图 @State 里）',
      /final class RichTextCache/.test(chat) &&
      /static let shared = RichTextCache\(\)/.test(chat) &&
      /RichTextCache\.shared\.blocks\(for: text\)/.test(chat) &&
      /RichTextCache\.shared\.attributed\(for:/.test(chat),
      '缓存回到 @State 就会随 LazyVStack 回收，长会话越翻越卡');
// **反向：视图里不许再有这三个缓存字段。** 只查「有没有 RichTextCache」
// 的话，把它加回来、旧字段忘了删，断言照样绿
check('视图里没有 cacheKey/cacheBlocks/cacheText 残留',
      (() => {
        const i = chat.indexOf('struct RichText: View');
        if (i < 0) return false;
        let depth = 0, end = chat.length;
        for (let k = chat.indexOf('{', i); k < chat.length; k++) {
          if (chat[k] === '{') depth++;
          else if (chat[k] === '}') { depth--; if (depth === 0) { end = k; break; } }
        }
        const body = chat.slice(i, end)
          .split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
        return !/@State private var cache(Key|Blocks|Text)/.test(body);
      })(),
      '旧的 @State 缓存没删干净，两套缓存会同时存在谁也不服谁');
// **缓存要有上限。** 无上限的文本缓存就是内存泄漏：
// 长会话每轮都是新文本，几十轮下来能到几十兆
check('缓存有容量上限（无上限 = 内存泄漏）',
      /private static let capacity = \d+/.test(chat) &&
      /evict\(\)/.test(chat),
      '长会话里每轮都是新文本，无上限会一路涨到几十兆');
check('切块是外部可达的纯静态函数',
      /static func splitBlocks\(_ text: String\)/.test(chat) &&
      !/private static func splitBlocks/.test(chat),
      '缓存要调它，private 了缓存就只能自己再抄一份切块逻辑');
// **滚动位置不许是 @State。** 它每帧都变，而没有任何视图读它来画；
// 写成 @State 就是「滚动期间每帧让整个 body 重算」
check('滚动位置不是 @State（每帧写会全页重算）',
      /final class ScrollYRef/.test(chat) &&
      /@State private var scrollYRef = ScrollYRef\(\)/.test(chat) &&
      !/@State private var lastScrollY/.test(chat),
      '`@State var lastScrollY` 在 handleScroll 里每帧赋值 → body 每帧重算');
// **流式滚动不许抢用户的位置。** 原来无条件 scrollTo：
// 用户往上翻历史，引擎一秒几十片把他拽回底部几十次
//
// **判据要落在 `streamTailLength` 那一段里。** `guard followBottom`
// 在 `items.count` 那处也有一句 —— 只查「文件里有没有这句话」的话，
// 把流式那处的判据删掉，这条照样绿（反向验证第一次就是这么骗过去的）
const streamScrollBody = (() => {
  const i = chat.indexOf('onChange(of: streamTailLength)');
  if (i < 0) return '';
  return chat.slice(i, i + 400)
    .split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
})();
check('流式滚动前判「还在底部」（不抢历史浏览）',
      /guard followBottom else \{ return \}/.test(streamScrollBody),
      '无条件 scrollTo 会让用户没法看上面的内容');
check('流式滚动不开弹簧动画（几十个动画互相打断会卡）',
      /proxy\.scrollTo\("bottom"/.test(streamScrollBody) &&
      !/withAnimation/.test(streamScrollBody.split('\n').slice(1, 6).join('\n')),
      '每片都开动画 → 几十个动画同时在路上互相打断');

console.log('\n— 提问卡（主人：选项之外没有自定义输入框）—');
// **有选项时也得能自己写。** 引擎协议本身就是 {selected, custom?} 两个字段并存
// （`引擎接口地图.md` 4.3），只给选项等于把协议砍掉一半
check('有选项时也留自填框',
      chat.includes('selfFillField(item)') &&
      chat.includes('"想说的不在上面？写在这儿"'));
check('无选项时仍有自填框（文案没被换掉）',
      chat.includes('"自己写一个答案"'));

console.log('\n— 插话（忙的时候能塞进当前这一轮）—');
const svcSteer = readFileSync('ios/Near/EngineChatService.swift', 'utf8');
check('有 steer 通道（session/prompt 的 mode: steer）',
      /func steer\(text: String/.test(svcSteer) && svcSteer.includes('"mode": "steer"'));
// steer 绝不能另起读循环：socket 上只能有一条 receive 在跑，两条会互吞帧
check('steer 不另起读循环', (() => {
  const i = svcSteer.indexOf('func steer(text: String');
  const j = svcSteer.indexOf('private func beginStream');
  if (i < 0 || j < 0) return false;
  return !svcSteer.slice(i, j).includes('readLoop');
})());
// 忙的时候必须分叉到插话，不能又被 !busy 挡掉
check('忙时 send 走插话而不是静默 return',
      /if busy \{\s*\n\s*steerNow\(\)\s*\n\s*return\s*\n\s*\}/.test(store));
// 插不进去要退回输入框，不能把话吃掉
check('插话失败把文字退回输入框',
      /if input\.isEmpty \{ input = text \}/.test(store));
check('输入框占位文字随忙闲变',
      chat.includes('store.busy ? "插一句进去（回车）" : "和她说点什么"'));
// 忙时那颗按钮：框里有字 = 插话，空着 = 停止
check('忙时发送键一分为二（有草稿插话/空着停止）',
      chat.includes('let hasDraft = !store.input.trimmingCharacters') &&
      chat.includes('if hasDraft { sendWithAttachments() } else { store.cancel() }'));
// 乐观气泡要登记，否则引擎把 user/message 推回来会画两条。
// **登记必须带 rpcId** —— 用文本当键在连说两句一样的话时会配错对象，
// 那是「发消息有几率把上句一起发出来」的来源
check('插话也登记 optimistic（不重复画气泡）',
      /registerOptimistic\(mine\)/.test(store) &&
      /private func registerOptimistic\(/.test(store));
check('乐观气泡按 rpcId 去重（不拿文本当键）', (() => {
  if (!/private var optimistic: \[String: UUID\]/.test(store)) return false;
  // 旧写法必须没了。**要剔掉注释再查** —— 说明这段历史的注释里就写着
  // `optimistic[text] = id`，直接搜字会把这句注释当违规（栽过一次）
  const code = store.split('\n')
    .filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l))
    .join('\n');
  if (/optimistic\[text\]/.test(code)) return false;
  const i = store.indexOf('private static func takeOptimistic');
  if (i < 0) return false;
  // 按花括号配平切出整个函数体，别用固定长度窗口（注释一长就切不全）
  let depth = 0, end = store.length;
  for (let k = store.indexOf('{', i); k < store.length; k++) {
    if (store[k] === '{') depth++;
    else if (store[k] === '}') { depth--; if (depth === 0) { end = k; break; } }
  }
  const body = store.slice(i, end).split('\n')
    .filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l))
    .join('\n');
  // rpcId 优先，文本排队兜底 —— 顺序反了就会配错
  const byId = body.indexOf('map.removeValue(forKey: rid)');
  const byText = body.indexOf('loose[key]');
  return byId > -1 && byText > -1 && byId < byText;
})());
check('发消息前先造 requestId 并交给引擎',
      /let reqId = EngineChatService\.newRequestId\(\)/.test(store) &&
      /requestId: reqId\)/.test(store));
check('user/message 的 source.rpcId 被读出来挂在消息上',
      /source\?\["rpcId"\] as\? String/.test(
        readFileSync('ios/Near/EngineEventReducer.swift', 'utf8')) &&
      /ChatMessage\(role: \.me, text: text, images: images,\s*\n\s*origin: \.history, rpcId: rpcId\)/.test(
        readFileSync('ios/Near/EngineEventReducer.swift', 'utf8')));
// 插不进去要把刚画的气泡撤掉，不能让屏幕留着一条引擎没收的话
check('插话失败把气泡撤掉',
      /items\.removeAll \{ item in\s*\n\s*if case \.msg\(let m\) = item \{ return m\.id == mine\.id \}/.test(store));
// steer 里不许自己判 isRunning：界面状态会因 socket 断开而误判，谁是权威是引擎
check('steer 不自己判 isRunning（交给引擎回 steer-unavailable）',
      !/guard .*isRunning/.test(svcSteer.slice(
        svcSteer.indexOf('func steer(text: String'),
        svcSteer.indexOf('private func beginStream'))));
// 调试指令必须在忙闲分叉之前拦，不然忙时说「表情 happy」会发给模型
check('调试指令在忙闲分叉之前拦', (() => {
  const body = store.slice(store.indexOf('func send()'), store.indexOf('func send()') + 2000);
  const iDebug = body.indexOf('handleDebugCommand');
  const iBusy = body.indexOf('if busy {');
  return iDebug > -1 && iBusy > -1 && iDebug < iBusy;
})());
// 三条提示共用一个 toast 队列，不许各写各的 toastText + 各起定时器
check('三条提示走同一个 toast 队列',
      chat.includes('pushToast(v)') &&
      /private func pushToast\(/.test(chat) &&
      /private func showNextToast\(/.test(chat));
check('toast 自动消失只在 toastText 还是自己那句时才清', (() => {
  const i = chat.indexOf('DispatchQueue.main.asyncAfter(deadline: .now() + 1.8)');
  if (i < 0) return false;
  return chat.slice(i, i + 300).includes('guard toastText == t else { return }');
})());

console.log('\n— 思考/工作的头顶圈（主人点名要的那个动作）—');
// 大鱼的 TapBody 有七个动作，只有 index 5（m007）自带 key8=加载 转圈。
// 按组名随机抽，十次里只中一两次 —— 所以必须精确到下标。
const js2 = readFileSync('ios/Resources/web/live2d.js', 'utf8');
check('thinking 用 m007 那个动作（TapBody#5）',
      /thinking: \{[\s\S]{0,400}?motion: "TapBody#5"/.test(js2));
check('tool 也用同一个（两个工作态都该在忙）',
      /tool: \{[\s\S]{0,400}?motion: "TapBody#5"/.test(js2));
check('有 playStateMotion 支持组名+下标',
      /function playStateMotion\(/.test(js2) &&
      /model\.motion\(group, Math\.floor\(index\)\)/.test(js2));
// setState 里不许再自己拼一套播动作的逻辑（一份两遍迟早对不上）。
// 判据：**setState 这个函数体里**不许再出现 `motions.filter` / `model.motion(`，
// 全交给 playStateMotion
check('setState 只调 playStateMotion，不自己拼', (() => {
  const i = js2.indexOf('function setState(key)');
  if (i < 0) return false;
  const j = js2.indexOf('\n  function ', i + 10);
  const body = js2.slice(i, j > i ? j : i + 2000);
  return body.includes('playStateMotion(st)') &&
         !body.includes('motions.filter') &&
         !body.includes('model.motion(');
})());

console.log('\n— 工具行 —');
check('只有一条工具时直接铺开，不套「跑了 1 个」',
      chat.includes('if g.lines.count == 1, let only = g.lines.first'));
check('折叠组拆成独立的 toolGroupStack（ViewBuilder 不写 return）',
      chat.includes('private func toolGroupStack(_ g: ToolGroup) -> some View'));
check('聊天页没有 AnyView', !stripComments(chat).includes('AnyView'));

console.log(ok ? '\n全部通过' : '\n有失败项');
process.exit(ok ? 0 : 1);
