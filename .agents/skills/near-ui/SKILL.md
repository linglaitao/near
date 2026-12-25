---
name: near-ui
description: near UI 设计与实现规范。改 near 的界面、配色、排版、动效时使用：向最新 iOS 风格（Liquid Glass、系统材质、弹簧动效、触感）对齐，保持黑白灰与直播间主题共存。
---

# near-ui · 界面设计与实现

## 设计基线

- 颜色默认黑白灰：中性灰白黑，不偏暖；主题色只做强调（选中、链接），不大面积铺。
- 材质用系统原生：`.ultraThinMaterial` / `GlassEffectContainer` 等，玻璃折射与高光交给系统；适配「减弱动态效果」「降低透明度」。
- 动效：spring 过渡、下拉关闭、交互式收键盘、触感反馈（UIImpactFeedbackGenerator / sensoryFeedback）。
- 信息层级：顶部角色状态区（角色名、会话名、状态）· 中部消息与执行区 · 底部统一输入与导航。
- 两套主题：默认（黑白灰现代）与直播间（复古像素像素字体/窗口边框），都要能用、都能发送灰色用户气泡。

## 消息渲染（ChatView）

- 用 `MessageMarkdown.swift` + `MessageBlocks.swift` 的统一 Rich Renderer：标题、正文、嵌套列表、引用、表格、代码块（可复制）、SwiftMath 行内/独立公式、图片/视频、清单卡。
- 流式输出时增量排版；各模型共用同一套渲染器。
- AI 回复里的附件走 `ReplyFile.swift` / `ReplyFileCard.swift`。

## 检查清单

- [ ] 新界面是否同时照顾默认主题与直播间主题？
- [ ] 文案是否与真实实现一致（不写死数量/名称，引擎值不落本地副本）？
- [ ] 触控目标 ≥ 44pt，有无 VoiceOver 标签？
- [ ] 有没有用 iOS 16.4+ 才有的 SwiftUI API？
- [ ] 状态提示是否遮挡角色区/输入区？

## 验证

- 跑 `node tools/preflight.mjs` 必须「全部通过，可以推」。
- Windows 无 Xcode：视觉与动效只能标「待真机验证」，不要宣称已生效。
- 能截图时，用截图核对布局；不确定就说明。
