// 手机尺寸下验证「调试台能不能吃进真事件」。
//
// 跟 cdp-shot 一样的 CDP 路子，只是把要跑的步骤写死在文件里 ——
// 中文和双引号通过 PowerShell 命令行传会炸，落成文件最省事。
//
// 用法：node tools/lab-probe.mjs [out.png] [W] [H]
import { spawn } from 'node:child_process';
import { writeFileSync, mkdirSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { tmpdir } from 'node:os';

const OUT = resolve(process.argv[2] || 'runs/lab-mobile.png');
const VW = Number(process.argv[3] || 390);
const VH = Number(process.argv[4] || 844);

const PAGE = process.argv[5] || 'http://127.0.0.1:8899/viz-lab.html';

const EVENTS = [
  { t: 'job_start', job: 'j1', target: '45.33.12.7', label: '真事件' },
  { t: 'think', job: 'j1', text: '先从 22 端口试一下' },
  { t: 'line', job: 'j1', stage: 'probe', tool: 'nmap -sV 45.33.12.7', detail: '端口探测' },
  { t: 'stage', job: 'j1', stage: 'probe', ok: true, summary: '22 open' },
  { t: 'line', job: 'j1', stage: 'trial', tool: 'hydra -l root -P pw.txt ssh://45.33.12.7', detail: '弱口令' },
  { t: 'stage', job: 'j1', stage: 'trial', ok: true, summary: 'root/password 进了' },
  { t: 'think', job: 'j1', text: '进去看看能不能提权' }
];

const PORT = 9600 + Math.floor(Math.random() * 200);
const EDGE = 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const profile = resolve(tmpdir(), 'lab-probe-' + Date.now());
mkdirSync(dirname(OUT), { recursive: true });

const child = spawn(EDGE, [
  '--headless=new', '--disable-gpu', '--no-sandbox', '--hide-scrollbars',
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
      const p = list.find((x) => x.type === 'page');
      if (p && p.webSocketDebuggerUrl) return p.webSocketDebuggerUrl;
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
});

await new Promise((r) => ws.addEventListener('open', r));

async function evalJs(expr) {
  const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails));
  return r.result && r.result.value;
}

await send('Page.enable');
await send('Runtime.enable');
await send('Log.enable');
await send('Emulation.setDeviceMetricsOverride', {
  width: VW, height: VH, deviceScaleFactor: 2, mobile: true
});
await send('Page.navigate', { url: PAGE + '?lab=1&target=45.33.12.7' });
await sleep(2500);

// 一条一条喂进去，走的就是 Swift 那边 `VizLabBridge.send` 的同一个入口
const results = [];
for (const ev of EVENTS) {
  const line = '@@EV ' + JSON.stringify(ev);
  const ok = await evalJs('window.__lab && window.__lab.apply(' + JSON.stringify(line) + ')');
  results.push(ok);
  await sleep(260);
}

const info = await evalJs('JSON.stringify(window.__lab && window.__lab.info ? window.__lab.info() : null)');
const probe = await evalJs(`JSON.stringify({
  hasLab: !!document.getElementById('lab'),
  bodyLab: document.body.classList.contains('lab'),
  labRect: (function(){ var e = document.getElementById('lab'); if (!e) return null;
    var r = e.getBoundingClientRect(); return {x:Math.round(r.x),y:Math.round(r.y),w:Math.round(r.width),h:Math.round(r.height)}; })(),
  canvasW: document.querySelector('canvas') ? document.querySelector('canvas').width : 0,
  logRows: document.querySelectorAll('#labLog .ev').length,
  caps: window.__lab && window.__lab.caps ? window.__lab.caps() : null
})`);

await sleep(900);
const shot = await send('Page.captureScreenshot', { format: 'png' });
writeFileSync(OUT, Buffer.from(shot.data, 'base64'));

console.log('每条 apply 结果:', JSON.stringify(results));
console.log('info:', info);
console.log('探测:', probe);
console.log(logs.length ? '控制台问题 ' + logs.length + ' 条:\n' + logs.slice(0, 20).map((x) => x.join(' ')).join('\n') : '控制台干净');
console.log('截图 →', OUT);

ws.close();
child.kill();
process.exit(0);
