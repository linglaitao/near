# near 交接卡

> 写给下一个接手的人（也就是压缩上下文之后的我）。**先读这一页，再动手。**
> 配套：`已知问题.md`（21 条坑，带根因）、`引擎接口地图.md`（实测协议）、`更新清单.md`（每次改动）。

---

## 一、现在在哪

| 项 | 值 |
|---|---|
| **已打包** | `36851e3` · 07:44 · 93.85 MB · SHA256 `65AC20E48D44D4915694C72267AA0501833173D6C517093C39505A067050A5BD` |
| 那个包里有什么 | 第二条必断（socket 代数）、错误原因字段名、重连误报断开、摸头抖+黑脸、五档状态联动、模式改成 agent preset、思考照 dsh 摆法、调试台进包、工具行单条直出、第三方键盘、崩溃三处 |
| **未打包** | 无。清单 `dc876c4` 只是文档 |
| ipa 路径 | `near-repo/Near-unsigned.ipa`（未签名，主人自己 zsign） |
| 主人手上装的 | 让他看「设置 → 引擎 → 构建」那行，对 `36851e3` 就说明是最新的 |

**主人明确说过：不许擅自打包。** 改完停在「等你说」的状态。问一句「要不要打」也算多嘴，他会烦。

**推之前先跑 `node tools/preflight.mjs`。** 这一夜因为没跑，连挂四趟，每趟二十分钟白等。

---

## 一·五、这一版（`4afb6d2` 之后）修的真凶

### 1. 第二条消息必断 —— socket 被复用了

`onTermination` 里那次 `closeSocket()` 是 `Task { }` **异步**跑的，第二条消息进来时它可能还没执行；而 `openSocket` 看到 `socket.state == .running` 会**直接复用**旧 socket。于是第一条的 `readLoop` 还挂在那儿 `receive()`，第二条又起一条 —— 两条抢同一条连接，帧被随机吃掉。

**表现**：第一条聊得好好的，发第二条直接 `断了：服务器发出错误的响应`。

**修**：`stream()` 里 `openSocket` 之前无条件 `await closeSocket()`。

### 2. 「服务器发出错误的响应」什么线索都没有

`rpc()` 里三处 `badResponse`，其中两处现在会把原始回包记进「没认出来的事件」（`rpc/notJSON` / `rpc/noResult`，带 endpoint / 状态码 / 前 400 字）。

**顺带**：会话流的次要事件（`step/start`、`user/message`、`approval/*`）不再往诊断池记 —— 那些由 reducer 那条路处理，在这一层「没认出来」是正常的，可它把 100 格的池子几分钟占满（截图 53/100），真异常反而被挤掉。

### 3. 空气泡占位

气泡入口条件是 `!m.text.isEmpty || m.images.isEmpty` —— 正文空、无图时是 `false || true` = **true**，照画不误。一个空 `VStack` 加气泡 padding，白占一截高度，几十条工具行之间就堆出一片片空白。补上 `!`。

### 4. 提示词从来没进过引擎

`web/攻击可视化-提示词.md` 里写着「第一节整段复制，粘进 near 的系统提示词里」—— **这一步一次都没做过**。所以模型不知道要吐 `@@EV`，地图上永远只有演示弧。

引擎的系统提示词是**从文件读的**：`@deepseek-ai/dsh-agent-instructions` 从会话 cwd 往上找项目根（标记 `.git`），沿途收 `AGENTS.md` / `CLAUDE.md`。所以 `NearEngine.prepareDirs()` 现在会调 `installAgentInstructions()`，把 `Resources/prompts/attack-viz.md` 写到 `workspace/AGENTS.md`。

**`ios/project.yml` 必须打包 `Resources/prompts`**（`type: folder`），漏了这一条 `Bundle.main.url` 返回 nil，等于没做。

### 5. 地图「改了不生效」

`NearSchemeHandler` 发了 `Cache-Control: no-cache`，但 `WKWebView` 自己的资源缓存不认 —— 同一串 URL 一直吃上次那份 HTML。`mapURL` 现在带 `&v=<NearBuildCommit>`。

**调试台和运行时是两个文件**：`web/viz-lab.html` 由 `tools/build-vizlab.mjs` 从 `map.html` 生成（复制 + 注入调试层）。**改完 `map.html` 必须重跑那个脚本**，否则调试台看着是老的，会误判成「升级没生效」。

