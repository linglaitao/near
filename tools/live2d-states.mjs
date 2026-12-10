// 在真浏览器里验 Live2D 的状态联动与摸头。
//
// 为什么必须真跑：这些是 canvas 参数（头角度、眼高、呼吸），
// 光看代码看不出「切了状态到底动没动」。这里走 CDP：
//   1) 等模型就绪
//   2) 依次切 thinking / tool / writing / success / fail
//   3) 每一档稳定后读 __probe() 里那几个参数，落成 trace
//   4) 最后按状态各截一张
//
// 用法：node tools/live2d-states.mjs [outDir]
import { spawn } from 'node:child_process';
import { writeFileSync, mkdirSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { tmpdir } from 'node:os';

const OUT = resolve(process.argv[2] || 'runs/live2d');
const PAGE = process.argv[3] || 'http://127.0.0.1:8897/live2d-lab.html';
const VW = 420, VH = 860;

const PORT = 9800 + Math.floor(Math.random() * 150);
const EDGE = 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const profile = resolve(tmpdir(), 'l2d-' + Date.now());
mkdirSync(OUT, { recursive: true });

const child = spawn(EDGE, [
  '--headless=new',
  // 软件渲染：headless 下 GPU 常拿不到，WebGL 直接失败
  '--use-gl=swiftshader',
  '--enable-unsafe-swiftshader',
  '--disable-gpu-sandbox',
  '--no-sandbox',
  '--hide-scrollbars',
  '--window-size=' + VW + ',' + VH,
  '--remote-debugging-port=' + PORT,
  '--user-data-dir=' + profile,
  'about:blank'
], { stdio: ['ignore', 'ignore', 'ignore'] });

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function getWs() {
  for (let i = 0; i < 80; i++) {
    try {
      const r = await fetch('http://127.0.0.1:' + PORT + '/json/list');
      const list = await r.json();
      const p = list.find((x) => x.type === 'page');
      if (p && p.webSocketDebuggerUrl) return p.webSocketDebuggerUrl;
    } catch {}
    await sleep(200);
  }
  throw new Error('CDP 连不上');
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
    logs.push('EXC ' + ((d.exception && d.exception.description) || d.text || '?'));
  }
  if (m.method === 'Runtime.consoleAPICalled' && m.params.type === 'error') {
    logs.push('ERR ' + m.params.args.map((a) => a.value ?? a.description ?? a.type).join(' '));
  }
});
await new Promise((r) => ws.addEventListener('open', r));

async function ev(expr) {
  const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails).slice(0, 300));
  return r.result && r.result.value;
}

async function shot(name) {
  const s = await send('Page.captureScreenshot', { format: 'png' });
  const p = resolve(OUT, name + '.png');
  writeFileSync(p, Buffer.from(s.data, 'base64'));
  return p;
}

await send('Page.enable');
await send('Runtime.enable');
await send('Log.enable');
await send('Emulation.setDeviceMetricsOverride', { width: VW, height: VH, deviceScaleFactor: 2, mobile: true });
await send('Page.navigate', { url: PAGE });

// 等模型就绪（大模型要走网络/解码，给足时间）
let ready = false;
for (let i = 0; i < 60; i++) {
  await sleep(500);
  try {
    ready = await ev('!!(window.dshNear && window.dshNear.isReady && window.dshNear.isReady())');
    if (ready) break;
  } catch {}
}
console.log('模型就绪:', ready);
if (!ready) {
  console.log('探针:', await ev('JSON.stringify({err: document.getElementById("err").textContent, has: !!window.dshNear})'));
  console.log(logs.join('\n'));
  ws.close(); child.kill(); process.exit(1);
}

console.log('character:', await ev('window.dshNear.character()'));
console.log('states:', await ev('JSON.stringify(window.dshNear.states())'));
console.log('motions:', await ev('JSON.stringify(window.dshNear.motions())'));

// 关掉待机随机动作：它会随机播 motion，把测出来的姿态搅乱
await ev('window.dshNear.setConfig({idleAnim:false, followFinger:false, nativeGaze:false})');

const KEYS = ['ParamAngleX', 'ParamAngleY', 'AngleX', 'AngleY', 'ParamBodyAngleX', 'ParamEyeLOpen', 'ParamEyeBallY'];

async function probe() {
  const raw = await ev('JSON.stringify(window.__probe())');
  const p = JSON.parse(raw);
  const o = {};
  for (const k of KEYS) o[k] = p[k];
  return o;
}

const rows = [];
for (const st of ['idle', 'thinking', 'tool', 'writing', 'success', 'fail']) {
  await ev('window.dshNear.state(' + JSON.stringify(st) + ')');
  // 姿态是滑过去的（0.05 系数），给足时间落定
  await sleep(2600);
  const p = await probe();
  const cur = JSON.parse(await ev('JSON.stringify(window.dshNear.current())'));
  rows.push({ state: st, ...p, hair: cur.hair, since: Math.round(cur.since) });
  await shot('state-' + st);
}

// 摸头：直接调 pat，读反应后的姿态
await ev('window.dshNear.state("idle")');
await sleep(1800);
const beforePat = await probe();
await ev('window.dshNear.pat("head")');
await sleep(700);
const afterPat = await probe();
await shot('pat-after');

console.log('\n=== 各状态实测 ===');
for (const r of rows) {
  console.log(JSON.stringify(r));
}
console.log('\n=== 摸头前后 ===');
console.log('前', JSON.stringify(beforePat));
console.log('后', JSON.stringify(afterPat));

const diff = {};
for (const k of Object.keys(beforePat)) {
  const a = beforePat[k], b = afterPat[k];
  if (typeof a === 'number' && typeof b === 'number' && Math.abs(a - b) > 0.05) diff[k] = +(b - a).toFixed(2);
}
console.log('摸头改变了:', JSON.stringify(diff));

console.log('\n=== 各状态之间的差异（证明每一档真的不一样）===');
for (let i = 1; i < rows.length; i++) {
  const a = rows[i - 1], b = rows[i];
  const d = {};
  for (const k of KEYS) {
    if (typeof a[k] === 'number' && typeof b[k] === 'number' && Math.abs(a[k] - b[k]) > 0.3) {
      d[k] = +(b[k] - a[k]).toFixed(1);
    }
  }
  console.log(a.state + ' → ' + b.state + ': ' + JSON.stringify(d));
}

console.log('\n控制台:', logs.length ? logs.slice(0, 10).join('\n') : '干净');
ws.close();
child.kill();
process.exit(0);
