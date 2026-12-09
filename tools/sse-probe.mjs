// 直接拉一次 SSE 看原始字节，不经过浏览器。
// 浏览器那层变量太多，先确认桥本身有没有吐东西。
const url = process.argv[2] || 'http://127.0.0.1:8897/stream';
const limitMs = Number(process.argv[3] || 90000);

const ctrl = new AbortController();
const timer = setTimeout(() => ctrl.abort(), limitMs);

console.log('连', url);
const t0 = Date.now();

try {
  const r = await fetch(url, { signal: ctrl.signal });
  console.log('HTTP', r.status, r.headers.get('content-type'));
  const reader = r.body.getReader();
  const dec = new TextDecoder();
  let n = 0, bytes = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    bytes += value.length;
    const s = dec.decode(value, { stream: true });
    for (const line of s.split('\n')) {
      if (!line.startsWith('data: ')) continue;
      n++;
      const ms = Date.now() - t0;
      if (n <= 12) console.log('+' + ms + 'ms  ' + line.slice(0, 160));
    }
    if (n > 0 && n % 10 === 0) console.log('… 已收 ' + n + ' 条，' + bytes + ' 字节');
  }
  console.log('结束：' + n + ' 条 data，' + bytes + ' 字节，用时 ' + (Date.now() - t0) + 'ms');
} catch (e) {
  console.log('中断：' + e.message + ' · 已过 ' + (Date.now() - t0) + 'ms');
} finally {
  clearTimeout(timer);
}
