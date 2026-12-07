# near

iOS 上的私人 AI Agent 客户端：界面里有个会动、会变表情的 Live2D 角色。

> 名字待定（near / 其他）。代码还在很早期。

## 现在有什么

- 网页层：双角色（大鱼立绘 / 小鱼 Q 版）、十档情绪、跟手、摸她、待机呼吸与眨眼
- iOS 壳：WKWebView + 自定义协议（`near://app/`），`/chat` 由 Swift 转发到模型
- 构建：GitHub Actions 出未签名 ipa，自己用 p12 签

## 目录

```
ios/            Xcode 工程（XcodeGen 生成）
  Near/         Swift 源码
  Resources/    编译时由 workflow 填充网页资源
models/         Live2D 模型
dsh-whale-girl-live2d/   小鱼模型与运行库
design/         UI 设计图
chat.html       聊天页
chat.js         角色加载、待机、跟手、状态机
characters.js   角色表
app.js          Live2D 加载与对外接口
```

## 本地预览（网页层）

```bash
python3 -m http.server 8790
# 打开 http://127.0.0.1:8790/chat.html
```

想接真模型对话，用包里的 `server.mjs`：

```bash
DEEPSEEK_API_KEY=sk-xxx node server.mjs
```

## 构建 ipa

推上去，Actions 自动出产物（未签名）。仓库 Settings → Secrets 里加 `DS_KEY`。

## 授权

**模型**：CC BY-NC-SA 4.0，非商用。署名必须写全：

- 上善无形
- ZipZipPipe
- 氵六青

**代码**：见 LICENSE。

模型别卖。
