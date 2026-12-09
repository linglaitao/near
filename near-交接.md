# near 交接卡

> 写给下一个接手的人（也是写给压缩上下文之后的我）。先读这一页，再动手。
> 配套两份：`已知问题.md`（21 条坑，带根因）、`引擎接口地图.md`（实测过的协议）。

---

## 一、现在在哪

| 项 | 值 |
|---|---|
| 已打包的版本 | `c8dd06f`（2026-12-10 02:24，93.63 MB） |
| 已推未打包 | `5d9c7f3`（会话创建不再传宿主 cwd + 错误带 code） |
| **未提交的改动** | `NearMCPServer.swift`（新）、`Live2DBridge` / `MapBridge` / `AppStore` 各加 `static weak var shared` |
| 主机上主人装的 | `c8dd06f`（他能自己看重：设置 → 引擎 → 构建） |

**手上悬着的活**：live2d / 攻击可视化的 MCP 桥接。代码骨架写完了，**一行没编译过，也没提交**。主人叫停，等他说动手再继续。

---

## 二、这一夜修了什么（14 个提交，全部已进 `c8dd06f`）

按"会不会咬人"排：

1. **卡死**（`89037e6`）正文分片攒 80ms 批量刷。原来每片都整屏重绘，`RichText` 每次求值都要重新解析整段 markdown，一条长回复几百轮，主线程饱和
2. **开新会话闪退**（`76ea0ba`）清 `items` 时没清残留的审批/提问卡，卡片渲染时取空数组 `[0]`
3. **输入一个词回车就崩**（`c8dd06f`）`handleDebugCommand` 里 `parts[1]` 没边界
4. **发图就断 / 发几张闪退**（`10634b4`）发前压到长边 1280、JPEG 0.72
5. **气泡满宽**（`b926ead` + `c1d6009`）`RichText` 里那句 `.frame(maxWidth: .infinity)` 是元凶；上限放 82%
6. **角色层级**（`c1d6009`）统一浮最上层（zIndex 3）
7. **AI 回复套白卡片**（`c1d6009`）背景改透明，markdown/表格/代码块不动
8. **工具铺满屏**（`dd0eaf8`）收组成折叠，工具名说人话
9. **工具看不到详情**（`419cfa4` → `f73497f` → `d084dbd`）独立面板，三块（工作目录 / 命令 / 结果），错误换色，超 8 行折叠
10. **思考看不到全文**（`24b61d7`）点「想过 N 字」弹面板

---

## 三、架构：设置项归谁管

> **引擎相关的值不许有本地副本；App 偏好不许发往引擎。**

| 归属 | 内容 | 存哪 | 谁说了算 |
|---|---|---|---|
| **引擎** | model / thinking / accessMode / 插件 / 记忆 / 权限 | 引擎 | 引擎（订阅回读） |
| **App** | Live2D 模型、大小、透明度、位置、角色、主题、触感、语言 | 本地 UserDefaults | 本地（立即生效） |

**判据**：这个值换个手机、换个引擎，它还该在吗？该在 → 本地；不该在 → 引擎。

主人这轮又加了一条更狠的：
> **「什么都是按后端来，前端是显示和分发指令。」**

意思是前端不许自己攒真相。已经交了：`items` 由 `EngineEventReducer` 产出、`busy/stateKey/elapsed` 由引擎事件推、`sessionId` 只认引擎、`history` 数组删了。
**还没交的**：前端仍有十来处自己攒的（`optimistic`、`unknownEvents` 镜像、`backgroundTasks` 计数等），见 `已知问题.md` 的 E 组。

---

## 四、三个必须知道的文件

1. **`引擎接口地图.md`** —— Typert RPC 协议、`settings` 读写、两条 waterfall（审批 / `ask_user_question`）、`$events` 帧形状、隔离实例怎么起。**全部实测过**，不是猜的
2. **`已知问题.md`** —— 21 条坑，分 A~F 六类，每条带现象/根因/修法/状态
3. **`更新清单.md`** —— 每次改完追加一条（最新在最上面），标 commit 短 hash + 是否打包

---

## 五、这一夜新踩的坑（省时间）

