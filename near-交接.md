# near 交接卡

> 写给下一个接手的人（也是写给三天后的我）。先读这一页，再动手。

---

## 现在在哪

**能用的**：本机引擎能起来、能聊、工具调用有卡片、图片真发得出去、markdown 表格真渲染、会话列表读引擎。

**代价**：工具那一半是废的（bash/glob/grep 全是虚拟桩），因为 iOS 分支没有真 Linux。

---

## 架构：设置项归谁管（最容易重蹈覆辙的一条）

不是"有两套主人"，是**设置页里的每个值都有一个明确的归属方**：

> **引擎相关的值不许有本地副本；App 偏好不许发往引擎。**

| 归属 | 内容 | 存哪 | 谁说了算 |
|---|---|---|---|
| **引擎** | model / thinking / accessMode / 插件 / 记忆 / 权限 | 引擎 | 引擎（订阅回读） |
| **App** | Live2D 模型、大小、透明度、位置、角色、主题、触感、语言 | 本地 UserDefaults | 本地（立即生效） |

**判据一句话**：这个值，换个手机、换个引擎，它还该在吗？
- 该在（模型、字号、角色）→ **本地**
- 不该在（当前用哪个模型、权限开没开）→ **引擎**

设置页要物理隔开：「引擎」组和「外观 / 角色」组用不同 section header。
每个设置项在代码里标 `SettingSource`（`.engine` / `.local`），防止半年后自己把本地偏好接进引擎接口。

**Live2D 表情**是特例：可以由引擎事件驱动（`tool.call.started` → 切"思考"表情），但**表情选择本身是本地状态**，不能写进 session。

---

## 已经打通的链路

| 功能 | 怎么走的 | 关键位置 |
|---|---|---|
| 对话 | Typert RPC：`POST /api/session/prompt` + WebSocket `/api/remote.mux` | `EngineChatService.swift` |
| 认证 | `GET /connect?token=…&interactions=answer` → 302 + HttpOnly cookie | 同上 |
| 工具卡片 | `tool/call`（running）/ `tool/result`（done/failed），同 callId 认领替换 | `EngineChatService.onTool` → `AppStore` |
| 图片 | `session/prompt` 的 `content` 里 `{"type":"image","mediaType","data":base64}`；mediaType 必须按魔数判断，不符会被 `IMAGE_TYPE_MISMATCH` 拒 | `EngineImage.from(data:name:)` |
| 会话列表 | `POST /api/session/list`，标题在 `projections.values.title`（没标题时**键不存在**） | `EngineState.swift` |
| 表格 | 按行切块，表格行单独渲染（3 列内格子、4 列以上退化成一行一条） | `ChatView.RichText` |

**引擎那侧的关键参数**（`NearEngine.swift`）：

```
support/runtime/tree/         runtime_root（RuntimeInstaller 解包到 tree/）
support/linux/                linux，必须和 runtime、guest 互不包含
support/guest/root/           guest_root
support/guest/root/{.dsh,.agents,workspace}   这四条必须真实存在
env 只传 TZ + DEEPSEEK_API_KEY
  HOME/TMPDIR/DSH_HOME/DSH_AGENTS_HOME 在 ProtectedEnv 里，传进去直接抛错
```

---

## 没做的（按优先级）

1. **设置项归属改造** —— model / thinking / accessMode 三个开关现在还是**本地状态**，点了没往引擎发，是"死开关"。要做成：读引擎 → 显示 → 改的时候发命令 → 回读
2. **审批弹窗** —— 引擎遇到确认就永久卡住，体验上像死机。必须做
3. **未知事件不丢** —— `EngineChatService` 里 `default: continue` 把不认识的事件扔了，调试时完全看不到缺口
4. **连接态** —— 没有 `connected / reconnecting / offline`，断线了 UI 还一副能用的样子
5. **会话历史** —— 点列表只钉了 `store.sessionId`，看不到历史消息（要 `session/observeEvent` 订阅 + `session/events` 分页）
6. **列表不自动刷新** —— 没订阅，只在进页面时拉一次
7. **模型清单** —— `refreshModels()` 是空壳，endpoint 未确认
8. **置顶失效** —— 本地 `SessionStore` 按本地 sid 存，跟引擎 `sessionId` 对不上
9. **guest（真 Linux）** —— `runtime/ios/guest/` 有 29 个文件，但缺 rootfs 和 App 里的安装入口。装上 bash/glob/grep 才真能用
10. **本地装插件** —— `dsh plugin` 转发 pnpm，iOS 上 fork 不了子进程

---

## 踩过的坑（省时间）

| 坑 | 教训 |
|---|---|
| **改 UTF-8 中文源码用 PowerShell 文本替换** | 5.1 默认按 GBK 读，中文变乱码、换行被吃。已经栽两次（`AppStore.swift`、`EngineChatService.swift`），只能回滚。**一律用 edit 工具** |
| `Text(...)` 链上 `.foregroundStyle` 后接 `.tracking`/`.lineSpacing` | 这两个只有 `Text` 有，会把 `foregroundStyle` 逼到 iOS 17 重载 → 编译失败 |
| `CodingKeys` 留只给解码用的 `case` | 要求能对上存储属性，计算属性不行，`Encodable` 合成直接被拒 |
| `WKOpenPanelParameters` / `runOpenPanelWith` | **iOS 18.4 才有**，部署 16.0 写了就挂。iOS 上 `<input type=file>` 本来就走系统默认 |
| WebSocket 发 binary | 引擎 `close(1003, "text messages required")`，必须 `.string` |
| `core.getParameterIndex(不存在的名字)` | **不返回 -1**，会临时分配一个恒 0 的影子槽，写进去不报错也不生效 |
| `getParameterValueById` 传索引 | 只认参数名，传索引每次返回 0 —— 我拿假数据改了三轮跟手 |
| `beforeModelUpdate` 事件 | 真机 WKWebView 上可能不发；补写参数不能只挂这一条 |
| `tools/swift-balance.js` | 开头是 `process.argv.slice(2)`，**不传参数等于空跑**，一直 exit 0 |
| 多分身同仓库 | 各自只 `git add` 自己的文件，绝不 `git add -A` |

---

## 常用路径

```
仓库      C:\Users\Administrator\Documents\deepseek-harness\default-workspace\near-repo
git       ...\default-workspace\tools\git\cmd\git.exe
node      C:\nodejs\node.exe
python    C:\Users\Administrator\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe
token     ...\default-workspace\.codemagic.token
buildId   ...\default-workspace\.codemagic.buildid
盯梢      powershell -File tools\finish-build.ps1 -BuildId <id> -MaxMinutes 90
构建      POST https://api.codemagic.io/builds
          {"appId":"6b16e85ee2ebdad8c2ae2bfb","workflowId":"ios-unsigned","branch":"main"}
          走代理 -x http://127.0.0.1:7897
调试网页  https://raw.githack.com/linglaitao/near/<commit>/ios/Resources/web/live2d.html?c=big&debug=1
          （本地也可：near-repo/ios/Resources/web 下起 http.server 8899）
探针      tools/param-probe.js（读参数值）、tools/gaze-probe.js（截图对比）
```

**规矩：不许擅自打包。** 打完必须核对 build 记录里的 commit hash 和 ipa 一起报。
**每次改完往 `更新清单.md` 追加一条**（最新在最上面，标 commit 短 hash + 是否打包）。
