#!/usr/bin/env node
// 用 MiniMax 审代码（kimi 那条线额度用尽了）。
//
// 为什么换成 MiniMax：kimi 回的 `exceeded_current_quota_error`（check your account
// balance），是**账户余额**不是按天刷新的额度 —— 等不到。MiniMax 同一个接口形态
// （`/v1/text/chatcompletion_v2`，OpenAI 兼容那套），能用。
//
// **实测要点**（别改成"看起来对"的写法）：
//   · 端点 `https://api.minimax.chat/v1/text/chatcompletion_v2`
//   · 能用的模型：`MiniMax-M1`。`MiniMax-M2` 回 2069 "no longer available"
//   · 它在 content 前面会垫一个 `\n`，审阅输出要去掉
//   · 业务错误**也是 HTTP 200**，要读 `base_resp.status_code`，不能只看状态码
//
// key 来源：环境变量 MM_KEY，或 tools/.mm.key（已 gitignore，不进仓库）。
//
// 用法：
//   node tools/minimax_review.mjs 说明.md 文件1 文件2
// 输出：终端 + tools/.minimax-last.md
import { readFileSync, writeFileSync, existsSync } from 'node:fs';
import { join, dirname, isAbsolute, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(HERE, '..');
const KEY_FILE = join(ROOT, 'tools', '.mm.key');
const OUT_FILE = join(ROOT, 'tools', '.minimax-last.md');
const ENDPOINT = 'https://api.minimax.chat/v1/text/chatcompletion_v2';
const MODEL = 'MiniMax-M1';

const SYSTEM = `你是 Swift 代码审查员。只审，不改。不要复述代码，不要输出整份文件。

只报真问题，按这个格式：
- 必挂（不修就编不过，给行号与原因）
- 会出错（编得过但行为错，给行号与触发条件）
- 没问题（一句话）

没发现就写「没发现」。每条约一句话，别写段落。`;

function readKey() {
  if (process.env.MM_KEY) return process.env.MM_KEY.trim();
  if (existsSync(KEY_FILE)) return readFileSync(KEY_FILE, 'utf8').trim();
  return '';
}

async function ask(prompt, maxTokens = 3000) {
  const key = readKey();
  if (!key) return { code: -1, text: '没拿到 key。设环境变量 MM_KEY，或写进 tools/.mm.key' };
  try {
    const r = await fetch(ENDPOINT, {
      method: 'POST',
      headers: { Authorization: 'Bearer ' + key, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        model: MODEL,
        messages: [
          { role: 'system', content: SYSTEM },
          { role: 'user', content: prompt }
        ],
        max_tokens: maxTokens,
        temperature: 1
      }),
      signal: AbortSignal.timeout(300_000)
    });
    const j = await r.json();
    // **业务错误也是 200**，必须读 base_resp
    const bc = j?.base_resp?.status_code;
    if (bc !== 0) {
      return { code: bc ?? -2, text: String(j?.base_resp?.status_msg ?? JSON.stringify(j)).slice(0, 300) };
    }
    const text = (j?.choices?.[0]?.message?.content ?? '').trim();
    return { code: 0, text: text || '（空回包）' };
  } catch (e) {
    return { code: -3, text: String(e).slice(0, 300) };
  }
}

const args = process.argv.slice(2);
if (args.length === 0) {
  console.log('用法：node tools/minimax_review.mjs 说明.md 文件1 [文件2 …]');
  process.exit(2);
}

const parts = [];
for (const a of args) {
  const p = isAbsolute(a) ? a : join(ROOT, a);
  if (!existsSync(p)) { console.log('跳过（读不到）：' + a); continue; }
  let text = readFileSync(p, 'utf8');
  // 单份太大就切段：MiniMax 对超长输入的失败是断连，不是报错
  if (text.length > 120_000) text = text.slice(0, 120_000) + '\n\n…（后面截掉了）';
  parts.push(`===== ${a} =====\n${text}`);
}
if (parts.length === 0) { console.log('没有可审的内容'); process.exit(2); }

const prompt = '项目 near（iOS SwiftUI 客户端，连本机 DSH 引擎）。审下面这些。\n\n'
  + parts.join('\n\n');

// **一次只发一个请求。** kimi 那条线栽过：并发上限 1，两个并行互撞 429。
// MiniMax 这边没验过并发上限，不冒险
const r = await ask(prompt);
if (r.code === 0) {
  console.log(`[用 ${MODEL} 审完]\n`);
  console.log(r.text);
  writeFileSync(OUT_FILE, `# ${MODEL}\n\n${r.text}`, 'utf8');
  process.exit(0);
}
console.log(`[不通] code=${r.code} ${r.text}`);
process.exit(1);
