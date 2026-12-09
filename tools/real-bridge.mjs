// 真桥：把 dsh headless 的 JSON 流，转成调试台能吃的 SSE。
//
//   node tools/real-bridge.mjs 8897 --file tools/__task.txt
//   调试台：http://127.0.0.1:8899/viz-lab.html?lab=1&sse=http://127.0.0.1:8897/stream
//
// 三条设计，都是被坑出来的：
//
// ① 桥不跟着浏览器生命周期走。
//    第一版在 res close 时 kill 子进程，结果页面一重连（或者 headless 浏览器截图那一下）
//    就把跑到一半的 agent 杀了，表现是「连上了，一条事件都没收到」。
//    现在跑一次跑到底，产出缓存起来，新连接先把缓存重放一遍。
//
// ② thinking 直接转成协议里的 reason。
//    模型的原始推理本来就在 {"type":"thinking"} 这条流里，
//    不用另开一个事件让它自己压缩——这边转一下，网页那个折叠面板就吃到真货了。
//
// ③ 正文原样下发，不做协议判断。
//    @@EV 的合法性交给网页那边的 AttackStream，两边看同一份数据，出问题才好定位。

import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const DSH_ROOT = 'C:\\newfolder\\resources\\app\\dsh';
const DSH_BIN = DSH_ROOT + '\\node_modules\\@deepseek-ai\\dsh\\lib\\bin.js';

const PORT = Number(process.argv[2] || 8897);
let TASK;
const fileArg = process.argv.indexOf('--file');
if (fileArg > 0) TASK = readFileSync(resolve(process.argv[fileArg + 1]), 'utf8');
else if (process.argv[3] && !process.argv[3].startsWith('--')) TASK = process.argv.slice(3).join(' ');
else TASK = '只输出一行：@@EV {"t":"think","job":"j1","text":"连上了"}';

const chunks = [];          // 产出过的所有载荷，重连时重放
const subs = new Set();     // 当前在听的响应
let running = false;
let finished = false;
let lastCode = null;

function send(res, obj) {
  try { res.write('data: ' + JSON.stringify(obj) + '\n\n'); } catch (_) {}
}

function broadcast(obj) {
  chunks.push(obj);
  for (const r of subs) send(r, obj);
}

function startRun() {
  if (running || finished) return;
  running = true;
  console.log('--- 起 headless ---');

  const child = spawn(process.execPath, [
    DSH_BIN, 'headless', '--json',
    '--permission-mode', 'workspace-write',
    '--approval-policy', 'never'
  ], { cwd: DSH_ROOT, stdio: ['pipe', 'pipe', 'pipe'] });

  child.stdin.write(TASK);
  child.stdin.end();

  let buf = '';
  let nReason = 0, nText = 0;

  child.stdout.on('data', (d) => {
    buf += d.toString('utf8');
    let i;
    while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i);
      buf = buf.slice(i + 1);
      if (!line.trim()) continue;
      let ev;
      try { ev = JSON.parse(line); } catch { continue; }

      if (ev.type === 'thinking' && ev.text) {
        nReason++;
        broadcast({ c: '@@EV ' + JSON.stringify({ t: 'reason', job: '', text: ev.text }) + '\n' });
      } else if (ev.type === 'text' && typeof ev.text === 'string') {
        nText++;
        broadcast({ c: ev.text.endsWith('\n') ? ev.text : ev.text + '\n' });
      } else if (ev.type === 'error') {
        broadcast({ c: '@@EV ' + JSON.stringify({ t: 'error', job: '', text: String(ev.message || '出错') }) + '\n' });
      }
    }
  });

  child.stderr.on('data', (d) => {
    const s = d.toString('utf8').trim();
    if (s) console.log('[stderr]', s.slice(0, 160));
  });

  child.on('close', (code, signal) => {
    running = false; finished = true; lastCode = code;
    console.log('--- headless 结束 code=' + code + ' signal=' + signal +
                ' · reason ' + nReason + ' 条 · 正文 ' + nText + ' 段 ---');
    for (const r of subs) {
      try { r.write('event: done\ndata: {}\n\n'); r.end(); } catch (_) {}
    }
    subs.clear();
  });
}

createServer((req, res) => {
  const url = (req.url || '/').split('?')[0];

  if (url === '/stream') {
    res.writeHead(200, {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'no-cache',
      'Connection': 'keep-alive',
      'Access-Control-Allow-Origin': '*',
      'X-Accel-Buffering': 'no'
    });
    res.write(': connected\n\n');
    res.write('retry: 1000\n\n');

    // 先把已经产出的重放一遍——浏览器重连、页面刷新都不会丢
    for (const c of chunks) send(res, c);
    if (finished) {
      res.write('event: done\ndata: {}\n\n');
      res.end();
      return;
    }
    subs.add(res);
    res.on('close', () => subs.delete(res));   // 断的是这个观众，不是 agent
    startRun();
    return;
  }

  if (url === '/restart') {
    chunks.length = 0; finished = false; lastCode = null;
    res.writeHead(200, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('已清空，下次连接重新跑\n');
    startRun();
    return;
  }

  if (url === '/') {
    res.writeHead(200, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('real bridge · /stream 拉流 · /restart 重跑\n' +
            '状态：' + (running ? '跑着' : (finished ? '已结束 code=' + lastCode : '待命')) +
            ' · 已产出 ' + chunks.length + ' 段\n');
    return;
  }

  res.writeHead(404); res.end('404');
}).listen(PORT, '127.0.0.1', () => {
  console.log('真桥 http://127.0.0.1:' + PORT + '/stream');
  console.log('调试台 http://127.0.0.1:8899/viz-lab.html?lab=1&sse=http://127.0.0.1:' + PORT + '/stream');
  console.log('任务：' + TASK.slice(0, 70).replace(/\n/g, ' '));
});
