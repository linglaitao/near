#!/usr/bin/env node
// 一次只审一块（MiniMax-M4），给足推理额度。
//
// M4 的坑（记清楚，别再栽）：
//   · 它是推理模型：先写 `reasoning_content`，想完才写 `content`
//   · `max_tokens` **两者共用**。给 2500/16000 时它想到一半就被切，
//     `finish_reason: "length"`、`content` 空 —— 看着像「审完了没说话」
//   · 所以要么给到 32000，要么把块切小。这里两个都做
//   · 业务错误也是 HTTP 200，必须读 `base_resp.status_code`
//
// 用法：node tools/review-one.mjs <锚点关键字> [文件名]
//   例如：node tools/review-one.mjs isIdempotent
// 不带参数就列出可审的锚点。
import { readFileSync, writeFileSync, existsSync } from 'node:fs';

const KEY = existsSync('tools/.mm.key')
  ? readFileSync('tools/.mm.key', 'utf8').trim()
  : (process.env.MM_KEY || '');
const ENDPOINT = 'https://api.minimax.chat/v1/text/chatcompletion_v2';
const MODEL = 'MiniMax-M4';

// 可审的锚点：(名字, 文件, 锚点)。**锚点必须是真实存在于文件里的字符串**，
// 写错的后果是切不到、模型对着「找不到」硬猜（上一版就这样烧了三块）
const ANCHORS = [
  ['isIdempotent', 'ios/Near/EngineChatService.swift', 'private static func isIdempotent'],
  ['postWithRetry', 'ios/Near/EngineChatService.swift', 'private func postWithRetry'],
  ['startPollBackup', 'ios/Near/EngineChatService.swift', 'func startPollBackup(sessionId'],
  ['sessionIsGone', 'ios/Near/EngineChatService.swift', 'static func sessionIsGone'],
  ['snapshot', 'ios/Near/EngineChatService.swift', 'case "snapshot"'],
  ['interrupt', 'ios/Near/EngineChatService.swift', 'private func interrupt() async'],
  ['loadHistoryPage', 'ios/Near/AppStore.swift', 'func loadHistoryPage(reset: Bool'],
  ['sameOwnerMessage', 'ios/Near/AppStore.swift', 'private static func sameOwnerMessage'],
  ['upsert', 'ios/Near/AppStore.swift', 'private func upsert(_ item: ChatItem)'],
  ['NearReply', 'ios/Near/NearAbility.swift', 'final class NearReply'],
  ['NearMCPTools', 'ios/Near/NearMCPServer.swift', 'enum NearMCPTools'],
  ['Notifier.post', 'ios/Near/Notifier.swift', 'func post(title:'],
  ['splitBlocks', 'ios/Near/ChatView.swift', 'private static func splitBlocks'],
  ['refreshCacheIfNeeded', 'ios/Near/ChatView.swift', 'private func refreshCacheIfNeeded'],
  ['newSessionSheet', 'ios/Near/SessionsView.swift', 'private var newSessionSheet'],
  ['NearWorseQuery', 'ios/Near/NearWorseQuery.swift', null],   // null = 整文件
  ['NearSandboxProbe', 'ios/Near/NearSandboxProbe.swift', null],
];

const SYSTEM = `你是 Swift 代码审查员。只审，不改，不要复述代码。

只报真问题：
- 必挂：不修就编不过（给函数名 + 原因）
- 会出错：编得过但行为错（给函数名 + 触发条件）
- 没问题：一句话

没发现就写「没发现」。不要提「可以更好」。`;

function slice(file, anchor) {
  const src = readFileSync(file, 'utf8');
  if (anchor === null) return src;
  const i = src.indexOf(anchor);
  if (i < 0) return null;
  let depth = 0, started = false;
  for (let k = i; k < src.length; k++) {
    if (src[k] === '{') { depth++; started = true; }
    else if (src[k] === '}') {
      depth--;
      if (started && depth === 0) return src.slice(i, k + 1);
    }
  }
  return src.slice(i, i + 6000);
}

const want = process.argv[2];
if (!want) {
  console.log('可审的锚点：');
  for (const [n] of ANCHORS) console.log('  ' + n);
  process.exit(0);
}

const hit = ANCHORS.find(([n]) => n === want);
if (!hit) { console.log('没这个锚点：' + want); process.exit(2); }

const [name, file, anchor] = hit;
const code = slice(file, anchor);
if (!code) {
  // **切不到不许硬问** —— 上一版就是这样让模型对着「找不到」猜了三块
  console.log(`锚点 "${anchor}" 在 ${file} 里找不到。`);
  process.exit(2);
}

const prompt = `项目 near（iOS SwiftUI，连本机 DSH 引擎）。
审这一块：${name}（${file}）

\`\`\`swift
${code}
\`\`\``;

const r = await fetch(ENDPOINT, {
  method: 'POST',
  headers: { Authorization: 'Bearer ' + KEY, 'Content-Type': 'application/json' },
  body: JSON.stringify({
    model: MODEL,
    messages: [
      { role: 'system', content: SYSTEM },
      { role: 'user', content: prompt }
    ],
    max_tokens: 32000,
    temperature: 1
  }),
  signal: AbortSignal.timeout(900_000)
});
const j = await r.json();
const bc = j?.base_resp?.status_code;
if (bc !== 0) {
  console.log(`[不通] code=${bc} ${j?.base_resp?.status_msg ?? ''}`);
  process.exit(1);
}
const choice = j?.choices?.[0];
const content = (choice?.message?.content ?? '').trim();
const reasoning = (choice?.message?.reasoning_content ?? '').trim();
const usage = j?.usage ?? {};

console.log(`finish=${choice?.finish_reason} tokens=${usage.total_tokens}`
  + `(reasoning ${usage.completion_tokens_details?.reasoning_tokens ?? '?'})`);
if (content) {
  console.log('\n' + content);
  writeFileSync(`tools/.review-${name}.md`, `# ${name}\n\n${content}\n`, 'utf8');
} else {
  console.log('\n⚠️ 正文为空，只剩推理残留（不算结论）：\n');
  console.log(reasoning.slice(0, 1500));
  process.exit(1);
}
