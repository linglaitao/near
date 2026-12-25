# near · DSH × WorkBuddy 双框架协作系统 技术实施方案（v1）

> 状态：**只做了检查，没有改任何代码**。所有结论都来自实际检查（2026-12-23）。
> 待主人确认后再开工。

---

## 0. 实际检查到的事实（先摆证据）

### 0.1 near（iPhone App）

| 项 | 实情 | 证据 |
|---|---|---|
| 形态 | SwiftUI 原生 App，**内嵌 DSH 引擎**（NodeMobile，跑在手机里） | `ios/Near/NearEngine.swift`、`EngineChatService.swift` |
| 与引擎的通道 | 本地 HTTP：`/connect?token=…` 握手拿 HttpOnly cookie → `POST /api/<endpoint>`（Typert RPC），外加 WebSocket 订阅 | `EngineChatService.swift`、`EngineState.swift` |
| 已知 RPC | `session/prompt`、`session/follow`、`session/page`、`session/observeEvent`、`settings/update`、`job/list` 等 | `EngineChatService.swift`、`EngineHistory.swift` |
| 引擎插件面（已核对引擎包） | **有** `dsh-subagent`、`dsh-tool-subagent`、`dsh-workflow`、`dsh-tool-workflow`、`dsh-experimental-agent-team`、`dsh-jobs`、`dsh-schedule`、`dsh-mcp-client`、`dsh-compaction` 等（共 328 个 @deepseek-ai 包） | `ios/Resources/engine-runtime.zip` |
| near 自有能力 → 引擎 | App 内起了一个 **in-app MCP server**（streamable-http，`127.0.0.1:<port>/mcp`），登记进引擎 `mcp-manager.servers`（名字 `near-local`），引擎的 agent 能调 App 的 8 个工具 | `NearMCPServer.swift`、`NearMCPRegister.swift`、`NearAbility.swift` |
| 后台/任务 | `TaskDesk` 任务管理器、Live Activity、通知；24h 音频保活（`BackgroundKeeper`） | `TaskDesk.swift`、`BackgroundKeeper.swift` |

**边界**：near 的引擎在 iPhone 里，WorkBuddy / codebuddy CLI / dsh-wb 插件全在 Windows 这台上 —— 两边不在同一台机器、也不在同一进程。

### 0.2 DSH（Windows 这台）

| 项 | 实情 |
|---|---|
| 运行中 | DSH 桌面版（`127.0.0.1:38027`，需鉴权），本会话就跑在上面 |
| 现成插件 | `dsh-wb`（四个域 25 个工具）：**bridge** = headless `codebuddy -p` 遥控；**gui** = CDP 驱动 WorkBuddy 应用本体；**chat** = SSE 对话面板；**sync** = 记忆/技能同步 |
| 另有 | `dsh-connect-workbuddy`：把 WorkBuddy 的模型（含积分倍率）接进 DSH 的模型选择器（模型层，不是 agent 层） |
| 远程可达 | 文档写「dsh 可被手机远程访问（lan-gate + Tailscale）」；**这台机器当前没看到 Tailscale 进程，也没装 lan-gate 包** |

### 0.3 WorkBuddy

| 项 | 实情（实测） |
|---|---|
| 桌面 App | 在跑（`WorkBuddy-app.exe` 5.13.1，6 个进程），监听若干 127.0.0.1 端口（14600/14633/18488/39099/39140/41880/41909） | 
| CDP 调试口 | **没开**。`wb_gui_status` → `fetch failed`（9223 连不上）。`docs/gui.md` 写明：必须 `--remote-debugging-port=9223` 启动，且要先退干净（托盘也退） |
| codebuddy CLI | **在**：`C:\nodejs\node_modules\@tencent-ai\codebuddy-code\bin\codebuddy`，**v2.191.3** |
| CLI 关键参数（实测 `--help`） | `-p/--print`（非交互）、`--output-format text/json/stream-json`、`--input-format stream-json`、`--model`（`--help` 列的是旧表，没有 k3.2 —— WB 应用菜单里才有 `Kimi-K3.2-Flash`）、`--resume <sessionId>` / `--session-id`、`--mcp-config`、`--serve`（HTTP REST+SSE）、`--acp`（stdio ndjson）、`--max-turns`、`--permission-mode`、`--tools/--allowedTools/--disallowedTools`、`--add-dir`、`--json-schema` |
| CLI 当前登录态 | **未登录**：`-p` 实测返回 `Authentication required. Please use /login command to sign in to your account`；`~/.codebuddy/models.json` 也不存在 → headless 这条路**现在走不通**，要先 `codebuddy /login` 或在 models.json 配自己的 key |
| WorkBuddy 公开 HTTP API / Webhook | 没查到，不能假设有 |

