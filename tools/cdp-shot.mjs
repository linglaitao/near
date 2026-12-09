// 用 CDP 驱动 headless Edge：抓控制台错误 + 截图。
// 用法：node tools/cdp-shot.mjs <url> <out.png> [等待毫秒]
//
// 为什么不用 --screenshot 命令行：那样拿不到 JS 报错，页面白屏也只能干看着。
// 这里走 CDP，Runtime.exceptionThrown / console.error 全都收得到。

import { spawn } from 'node:child_process';
import { writeFileSync, mkdirSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { tmpdir } from 'node:os';

const URL_ARG = process.argv[2] || 'http://127.0.0.1:8899/viz-lab.html?lab=1';
const OUT = resolve(process.argv[3] || 'runs/shot.png');
const WAIT = Number(process.argv[4] || 5000);
const VW = Number(process.argv[6] || 1440);
const VH = Number(process.argv[7] || 900);
const PORT = 9333 + Math.floor(Math.random() * 200);

const EDGE = 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const profile = resolve(tmpdir(), 'vizlab-cdp-' + Date.now());

mkdirSync(dirname(OUT), { recursive: true });

const child = spawn(EDGE, [
  '--headless=new',
  '--disable-gpu',
  '--no-sandbox',
  '--hide-scrollbars',
  '--window-size=' + VW + ',' + VH,
  '--remote-debugging-port=' + PORT,
  '--user-data-dir=' + profile,
  'about:blank'
], { stdio: ['ignore', 'ignore', 'ignore'] });

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function getWs() {
  for (let i = 0; i < 60; i++) {
    try {
      const r = await fetch('http://127.0.0.1:' + PORT + '/json/list');
      const list = await r.json();
      const page = list.find((x) => x.type === 'page');
      if (page && page.webSocketDebuggerUrl) return page.webSocketDebuggerUrl;
    } catch {}
    await sleep(200);
  }
  throw new Error('CDP 连不上（端口 ' + PORT + '）');
}

const ws = new WebSocket(await getWs());
let id = 0;
const pending = new Map();
const logs = [];

function send(method, params = {}) {
  const mid = ++id;
  ws.send(JSON.stringify({ id: mid, method, params }));
  return new Promise((res, rej) => pending.set(mid, { res, rej }));
}

ws.addEventListener('message', (ev) => {
  const m = JSON.parse(ev.data);
  if (m.id && pending.has(m.id)) {
    const p = pending.get(m.id);
    pending.delete(m.id);
    m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result);
    return;
  }
  if (m.method === 'Runtime.exceptionThrown') {
    const d = m.params.exceptionDetails;
    logs.push(['EXC', (d.exception && d.exception.description) || d.text || '?']);
  }
  if (m.method === 'Runtime.consoleAPICalled') {
    const t = m.params.type;
    if (t === 'error' || t === 'warning') {
      logs.push([t.toUpperCase(), m.params.args.map((a) => a.value ?? a.description ?? a.type).join(' ')]);
    }
  }
  if (m.method === 'Log.entryAdded') {
    const e = m.params.entry;
    if (e.level === 'error') logs.push(['LOG', e.text + ' @' + (e.url || '')]);
  }
});

await new Promise((r) => ws.addEventListener('open', r));

await send('Page.enable');
await send('Runtime.enable');
await send('Log.enable');
await send('Emulation.setDeviceMetricsOverride', { width: VW, height: VH, deviceScaleFactor: 2, mobile: VW < 700 });
await send('Page.navigate', { url: URL_ARG });

await sleep(WAIT);

// 可选：截图前在页面里跑一段 JS（点按钮、改状态都行）
const PRE_JS = process.argv[5];
if (PRE_JS) {
  try {
    const r = await send('Runtime.evaluate', { expression: PRE_JS, awaitPromise: true, returnByValue: true });
    if (r.result && r.result.value !== undefined) {
      console.log('PRE_JS 结果:', typeof r.result.value === 'string' ? r.result.value : JSON.stringify(r.result.value));
    }
    await sleep(2600);
  } catch (e) {
    console.log('PRE_JS 执行失败:', e.message);
  }
}

// 顺手问一句页面自己现在的状态
let probe = null;
try {
  const r = await send('Runtime.evaluate', {
    expression: `JSON.stringify({
      arcs: (typeof arcs !== 'undefined' ? arcs.length : -1),
      lab: !!document.getElementById('lab'),
      canvasW: document.querySelector('canvas') ? document.querySelector('canvas').width : 0,
      bodyLab: document.body.classList.contains('lab'),
      jobs: (typeof jobs !== 'undefined' ? Object.keys(jobs).length : -1)
    })`,
    returnByValue: true
  });
  probe = r.result && r.result.value;
} catch (e) {
  probe = 'eval 失败: ' + e.message;
}

const shot = await send('Page.captureScreenshot', { format: 'png' });
writeFileSync(OUT, Buffer.from(shot.data, 'base64'));

console.log('截图 →', OUT);
console.log('页面探测:', probe);
if (logs.length) {
  console.log('--- 控制台问题 (' + logs.length + ') ---');
  for (const [k, v] of logs.slice(0, 30)) console.log('[' + k + '] ' + String(v).slice(0, 400));
} else {
  console.log('控制台：干净，没有报错');
}

ws.close();
child.kill();
process.exit(0);
