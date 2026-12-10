// 验「按一下 / 按住摸头 / 揉 / 点空处 / 拖拽」这五种手势的手感对不对。
//
// 光看代码不算：手指事件是合成的还是真的、按住多久算摸，
// 只有真在浏览器里按下才看得出。这里用 CDP 的 Input.dispatchTouchEvent
// 合成手势，再读 `dshNear.hook().pats` 与 `lastPat` 确认哪一下真的进了 react()。
//
// 用法：node tools/live2d-pat.mjs
import { spawn } from 'node:child_process';
import { resolve } from 'node:path';
import { tmpdir } from 'node:os';

const PAGE = process.argv[2] || 'http://127.0.0.1:8897/live2d-lab.html';
const VW = 420, VH = 860;
const PORT = 9950 + Math.floor(Math.random() * 40);
const EDGE = 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const profile = resolve(tmpdir(), 'l2dpat-' + Date.now());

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
const logs = [];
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
    return;
  }
  if (m.method === 'Runtime.exceptionThrown') {
    logs.push('EXC ' + ((m.params.exceptionDetails.exception || {}).description || m.params.exceptionDetails.text));
  }
});
await new Promise((r) => ws.addEventListener('open', r));

async function ev(expr) {
  const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails).slice(0, 300));
  return r.result && r.result.value;
}

await send('Page.enable'); await send('Runtime.enable');
await send('Emulation.setDeviceMetricsOverride', { width: VW, height: VH, deviceScaleFactor: 2, mobile: true });
await send('Emulation.setTouchEmulationEnabled', { enabled: true, maxTouchPoints: 5 });
await send('Page.navigate', { url: PAGE });

let ready = false;
for (let i = 0; i < 60; i++) {
  await sleep(500);
  try { ready = await ev('!!(window.dshNear && window.dshNear.isReady && window.dshNear.isReady())'); if (ready) break; } catch {}
}
console.log('就绪:', ready);
if (!ready) { ws.close(); child.kill(); process.exit(1); }

// 关待机随机动作；nativeTap=false → 模拟圆脸（网页自己管点与摸）
await ev('window.dshNear.setConfig({idleAnim:false, nativeGaze:false, nativeTap:false})');

async function pats() {
  const h = JSON.parse(await ev('JSON.stringify(window.dshNear.hook())'));
  return { n: h.pats, last: h.lastPat };
}
async function reset() { await ev('window.dshNear.reset(); true;'); }

const cx = Math.round(VW * 0.5);
const cy = Math.round(VH * 0.18);   // 上身：圆脸与全身都算头

async function touch(type, pts) {
  await send('Input.dispatchTouchEvent', {
    type, touchPoints: pts.map((p, i) => ({ x: p[0], y: p[1], id: i + 1 }))
  });
}

async function caseRun(name, fn, expect) {
  const before = await pats();
  await fn();
  await sleep(420);
  const after = await pats();
  const got = after.n - before.n;
  const ok = expect(got) ? 'PASS' : 'FAIL';
  console.log(`${ok} ${name}: 触发 ${got} 次  last=${JSON.stringify(after.last)}`);
  return got;
}

// ① 点一下：按下 80ms 抬起 → 1 次
await caseRun('① 点一下', async () => {
  await touch('touchStart', [[cx, cy]]);
  await sleep(80);
  await touch('touchEnd', []);
}, (n) => n === 1);

// ② 按住 1 秒不放 → 1 次（超 440ms 那一下）
await caseRun('② 按住 1 秒', async () => {
  await touch('touchStart', [[cx, cy]]);
  await sleep(1000);
  await touch('touchEnd', []);
}, (n) => n === 1);

// ③ 按住来回揉 12 次移动（每 4 次一次，冷却 260ms）→ 至少 2 次
await caseRun('③ 揉 12 次移动', async () => {
  await touch('touchStart', [[cx, cy]]);
  for (let i = 0; i < 12; i++) {
    const x = cx + (i % 2 === 0 ? 6 : -6);
    await send('Input.dispatchTouchEvent', { type: 'touchMove', touchPoints: [{ x, y: cy, id: 1 }] });
    await sleep(70);
  }
  await touch('touchEnd', []);
}, (n) => n >= 2);

// ④ 点下半截空处 → 0 次
await caseRun('④ 点下半截空处', async () => {
  await touch('touchStart', [[cx, Math.round(VH * 0.92)]]);
  await sleep(80);
  await touch('touchEnd', []);
}, (n) => n === 0);

// ⑤ 拖拽 60px → 0 次（不是点）
await caseRun('⑤ 拖拽 60px', async () => {
  await touch('touchStart', [[cx, cy]]);
  await send('Input.dispatchTouchEvent', { type: 'touchMove', touchPoints: [{ x: cx + 60, y: cy + 60, id: 1 }] });
  await sleep(60);
  await touch('touchEnd', []);
}, (n) => n === 0);

// ⑥ 原生接管模式（nativeTap=true，全身形态）→ 点一下该是 0 次，交给原生
await ev('window.dshNear.setConfig({nativeTap:true})');
await caseRun('⑥ nativeTap=true 点一下（应交给原生）', async () => {
  await touch('touchStart', [[cx, cy]]);
  await sleep(80);
  await touch('touchEnd', []);
}, (n) => n === 0);

console.log('\n控制台:', logs.length ? logs.slice(0, 6).join('\n') : '干净');
ws.close(); child.kill(); process.exit(0);
