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

// ---------- Set<AnyObject> 这类「泛型约束不满足」的写法 ----------
//
// Swift 的 `Set<Element>` 要求 `Element: Hashable`。`AnyObject` 不满足 ——
// 这是**编译期错**，上面那套结构检查一条都报不出来，只能等云端构建排队
// 二十分钟之后在日志里看见一句
//   `type 'AnyObject' does not conform to protocol 'Hashable'`
//
// 已经栽过：写 `coll as? Set<AnyObject>` 想接 `plugInKitPlugins` 的 NSSet 形态。
// 正确写法是 `as? NSSet` + `.allObjects`
const BAD_GENERIC = [
  { re: /Set<AnyObject>/, fix: '`NSSet` + `.allObjects`' },
  { re: /\bSet<Any\b/, fix: '`NSSet` + `.allObjects`' },
  { re: /Dictionary<AnyObject,/, fix: '`NSDictionary` + 转换' },
  { re: /\[AnyObject:\s*AnyObject\]/, fix: '`NSDictionary` + 转换' },
  // **`NSSet.allObjects` 是 `[Any]`，不是 `[AnyObject]`。**
  // 直接赋给 `[AnyObject]` 编不过：
  //   `cannot assign value of type '[Any]' to type '[AnyObject]'`
  // 这是紧跟上面那条之后栽的第二个 —— 我当时想当然以为 allObjects 给 [AnyObject]
  { re: /=\s*[A-Za-z_][A-Za-z0-9_]*\.allObjects\s*$/, fix: '`.allObjects.map { $0 as AnyObject }`' },
  { re: /=\s*[A-Za-z_][A-Za-z0-9_]*\.allObjects\s*\)/, fix: '`.allObjects.map { $0 as AnyObject }`' }
];
const genericHits = [];
for (const f of files) {
  const lines = readFileSync(join(DIR, f), 'utf8').split('\n');
  lines.forEach((raw, i) => {
    // **剥注释。** 解释里会引用这些坏写法（比如本文件的注释）
    const t = raw.trim();
    if (t.startsWith('//') || t.startsWith('*') || t.startsWith('/*')) return;
    for (const { re, fix } of BAD_GENERIC) {
      if (re.test(raw)) genericHits.push(`${f}:${i + 1}  ${t.slice(0, 90)}  → 改用 ${fix}`);
    }
  });
}

// ---------- 结构体名和函数名撞车：`statfs(path, &x)` 这种写法编不过 ----------
//
// **真实栽过**：写 `Darwin.statfs(rootApplication, &sfs) == 0`，编译报
//   `argument passed to call that takes no arguments`
//   `referencing operator function '==' on 'BinaryInteger' requires that
//    'statfs' conform to 'BinaryInteger'`
//
// 原因：`statfs` 在 Swift 里同时是**结构体名**和**C 函数名**。
// 直接调用会被解析成「用参数构造一个 statfs 结构体」——
// 加 `Darwin.` 前缀也救不回来（`Darwin.statfs` 指的仍是那个类型）。
// 唯一正确写法是 `dlsym` 取函数指针再调。
//
// 同类陷阱：`stat` / `time` / `clock` / `utime` 这些「结构体与函数同名」的
const BAD_TYPENAME_CALL = [
  { re: /\b(?:Darwin\.)?statfs\s*\([A-Za-z_]/, fix: 'dlsym 取 statfs 函数指针' },
  { re: /\b(?:Darwin\.)?\bstat\s*\([A-Za-z_&]/, fix: 'dlsym 取 stat 函数指针' }
];
const typeCallHits = [];
for (const f of files) {
  const lines = readFileSync(join(DIR, f), 'utf8').split('\n');
  lines.forEach((raw, i) => {
    const t = raw.trim();
    if (t.startsWith('//') || t.startsWith('*') || t.startsWith('/*')) return;
    const code = raw.replace(/"(?:[^"\\]|\\.)*"/g, '""');
    for (const { re, fix } of BAD_TYPENAME_CALL) {
      // `statfs()` 零参是合法的（造一个空结构体），只有带参数才是误用
      if (re.test(code)) typeCallHits.push(`${f}:${i + 1}  ${t.slice(0, 80)}  → ${fix}`);
    }
  });
}

console.log('CGRect 变量：' + ([...rectVarsAny()].join(', ') || '（无）'));
if (!typeCallHits.length) {
  console.log('✓ 没有「结构体名当函数调」的（statfs/stat 这类同名陷阱）');
} else {
  console.log('\n同名陷阱 ' + typeCallHits.length + ' 处：');
  for (const h of typeCallHits) console.log('  ' + h);
  problems.push({ file: '（见上）', line: 0, why: '结构体名当函数调', text: '' });
}
if (!genericHits.length) {
  console.log('✓ 没有 Set<AnyObject> 这类泛型约束不满足的写法');
} else {
  console.log('\n泛型约束不满足 ' + genericHits.length + ' 处（这类是编不过，不是风格）：');
  for (const h of genericHits.slice(0, 6)) console.log('  ' + h);
  problems.push({ file: '（见上）', line: 0, why: 'Set<AnyObject> 之类编不过', text: '' });
}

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
