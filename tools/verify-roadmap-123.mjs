// 反向验证：2026-12-19「路线图前三段 + 新功能」这一批有没有牙齿。
//
// 这一批落的东西：
//   A. 上下文压缩：/compact 走 commands/execute（不再只能被动等 compaction 事件）
//   B. 后台任务：job/list 流 → NearJobs → 状态行胶囊 → 任务页 → job/kill
//   C. 定时任务：SchedulePage + NearSchedule（schedule/list|create|edit|run）
//   D. 一键滑到最底部（消息区浮按钮，翻上去才出现）
//   E. 落盘日志 NearLog + 设置→引擎→运行日志 导出
//   F. 切后台卡死：RootView scenePhase 日志 + EngineState.refreshSessions 可取消
//   G. 浏览器桌面视口脚本注入时机（必须在 WKWebView 创建之前）
//   H. 当前 App 容器排最前 + app_name 补齐 + 输出带 current 标记
//
// 每一条都要「反向验证」：把关键实现改坏，断言必须红。

import { readFileSync } from 'node:fs';

const chatService = readFileSync('ios/Near/EngineChatService.swift', 'utf8');
const appStore = readFileSync('ios/Near/AppStore.swift', 'utf8');
const chatView = readFileSync('ios/Near/ChatView.swift', 'utf8');
const nearJobs = readFileSync('ios/Near/NearJobs.swift', 'utf8');
const nearSchedule = readFileSync('ios/Near/NearSchedule.swift', 'utf8');
const nearLog = readFileSync('ios/Near/NearLog.swift', 'utf8');
const rootView = readFileSync('ios/Near/RootView.swift', 'utf8');
const engineState = readFileSync('ios/Near/EngineState.swift', 'utf8');
const settingsData = readFileSync('ios/Near/SettingsData.swift', 'utf8');
const settingsView = readFileSync('ios/Near/SettingsView.swift', 'utf8');
const enginePage = readFileSync('ios/Near/EnginePage.swift', 'utf8');
const nearBrowser = readFileSync('ios/Near/NearBrowser.swift', 'utf8');
const worse = readFileSync('ios/Near/NearWorseQuery.swift', 'utf8');
const sandboxAbility = readFileSync('ios/Near/NearSandboxAbility.swift', 'utf8');
// 离底距离的两个小件（BottomDistanceObserver / MessageBottomYKey）住在这里 ——
// 每条 case 都固定带上它（不受各 case 只替换某个文件的影响）
const scrollOffsetKey = readFileSync('ios/Near/ScrollOffsetKey.swift', 'utf8');