| 坑 | 教训 |
|---|---|
| **在 `session/create` 里传宿主机 cwd** | 引擎是虚拟文件系统，认它自己视角的 `/root/workspace`。传 iOS 绝对路径 → 会话建不出来 → 表现成「断了：服务器发出错误的响应」，而且**引擎网页端连用户那句话都看不到**。工作目录交给引擎默认，要换走 `working_directory` 工具 |
| **虚拟 shell 只认两个沙箱档** | `read-only` / `workspace-write`。`danger-full-access` 它直接不接。代码在 `runtime/ohos/process/runtime.mjs` 的 `prepare()` |
| **那句「工作目录不在授权工作区内」是 JS 抛的** | 不在 Go 二进制里。`runtime/ohos/process/runtime.mjs` 里有两处 `EACCES`，nearai 那份清单把它归给 Go 是错的 |
| **`@Published private(set) var x: [K:V] = []`** | 要写 `= [:]`，`[]` 会让类型推断失败，然后连带报一堆"setter unavailable" |
| **给整个类挂 `@MainActor`** | 会连带一大片（视图、Task 上下文、Combine sink）。只给需要的方法挂，sink 里用 `Task { @MainActor in }` 跳 |
| **enum case 关联值不能有默认值** | 想给 `readonly(value:desc:)` 加默认参数糊过去？Swift 不支持，会引入新错 |
| **`RichText` 里 `.frame(maxWidth: .infinity)`** | 会让任何长度的文本撑满可用宽度。短消息气泡变一整条就是它 |
| **`UITextView` + `isScrollEnabled = true`** | 在 SwiftUI 里没有固有高度，算成 0 → 整页空白。选择文本那页改用纯 SwiftUI `Text` + `.textSelection(.enabled)` |
| **Combine 的 `sink` 闭包不是 MainActor** | `.receive(on: RunLoop.main)` 只保证跑在主线程，编译器不认。要访问 `@MainActor` 的东西得自己跳 |
| **`finish-build.ps1` 拿不到失败日志** | 要从 `/builds/{id}` 里取 failed 那步的 `_id`，拼 `/step/{_id}` 拉 |
| **Codemagic 取消构建** | `POST /builds/{id}/cancel` **必须带 `Content-Length: 0`**，不带就静默失败 |

---

## 六、引擎那边的硬限制（App 补不了）

- **`workflow` 完全不可用**：iOS 这个 Node 没编 WASM
- **`glob` 的 `**` / `{}` 用不了**：靠 spawn ripgrep，iOS 沙盒起不来
- **插件市场装不上**：`ERR_OHOS_PLUGIN_PACKAGE: which-command: archive manifest differs from locked bin`。包其实已经在 `runtime.zip` 的 `node_modules` 里，但**没有被 profile 登记**，`setBundleEnabled` 不一定认
- **会话级换权限做不到**：引擎只暴露 `permissionPresets/catalog`，没有给单条会话换档的 Remote
- **guest Linux 没装**：`runtime/ios/guest/` 有 bootstrap，但要 `root/data`、`meta.db`、`installed.json`（version 3.24.4 + 固定 SHA256），App 里没有安装入口

---

## 七、引擎可用的接口（这次摸到的）

```
pluginManager    listBundles / listPlugins / setBundleEnabled / setPluginEnabled /
                 installBundle / readBundleDetail / registries / inspect / listVersions
settings         describe / update / replace / mutate / openSettingsDocument
permissionPresets catalog
session          list / create / prompt / cancel / events / page / observeEvent / modelCatalog / projections
mcp-manager      servers（settings 里的一个域，dict）
文件沙箱         只有 read-only / workspace-write 两档
```

MCP 客户端是**官方 SDK** 的 `StreamableHTTPClientTransport` → 想给 AI 加能力，
就在 App 里起个标准 MCP server（`streamable-http`），登记到 `mcp-manager.servers`。

---

## 八、规矩（主人明令）

1. **不许擅自打包。** 明确说了"打"才打
2. **不许补丁式修改。** 先摸清上下游，同类的合并成一次改。已经栽过：修 EACCES 修出「会话建不出来」
3. **没编译过的代码不许直接推。** 今晚因此连挂三轮编译，每轮排队四十分钟
4. **不许说"应该没问题"。** 分成「实测过」和「推断未验证」两块说
5. **每次改完往 `更新清单.md` 追加一条**
6. **改 UTF-8 中文源码一律用 `edit` 工具**，绝不用 PowerShell 的 `Get-Content/Set-Content`（已栽两次，只能回滚）
7. **不许动不动说时间/催睡觉。** 主人烦这个（我还算错过一次钟点，被骂）

---

## 九、常用路径

```
仓库      C:\Users\Administrator\Documents\deepseek-harness\default-workspace\near-repo
git       ...\default-workspace\tools\git\cmd\git.exe
node      C:\nodejs\node.exe
python    C:\Users\Administrator\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe
token     ...\default-workspace\.codemagic.token
构建      POST https://api.codemagic.io/builds
          {"appId":"6b16e85ee2ebdad8c2ae2bfb","workflowId":"ios-unsigned","branch":"main"}
          走代理 -x http://127.0.0.1:7897
盯梢      powershell -File tools\finish-build.ps1 -BuildId <id> -MaxMinutes 180
语法自检  node tools\swift-balance.js <文件绝对路径>   ← 不传参数等于空跑
隔离引擎  _dshprobe/ 下有 probe-rpc.cjs / probe-settings.cjs / probe-events.cjs
          起法见 `引擎接口地图.md` 第三节
```

`swift-balance.js` 只查括号和字符串平衡，**不是编译器**。真正的类型检查只有在 Codemagic 那台 Mac 上能做。
