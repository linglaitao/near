// 扫「把 CGRect 当 CGSize 用」这类类型错。
//
// 已栽的：`UIBezierPath(ovalIn: CGRect(origin: .zero, size: web.bounds))` ——
// `web.bounds` 本来就是 CGRect，塞进 size 位置就是 CGSize ← CGRect，编不过。
// 编译器报的是 "cannot convert value of type 'CGRect' to expected argument
// type 'CGSize'"，一眼能看懂，但本地没 swiftc 就得靠推。
//
// 判据（只看真正会错的写法，不追求覆盖全）：
//   · `size: <expr>` 里 expr 的名字带 bounds / frame / rect / .bounds
//   · `CGRect(origin: .zero, size: xxx)` 的 xxx 明显是 CGRect
//
// 用法：node tools/swift-types.mjs
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

const DIR = 'ios/Near';
const files = readdirSync(DIR).filter((f) => f.endsWith('.swift'));

/** 变量名 → 它大概是 CGRect 还是 CGSize（按赋值右侧猜） */
const RECT_RE = /(bounds|frame|\.rect\b|Rect\b|cgRect)/;
const SIZE_RE = /^(CGSize|\.size$|size$)/;

const problems = [];

for (const f of files) {
  const src = readFileSync(join(DIR, f), 'utf8');
  const lines = src.split('\n');

  // 先收集：哪个名字赋的是 CGRect（`let b = web.bounds` / `let r: CGRect = ...`）
  const rectVars = new Set();
  const sizeVars = new Set();
  lines.forEach((raw) => {
    const t = raw.replace(/\/\/.*$/, '');
    const m = t.match(/\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*([A-Za-z]+))?\s*=\s*(.+)$/);
    if (!m) return;
    const [, name, type, rhs] = m;
    if (type === 'CGRect') { rectVars.add(name); return; }
    if (type === 'CGSize') { sizeVars.add(name); return; }
    if (RECT_RE.test(rhs) && !/CGSize\(/.test(rhs)) rectVars.add(name);
    if (/CGSize\(|\.size\b/.test(rhs)) sizeVars.add(name);
  });

  lines.forEach((raw, i) => {
    const t = raw.trim();
    if (t.startsWith('//') || t.startsWith('///')) return;
    const code = raw.replace(/"(?:[^"\\]|\\.)*"/g, '""');

    // `size: b` 里 b 是 CGRect
    let m;
    const re = /\bsize:\s*([A-Za-z_][A-Za-z0-9_]*)\b/g;
    while ((m = re.exec(code))) {
      const name = m[1];
      if (rectVars.has(name) && !sizeVars.has(name)) {
        problems.push({ file: f, line: i + 1, why: 'size: ' + name + ' （这是 CGRect）', text: t.slice(0, 110) });
      }
    }
    // 明显把一个 .bounds 塞进 size:
    if (/\bsize:\s*[A-Za-z_][A-Za-z0-9_]*\.(bounds|frame)\b/.test(code)) {
      problems.push({ file: f, line: i + 1, why: 'size: xxx.bounds/frame', text: t.slice(0, 110) });
    }
  });
}

console.log('CGRect 变量：' + ([...rectVarsAny()].join(', ') || '（无）'));

function rectVarsAny() {
  const out = new Set();
  for (const f of files) {
    const lines = readFileSync(join(DIR, f), 'utf8').split('\n');
    lines.forEach((raw) => {
      const t = raw.replace(/\/\/.*$/, '');
      const m = t.match(/\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+)$/);
      if (m && RECT_RE.test(m[2]) && !/CGSize\(/.test(m[2])) out.add(m[1]);
    });
  }
  return out;
}

if (!problems.length) {
  console.log('✓ 没扫到 CGRect/CGSize 混用');
} else {
  console.log('\n可疑 ' + problems.length + ' 处：');
  for (const p of problems) {
    console.log('  ' + p.file + ':' + p.line + '  [' + p.why + ']');
    console.log('      ' + p.text);
  }
}
process.exit(problems.length ? 1 : 0);