### 0.4 一眼看穿的结论

1. **WorkBuddy 没有公开 API**。能走的两条：① headless `codebuddy -p`（要先登录）；② CDP 驱动 App 本体（要先带端口重启）。两条现在都是红灯，但都有明确解法。
2. **near 与 WorkBuddy 不同机**：Coordinator 要跨设备 → 必须在 Windows 这台上放一个**适配器服务**，near 走 HTTP 调它。
3. DSH 引擎本身的多 agent 能力（subagent / workflow / team / jobs / schedule / mcp-client）**已经很全**，不用再造。

---

## 1. 双框架协作架构（推荐）

```
 ┌────────────────────── iPhone · near ──────────────────────┐
 │  ChatView / TaskDesk                                       │
 │      │ 用户下任务（一句话）                                 │
 │      ▼                                                     │
 │  Coordinator.swift  (新)                                    │
 │    ├─ Planner      拆任务 → 子任务 + 依赖                   │
 │    ├─ TaskStore    持久化 JSON + 执行日志（可中断恢复）      │
 │    ├─ Dispatcher   ├─ DSH 路：EngineChatService RPC        │
 │    │               └─ WB  路：HTTP → WB Adapter（见下）     │
 │    ├─ Reviewer     交叉审查 / 冲突判定 / 复核               │
 │    └─ Aggregator   最终报告（一致 / 分歧 / 待验证）          │
 │      │                                                     │
 │      ▼ 内嵌 DSH 引擎（同机）                                │
 │  dsh-subagent / workflow / jobs …                          │
 └────────────────────┬───────────────────────────────────────┘
                      │ HTTP + JSON（Bearer token）
                      │ 局域网 / Tailscale / cloudflared 隧道
 ┌────────────────────▼──── Windows 这台 ─────────────────────┐
 │  WB Adapter（新，Node 单文件 ~300 行，127.0.0.1:17623）      │
 │    POST /v1/tasks            派活（spawn codebuddy -p）      │
 │    GET  /v1/tasks/{id}       状态/结构化结果                 │
 │    GET  /v1/tasks/{id}/events SSE 进度                      │
 │    POST /v1/tasks/{id}/cancel 取消（杀进程树）               │
 │    GET  /v1/health /v1/models                               │
 │         │                                                  │
 │         ├── A 路（主）：codebuddy -p --output-format stream-json
 │         └── B 路（备）：CDP 9223 驱动 WorkBuddy 应用本体     │
 └────────────────────────────────────────────────────────────┘
```

**为什么 Coordinator 放 near 而不是 Windows DSH**：
- 用户只向 near 下任务（需求原话），near 的「任务管理器」就是现成入口；
- near 调自家引擎零成本（已有 RPC），只有 WB 一侧要走网络；
- 日志、状态、恢复都在 App 里，和 TaskDesk 一套 UI 贯通。

（备选：Coordinator 做成 Windows DSH 的插件，near 只当遥控器 —— 需要 near→PC 的反向通道，pass。）

---

## 2. WorkBuddy 接入可行性

| 路 | 做法 | 现状 | 优点 | 缺点 |
|---|---|---|---|---|
| **A headless CLI（主）** | WB Adapter spawn `codebuddy -p --output-format stream-json --model <m> --max-turns N --permission-mode plan`，读 stdout 的 JSON 行；续同一会话用 `--resume <sessionId>` | **未登录**（`Authentication required`）→ 需主人先 `codebuddy /login`（或在 `~/.codebuddy/models.json` 配自己的 key，像文档里那样） | 结构干净、可并发、`--json-schema` 能强制结构化输出、可用 `--mcp-config` 让它接 MCP、可 `--add-dir` 指定目录 | 吃登录态额度；启动一次几秒；只读要显式限制 |
| **B CDP 驱动 App（备）** | 复用 `dsh-wb` gui 域的知识：`--remote-debugging-port=9223` 重启 WB → 受信任输入发消息 → 轮询界面读回复 | **9223 没开**（`wb_gui_status` fetch failed）；重启要退干净 | 用 WB 账号积分、在 WB 历史里留痕、用户看得到 | 轮询慢（~900ms）、UI 改版会碎、一次只能跑一段会话（单界面） |
| C 现成 dsh-wb 工具 | `wb_run_agent` 等 25 个工具 | 活在 **Windows DSH 会话**里，near 调不到 | 现成 | 对 near 不可达；其 headless 也依赖 A 的登录态 |

