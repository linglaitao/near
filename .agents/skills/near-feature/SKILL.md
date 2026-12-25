---
name: near-feature
description: near 新功能开发流程。在 near-repo 里新增或改动功能时使用：先读现有实现，再按 需求分析 → 架构调查 → 方案 → 实现 → 审查 → 验收 执行。
---

# near-feature · 新功能开发流程

目标：在 near（SwiftUI iOS App，内嵌 Node 引擎）里安全地加功能，不重复已实现的能力，不破坏已有行为。

## 0. 先确认真的没有

- 读 `路线图.md`、`项目汇总.md`、`更新清单.md` 顶部、`ios/Near/*.swift` 文件名与相关符号。
- 已经完成、不得当作「未实现」重新开发：iOS 原生 API 接入、系统音乐控制、内置浏览器、iCTRL 手机操控、NearTunnel（NetworkExtension）骨架、Live2D 与主题、Markdown 消息渲染（MessageMarkdown/MessageBlocks）、系统级任务小窗（TaskPiP）。
- 不确定是否有现成实现：用 Grep 搜符号，再读调用链。

## 1. 需求与边界

1. 用一句话写清功能目标与验收方式（用户能看到什么）。
2. 标出涉及层：UI（ChatView/Settings/Sessions/Studio）· 状态（AppStore/EngineState/EngineEventReducer）· 服务（EngineChatService/NearAbility/NearSpeaker/NearEar/NearICTRL）· 引擎 RPC（`/api/<ns>/<method>`）。
3. 判断每个新值归谁管：换个手机/换个引擎还在 → 本地 UserDefaults；不在 → 引擎。禁止搞反。

## 2. 架构调查

- 读对应文件与调用者，写出调用链（文件:行号）。
- 检查 `tools/preflight.mjs` 是否已有关于该区域的断言（断言按源码文本匹配，改动顺序可能导致假红/假绿）。

## 3. 方案

给出：改动文件清单、接口变化、边界条件、兼容性（部署目标 iOS 16.0）、风险。

## 4. 实现

- 用逐处替换的编辑工具（不要用 PowerShell 的 Get-Content/Set-Content 处理中文 UTF-8 文件）。
- 小步改动，遵守现有命名与注释风格。
- 不改 `tools/preflight.mjs` 的断言来迁就实现。
- 不擅自重构无关模块，不擅自加第三方依赖（要加就写进 `ios/project.yml` 并说明理由）。

## 5. 审查

- 让 reviewer 或自己按 `near-review` 走一遍：并发、状态机、生命周期、回归。
- 重点检查：@MainActor 隔离、Task 取消、会话/轮次身份校验、音频会话切换。

## 6. 验收

- 在 near-repo 跑 `node tools/preflight.mjs`，必须输出「全部通过，可以推」。
- `git diff --stat` 确认改动范围。
- 明确列出：已验证（静态/脚本）与待真机验证（Xcode 编译、真机行为）。
- 不 commit、不 push、不打包，除非用户明确要求。
