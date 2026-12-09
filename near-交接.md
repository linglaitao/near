# near 交接卡

> 最近一次更新：`158915f` 这一轮。下次开工先看「现在在哪」和「下一步」两节。

---

## 现在在哪

**本机引擎跑通了。** 三道门全过，设置 → 引擎显示绿色「跑着」，`Node 24.22.1`，
接口 `http://127.0.0.1:<port>`（端口每次随机）。

三道门依次是（`host_core.cpp` 的 `Host::Start`，顺序检查，一次只报一条）：

1. `Relocation requires the fixed iOS guest layout`
   → guest 必须是 `guest/root/{.dsh,.agents,workspace}`，HOME 以 `/root` 结尾，DSH_HOME 正好 `$HOME/.dsh`
2. `Linux data must not be redirected by symlinks`
   → linux 目录的 realpath 必须等于字面值（iOS 沙盒 `/var` → `/private/var`，要用 POSIX `realpath`）
3. `Linux data must be separate from the runtime and host workspace`
   → linux 目录要和 `runtime_root`、`guest_root` **互不包含**（互相 hasPrefix 都不行）

外加一条容易漏的：`$HOME/.agents` 必须存在（和 `.dsh`、`workspace` 一起查四条 layout 路径）；
`env` 里**不能**传 `HOME` / `TMPDIR` / `DSH_HOME` / `DSH_AGENTS_HOME` —— 它们在 `ProtectedEnv()` 里，
传进去直接抛 `ERR_OHOS_HOST_ENV`，这四样宿主自己按 `guest_root` 和 `cache_dir` 算。

当前布局（`NearEngine.swift`）：

```
support/runtime/tree/      ← runtime_root（RuntimeInstaller 解包到 tree/）
support/linux/             ← linux，跟 guest 平级，互不包含
support/cache/             ← 宿主自己会拆 ohos-process 和 node-compile-cache
support/guest/root/        ← guest_root 下面这四样必须真实存在
support/guest/root/.dsh/
support/guest/root/.agents/
support/guest/root/workspace/
```

---

## 这轮改了什么（`158915f`）

| 文件 | 改动 |
|---|---|
| `EngineWebView.swift` | **整个重写**。token 拼进 URL query（`dsh web` 认这个，它回 303 + `dsh-auth-*` HttpOnly cookie，之后全靠 cookie）；左上角返回玻璃圆；顶部细进度条；失败卡片 + 重试；`window.open`/`target=_blank` 在当前层打开 |
| `ChatView.swift` | 跟手改走 `simultaneousGesture`；`bridge.web` 每次 `updateUIView` 重钉；toast 圆脸形态下落圆下面；消息区底部让出 `composerGap`；ScrollView 淡出从 78% 推到 95% |
| `Live2DView.swift` | 补圆角改成按「尺寸/形态变没变」触发 + 代数作废旧排程 |
| `Models.swift` | `offsetY` 拆成 `offsetYBig`/`offsetYSmall`；`CharacterSettings` 手写 `CodingKeys` + `init(from:)` 逐字段兜底 |
| `AppStore.swift` | `showCharacter` 开关（独立 UserDefaults key）；`role` 落盘防抖 300ms |
| `CharacterSettingsPage.swift` | 「显示角色」开关行；推配置防抖 120ms；删掉假的「记住上次」 |
| `RootView.swift` | `onChange(of: tab)` 里改 tab 改成下一轮再改 |

---

## 下一步（重要）

**主人要的是：原生聊天页真的跟引擎说话。网页端只用来显示那些插件设置。**

现状：`ChatService` 是标准 OpenAI `/chat/completions` 客户端，引擎对外是 **Typert RPC**
（`/api` + InvocationDescriptor + codec + SSE），两边对不上。

已经确认的事实：

- 引擎跑的是 `dsh web`，**没有** OpenAI 兼容端点
- `dsh-acp` / `dsh-acp-app` 存在，但 ACP 走 **stdio**，而 `host_core.cpp` 里 `web` 是硬编码的，
  iOS 上起不了第二个 profile
- 认证 = URL 带 token 换 cookie（已验证），之后带 cookie 访问
- `GET /api` 是 404，真实 RPC 路径藏在打包后的前端里，`index.html` 一次 preload 五十多个插件模块
- 前端金矿：`dsh-api-gateway/lib/client.browser.js`(84KB)、`dsh-client-connection`、
  `dsh-api-session-controller/lib/types/*`（`session/prompt` 在这）

两条候选路线：
- **稳的**：App 里藏一个不可见的 WKWebView 加载引擎页面，在**页面上下文里**发 fetch ——
  cookie、Origin fence 全自动带，省掉整个传输层
- **干净的**：Swift 里写最小 RPC 客户端，复刻 descriptor + codec + SSE

---

## 踩过的坑（省点时间）

| 坑 | 教训 |
|---|---|
| `Text(...)` 链上 `.foregroundStyle` 后面还挂着 `.tracking`/`.lineSpacing` | 这两个只有 `Text` 有，逼得 `foregroundStyle` 只能选 iOS 17 那个重载 → 必挂。修饰符顺序要让它落到链尾 |
| `CodingKeys` 里留一个只给解码用的 `case` | 会要求能对上一条**存储属性**，计算属性不行，`Encodable` 合成直接被拒 |
| `WKOpenPanelParameters` / `runOpenPanelWith` | **iOS 18.4 才有**。部署 16.0 写了就挂。iOS 上 `<input type=file>` 本来就走系统默认面板 |
| `tools/swift-balance.js` | 开头是 `process.argv.slice(2)`，**不传参数等于空跑**，一直 exit 0。必须 `@files` 传进去 |
| `1.0` 的判断 | 没有设备就别说「应该没问题」。分开写「验过的」和「从代码推的」 |
| 构建 | 修完 bug 不验就打包等于空转。**打完包必须核对 build 记录里的 commit hash** |
| `dsh web` 的 token | 在 URL 上，不在请求头。头部那份是给个别路由兜底的 |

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
构建      POST https://api.codemagic.io/builds  {"appId":"6b16e85ee2ebdad8c2ae2bfb","workflowId":"ios-unsigned","branch":"main"}
          走代理 -x http://127.0.0.1:7897
dsh 源码  ...\default-workspace\_dshgo-full\dsh-Go-main
引擎解包  ...\default-workspace\_dshrun\files（本机跑引擎用 _dshprobe 那套临时 HOME）
```

**规矩：不许擅自打包。** 打完要把 commit hash 和 ipa 一起报。
