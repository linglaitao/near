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

// **主人 2026-12-13 改口了，这条断言也跟着反过来。**
//
// 他原话：「我在里面选择的是 standard，退出来显示的居然是 danger-full-access」
//   → 加号面板那行「模式」和空会话页那颗胶囊，都该是 **agent preset**，
//     不是权限档（read-only / workspace-write / danger-full-access）。
// 权限档是「设置 → 引擎 → 权限」那一页的事。
check('加号面板的模式列 agent preset（store.agentPresets）',
      (() => {
        const i = chat.indexOf('if expandModes {');
        const body = stripComments(chat.slice(i, i + 2000));
        return body.includes('ForEach(store.agentPresets');
      })());
check('加号面板的模式不再列权限档（AgentMode.all）',
      (() => {
        const i = chat.indexOf('if expandModes {');
        const body = stripComments(chat.slice(i, i + 2000));
        return !body.includes('ForEach(AgentMode.all');
      })());
check('模式胶囊读 preset 不读权限档',
      chat.includes('text: store.agentPresetName)') &&
      !chat.includes('text: store.currentMode.shortName'));
check('ChatView 的模式面板不再用 AgentMode.all',
      (() => {
        const i = chat.indexOf('ForEach(store.agentPresets) { preset in');
        return i > 0 && !stripComments(chat.slice(i, i + 1500)).includes('ForEach(AgentMode.all');
      })());
check('SessionsView 新会话对话框读 store.agentPresets',
      sessions.includes('private var presets: [AgentPreset] { store.agentPresets }'));
check('SessionsView 不再用 pickedMode', !sessions.includes('pickedMode'));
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
check('不再拿 index 判跳号（会误杀正常正文）',
      !svcCode2.includes('stream/gap') && !svcCode2.includes('liveNextIndex'));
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
check('底部状态条不再写「正在跑」也不再跳秒',
      /case "running", "thinking", "writing", "incoming", "success", "idle", "fail":\s*\n\s*return nil/.test(chat));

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
const settingsSrc = readFileSync('ios/Near/EngineSettings.swift', 'utf8');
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
check('模型自愈只跑一次（有标记就返回）',
      /if !force, UserDefaults\.standard\.bool\(forKey: Self\.modelHealedKey\) \{ return nil \}/.test(settingsSrc));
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

console.log('\n— 引擎说在跑就是在跑（退出重进也要对）—');
const svcSrc3 = readFileSync('ios/Near/EngineChatService.swift', 'utf8');
const stateSrc = readFileSync('ios/Near/EngineState.swift', 'utf8');
// 鱼袋同款：$events 的 api-session/status 是活的 running 判决，
// session/list 那份写盘快照在工具跑着时可能误报 idle
check('接住 api-session/status 的 running',
      /name == "api-session\/status"[\s\S]{0,400}noteRunning\(sessionId: sid, running: running\)/.test(svcSrc3));
check('live 判决盖掉列表快照',
      /if let live = liveRunning\[r\.id\] \{ r\.running = live \}/.test(stateSrc));
check('进会话时问一次引擎还原 running',
      /func restoreRunningState[\s\S]{0,900}state\.isRunning\(sessionId: engineSessionId\)/.test(storeSrc));
check('在跑就把正文订阅补上',
      /if running \{[\s\S]{0,400}ensureFollowing\(\)/.test(storeSrc));

console.log('\n— 前端慢（O(n²) 那两处）—');
check('RichText 按文本缓存切块与解析',
      /private func refreshCacheIfNeeded\(\)[\s\S]{0,600}cacheBlocks = blocks/.test(chat));
check('流式滚动不再每片开弹簧动画',
      /\.onChange\(of: streamTailLength\) \{ _ in\s*\n\s*proxy\.scrollTo\("bottom", anchor: \.bottom\)\s*\n\s*\}/.test(chat));

console.log('\n— 工具行 —');
check('只有一条工具时直接铺开，不套「跑了 1 个」',
      chat.includes('if g.lines.count == 1, let only = g.lines.first'));
check('折叠组拆成独立的 toolGroupStack（ViewBuilder 不写 return）',
      chat.includes('private func toolGroupStack(_ g: ToolGroup) -> some View'));
check('聊天页没有 AnyView', !stripComments(chat).includes('AnyView'));

console.log(ok ? '\n全部通过' : '\n有失败项');
process.exit(ok ? 0 : 1);