### 6. 思考过程不该收成按钮

主人原话「脱裤子放屁」。原来是一个「思考 >」按钮弹 sheet；现在直接铺在正文下面，一行一句、前面一个 💡，默认 4 行，多了给「展开全部 N 行」内联展开。逻辑在 `ChatView.thinkingBlock` / `thinkingLines`。

---

## 二、这一夜验出来的六个真凶（最值钱的部分）

按「哪条咬人最狠」排。

### 1. `5d9c7f3` 这个提交本身一直编不过

```
EngineChatService.swift:709  error: cannot find 'cwd' in scope
```

`stream(text:appSession:images:)` 的签名里**没有 `cwd` 参数**。那次改「会话创建不再传宿主 cwd」时主路径改成了 `cwd: ""`，**catch 里重建会话那一行漏了**。

之后没再打过包，所以谁都不知道。`146c6b2` 就是修这个才编过的。

**教训：审编译风险不能只审本次 diff**，老账也得扫。分身因为这个漏了。

### 2. 会话工作目录不传 → 工具全挂

`session/create` 不传 cwd，引擎用自己的默认值 = **App 容器里一个 UUID 目录**，不在虚拟 shell 的授权白名单里。

实测后果（主人截图）：**12 个工具 8 个失败**

```
跑命令  → EACCES: 工作目录不在授权工作区内
改文件  → FS_PERMISSION_DENIED
搜文件  → SEARCH_FAILED
read    → ✅     搜网页 → ✅
```

**修法**：传 `NearEngine.shared.workspacePath`（`guest/root/workspace` 的 realpath）。

那个属性注释里早就写着「**会话的工作目录必须是这个**」，只是上一轮没人从这头用。

### 3. 旧 sessionId 缓存在 UserDefaults，新会话会捡回来

`unbindEngineSession()` 只清了内存里的 `sessionId`，没清 UserDefaults。
而 `ensureSession()` 第二句就是 `if let saved = UserDefaults…` —— 立刻捡回来。

捡回来那条是老版本建的、工作目录还绑在宿主 `/var/mobile/…/Documents`，于是：

```
断了：working-directory: directory does not exist: /var/mobile/…/Documents
```

### 4. 思考内容一直在发，只是被当垃圾扔了

**这是「设了高思考深度却没有 `reasoning`」的真正原因。**

引擎把推理当成 **`message.content` 里的独立 part** 发：

```json
{"type":"reasoning","text":"Still denied. So bash is blocked at host level entirely…"}
```

**不是** `chunk` 里的 `reasoning-delta`（`takeChunk` 认那个，代码是对的）。

两处 switch 只有 `text` / `tool-call`，`reasoning` 掉进 `default` 被扔掉：

- `EngineChatService.swift` 的 `assistant/message` 分支
- `EngineEventReducer.appendWholeMessage` —— 这条更狠，它连 `ChatMessage(role:text:origin:)` 都没传 `thinking`

**证据来源：主人截的「没认出来的事件」页**，里面两条 `content/reasoning` 明晃晃挂着。

> 那个未知事件池就是为这种时候准备的。以后写功能前先去看它，比读代码快。

### 5. `map.html` 从来没被改过

前几轮所有可视化工作（slerp 弧、彩虹、持久轨迹、字幕）**全在调试台 `web/viz-lab.html` 里**，App 真正加载的 `map.html` 一行没动。

主人一句「看着怎么还是老版」才发现。

**已搬进去**（`2dba162`）：贝塞尔→球面大圆、钟形抬升（端点精确落球面）、阶段色串成彩虹、真弧持久 + 收线退场。

### 6. 工具失败那行点不开

```swift
let hasDetail = !line.detail.trimmed.isEmpty   // ← 只看 detail
Button { guard hasDetail else { return } ... }
```

`detail` 是**旧字段**，现在基本空着；报错躺在 `result` 里。所以按钮在、按下去无声无息（连 Haptics 都在 guard 后面）。

修：三个字段任一非空就能点。`ToolInspector` 本身一直是好的，只是没人给它开门。

---

## 三、未打包的 11 个提交

