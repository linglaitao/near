// kimi 审查（node 版）。
//
// 为什么不用 tools/kimi_review.py：这台机器上没有 python 解释器（全盘搜过），
// 而接口只是普通 HTTP，用 node 一样。key 还是 tools/.kimi.key，
// 模型还是 kimi-k3.1-pro → kimi-k3 那两条，temperature 必须 1。
//
// 用法：
//   node tools/kimi_review.mjs 说明.md 文件1 文件2
// 输出：终端 + tools/.kimi-last.md
import { readFileSync, writeFileSync, existsSync } from 'node:fs';
import { join, dirname, isAbsolute, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(HERE, '..');
const KEY_FILE = join(ROOT, 'tools', '.kimi.key');
const OUT_FILE = join(ROOT, 'tools', '.kimi-last.md');
const ENDPOINT = 'https://api.moonshot.cn/v1/chat/completions';
// 这把 key 能用的只有这两条（100 万上下文）。别写 moonshot-v1-8k 那种老名字，回 404
const MODELS = ['kimi-k3.1-pro', 'kimi-k3'];

const SYSTEM = `你是代码审查员。只审，不改。不要输出整份文件。

审什么：
1. 编译一定会挂的错（类型、actor 隔离、签名不匹配、switch 不全）
2. SwiftUI 正确性问题（ForEach 的 id 是否唯一稳定、@State 用错、渲染期改状态）
3. 和这套引擎的语义不符：引擎是唯一真相源，App 不许留引擎值的本地副本
4. 逻辑错：状态机漏分支、竞态、丢失订阅

输出格式，只写这几节：
- 必挂（不修就编不过）
- 会出错（编得过但行为错）
- 可疑（需要问作者）
- 没问题的地方（一句话）

没发现问题就说没发现，别硬凑。每条指到文件和行号或函数名。`;

function readKey() {
  if (process.env.KIMI_API_KEY) return process.env.KIMI_API_KEY.trim();
  if (existsSync(KEY_FILE)) return readFileSync(KEY_FILE, 'utf8').trim();
  return '';
}

async function call(key, model, prompt, maxTokens = 20000) {
  // max_tokens 必须给：不给的话模型一路输出到自己的上限，审两千行文件时
  // 能写几分钟，中途被读超时掐断 —— 看着像服务挂了，其实是我们没设边界
  const body = JSON.stringify({
    model,
    messages: [
      { role: 'system', content: SYSTEM },
      { role: 'user', content: prompt }
    ],
    temperature: 1,
    max_tokens: maxTokens
  });
  try {
    const resp = await fetch(ENDPOINT, {
      method: 'POST',
      headers: {
        Authorization: 'Bearer ' + key,
        'Content-Type': 'application/json'
      },
      body,
      signal: AbortSignal.timeout(600_000)
    });
    const text = await resp.text();
    if (!resp.ok) return { code: resp.status, text };
    const data = JSON.parse(text);
    const choice = data.choices?.[0];
    let out = choice?.message?.content ?? '';
    if (choice?.finish_reason === 'length') {
      out += '\n\n（⚠️ 输出被 max_tokens 截断，这一轮只审到一半）';
    }
    return { code: 200, text: out };
  } catch (e) {
    return { code: 0, text: String(e) };
  }
}

const args = process.argv.slice(2);
if (args.length === 0) {
  console.log(readFileSync(fileURLToPath(import.meta.url), 'utf8').slice(0, 800));
  process.exit(2);
}

const key = readKey();
if (!key) {
  console.log('没拿到 key。设环境变量 KIMI_API_KEY，或写进 tools/.kimi.key');
  process.exit(2);
}

const parts = [];
for (const a of args) {
  const p = isAbsolute(a) ? a : join(ROOT, a);
  if (!existsSync(p)) { console.log('跳过（读不到）：' + a); continue; }
  let text = readFileSync(p, 'utf8');
  // 单份超 400k 字符就截，接口吃不下
  if (text.length > 400_000) text = text.slice(0, 400_000) + '\n\n…（后面截掉了）';
  parts.push(`===== ${a} =====\n${text}`);
}
if (parts.length === 0) { console.log('没有可审的内容'); process.exit(2); }

const prompt = '审下面这些。主人的项目叫 near（iOS SwiftUI 客户端，连本机 DSH 引擎）。\n\n'
  + parts.join('\n\n');

let last = '';
for (const model of MODELS) {
  const r = await call(key, model, prompt);
  if (r.code === 200) {
    console.log(`[用 ${model} 审完]\n`);
    console.log(r.text);
    writeFileSync(OUT_FILE, `# ${model}\n\n${r.text}`, 'utf8');
    process.exit(0);
  }
  last = `${model} → HTTP ${r.code}: ${String(r.text).slice(0, 300)}`;
  console.log(`[${model} 不通] ${String(r.text).slice(0, 160)}`);
}
console.log('\n全都不通。最后一次：' + last);
process.exit(1);
