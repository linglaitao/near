# near · AGENTS.md（Codex 研发环境规则）

> 项目根：`near-repo/`（GitHub `linglaitao/near`，分支 `main`）。
> 本文件是 Codex 进入本仓库的工作约定。与用户当轮指令冲突时，以用户指令为准。

## 1. 产品定位

**near 是「人格伴侣 + Agent」深度融合的 iOS 个人 AI 助手，两者不分主次。**
开发策略：产品体验（人格化交互、视觉、语音）与 Agent 能力（系统能力调度、Computer Use、长期任务）并行推进。

北极星：替代传统 Siri 交互体验、深度融入 iOS 的个人助手入口。评估任何新功能先问：它是否让 near 更接近真正的 iOS 智能助手？

## 2. 已经完成的能力（先读代码，禁止重复开发）

不得把这些说成「尚未实现」：

- **iOS 原生 API 接入**（日历、提醒事项、定位、剪贴板等见 `NearSystemAbility.swift` / `NearSystemTools.swift` / `NearAbility.swift`，手电筒走 `Intents.swift` 的 App Intents）
- **系统音乐控制**（`NearMusicAbility.swift`）
- **内置浏览器**（`NearBrowser.swift` / `NearBrowserWebView.swift` / `BrowserFullView.swift`，含小窗防闪、收纳成球、地址栏/前进后退/刷新/分享/全屏）
- **iCTRL 手机操控**（`NearICTRL.swift` + `NearPhoneControl.swift`：本机 `127.0.0.1:8200` 的加密 RPC；前台守卫只看前台 App/屏幕尺寸/锁屏；一次性截图帧 `frame`；坐标校验；掉线不重放）
- **NearTunnel 第一阶段**（`ios/NearTunnel/` 的 NetworkExtension packet tunnel）。设置 → 操控手机 → 高级诊断 → 测试 VPN 端口（`PhoneControlPage.swift` / `NearTunnelPanel.swift`）只测本机配对端口。RSD 配对和 HID 注入尚未接入，触摸仍走 iCTRL。
- **人格与视觉**：Live2D 角色（`Live2DView.swift` / `Live2DBridge.swift` / `Resources/web/live2d.js`）、直播间主题（`StudioDesktop.swift` / `StudioTheme.swift`）、默认主题（`Theme.swift`）；Live2D 陀螺仪已砍掉
- **消息渲染系统**（`MessageMarkdown.swift` / `MessageBlocks.swift`）支持 Markdown、表格、代码块、SwiftMath 公式、图片视频、清单卡和流式排版。AI 附件由 `EngineEventReducer.swift`、`ReplyFile.swift` 和 `ReplyFileCard.swift` 处理。HTTP(S) 链接可打开，可读的工作区文件和内嵌数据可预览或分享，失效引用显示读取失败。
- **语音输入**优先使用系统识别（`NearEar.swift`），配置伶鹊且密钥可用时支持云端回退（`LingqueInput.swift`）。**朗读**按 `VoicePage.swift` / `VoiceAPI.swift` 选择服务，支持 OpenAI 兼容接口、MiniMax 和伶鹊。未配置或请求失败时可回退到系统朗读（`NearSystemAbility.swift`）。
- **系统入口**：App Intents / 快捷指令（`Intents.swift`，含连续语音、Ask Near、任务进度 `near://tasks`）、Siri 指定会话（`ShortcutSessionPage.swift`）
- **后台运行**由 `BackgroundKeeper.swift` 按任务状态和本地偏好尝试通过音频维持，时长由 iOS 决定。已接入本地通知（`Notifier.swift`）、实时活动、灵动岛、小组件（`NearLiveActivity.swift` / `ios/NearWidget/`）和画中画任务小窗（`TaskPiP.swift`）。
- **任务跟踪**（`TaskDesk.swift` / `TaskDeskView.swift` / `TaskReport.swift`）支持保存断点、回到前台补读已选会话、检查验收记录和整理经验。验收记录仍需核对原件。
- **工作台**（`WorkbenchView.swift` / `WorkbenchTerminal.swift`）：终端连接、文件浏览、浏览器、改动记录、上下文管理
- **构建**：GitHub Actions（`.github/workflows/ios.yml`，macos-15-intel）出未签名 ipa；另有 `tools/preflight.mjs` 静态预检