**结论**：做 **WB Adapter**，A 为主、B 为备（Adapter 内两套 driver，接口一致，切换靠 `mode` 字段）。绝不自造接口、不假装有 API。

**模型名**：**以 WorkBuddy 应用菜单为准**。主人截图里 WB 菜单有 `Kimi-K3.2-Flash`（0.10x，已选中），同菜单还有 `极致 1.00x / Hy4 0.29x / Hy4 flash 0x / DeepSeek-V4.1-Flash 0.11x / MiniMax-M4 / Qwen4-Max / MiniMax-M4-Highspeed / GLM-5.4`。
`codebuddy --help` 打出来的可选列表（`kimi-k3.1-pro / kimi-k3-1 / kimi-k2.8-preview …`）和 CLI 自带 `product.json`（只有 `kimi-k3 / kimi-k2.6`）都是**旧的**，没有 k3.2；`dsh-connect-workbuddy` 的模型目录是运行时从 WB 菜单动态读的，会包含 Kimi-K3.2-Flash。
→ Adapter 的 `/v1/models` **不硬编码**：走 GUI 路时从 WB 菜单读；走 CLI 路时试 `--model kimi-k3.2-flash`（服务端收不收待登录后实测），不行就回退 CLI 列表里的 `kimi-k3.1-pro`。

---

## 3. DSH 接入方案

- **派活**：新开一个独立 DSH 会话（或复用 `subagent`）→ `session/prompt` 发「任务书 + 只读约束 + 输出格式要求」→ `session/follow` 收流 → 结束时拿最终 assistant 文本。
- **结构化**：任务书末尾要求只回一个 JSON（finding 数组），App 侧解析（解析失败就落 raw 文本，不丢）。
- **不碰写操作**：默认在只读权限下发 prompt；要改代码必须过 near 的「用户批准」。
- **可选增强**：把 Coordinator 的几个工具（`coord_get_brief` / `coord_submit_report`）挂进 **in-app MCP server（near-local）** 或直接复用引擎已经有的 `subagent`/`workflow` 做 DSH 内的分步。
- **DSH 用哪台**：优先 **iPhone 里那个引擎**（同机、零网络）；Windows DSH 的会话不进这条链（除非以后要做远程入口）。

---

## 4. 通信协议（选定）

| 段 | 协议 | 说明 |
|---|---|---|
| near ⇄ Coordinator | 进程内（Swift 对象） | 不走网络 |
| Coordinator ⇄ DSH | 复用 `EngineChatService`（HTTP `/api/*` + WS） | 不新造通道 |
| Coordinator ⇄ WB Adapter | **HTTP + JSON**（Bearer token），可选 SSE 进度 | 最短、最稳；路由见 §1 图 |
| WB Adapter ⇄ codebuddy | **子进程 CLI（stdout stream-json）** | 本地，不经网 |
| WB（可选显式回调） | `--mcp-config` 挂 Coordinator MCP（`get_task_context` / `get_dsh_report` / `submit_review`） | **第二阶段再加**；第一阶段用「Coordinator 把 DSH 报告塞进 WB 下一轮 prompt」的轮次式即可 |
| 任务交换格式 | 统一 JSON（下 §5） | 双方看到的是同一份结构 |

**不做**：群聊机器人、无限对话。每一轮都有明确完成条件（见 §6）。

---

## 5. 统一任务数据结构

