// 把「五档状态 + 摸头」按同一条时间轴逐帧录下来，做成对照图和 GIF。
//
// 为什么要假时钟：无头浏览器画得慢，用真实时间录，每次停的位置都不一样。
// 这里页面里的时间只在我们说「往前走 40ms」时才走，录完逐帧对得上。
//
// 用法：node tools/live2d-gif.mjs
import { spawn } from 'node:child_process';
import { writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { resolve, join } from 'node:path';
import { tmpdir } from 'node:os';

const OUT = resolve('runs/l2d-gif');
const PAGE = 'http://127.0.0.1:8897/live2d-lab.html';
const VW = 300, VH = 470;
const PORT = 9700 + Math.floor(Math.random() * 40);
const EDGE = 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const profile = resolve(tmpdir(), 'l2dgi' + Date.now());

rmSync(OUT, { recursive: true, force: true });
mkdirSync(OUT, { recursive: true });

const child = spawn(EDGE, [
  '--headless=new', '--use-gl=swiftshader', '--enable-unsafe-swiftshader',
  '--no-sandbox', '--hide-scrollbars', '--window-size=' + VW + ',' + VH,
  '--remote-debugging-port=' + PORT, '--user-data-dir=' + profile, 'about:blank'
], { stdio: ['ignore', 'ignore', 'ignore'] });

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function getWs() {
  for (let i = 0; i < 80; i++) {
    try {
      const r = await fetch('http://127.0.0.1:' + PORT + '/json/list');
      const l = await r.json();
      const p = l.find((x) => x.type === 'page');
      if (p && p.webSocketDebuggerUrl) return p.webSocketDebuggerUrl;
    } catch {}
    await sleep(200);
  }
  throw new Error('CDP 连不上');
}
const ws = new WebSocket(await getWs());
let id = 0;
const pending = new Map();
function send(m, p = {}) {
  const mid = ++id;
  ws.send(JSON.stringify({ id: mid, method: m, params: p }));
  return new Promise((res, rej) => pending.set(mid, { res, rej }));
}
ws.addEventListener('message', (ev) => {
  const m = JSON.parse(ev.data);
  if (m.id && pending.has(m.id)) {
    const p = pending.get(m.id); pending.delete(m.id);
    m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result);
  }
});
await new Promise((r) => ws.addEventListener('open', r));
async function ev(expr) {
  const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails).slice(0, 200));
  return r.result && r.result.value;
}

await send('Page.enable'); await send('Runtime.enable');
await send('Emulation.setDeviceMetricsOverride', { width: VW, height: VH, deviceScaleFactor: 1, mobile: true });
await send('Page.navigate', { url: PAGE });

for (let i = 0; i < 60; i++) {
  await sleep(500);
  if (await ev('!!(window.dshNear && window.dshNear.isReady && window.dshNear.isReady())')) break;
}
await ev('window.dshNear.setConfig({idleAnim:false, followFinger:false, nativeTap:false})');

// 每帧 60ms：姿态是 0.05 系数滑过去的，60ms ≈ 三帧就能看出变化
const STEP = 60;
const SEQ = [
  ['idle', 10], ['thinking', 14], ['tool', 14],
  ['writing', 12], ['success', 10], ['fail', 12], ['idle', 10]
];

let frame = 0;
const names = [];
async function grab(label) {
  const s = await send('Page.captureScreenshot', { format: 'png', clip: { x: 0, y: 0, width: VW, height: VH, scale: 1 } });
  const n = String(frame).padStart(4, '0');
  writeFileSync(join(OUT, n + '.png'), Buffer.from(s.data, 'base64'));
  names.push(n + ' ' + label);
  frame++;
}

for (const [st, count] of SEQ) {
  await ev('window.dshNear.state(' + JSON.stringify(st) + ')');
  for (let i = 0; i < count; i++) {
    await grab(st);
    await sleep(STEP);
  }
}
// 摸头：按下那一瞬的反应
await ev('window.dshNear.pat("head")');
for (let i = 0; i < 12; i++) { await grab('pat'); await sleep(STEP); }

writeFileSync(join(OUT, 'labels.txt'), names.join('\n'), 'utf8');
console.log('录了 ' + frame + ' 帧 →', OUT);
ws.close(); child.kill(); process.exit(0);
