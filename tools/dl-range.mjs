// 分段并行下载一个大文件（GitHub Release 资产）。
// 单连接走代理只有几十 KB/s，8 段并行能快 4~6 倍。
// 用法: node tools/dl-range.mjs <url> <输出路径> [段数=8]
import { createWriteStream, existsSync, statSync, readFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

const url = process.argv[2];
const out = process.argv[3];
const parts = Number(process.argv[4] || 8);
if (!url || !out) { console.log('用法: node tools/dl-range.mjs <url> <out> [parts]'); process.exit(2); }

const PROXY = 'http://127.0.0.1:7897';
const curl = (args, opts) => execFileSync('curl.exe', args, { maxBuffer: 1024 * 1024, ...opts });

// 用 `-r 0-0` 探总长（Content-Range: bytes 0-0/总长 最稳：HEAD 走 302 时
// 会先回一条 Content-Length: 0，容易抓错）
const probe = curl(['-sS', '-m', '60', '-x', PROXY, '-r', '0-0', '-L', '-D', '-', '-o', 'NUL', url], { encoding: 'utf8' });
const total = Number((/Content-Range:\s*bytes\s+\d+-\d+\/(\d+)/i.exec(probe) || [])[1] || 0);
if (!total) { console.log('拿不到总长'); process.exit(1); }
console.log('total', total, 'bytes →', parts, '段');

const chunk = Math.ceil(total / parts);
const tmp = [];
let ok = 0;

for (let i = 0; i < parts; i++) {
  const from = i * chunk;
  const to = Math.min(total - 1, (i + 1) * chunk - 1);
  const f = `${out}.p${i}`;
  tmp.push(f);
  console.log(`段 ${i}: ${from}-${to} (${((to - from + 1) / 1048576).toFixed(1)} MB)`);
  // 单段失败重试 3 次
  let done = false;
  for (let attempt = 1; attempt <= 3 && !done; attempt++) {
    try {
      curl(['-sS', '-L', '-m', '1800', '-x', PROXY, '-r', `${from}-${to}`, '-o', f, url]);
      if (existsSync(f) && statSync(f).size === to - from + 1) done = true;
      else console.log(`  段 ${i} 第 ${attempt} 次不完整：${existsSync(f) ? statSync(f).size : 0}/${to - from + 1}`);
    } catch (e) {
      console.log(`  段 ${i} 第 ${attempt} 次失败：${String(e).slice(0, 100)}`);
    }
  }
  if (done) ok++;
}

if (ok !== parts) { console.log(`只有 ${ok}/${parts} 段完整，拼不了`); process.exit(1); }
// 拼接
const fd = createWriteStream(out);
for (const f of tmp) fd.write(readFileSync(f));
fd.end();
// **等 flush 完再 stat** —— 原来 write 完就 stat，文件还没落盘 → ENOENT
await new Promise((resolve, reject) => {
  fd.on('finish', resolve);
  fd.on('error', reject);
});
console.log('拼好了', out, statSync(out).size, 'bytes');