```json
{
  "task_id": "cd-20261223-0001",
  "parent_id": null,
  "task_type": "review_code | review_arch | scan | propose | question",
  "assigned_agent": "dsh | workbuddy | both",
  "task_status": "pending | planned | assigned | running | succeeded | failed | timeout | cancelled | awaiting_review | reviewed | conflict | resolved",
  "priority": "P0 | P1 | P2",
  "depends_on": ["cd-…"],
  "input_context": {
    "brief": "审查 near 的 Coordinator 相关改动",
    "scope": ["ios/Near/ChatView.swift", "ios/Near/EngineState.swift"],
    "artifacts": [{"kind": "diff", "ref": "…"}],
    "cache_key": "git:2936fe3:ios/Near"
  },
  "output_report": {
    "summary": "",
    "findings": [
      {"id": "F1", "fingerprint": "file:line:rule", "title": "", "severity": "high|medium|low",
       "file": "", "line": 0, "claim": "", "evidence": ""}
    ],
    "raw": ""
  },
  "evidence": ["log/….jsonl", "adb:…"],
  "assignee": {"dsh_session": "…", "wb_session": "…"},
  "attempts": 1, "max_attempts": 2,
  "timeout_s": 600,
  "created_at": "2026-12-23T20:00:00+08:00",
  "updated_at": "2026-12-23T20:00:05+08:00"
}
```

- 存哪：near 的 `Documents/coordinator/tasks/<task_id>.json` + `events.jsonl`（append-only）；`TaskStore` 启动时扫盘 → 中断恢复。
- 缓存：`cache_key`（commit + 范围）+ 文件 md5 清单，命中就不重复让两边读全项目。

---

## 6. 任务生命周期（状态机）

```
pending ──plan──▶ planned ──dispatch──▶ assigned ──▶ running
                                                   ├─▶ succeeded ─▶ awaiting_review
                                                   ├─▶ failed ──(attempts<max)──▶ assigned（重试）
                                                   ├─▶ timeout ──(可重试)──────▶ assigned
                                                   └─▶ cancelled（用户取消 / 上游取消）
awaiting_review ──review──▶ reviewed ──(无冲突)──▶ 汇总
                               └─(有冲突)──▶ conflict ──round2──▶ resolved / 人工裁决
```

- **并行**：`depends_on` 为空的子任务同时派（DSH 会话 + WB 任务各一条）。
- **依赖**：`depends_on` 全绿才 `assigned`。
- **超时**：Coordinator 单任务计时（默认 600s）；到点 → `timeout`，对 WB 调 `cancel`（杀进程树）、对 DSH 发 `session/cancel`（有则用，没有就放弃该 session 的 follow）。
- **重试**：`attempts < max_attempts`（默认 2）自动重派；记录 `last_error`。
- **取消**：用户点取消 → 当前所有 running 的子任务走 `cancel`；依赖它的转 `cancelled`。
- **中断恢复**：App 被杀后重启：`TaskStore` 扫盘，`running` 且 `updated_at` 超过租期（如 120s 无事件）→ 判 `timeout` 或续；WB 侧因为 Adapter 是独立进程，**任务还在跑** → near 重启后 `GET /v1/tasks/{id}` 接上（Adapter 按 task_id 存状态，不依赖 near 存活）。
- **状态同步**：每次状态变更写 `events.jsonl` 并（近实时）推 UI；SSE 可选（先 3s 轮询 `/v1/tasks/{id}` 够用）。

---

## 7. 交叉审查与冲突处理

1. **round 1（各干各的）**：DSH 与 WB 按同一任务书各自输出 findings（JSON）。
2. **归一化**：Coordinator 按 `fingerprint`（file:line:rule 或标题 hash）对齐两份 findings：
   - `both agree`：两边都有、严重级一致或接近 → 一致认可
   - `dsh_only` / `wb_only`：一边有 → 待验证（交给对方质证）
   - `disputed`：同一处、结论相反（一边说有问题一边说没问题）→ 冲突
3. **round 2（互相质证）**：把「对方的报告 + 要求：逐条给 accept/reject + 证据（文件行号/命令）」塞回**同一个 session**（DSH 用原会话，WB 用 `--resume <sessionId>`），各自输出 review 结果（JSON）。
4. **Collapse**：accept → 并入一致；reject 且给了证据 → 记为分歧；两边仍相反 → 标 **需人工裁决**。
5. **轮次上限 2**（round 1 + round 2 质证）；绝不无限对话。
6. **最终报告**（Aggregator）：
   - 双方一致认可的问题（按严重级排序）
   - 分歧项（各自理由 + 证据）
   - 待验证项（单边发现）
   - 优化建议及优先级
   - 汇总 top 结论

---

## 8. 权限与安全

- **默认只读**：
  - WB：`--permission-mode plan` / `--tools Read,Grep,Glob`（不写文件、不执行命令）
  - DSH：任务书明写「只审查、不改文件」，并走只读权限档
  - 任何写操作（改代码/删文件/跑脚本）→ 必须 near 弹窗「用户批准」
