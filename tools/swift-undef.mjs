// 扫「调用了但整个项目里找不到定义」的私有方法。
//
// 为什么需要这个：本地是 Windows，没有 Xcode，编不了。上一批连炸四次
// 全是这类 —— `firstThinkingLine` / `Self.xxx` 写了调用点、定义忘了补，
// 一路推到 Codemagic 才报 `cannot find 'xxx' in scope`，白等一趟。
//
// 扫的是 `Self.foo(` / `self.foo(` 这种明确指向本类型的调用，
// 加探针看全项目有没有 `func foo(`。不做类型推断，只是粗筛；
// 误报靠人工瞄一眼，漏报比误报危险得多。
//
// 用法：node tools/swift-undef.mjs
import { readFileSync, readdirSync } from 'node:fs';
import { join, dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const dir = resolve(here, '..', 'ios', 'Near');

const files = readdirSync(dir).filter((f) => f.endsWith('.swift'));

/** 全项目所有 `func 名字(` 的定义（含 `static func` / `private func` …） */
const defined = new Set();
/** 所有 `var 名字` / `let 名字` 属性（属性不算方法，但要放行） */
const props = new Set();

for (const f of files) {
  const src = readFileSync(join(dir, f), 'utf8');
  for (const m of src.matchAll(/\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*[<(]/g)) defined.add(m[1]);
  for (const m of src.matchAll(/\b(?:var|let)\s+([A-Za-z_][A-Za-z0-9_]*)/g)) props.add(m[1]);
  // 枚举 case / 结构体成员也可能是被 `Self.x` 引用的
  for (const m of src.matchAll(/\bcase\s+([A-Za-z_][A-Za-z0-9_]*)/g)) props.add(m[1]);
}

// SwiftUI / Foundation 里那些高频的、没定义但完全正常的（协议要求、外部类型）
const WHITELIST = new Set([
  // 类型自身固有
  'init', 'self', 'self$',
  // 常见的静态成员访问会被误当调用
  'main', 'shared', 'standard', 'default',
  // `extension View` 里 `self.background(` / `self.overlay(` / `self.frame(`
  // 是 SwiftUI 自己的修饰符，不是本类型的方法
  'background', 'overlay', 'frame', 'padding', 'foregroundStyle', 'foregroundColor',
  'clipShape', 'mask', 'shadow', 'offset', 'scaleEffect', 'opacity', 'task',
  'onAppear', 'onDisappear', 'onChange', 'onTapGesture', 'gesture', 'sheet',
  'presentationDetents', 'transition', 'animation', 'lineLimit', 'font'
]);

const problems = [];

for (const f of files) {
  const src = readFileSync(join(dir, f), 'utf8');
  const lines = src.split('\n');
  lines.forEach((line, i) => {
    // 跳注释
    const code = line.replace(/\/\/.*$/, '');
    for (const m of code.matchAll(/\b(?:Self|self)\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)\s*\(/g)) {
      const name = m[1];
      if (WHITELIST.has(name)) continue;
      if (defined.has(name)) continue;
      if (props.has(name)) continue;     // 属性当闭包用的情况，放行
      problems.push({ file: f, line: i + 1, name, text: line.trim() });
    }
  });
}

if (!problems.length) {
  console.log('✓ 没扫到「Self.xxx( 调用无定义」的');
} else {
  console.log('可疑 ' + problems.length + ' 处（人工瞄一眼）：');
  for (const p of problems) {
    console.log('  ' + p.file + ':' + p.line + '  ' + p.name + '()');
    console.log('      ' + p.text.slice(0, 120));
  }
}
console.log('扫了 ' + files.length + ' 个文件，定义 ' + defined.size + ' 个 func');

// ---------- ② 命名空间静态成员：`Palette.xxx` / `Metrics.xxx` / `Icon.xxx` ----------
//
// 真实栽过的：写 `.padding(.bottom, Palette.dockH + …)`，而 `dockH` 住在
// `Metrics` 里、`Palette` 根本没有这个成员 —— 编译报
//   type 'Palette' has no member 'dockH'
// 上面那条只扫 `Self.x(`，扫不到这类。
//
// **只查这三个命名空间**（项目里所有「一堆静态常量」都在这三处）。
// 不泛化到所有类型：`AppTab.look` / `TranscriptLevel.allCases` 这种
// 「成员在 extension 或系统协议里」的情况太多，泛化之后误报淹掉真问题。
const NAMESPACES = ['Palette', 'Metrics', 'Icon'];

/** 从某个 enum 块里收集 static let/var/func 和 case */
function collectMembers(file, name) {
  const src = readFileSync(join(dir, file), 'utf8');
  const out = new Set();
  let inside = false;
  for (const line of src.split('\n')) {
    const t = line.trim();
    if (!inside) {
      if (new RegExp('^(?:public |internal |private |fileprivate )?(?:enum|struct)\\s+' + name + '\\b').test(t)) {
        inside = true;
      }
      continue;
    }
    if (t.startsWith('}')) break;      // 顶格闭合，这个类型结束
    for (const m of line.matchAll(/\bstatic\s+(?:let|var|func)\s+([A-Za-z_][A-Za-z0-9_]*)/g)) out.add(m[1]);
    for (const m of line.matchAll(/^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)/g)) out.add(m[1]);
  }
  return out;
}

const nsMembers = new Map();
for (const ns of NAMESPACES) {
  const merged = new Set();
  for (const f of files) for (const m of collectMembers(f, ns)) merged.add(m);
  nsMembers.set(ns, merged);
}

const nsProblems = [];
for (const f of files) {
  const src = readFileSync(join(dir, f), 'utf8');
  src.split('\n').forEach((line, i) => {
    // 注释整行跳过（说明里会提到成员名）
    if (/^\s*(\/\/|\/\*|\*)/.test(line)) return;
    const code = line.replace(/\/\/.*$/, '');
    for (const ns of NAMESPACES) {
      const re = new RegExp('\\b' + ns + '\\.([A-Za-z_][A-Za-z0-9_]*)', 'g');
      let m;
      while ((m = re.exec(code))) {
        const member = m[1];
        const members = nsMembers.get(ns);
        if (members.has(member)) continue;
        // 这三个命名空间里没声明、但确实存在的（比如 Color 的语义色转发）
        nsProblems.push({ file: f, line: i + 1, ns, member, text: line.trim() });
      }
    }
  });
}

if (!nsProblems.length) {
  console.log('✓ 没扫到「命名空间成员不存在」的');
} else {
  console.log('\n可疑 ' + nsProblems.length + ' 处（类型里查不到这个成员）：');
  for (const p of nsProblems) {
    console.log('  ' + p.file + ':' + p.line + '  ' + p.ns + '.' + p.member);
    console.log('      ' + p.text.slice(0, 120));
  }
  process.exitCode = 1;
}
