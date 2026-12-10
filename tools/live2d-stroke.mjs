// 验「摸头」这一下：会不会抖、会不会摸一会儿就黑脸。
//
// 具体验两个数：
//   ① 抖动 —— 摸着期间逐帧记 model.position.y，看它有没有反复上下跳。
//      上一版每揉一下就重设 touchedAt，位置在「下沉 3pt → 弹回」之间抖
//   ② 黑脸 —— 摸 3 秒，看最后的表情是不是还剩在 annoyed（阈值 4 被蹭满）
//
// 用法：node tools/live2d-stroke.mjs
import { spawn } from 'node:child_process';
import { resolve } from 'node:path';
import { tmpdir } from 'node:os';

const PAGE = process.argv[2] || 'http://127.0.0.1:8897/live2d-lab.html';
const VW = 420, VH = 860;
const PORT = 9970 + Math.floor(Math.random() * 25);
const EDGE = 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const profile = resolve(tmpdir(), 'l2dstk' + Date.now());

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
  if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails).slice(0, 250));
  return r.result && r.result.value;
}

await send('Page.enable'); await send('Runtime.enable');
await send('Emulation.setDeviceMetricsOverride', { width: VW, height: VH, deviceScaleFactor: 1, mobile: true });
await send('Emulation.setTouchEmulationEnabled', { enabled: true, maxTouchPoints: 5 });
await send('Page.navigate', { url: PAGE });

for (let i = 0; i < 60; i++) {
  await sleep(500);
  if (await ev('!!(window.dshNear && window.dshNear.isReady && window.dshNear.isReady())')) break;
}
await ev('window.dshNear.setConfig({idleAnim:false, nativeGaze:false, nativeTap:false})');
await ev('window.dshNear.state("idle")');
await sleep(1200);

const cx = Math.round(VW * 0.5);
const cy = Math.round(VH * 0.18);

// 在页面里起一个逐帧采样器，记 model.position.y 和最后的表情名
await ev(`
  window.__trace = [];
  window.__emoSeen = [];
  (function () {
    var last = -1;
    function tick() {
      requestAnimationFrame(tick);
      try {
        var p = window.__probe();
        window.__trace.push([Math.round(performance.now()), +(p.modelY != null ? p.modelY : 0)]);
      } catch (e) {}
    }
    tick();
  })();
  true;
`);
console.log('探针里有没有 modelY:', await ev('JSON.stringify(Object.keys(window.__probe()).slice(0, 20))'));

// 按住不放，3 秒
await send('Input.dispatchTouchEvent', { type: 'touchStart', touchPoints: [{ x: cx, y: cy, id: 1 }] });
// 期间来回揉（真实摸头的动作）
for (let i = 0; i < 24; i++) {
  const x = cx + (i % 2 === 0 ? 10 : -10);
  await send('Input.dispatchTouchEvent', { type: 'touchMove', touchPoints: [{ x, y: cy, id: 1 }] });
  await sleep(120);
}
await send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
await sleep(600);

const hook = JSON.parse(await ev('JSON.stringify(window.dshNear.hook())'));
console.log('\n摸 3 秒的结果：');
console.log('  react/摸 触发次数:', hook.pats, '(期望 1 —— 整段按住只算一次)');
console.log('  lastPat:', JSON.stringify(hook.lastPat));

// 表情：看还在不在 annoyed
const emoNow = await ev('JSON.stringify(window.__probe && window.__probe().emo || null)');
console.log('  当前表情参数:', emoNow);

const trace = JSON.parse(await ev('JSON.stringify(window.__trace || [])'));
console.log('  采样帧数:', trace.length);

// 抖动量：相邻帧 y 的差值反复变号的次数
let flips = 0, prevSign = 0, maxJump = 0;
for (let i = 1; i < trace.length; i++) {
  const d = trace[i][1] - trace[i - 1][1];
  if (Math.abs(d) > maxJump) maxJump = Math.abs(d);
  const s = Math.sign(d);
  if (s !== 0 && s !== prevSign && prevSign !== 0) flips++;
  if (s !== 0) prevSign = s;
}
console.log('  位置 y 最大单帧跳变:', maxJump.toFixed(2), 'pt');
console.log('  方向反复变号次数:', flips, '(抖动就是这个数高)');

console.log('\n判定：');
console.log((hook.pats === 1 ? 'PASS' : 'FAIL') + ' 整段按住只算一次反应');
// 1.6pt 是按压那一小段本身（260ms 滑到底），不是抖；
// 抖的特征是「反复变号」，所以主判据看 flips
console.log((flips <= 4 ? 'PASS' : 'FAIL') + ' 不来回抖（方向变号 ≤ 4）');
console.log((maxJump <= 2.0 ? 'PASS' : 'FAIL') + ' 单帧不跳（≤ 2pt，按压过程本身约 1.6pt）');
// 表情：不该是 annoyed 那组（cheek 0.12 / mouth -0.62）
const e = JSON.parse(emoNow || 'null');
const annoyed = e && Math.abs(e.mouth + 0.62) < 0.15;
console.log((annoyed ? 'FAIL' : 'PASS') + ' 没黑脸（摸完不是 annoyed）');
console.log('  表情值 ' + emoNow);

ws.close(); child.kill(); process.exit(0);