const rules = {
  // A. /compact
  commandRpc: (s) => s.includes('"commands/execute"') && s.includes('"agentId": sid')
    && s.includes('"submittedAttachments"'),
  slashRoute: (s) => s.includes('runSlashCommand(text)') && s.includes('text.hasPrefix("/")')
    && s.includes('.approvalNotice = r.ok ?'),

  // B. 后台任务
  jobsStream: (s) => s.includes('"job/list"') && s.includes('"jobs-\\(UUID()') && s.includes('handleJobsFrame')
    && s.includes('value["type"] as? String) == "rows"')
    // readLoop 里真把 jobs 流分出来了（不然码收到也落进 observe 的 default）
    && s.includes('streamId == jobsStreamId {\n                handleJobsFrame(obj)'),
  jobsStore: (s) => s.includes('final class NearJobs') && s.includes('func apply(_ rows')
    && s.includes('func kill(') && s.includes('runningCount'),
  jobsKillRpc: (s) => s.includes('"job/kill"') && s.includes('"request": ["sessionId": sessionId, "jobId": jobId]'),
    jobsWiredUI: (s) => s.includes('@ObservedObject private var jobs = NearJobs.shared')
      && s.includes('showJobsSheet = true') && (s.includes('private var jobsSheet: some View')
        || s.includes('private func studioTasks(_ id: String?)') || s.includes('private var standardJobsSheet: some View'))
    && s.includes('jobs.kill('),
  jobsNotPhantom: (s) => s.includes('let tasks = max(store.backgroundTasks, jobs.runningCount)'),

  // C. 定时任务
  schedulePage: (s) => s.includes('struct SchedulePage: View') && s.includes('final class NearSchedule')
    && s.includes('"schedule/list"') && s.includes('"schedule/create"') && s.includes('"schedule/edit"')
    && s.includes('"schedule/run"'),
  scheduleGuard: (s) => s.includes('everyMinutes.isFinite') && s.includes('重复任务的间隔最少 1 分钟'),
  scheduleRouted: (s) => s.includes('current == "schedule"') && s.includes('SchedulePage(store: store, toast: showToast)'),
  schedulePages: (s) => s.includes('"schedule": SettingPage(title: "定时任务"')
    && s.includes('SettingRow(label: "定时任务", kind: .sub(go: "schedule")'),

  // D. 一键滑到底
  //   判据按「真·离底距离」写（GPT-6.3 审出的 bug）：旧判据 `y < -160` 是
  //   **离顶**偏移，滚到最底下它最小 → 按钮永远挂着 / 反着判。现在必须：
  //   距离由 BottomDistanceObserver 算（iOS18 滚动几何 + 低版本探针兜底），
  //   阈值写 `distance > 160`，并且**不许再出现旧公式**
  jumpBottom: (s) => s.includes('private var showJumpBottom = false')
    && s.includes('if showJumpBottom {') && s.includes('proxy.scrollTo("bottom", anchor: .bottom)')
    && s.includes('private func handleBottomDistance(')
    && s.includes('let wantJump = distance > 160')
    && s.includes('if wantJump != showJumpBottom')
    && s.includes('struct BottomDistanceObserver')
    && s.includes('onScrollGeometryChange(for: CGFloat.self)')
    // 离底 = 内容底边 − 可见区底边（visibleRect）。**不许退回 contentInsets 那套算口径**
    // —— safeAreaInset 的输入条下它永远多算一截 → 按钮常驻
    && s.includes('g.contentSize.height - g.visibleRect.maxY')
    && !s.includes('g.contentInsets.bottom')
    // 光定义不算：observer 必须真挂在 ScrollView 上、低版本探针必须还在
    && s.includes('.modifier(BottomDistanceObserver')
    && s.includes('handleBottomDistance(d, legacyFallback: legacy)')
    && s.includes('key: MessageBottomYKey.self')
    // 区分「手在拖」和「内容变长」的那层也得在
    && s.includes('struct ScrollDriverWatcher')
    && s.includes('scrollYRef.jumpingToBottom = true')
    && s.includes('struct MessageBottomYKey')
    && !s.includes('let wantJump = y < -160'),

  // E. 日志
  nearLog: (s) => s.includes('enum NearLog') && s.includes('static func log(')
    && s.includes('static func exportSnapshot(')
    // 落盘必须异步（串行队列），不许在调用线程里直接写
    && s.includes('ioQueue.async { appendLineToDisk(line) }'),
  logExport: (s) => s.includes('NearLog.exportSnapshot(header: header)')
    && s.includes('row("运行日志", cta: "导出"'),

  // F. 切后台卡死
  sceneLog: (s) => s.includes('NearLog.log("scene"')
    && /case \.background:\s+wasBackground = true\s+foregroundTask\?\.cancel\(\)/.test(s)
    && /guard !Task\.isCancelled else \{ return \}\s+drainBus\(\)/.test(s)
    && s.includes('background: ws=\\(EngineChatService.shared.linkReport)')
    && s.includes('restoreRunningState begin'),
  cancelableRefresh: (s) => s.includes('guard force, !Task.isCancelled else { return }')
    && /let job = Task \{ @MainActor in\s+defer \{ self\.inflight = nil \}\s+await self\.performRefresh/.test(s)
    && !s.includes('if inflight == job')
    && s.includes('if Task.isCancelled { return }'),

  // G. 浏览器注入时机
  viewportBeforeCreate: (s) => {
    const iWeb = s.indexOf('let w = WKWebView(frame: .zero, configuration: cfg)')
    const iVp = s.indexOf('Self.desktopViewportScript, injectionTime: .atDocumentStart')
    return iWeb > 0 && iVp > 0 && iVp < iWeb
  },

  // H. 当前容器排最前 + 名字补齐 + current 标记
  preferCurrent: (s) => s.includes('private static func preferCurrent(')
    && s.includes('out.insert(c, at: 0)') && s.includes('static func isCurrentContainer('),
  currentFlag: (s) => s.includes('if NearWorseQuery.isCurrentContainer(c.path) { r["current"] = true }'),
};

const cases = [
  {
    name: '① 现状',
    src: { chatService, appStore, chatView, nearJobs, nearSchedule, nearLog, rootView,
           engineState, settingsData, settingsView, enginePage, nearBrowser, worse, sandboxAbility },
    want: {
      commandRpc: true, slashRoute: true,
      jobsStream: true, jobsStore: true, jobsKillRpc: true, jobsWiredUI: true, jobsNotPhantom: true,
      schedulePage: true, scheduleRouted: true, schedulePages: true, scheduleGuard: true,
      jumpBottom: true,
      nearLog: true, logExport: true,
      sceneLog: true, cancelableRefresh: true,
      viewportBeforeCreate: true,
      preferCurrent: true, currentFlag: true,
    },
  },
  {
    name: '② 删掉 commands/execute 的 agentId（参数名错）',
    src: { chatService: chatService.replace('"agentId": sid', '"agent": sid'),
           appStore, chatView, nearJobs, nearSchedule, nearLog, rootView,
           engineState, settingsData, settingsView, enginePage, nearBrowser, worse, sandboxAbility },
    want: { commandRpc: false },
  },
  {
    name: '③ 斜杠指令不拦截（又当普通消息发出去）',
    src: { chatService, appStore: appStore.replace(/if runSlashCommand\(text\) \{ return \}/g, ''),
           chatView, nearJobs, nearSchedule, nearLog, rootView,
           engineState, settingsData, settingsView, enginePage, nearBrowser, worse, sandboxAbility },
    want: { slashRoute: false },
  },
  {
    name: '④ job/list 流没接（jobsStreamId 不看）',
    src: { chatService: chatService.replace('streamId == jobsStreamId {', 'streamId == "nope" {'),
           appStore, chatView, nearJobs, nearSchedule, nearLog, rootView,
           engineState, settingsData, settingsView, enginePage, nearBrowser, worse, sandboxAbility },
    want: { jobsStream: false },
  },
  {
    name: '⑤ 胶囊退回假计数（store.backgroundTasks 恒 0）',
    src: { chatService, appStore, chatView: chatView.replace('let tasks = max(store.backgroundTasks, jobs.runningCount)',
                                                            'let tasks = store.backgroundTasks'),
           nearJobs, nearSchedule, nearLog, rootView,
           engineState, settingsData, settingsView, enginePage, nearBrowser, worse, sandboxAbility },
    want: { jobsNotPhantom: false },
  },
  {
    name: '⑥ 定时任务页没接路由',
    src: { chatService, appStore, chatView, nearJobs, nearSchedule, nearLog, rootView,
           engineState, settingsData, settingsView: settingsView.replace(/} else if current == "schedule" \{[\s\S]*?\n            \} else \{/,
             '} else {'),
           enginePage, nearBrowser, worse, sandboxAbility },
    want: { scheduleRouted: false },
  },
  {
    name: '⑦ 一键滑到底删掉（回到翻上去就回不来）',
    src: { chatService, appStore, chatView: chatView.replace('if showJumpBottom {', 'if false {'),
           nearJobs, nearSchedule, nearLog, rootView,
           engineState, settingsData, settingsView, enginePage, nearBrowser, worse, sandboxAbility },
    want: { jumpBottom: false },
  },
  {
    name: '⑧ 日志改成主线程同步写（会把主线程卡死）',
    src: { chatService, appStore, chatView, nearJobs, nearSchedule,
           nearLog: nearLog.replace('ioQueue.async { appendLineToDisk(line) }', 'appendLineToDisk(line)'),
           rootView, engineState, settingsData, settingsView, enginePage, nearBrowser, worse, sandboxAbility },
    want: { nearLog: false },
  },
  {
    name: '⑨ 回前台的 force 刷新不再看取消',
    src: { chatService, appStore, chatView, nearJobs, nearSchedule, nearLog, rootView,
           engineState: engineState.replace('guard force, !Task.isCancelled else { return }', 'guard force else { return }'),
           settingsData, settingsView, enginePage, nearBrowser, worse, sandboxAbility },
    want: { cancelableRefresh: false },
  },
  {
    name: '⑨b 刷新结束时未释放占位，等待者可能空转',
    src: { chatService, appStore, chatView, nearJobs, nearSchedule, nearLog, rootView,
           engineState: engineState.replace('defer { self.inflight = nil }', ''),
           settingsData, settingsView, enginePage, nearBrowser, worse, sandboxAbility },
    want: { cancelableRefresh: false },
  },
  {
    name: '⑩ 桌面视口脚本写回 WKWebView 创建之后（永远不生效）',
    src: { chatService, appStore, chatView, nearJobs, nearSchedule, nearLog, rootView,
           engineState, settingsData, settingsView, enginePage, nearBrowser: nearBrowser.replace(
             '        cfg.userContentController.addUserScript(\n            WKUserScript(source: Self.desktopViewportScript, injectionTime: .atDocumentStart,\n                         forMainFrameOnly: true)\n        )\n        let w = WKWebView(frame: .zero, configuration: cfg)',
             '        let w = WKWebView(frame: .zero, configuration: cfg)\n        cfg.userContentController.addUserScript(\n            WKUserScript(source: Self.desktopViewportScript, injectionTime: .atDocumentStart,\n                         forMainFrameOnly: true)\n        )'),
           worse, sandboxAbility },
    want: { viewportBeforeCreate: false },
  },
  {
    name: '⑪ 输出不带 current 标记（又取错旧容器）',
    src: { chatService, appStore, chatView, nearJobs, nearSchedule, nearLog, rootView,
           engineState, settingsData, settingsView, enginePage, nearBrowser, worse,
           sandboxAbility: sandboxAbility.replace('if NearWorseQuery.isCurrentContainer(c.path) { r["current"] = true }', '') },
    want: { currentFlag: false },
  },
  {
    name: '⑫ 间隔不判 isFinite（无穷大或 0.5 分钟能送进 RPC）',
    src: { chatService, appStore, chatView, nearJobs,
           nearSchedule: nearSchedule.replace('everyMinutes.isFinite, ', ''),
           nearLog, rootView, engineState, settingsData, settingsView, enginePage, nearBrowser, worse, sandboxAbility },
    want: { scheduleGuard: false },
  },
  {
    name: '⑬ 离底距离判反（distance < 160 → 贴底才冒出按钮）',
    src: { chatService, appStore, chatView: chatView.replace('let wantJump = distance > 160', 'let wantJump = distance < 160'),
           nearJobs, nearSchedule, nearLog, rootView, engineState, settingsData, settingsView,
           enginePage, nearBrowser, worse, sandboxAbility },
    want: { jumpBottom: false },
  },
  {
    name: '⑭ 退回「顶部偏移当离底距离」的旧公式（y < -160）',
    src: { chatService, appStore, chatView: chatView.replace('let wantJump = distance > 160', 'let wantJump = y < -160'),
           nearJobs, nearSchedule, nearLog, rootView, engineState, settingsData, settingsView,
           enginePage, nearBrowser, worse, sandboxAbility },
    want: { jumpBottom: false },
  },
  {
    name: '⑮ 删掉 ScrollView 上的 observer 挂载（定义还在，但根本没人听）',
    src: { chatService, appStore, chatView: chatView.replace('.modifier(BottomDistanceObserver', '.modifier(EmptyWatcher'),
           nearJobs, nearSchedule, nearLog, rootView, engineState, settingsData, settingsView,
           enginePage, nearBrowser, worse, sandboxAbility },
    want: { jumpBottom: false },
  },
  {
    name: '⑯ 删掉低版本的底部探针（iOS 16/17 上永远测不到距离）',
    src: { chatService, appStore, chatView: chatView.replace('key: MessageBottomYKey.self', 'key: ScrollOffsetKey.self'),
           nearJobs, nearSchedule, nearLog, rootView, engineState, settingsData, settingsView,
           enginePage, nearBrowser, worse, sandboxAbility },
    want: { jumpBottom: false },
  },
  {
    name: '⑰ 退回 contentInsets 口径（输入条一挂 safeAreaInset，按钮就常驻）',
    src: { chatService, appStore, chatView, nearJobs, nearSchedule, nearLog, rootView,
           engineState, settingsData, settingsView, enginePage, nearBrowser, worse, sandboxAbility },
    want: { jumpBottom: false },
    override: { scrollOffsetKey: scrollOffsetKey.replace(
      'max(0, g.contentSize.height - g.visibleRect.maxY)',
      'max(0, g.contentSize.height + g.contentInsets.bottom - g.contentOffset.y - g.containerSize.height)') },
  },
];
let bad = 0;
for (const c of cases) {
  // 每条 case 拼成一份「文件 → 内容」的扫描器
  const hits = {};
  const sok = (c.override && c.override.scrollOffsetKey) || scrollOffsetKey;
  for (const [k, fn] of Object.entries(rules)) {
    // 一个规则只看它关心的那几个源文件：把全部拼起来查（key 名互不重复）
    const all = Object.values(c.src).join('\n@@SPLIT@@\n') + '\n@@SPLIT@@\n' + sok;
    hits[k] = fn(all) || false;
  }
  for (const [k, want] of Object.entries(c.want)) {
    const got = !!hits[k];
    if (got !== want) {
      bad++;
      console.log(`FAIL  ${c.name} · ${k} —— 期望 ${want}，实得 ${got}`);
    }
  }
  if (!bad) console.log(`PASS  ${c.name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log('\n反向验证通过：路线图前三段 + 新功能断言都会真的红');
