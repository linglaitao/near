// 分块问 kimi：一次只发一块，避免大请求被掐断。
//
// 上一版把 54KB diff 一口气塞进去，两次都 `fetch failed`（而 /v1/models
// 单独测是通的）—— 单个请求太大时连接会被从中断掉。
// 这里改成：每个问题只带它真正要看的那几段代码，逐块问。
import { readFileSync, writeFileSync, existsSync } from 'node:fs';
import { join, dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(HERE, '..');
const KEY = readFileSync(join(ROOT, 'tools', '.kimi.key'), 'utf8').trim();
const OUT = join(ROOT, 'tools', '.kimi-last.md');
const ENDPOINT = 'https://api.moonshot.cn/v1/chat/completions';

const SYSTEM = `你是 Swift 代码审查员。只审，不改。不要复述代码。

只报真问题，按这个格式：
- 必挂（不修就编不过，给行号与原因）
- 会出错（编得过但行为错，给行号与触发条件）
- 没问题（一句话）

没发现就写「没发现」。每条约一句话，别写段落。`;

function seg(file, anchor, len) {
  const s = readFileSync(join(ROOT, file), 'utf8');
  const i = s.indexOf(anchor);
  if (i < 0) return `（找不到锚点：${anchor}）`;
  return s.slice(Math.max(0, i - 200), i + len);
}

const CASES = [
  {
    name: 'RichText 缓存顺序',
    code: seg('ios/Near/ChatView.swift', 'private static func splitBlocks', 2600)
  },
  {
    name: 'SameOwnerMessage + upsert',
    code: seg('ios/Near/AppStore.swift', 'private static func sameOwnerMessage', 2200)
      + '\n\n--- upsert(实例版) ---\n'
      + seg('ios/Near/AppStore.swift', 'private func upsert(_ item: ChatItem)', 1400)
  },
  {
    name: 'loadHistoryPage reset 分支',
    code: seg('ios/Near/AppStore.swift', 'func loadHistoryPage(reset: Bool', 2600)
  },
  {
    name: 'NearReply 一次性 + tools/call 超时',
    code: seg('ios/Near/NearAbility.swift', 'final class NearReply', 1800)
      + '\n\n--- NearMCPTools.run ---\n'
      + seg('ios/Near/NearMCPServer.swift', 'enum NearMCPTools', 1600)
  },
  {
    name: 'streaming 锁 + retryConnect',
    code: seg('ios/Near/EngineChatService.swift', 'private func connect()', 1800)
      + '\n\n--- retryConnect ---\n'
      + seg('ios/Near/EngineChatService.swift', 'func retryConnect()', 700)
  },
  {
    name: 'sessionIsGone + postPrompt catch',
    code: seg('ios/Near/EngineChatService.swift', 'static func sessionIsGone', 1400)
      + '\n\n--- postPrompt ---\n'
      + seg('ios/Near/EngineChatService.swift', 'func postPrompt(_ sid: String)', 1600)
  },
  {
    name: 'startPollBackup 空转收口',
    code: seg('ios/Near/EngineChatService.swift', 'func startPollBackup', 3200)
  },
  {
    name: 'follow 快照 seq 闸',
    code: seg('ios/Near/EngineChatService.swift', 'case "snapshot"', 1800)
  },
  {
    name: 'Notifier.post 异步化',
    code: seg('ios/Near/Notifier.swift', '@discardableResult', 1600)
      + '\n\n--- notify 能力 ---\n'
      + seg('ios/Near/NearSystemTools.swift', 'name: "notify"', 1200)
  },
];

async function ask(model, prompt) {
  const body = JSON.stringify({
    model,
    messages: [
      { role: 'system', content: SYSTEM },
      { role: 'user', content: prompt }
    ],
    temperature: 1,
    max_tokens: 3000
  });
  const resp = await fetch(ENDPOINT, {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + KEY, 'Content-Type': 'application/json' },
    body,
    signal: AbortSignal.timeout(180_000)
  });
  const text = await resp.text();
  if (!resp.ok) throw new Error(`HTTP ${resp.status}: ${text.slice(0, 200)}`);
  const d = JSON.parse(text);
  return d.choices?.[0]?.message?.content ?? '（空回包）';
}

let out = `# kimi 分块审查（${CASES.length} 块）\n\n`;
for (const c of CASES) {
  const prompt = `项目 near（iOS SwiftUI 客户端，连本机 DSH 引擎）。
这一块叫「${c.name}」。审它有没有编译错或行为错。

\`\`\`swift
${c.code}
\`\`\``;
  let ans = '';
  try {
    ans = await ask('kimi-k3.1-pro', prompt);
  } catch (e) {
    out += `## ${c.name}\n\n（请求失败：${String(e).slice(0, 160)}）\n\n`;
    console.log(`[${c.name}] 失败`);
    continue;
  }
  out += `## ${c.name}\n\n${ans}\n\n`;
  console.log(`[${c.name}] ok`);
}
writeFileSync(OUT, out, 'utf8');
console.log('\n写进 tools/.kimi-last.md');