## 3. 现有架构与模块边界

```
ios/Near/             SwiftUI App 源码
  NearApp.swift       入口
  RootView.swift      主界面路由 / 深链 / 快捷指令入口（ShortcutEntry）
  ChatView.swift      聊天页（消息列表、输入栏、麦克风、附件、执行卡、浏览器小窗）
  AppStore.swift      核心状态机（会话、发送、语音、通知、任务状态）
  EngineChatService.swift  与引擎的 HTTP/WS 通道（/connect、/api/<ns>/<method>、WS /api/remote.mux）
  EngineState.swift / EngineEventReducer.swift / EngineHistory.swift  会话与事件归约
  EnginePermission.swift / EnginePresets.swift / EngineSettings.swift  引擎值读写
  NearAbility.swift / NearAbilityRegistry  暴露给引擎的工具（device 单入口）
  NearICTRL.swift / NearPhoneControl.swift  手机操控
  NearEar.swift / LingqueInput.swift / NearSystemAbility.swift  语音输入与朗读
  NearBrowser*.swift / BrowserFullView.swift  内置浏览器
  MessageMarkdown.swift / MessageBlocks.swift / ReplyFile*.swift  消息渲染
  TaskPiP.swift / NearLiveActivity.swift  系统级小窗与实时活动
  Notifier.swift / Intents.swift / ShortcutSessionPage.swift  通知与快捷指令
  WorkbenchView.swift / WorkbenchTerminal.swift  工作台
  Theme.swift / StudioTheme.swift / StudioDesktop.swift / Live2DView.swift  主题与角色
ios/NearWidget/      小组件 / 灵动岛扩展
ios/NearTunnel/      NetworkExtension packet tunnel 扩展
ios/Resources/web/   已入库的 Live2D 页面、脚本和模型，构建时 workflow 再复制其他资源
ios/project.yml      XcodeGen 配置（主应用和 NearTunnel 最低 iOS 16.0，NearWidget 最低 16.2）
仓库根目录            网页层（chat.html、chat.js、app.js、characters.js 等）
tools/preflight.mjs  静态预检（源码文本断言）
更新清单.md          每次改动/打包的记录（最新在最上面）
路线图.md / 项目汇总.md / 引擎接口地图.md / 设置项清单.md  项目事实文档
.codex/              agents（architect/explorer/developer/reviewer/tester）、hooks、hooks.json
.agents/skills/      near-feature / near-debug / near-review / near-ui / near-release
```

硬架构原则：
1. **前端只是 UI，一切以后端为准**：名字、数量、枚举不许自己编。
2. **引擎相关的值不许有本地副本；App 偏好不许发往引擎**。判据：换个手机、换个引擎还该在 → 本地 UserDefaults；不该在 → 引擎（`SettingSource`）。
3. 引擎侧 RPC 在 `引擎接口地图.md` 有实测记录，调用前先查。

## 4. 代码规范

- 主应用最低部署 **iOS 16.0**。较新的 API 需做可用性判断并提供降级路径。例如，`Text.monospaced()` 需要 iOS 16.4，改用 `.font(.system(.body, design: .monospaced))`。`Font.monospaced()` 在 iOS 16.0 可用。
- 并发：UI 状态在 `@MainActor`；嵌套函数修改 `@MainActor` 属性要标 `@MainActor`；异步回包必须校验会话/轮次身份，防止旧任务污染新会话；Task 要可取消且取消后不再写入。
- 资源：`AVAudioSession` 用完释放；定时器/观察者/delegate 要清理；WebKit 页面等就绪再调用。
- 命名与风格：沿用现有注释风格（中文说明「为什么」），不写无意义注释。
- 依赖：不擅自新增第三方依赖；必须新增时写进 `ios/project.yml` 并说明理由。
- 中文 UTF-8 文件必须用逐处替换的编辑工具改，不要用 PowerShell 的 `Get-Content`/`Set-Content` 做文本替换（会按 GBK 读坏中文）。