```
3a1d3a0  修闪退：unbind 里 dictionaryRepresentation() 改成只删自己的 key
ce92a5d  文案：模式胶囊显示中文短名；工作目录写「默认工作区」
2dba162  把调试台验过的弧线搬进 map.html
48e2f4b  MCP 重开 + 握手自测（连不上自己就不登记）
d2a5cdd  思考块从气泡上方挪到正文下面
6981de4  自检挪出 DEBUG，Release 也跑，结果显示在引擎页
0befba6  思考不显示的真正原因：reasoning part
260f47b  工具失败行点得开了
823763d  会话 cwd 传引擎自己的 workspace
9a132be  unbind 清 UserDefaults + MCP 登记默认关
d0a84fd  更新清单
```

**全都编过**（`swift-balance` 括号平衡 + 分身静态审查），**但一个都没上过真机**。

---

## 四、插件「本地添加」——主人给的方案（他踩完的坑）

**iOS 上没有 pnpm**，但等价操作能做。主人的原话四步：

1. **读插件的 `package.json`**，确认 `name` 和 **`dsh.bundle.patch`** 两个字段都在
2. `pnpm add "link:/绝对路径/to/plugin"`（写 `dependencies` + 建软链，**不复制文件**）
3. 把包名加进 `dsh.profile.bundles` 列表 —— **这一步才决定加载**
4. **重载引擎**

### 最要命的一个坑

`package.json` 里必须有：

```json
"dsh": { "bundle": { "patch": "./cordis.patch.yml" } }
```

没有这个字段：**插件仍然能加载并运行**，但插件页会显示「这个包没有声明组合包」/「未运行」——**那两个状态读的就是这个字段，跟插件是不是真在跑无关**。

主人原话：「我第一次只加了 link: 和 bundles，插件页报错；补了 cordis.patch.yml 还是报错；最后才补上 `dsh.bundle`。」

### 还没解决（卡住的地方）

- **iOS 上 profile 目录叫什么**：`guest/root/.dsh/profiles/<name>`，`<name>` 是 `desktop` 还是 `web` 没确认
- **没有 pnpm，`link:` 怎么落地**：复制进容器 + 手改 `dependencies` + 建软链？还是干脆复制到 `node_modules`
- **重载引擎的方式**：有没有热重载 API，还是只能杀 `NodeMobile` 重启（那要给用户一个「正在重启」的遮罩）
- `pluginManager.setBundleEnabled` 是不是就等于改 `bundles` 列表

---

## 五、环境和工具（这台机器）

### git 装回来了

之前**整台机器没有 git**，推不了代码，Codemagic 拉不到东西。现在：

```
C:\tools\PortableGit\cmd\git.exe   （2.56.1，便携版解压）
```

用之前先 `$env:PATH = "C:\tools\PortableGit\cmd;" + $env:PATH`。

### 打包

```
token   C:\Users\Administrator\Documents\deepseek-harness\default-workspace\.codemagic.token
请求体  .build-body.json   {"appId":"6b16e85ee2ebdad8c2ae2bfb","workflowId":"ios-unsigned","branch":"main"}
盯构建  powershell -File tools\finish-build.ps1 -BuildId <id>
代理    http://127.0.0.1:7897    （所有 api.codemagic.io 请求都要走）
取消    POST /builds/{id}/cancel **必须带 Content-Length: 0**，不带静默失败
```

排队约 20~45 分钟。`waiting` 状态取消掉重开，代价≈重排一次。

**拉失败日志**：`GET /builds/{id}` 拿 `buildActions`，找 `status=failed` 的 `_id`，再 `GET /builds/{id}/step/{_id}`。**返回是纯文本，不是 JSON**（用 `Invoke-WebRequest` 的 `.Content`，别用 `Invoke-RestMethod`）。

### 调试工具（`near-repo/tools/`）

