#!/usr/bin/env node
// 按行区间审一段代码（**流式**）。
//
// 为什么必须流式：M4 是推理模型，先想几分钟才出字。非流式请求要等
// 「第一段正文」才回 header，undici 自己的 header 超时（默认 300 秒）
// 会先炸，报 `UND_ERR_HEADERS_TIMEOUT` / `fetch failed` ——
// 看着像服务挂了，其实是它等 header 等急了（栽过两次）。
//
// 流式模式下 header 立刻就到，后面一点点收 SSE。
//
// 用法：node tools/review-range.mjs <文件> <起始行> <结束行> [标题]
import { readFileSync, writeFileSync, existsSync } from 'node:fs';

const KEY = existsSync('tools/.mm.key')
  ? readFileSync('tools/.mm.key', 'utf8').trim()
  : (process.env.MM_KEY || '');
const ENDPOINT = 'https://api.minimax.chat/v1/text/chatcompletion_v2';
const MODEL = 'MiniMax-M4';

const [file, fromS, toS, title] = process.argv.slice(2);
if (!file || !fromS || !toS) {
  console.log('用法：node tools/review-range.mjs <文件> <起始行> <结束行> [标题]');
  process.exit(2);
}
const from = parseInt(fromS, 10);
const to = parseInt(toS, 10);
const lines = readFileSync(file, 'utf8').split('\n');
const code = lines.slice(from - 1, to).join('\n');
const name = title || `${file}:${from}-${to}`;

const SYSTEM = `你是 Swift 代码审查员。只审，不改，不要复述代码。

只报真问题：
- 必挂：不修就编不过（给函数名 + 原因）
- 会出错：编得过但行为错（给函数名 + 触发条件）
- 没问题：一句话

没发现就写「没发现」。不要提「可以更好」。`;

const r = await fetch(ENDPOINT, {
  method: 'POST',
  headers: { Authorization: 'Bearer ' + KEY, 'Content-Type': 'application/json' },
  body: JSON.stringify({
    model: MODEL,
    messages: [
      { role: 'system', content: SYSTEM },
      { role: 'user', content:
        `这段来自 near（iOS SwiftUI App），叫「${name}」。`
        + `它做的事：把自己的 App Group Library/Caches 临时换成指向目标路径的软链，`
        + `申请沙盒扩展，然后**必须换回来**。审它的编译错和行为错，`
        + `重点是「漏了哪条退路」——有没有某个 return / throw 之后 Caches 没被换回来。\n\n`
        + '```swift\n' + code + '\n```' }
    ],
    max_tokens: 32000,
    temperature: 1,
    stream: true
  })
});

if (!r.ok) {
  console.log('HTTP ' + r.status + ' ' + (await r.text()).slice(0, 300));
  process.exit(1);
}

// **流式必须自己解 SSE。** 只认 content，reasoning 计数但不打印
let content = '';
let reasoningLen = 0;
let finish = '';
let usage = null;
let buf = '';
const decoder = new TextDecoder();

for await (const chunk of r.body) {
  buf += decoder.decode(chunk, { stream: true });
  // SSE 以空行分隔事件
  let idx;
  while ((idx = buf.indexOf('\n\n')) >= 0) {
    const raw = buf.slice(0, idx);
    buf = buf.slice(idx + 2);
    for (const line of raw.split('\n')) {
      if (!line.startsWith('data:')) continue;
      const payload = line.slice(5).trim();
      if (payload === '[DONE]') continue;
      let j;
      try { j = JSON.parse(payload); } catch { continue; }
      // **业务错误也可能混在流里**
      const bc = j?.base_resp?.status_code;
      if (bc !== undefined && bc !== 0) {
        console.log(`[业务错误] code=${bc} ${j?.base_resp?.status_msg ?? ''}`);
        process.exit(1);
      }
      if (j?.usage) usage = j.usage;
      const c = j?.choices?.[0];
      if (!c) continue;
      if (c.finish_reason) finish = c.finish_reason;
      const d = c.delta ?? {};
      if (d.content) content += d.content;
      if (d.reasoning_content) reasoningLen += d.reasoning_content.length;
    }
  }
}

console.log(`finish=${finish} 正文 ${content.length} 字，推理 ${reasoningLen} 字`
  + (usage ? `，tokens=${usage.total_tokens}` : ''));
if (content.trim()) {
  console.log('\n' + content.trim());
  const safe = name.replace(/[^\w\u4e00-\u9fff-]/g, '_');
  writeFileSync(`tools/.review-${safe}.md`, `# ${name}\n\n${content.trim()}\n`, 'utf8');
} else {
  console.log('\n⚠️ 正文空（推理把额度用光了）');
  process.exit(1);
}
