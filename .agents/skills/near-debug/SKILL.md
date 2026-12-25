---
name: near-debug
description: near 系统化 Bug 调查流程。在 near-repo 里复现与定位 bug 时使用：复现 → 调用链 → 根因 → 最小修复 → 回归验证，必须给文件与行号证据。
---

# near-debug · Bug 调查流程

原则：先证实再动手；不靠猜；一次只修一个根因。

## 1. 复现与信息收集

- 先确认用户装的是哪个构建：`Info.plist` 的 `NearBuildCommit` 对应 `更新清单.md` 的哪一条。对不上就是没装上，别改代码。
- 收集：报错原文（含 OSStatus / kAFAssistantErrorDomain 等错误码）、截图、发生步骤、是否真机还是模拟。
- 查 `NearLog` 与相关文件里的日志标签。

## 2. 调用链分析

1. 从入口（ChatView / RootView / AppStore / NearEar / NearSystemAbility / NearICTRL / NearBrowser / Live2DView）追到下游。
2. 每条结论附 `文件:行号` 与短片段。
3. 区分「代码写了」「preflight 过了」「真机验了」。

## 3. 根因

- 一句话写根因，给出能解释现象的机制。
- 有多个候选时列出排除理由。
- 特别留意：
  - Swift 并发：@MainActor、Task 取消、旧回包污染新会话。
  - 音频：AVAudioSession 类别/激活、BackgroundKeeper 抢占、AVSpeechSynthesizer 音色。
  - WebKit/Live2D：页面未就绪、JS 语法错误。
  - 前台守卫：只看前台 App / 屏幕尺寸 / 锁屏，不看画面变化。
  - preflight 断言按源码文本匹配，改动顺序会影响断言。

## 4. 最小修复

- 只改根因相关处，不做顺带重构。
- 修完跑 `node tools/preflight.mjs` 必须「全部通过，可以推」。

## 5. 回归验证

- 列出同区域可能受影响的功能并逐项核对代码或断言。
- 标明哪些只能在真机验证。
- 输出：现象 → 根因（文件:行号）→ 改动 → 验证结果。