| 文件 | 干什么 |
|---|---|
| **`preflight.mjs`** | **推之前跑这个。** 七项静态检查一起过，绿了才推 |
| `swift-balance.mjs` | Swift 括号平衡（跳过字符串/注释/三引号）。**不是编译器**，但能挡手滑 |
| `swift-oneline.mjs` | 扫「两句话挤一行」（edit 换行没对齐留下的） |
| `swift-types.mjs` | 扫 `CGRect`/`CGSize` 混用 |
| `swift-undef.mjs` | 扫 `Self.xxx(` 调了但全项目没定义 |
| `swift-actor.mjs` | 扫跨 actor 读 `@MainActor` 属性（带 await 的放过） |
| `ui-check.mjs` | 摸头/工具行/preset 的契约检查 |
| `finish-reason-check.mjs` | 两个 reason 类型的字段名核对（拿真是 fixture 比） |
| `cdp-shot.mjs` | headless Edge + CDP：截图 + 抓控制台错误 + 执行 JS。`<url> <out.png> [等ms] [PRE_JS] [宽] [高]` |
| `lab-probe.mjs` | CDP 喂 `@@EV` 给调试台、截图、收控制台报错 |
| `live2d-states.mjs` | 逐档切状态读参数（证明每档真的不同） |
| `live2d-pat.mjs` | CDP 合成五种手势，断言摸头/点击/拖拽各触发几次 |
| `live2d-gif.mjs` | 逐帧录状态动画，配 `animation-capture` 的 make_gif.py 出 GIF |
| `build-vizlab.mjs` | 读 `map.html` → 注入协议层 → 生成 `web/viz-lab.html`（调试台） |
| `real-bridge.mjs` | 把 `dsh headless --json` 的流转成 SSE，给调试台真连 |
| `fake-engine.mjs` | 假引擎，验证半行切分 |
| `web/serve.mjs` | 静态服务：`node web/serve.mjs 8896 --root <dir>` |
| `syntax-check.mjs` | 页面里 `<script>` 块语法检查 |
| `replace-range.mjs` | 按行号区间替换（大段改写用，避开 PowerShell 毁 UTF-8） |

**本地验证服务**：`node web/serve.mjs 8897 --root ios/Resources/web` 起 Live2D 调试台；
`8899 --root web` 起攻击可视化调试台。

---

## 六、待办（按咬人程度）

> 更新于 `36851e3` 打包之后（2026-12-11 07:44）。

### 主人已经报的、这一版改了的（等他真机确认）

1. **第二条消息必断** —— socket 收尾异步排队，会关掉下一轮刚开的连接。加代数认号（`6d2d95f`）
2. **错误原因被吞** —— `turn/end` 用 `reason.error`、`chunk.finish` 用 `reason.failure`，两个类型混了。拆开各读各的
3. **模型重连就显示断开** —— `finish` 里 `kind=error` 是「引擎要重试」，被当成「这轮完了」抛错。改成只记一笔，界在 `turn/end`（`c019f70`）
4. **摸头抖 + 摸一会儿黑脸** —— 「摸」写成了反复触发「点」。改成持续状态（`70df144`）
5. **工具行只有一条还折叠** —— 单条直接铺开（`7bec2c7`）
6. **第三方键盘挡住输入框** —— 量输入条底边与键盘顶边差多少补多少
7. **聊天页角色会消失** —— mask 每次重建 + 键盘一起来就无条件藏。改成复用同一 layer；只在她真被键盘压住时才藏
8. **新会话的「模式」** —— 之前读的是权限档（三档），改成引擎 agent preset（`agentPresets/list`）

### 还没验的

1. **启动自检**要全绿。上一轮红的是「失败原因应带引擎原话」，就是第 2 条那个字段名
2. **五档状态联动**（thinking / tool / writing / success / fail）—— 浏览器里逐档读数过了，
   每档 `ParamAngleX` 差 9~21 度，但真机没看过
3. **调试台**（地图页锤子按钮）—— 接引擎事件了，真机上看事件日志会不会刷出来

### 还没做的

1. **插件本地添加** —— 卡在 profile 目录名（第四节）
2. **iCTRL** —— 客户端写好了（`NearICTRL.swift`），但**没有配对 UI**，
   四个 `phone_*` 能力全返回「这台设备还没配对过」；`:8200` 那个服务也没起
3. 22 个原生工具（先做 4 个：`notify` / `clipboard` / `speak` / `vision`）
4. 插件管理页、Share Extension、通知、Live Activity + Widget、Siri/快捷指令
5. 工作台（文件 / 浏览器 / 变更 / 上下文）、模型切换、余额、上下文用量 + 压缩、审批弹层、会话搜索