## 5. 开发工作流

1. 先读再改：读相关文件与 `路线图.md`、`更新清单.md` 顶部，确认已有实现与约束。
2. 需求 → 边界：说清验收标准；判断新值归引擎还是本地。
3. 方案：列改动文件、接口变化、风险（可用 architect / explorer 子智能体）。
4. 实现：小步、最小改动；不动无关模块（developer）。
5. 审查：按 `near-review` 或 reviewer 子智能体逐项查并发/状态机/生命周期/回归（reviewer）。
6. 验证：跑 `node tools/preflight.mjs`，必须看到「全部通过，可以推」（tester）。
7. 报告：改了哪些文件、怎么改、preflight 结尾、尚未真机验证的点。

对应技能：`near-feature` / `near-debug` / `near-review` / `near-ui` / `near-release`。
对应子智能体：`architect` / `explorer` / `developer` / `reviewer` / `tester`（默认继承主会话模型与推理档位，不擅自降档）。

## 6. 测试规范

- 本机唯一可跑的自动检查：`node tools/preflight.mjs`（输出必须包含「全部通过，可以推」）。
- **不得修改 `tools/preflight.mjs` 及其断言来迁就实现**；断言失败先查实现是否破坏了原有行为。
- 不得把静态检查、文本断言说成「真机测试通过」；Xcode 编译、ipa 打包、真机运行、音频出声、iCTRL 连接、NetworkExtension 权限都只能标「待 macOS/真机验证」。
- 发现失败要贴原始输出与定位。

## 7. 安全要求

- 不删除用户文件；不覆盖用户已有配置；不擅自重构项目。
- 不伪造测试结果、不虚构 MCP 连接状态、不擅自切换模型或推理档位。
- 凭据（API key、token）不写进日志或提交。
- 危险命令（递归删除、强推、`git reset --hard`、格式化、关机等）由 `.codex/hooks/pre_tool_use_guard.py` 拦截；确实需要时先征得用户同意。
- 受保护文件：`tools/preflight.mjs` 及 `tools/verify-*.mjs`，agent 不得擅自修改。

## 8. Git 规范

- git 本体在 `C:\tools\PortableGit\cmd\git.exe`；务必带 `-c core.autocrlf=false`（防 CRLF 污染）。
- 不 commit、不 push，除非用户明确要求。
- 提交信息用中文、带类型前缀（`feat(ios):` / `fix(ios):` / `docs(清单):`），一行说清改了什么。
- 推送 `main` 会触发构建；只改文档也会触发，属正常。
- 每次改动/打包要在 `更新清单.md` 最上面加一条（commit 短 hash、build、大小、SHA256、要点）。
- 不擅自打包：等用户说「打/打包」。

## 9. Windows 开发限制

- 本机是 Windows 11 云电脑，**没有 Xcode**：不能编译 Swift、不能真机运行。
- 不能跑虚拟机/安卓模拟器。
- 源码必须是 UTF-8（无 BOM）与 LF；注意 PowerShell 编码坑。
- 网络：GitHub / OpenAI 需走本机代理 `http://127.0.0.1:7897`。

## 10. iOS 构建与真机验收

- 构建：推送 `main` → GitHub Actions `.github/workflows/ios.yml`（macos-15-intel，约 10–20 分钟）→ Release `build-N` 的 `Near-unsigned.ipa`。
- 下载用多线程分片（单线程很慢），校验 `NearBuildCommit` 与 SHA256。
- 跑步机验收必须由用户在 iPhone 上完成：装了哪个构建（`Info.plist` 的 `NearBuildCommit`），真机行为逐条确认。
- 用户报「还是不行」时先确认他装的是哪个构建，对不上就是没装上，别急着改代码。