- **凭据隔离**：
  - WB 用它自己的登录态（codebuddy /login 或自己的 key），Adapter 不读不传 DSH 的 key
  - DSH 用引擎自己的 key，**不**把 key 写进任务书、日志
  - near ⇄ Adapter：随机 bearer token，near 存 Keychain，Adapter 存本地配置文件（权限 600）
- **网络**：Adapter 默认绑 `127.0.0.1`；跨机时只允许 Tailscale 网段（或 cloudflared 隧道），不直接暴露公网
- **审计**：Adapter 每次调用写 `adapter-log.jsonl`（task_id、命令行、退出码、耗时、token 用量）；near 侧 `events.jsonl`；密钥字段落地前脱敏
- **预算/限流**：`--max-turns`、`timeout_s`、单任务 token 上限、并发上限（默认 WB 1 并发、DSH 2 并发）
- **验证**：Adapter 的 `/v1/models`、`/v1/health` 只读检查；不伪造能力，不可用返回明确错误码

---

## 9. 开发工作量与风险

| 模块 | 估时 |
|---|---|
| WB Adapter（Node，含 job 表、取消、日志、token） | 0.5–1 天 |
| near `Coordinator.swift`（Planner/TaskStore/Dispatcher/Reviewer/Aggregator） | 2–3 天 |
| near UI（任务板 + 报告页 + 批准弹窗） | 1 天 |
| 交叉审查 + 冲突合并 + 端到端测试 | 1–2 天 |
| 合计（MVP：单任务、DSH+WB 各一份、汇总） | **约 2–3 天**；完整版（依赖/重试/恢复/并发）**4–6 天** |

**风险（按严重度）**
1. **codebuddy 未登录**（实测）：不解决 WB 什么都干不了 → 需主人先 `/login` 或配 key。
2. **iPhone→Windows 没通道**：这台没 Tailscale、没 lan-gate → 需要建：同 Wi-Fi 局域网 IP + token（最简）/ Tailscale / cloudflared。
3. **WB 模型名对不上**：CLI 列表没有 `kimi3.2`（有 kimi-k3.1-pro 等）→ 用 `/v1/models` 实际值。
4. **CDP 模式脆**：WB UI 更新就碎 → 只作备路。
5. **额度**：headless 走 codebuddy 登录态额度（WB 积分或自己的 key）；给 `--max-turns` 和时间上限兜底。
6. **重复读项目**：用 `cache_key` + 范围白名单，避免两边都读全仓。
7. **App 后台被杀**：靠 24h 静音保活 + TaskStore 恢复 + Adapter 独立存活（任务不丢）。

---

## 10. 分阶段实施计划

- **阶段 0 · 打通通道（半天）**：主人 `codebuddy /login`（或给 key）；决定 near↔PC 用哪种网络（局域网/Tailscale/cloudflared）；在 PC 上写 `wb-adapter.mjs` 并跑通一次 `codebuddy -p` 真任务。
- **阶段 1 · 最小可用（1 天）**：near 加 `Coordinator.swift`：任务结构 + TaskStore + Planner（固定模板：DSH 查代码 / WB 审架构）+ DSH 一路跑通（只 DSH）。
- **阶段 2 · 双路（1 天）**：接 WB Adapter：派活、轮询、超时、取消；两边都出报告。
- **阶段 3 · 交叉审查（1 天）**：round2 质证 + 冲突判定 + 最终报告。
- **阶段 4 · 健壮（1–2 天）**：并行/依赖/重试/中断恢复/cache_key/预算/UI/日志。
- **阶段 5 · 真实验证（半天）**：拿 near 这轮改动做一次真审查，看双方是否独立执行、互相审查、处理冲突。

---

## 11. 需要主人拍板的

1. **WB 的登录**：`codebuddy /login` 走 WB 账号，还是 `~/.codebuddy/models.json` 配自己的 key（像 dsh-wb 文档里那样）？
2. **网络**：near ↔ PC 走局域网直连（同 Wi-Fi）、Tailscale、还是 cloudflared？
3. **WB 模型**：默认用 `kimi-k3.1-pro` 还是别的（CLI 列表没有 kimi3.2）？
4. **跑起来的写权限**：默认只读审查（不动代码）—— 改代码要不要做「批准后执行」这一步？
5. **Coordinator 的入口**：放 near 的加号面板里，还是「任务管理器」里加一个页？