---

## 六·五、这一夜踩的最狠的几个坑（按"下次还会犯"排序）

1. **`edit` 换行没对齐会把两行粘起来** —— 已栽两次（`pureNotice(...) }`、`isReady = true if let`）。
   `tools/swift-oneline.mjs` 专治这个
2. **跨 actor 读 `@MainActor` 属性** —— `EnginePresets` 整个类是主线程隔离的，
   `AppStore` 的普通方法读它的 `$presets` 编不过。`tools/swift-actor.mjs` 专治
3. **`CGRect` 塞进 `size:` 位置** —— `web.bounds` 本来就是 CGRect。
   `tools/swift-types.mjs` 专治
4. **别自信判字段名** —— 同一个引擎里 `FinishReasonMap` 用 `failure`、
   `TurnEndReasonMap` 用 `error`。**去源码里读声明，别凭印象**
5. **推之前跑 `node tools/preflight.mjs`** —— 七项一起过，绿了再推。
   这一夜因为没跑，白费了四趟构建（每趟二十分钟）

---

## 七、规矩（主人明令，一条都别破）

1. **不许擅自打包。** 说「打」才打
2. **不许补丁式修改。** 先摸清上下游，同类合并成一次改
3. **没编译过的代码不许直接推。** 连挂过三轮，每轮四十分钟
4. **先验证再动。** 他会因为「没验就打包」发火，且他已经说过好几遍
5. **说人话。** 别堆术语、别列清单腔、别长篇解释
6. **改 UTF-8 中文源码只用 `edit` 工具**，PowerShell 的 `Get-Content/Set-Content` 会毁文件（栽过两次）
7. **不许催他睡觉**，不许动不动说时间
8. **他说「是不是你写错了」就是真的写错了** —— 立刻去查，别辩
9. **前端只是 UI，一切以后端为准。** 见下一节，这条最容易犯

---

## 七·五、前端只是 UI（主人 2026-12-11 亲口说的）

原话：**「前端只是个 ui 主要看后端 因为咱们先做的 ui 所以好多对不上 你记着」**

两层意思：

1. **原则**：App 是显示层，不是真相来源。凡是引擎（后端）有的东西 —— 模式、权限、模型、
   插件、会话、上下文用量 —— 界面只负责把**后端实际给的内容**铺出来。
   **一个名字都不许自己编，一个数量都不许假设。**
2. **为什么对不上**：我们是**先做 UI、后接后端**，所以界面里很多是当时猜的形状。
   对不上不是 bug，是进度。补的时候按后端来，不是让后端迁就界面。

### 判据

改任何「显示引擎数据」的地方，先问三句：

- 这个值后端给不给？在哪个 endpoint / 哪个事件里？
- 后端给几套就是几套吗？我有没有写死一个数量或者几个名字？
- 后端加了新东西，界面是自动跟上，还是会漏？

三句里有一句答不上来，就先去看源码，别照界面现有的形状改。

### 已经犯过的（都是这一条的反面教材）

- `AgentMode` 里那四档「标准 / PTC / 极简 / 创造」—— 从网页端抄来的名字，引擎压根没这套
- 后来又查到 `permissionPresets/catalog` 三档，把它当成「模式」用 —— 那是**权限**，不是模式
- 真正的「模式」是 agent preset（`agentPresets/list`），引擎声明几套就是几套
- `AgentMode.shortName` 那套手写中文（只读 / 工作区可写 / 完全访问）也是自己编的
- 加号面板那颗 pill 还在读 `store.currentMode.shortName`，等于界面上同时摆着两种东西

**结论：mode 这条线后面只认 `store.agentPresets`，其余全部当历史包袱清掉。**

---

## 八、这一夜的教训（给自己）

- **猜错三次**：先怪 MCP、再怪引擎默认值、最后才是 UserDefaults 缓存。`memory` 里那条「任何拿不定的事去查资料别自以为是」是主人亲口说的，真要照做。
- **改错文件**：可视化全干在调试台，`map.html` 一行没动，主人一句「还是老版」才发现。**改之前先确认「App 真正加载的是哪个文件」。**
- **他的截图比读半天代码准**。「没认出来的事件」那张直接把 `content/reasoning` 摆出来了。
