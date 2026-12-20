// 并行分段下载（8 段同时跑，不是一段一段串）
// 用法: node tools/dl-par.mjs <url> <out> [parts=8]
import { createWriteStream, existsSync, statSync, readFileSync, unlinkSync } from 'node:fs';
import { spawn, execFileSync } from 'node:child_process';

const url = process.argv[2];
const out = process.argv[3];
const parts = Number(process.argv[4] || 8);
if (!url || !out) { console.log('用法: node tools/dl-par.mjs <url> <out> [parts]'); process.exit(2); }

const PROXY = 'http://127.0.0.1:7897';

const probe = execFileSync('curl.exe', ['-sS', '-m', '60', '-x', PROXY, '-r', '0-0', '-L', '-D', '-', '-o', 'NUL', url], { encoding: 'utf8' });
const total = Number((/Content-Range:\s*bytes\s+\d+-\d+\/(\d+)/i.exec(probe) || [])[1] || 0);
if (!total) { console.log('拿不到总长'); process.exit(1); }
console.log('total', total, 'bytes →', parts, '段');

const chunk = Math.ceil(total / parts);
const jobs = [];
for (let i = 0; i < parts; i++) {
  const from = i * chunk;
  const to = Math.min(total - 1, (i + 1) * chunk - 1);
  const f = `${out}.p${i}`;
  jobs.push({ i, from, to, f });
}

const run = (j) => new Promise((resolve) => {
  if (existsSync(j.f) && statSync(j.f).size === j.to - j.from + 1) { console.log(`段 ${j.i}: 已有，跳过`); resolve(true); return; }
  const args = ['-sS', '-L', '-m', '3000', '-x', PROXY, '-r', `${j.from}-${j.to}`, '-o', j.f, url];
  const p = spawn('curl.exe', args, { stdio: 'ignore' });
  p.on('exit', () => {
    const ok = existsSync(j.f) && statSync(j.f).size === j.to - j.from + 1;
    console.log(`段 ${j.i}: ${ok ? '完成' : '不完整 ' + (existsSync(j.f) ? statSync(j.f).size : 0) + '/' + (j.to - j.from + 1)}`);
    resolve(ok);
  });
});

// 同时跑
const results = await Promise.all(jobs.map(run));
if (results.some((x) => !x)) { console.log('有段失败'); process.exit(1); }

const fd = createWriteStream(out);
for (const j of jobs) fd.write(readFileSync(j.f));
fd.end();
await new Promise((resolve, reject) => { fd.on('finish', resolve); fd.on('error', reject); });
console.log('拼好了', out, statSync(out).size, 'bytes');
for (const j of jobs) { try { unlinkSync(j.f); } catch {} }
