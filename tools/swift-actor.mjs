// 扫「@MainActor 隔离的东西在非隔离上下文里被读」。
//
// 这次编挂就是因为这个：`EnginePresets` 整个类是 `@MainActor`，
// 而 `AppStore.bindAgentPresets()` 和 ChatView 的 body 都不是隔离上下文，
// 直接读 `$presets` / `lastError` 就报
//   main actor-isolated property ... can not be referenced from a nonisolated context
//
// 本机没有 swiftc，只能静态扫。规则粗暴但够用：
//   ① 哪些类型标了 @MainActor（记下它们的属性名）
//   ② 在没标 @MainActor 的文件/类型里出现 `Foo.shared.<它的属性>` → 报
//
// 用法：node tools/swift-actor.mjs
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

const DIR = 'ios/Near';
const files = readdirSync(DIR).filter((f) => f.endsWith('.swift'));

/** 标了 @MainActor 的类/结构 → 它的 @Published / var 成员名 */
const isolated = new Map();

for (const f of files) {
  const src = readFileSync(join(DIR, f), 'utf8');
  const lines = src.split('\n');
  for (let i = 0; i < lines.length; i++) {
    if (!/^@MainActor\s*$/.test(lines[i].trim())) continue;
    // 往下找紧邻的类型声明
    for (let j = i + 1; j < Math.min(i + 6, lines.length); j++) {
      const m = lines[j].match(/^(?:final\s+)?(?:class|struct)\s+([A-Za-z_][A-Za-z0-9_]*)/);
      if (m) {
        const name = m[1];
        const props = new Set();
        // 扫这个类型体内的成员（直到顶格的 }）
        for (let k = j + 1; k < lines.length; k++) {
          if (/^\}/.test(lines[k])) break;
          // **成员声明的形状比这一条正则允许的多。**
          //
          // 原来的判据只认 `    @Published var x`（@Published 紧贴 var），
          // 而实际上有三种写法都会被漏掉：
          //   `@Published private(set) var usage`   ← 中间夹访问控制
          //   `@Published fileprivate var x`
          //   `private(set) var x`（没 @Published）
          // 今晚就吃到了：`EnginePermission.usage` 是
          // `@Published private(set) var usage`，没进属性表，
          // 于是 `AppStore.usageFraction` 里那句跨 actor 读一直没被报出来
          const p = lines[k].match(
            /^\s{4}(?:@[A-Za-z_]+\s+)*(?:(?:private|fileprivate|internal|public)(?:\(set\))?\s+)*(?:var|let)\s+([A-Za-z_][A-Za-z0-9_]*)/);
          if (p) props.add(p[1]);
        }
        isolated.set(name, props);
        break;
      }
    }
  }
}

console.log('@MainActor 类型：' +
  [...isolated.keys()].map((k) => k + '(' + isolated.get(k).size + ')').join(', '));

// 哪些文件/类型是隔离的（粗略：文件里出现了 @MainActor 标在类型上）
const isolatedTypes = new Set(isolated.keys());

const problems = [];

/** 一个文件里被 `Task { @MainActor in }` 这类闭包包住的行区间。 */
function closureRangesOf(lines) {
  const ranges = [];
  for (let i = 0; i < lines.length; i++) {
    if (!/@MainActor/.test(lines[i])) continue;
    if (/^\s*@MainActor\s*$/.test(lines[i])) continue;      // 属性标注，另算
    if (/Task\s*\{|withAnimation|Button|do\s*\{/.test(lines[i]) || /\bin\s*$/.test(lines[i])) {
      // **从本行那个 `Task {` 的 `{` 开始算深度，不能从行首。**
      //
      // 今晚吃到的：`@Published var currentMode ... { didSet { ... Task { @MainActor in
      // self.pushPermissionPreset(picked) } } }` —— 这一行上有**两个** `{`
      // （`didSet {` 和 `Task {`）。从行首起算会把 didSet 那个也算进来，
      // 于是闭包范围一路扩到外层 `}`，把七十多行外的 `usageFraction`
      // 也当成了「在 @MainActor 闭包里」，那句真实的跨 actor 读被漏掉
      const openAt = lines[i].indexOf("{", lines[i].indexOf("Task"));
      // 第一行**只数那个 `{`**（它一定开了一层），后面的行正常数。
      //
      // 取 slice(openAt) 去数是不对的：单行写法 `Task { @MainActor in foo() }`
      // 同一行既开又合，深度从头到尾都是 0 —— `started` 永远不成立，
      // 范围就一路扩到几十行后（今晚就是，把 `usageFraction` 也吞了）。
      // 正确做法：从 openAt 那个 `{` **之后**开始算，深度初始 1
      let depth = 1, started = true, end = lines.length - 1;
      if (openAt < 0) { depth = 0; started = false; }
      for (let k = i; k < lines.length; k++) {
        if (k === i) {
          // 第一行：openAt 之后的字符（不含那个 `{`）
          const seg = openAt >= 0 ? lines[k].slice(openAt + 1) : lines[k];
          depth += (seg.match(/{/g) || []).length - (seg.match(/}/g) || []).length;
        } else {
          depth += (lines[k].match(/{/g) || []).length - (lines[k].match(/}/g) || []).length;
        }
        if (depth <= 0) { end = k; break; }
      }
      ranges.push([i, end]);
    }
  }
  return ranges;
}

for (const f of files) {
  const src = readFileSync(join(DIR, f), 'utf8');
  const lines = src.split('\n');
  // 这个文件里哪些函数是 @MainActor 的（按行号区间近似：标了 @MainActor 的 func 往后到下一个顶格 } 都算）
  const okRanges = [];
  for (let i = 0; i < lines.length; i++) {
    if (!/@MainActor/.test(lines[i])) continue;
    const next = lines.slice(i, i + 4).join('\n');
    if (!/func\s/.test(next)) continue;
    let depth = 0, started = false, end = lines.length - 1;
    for (let k = i; k < lines.length; k++) {
      depth += (lines[k].match(/{/g) || []).length - (lines[k].match(/}/g) || []).length;
      if (depth > 0) started = true;
      if (started && depth === 0) { end = k; break; }
    }
    okRanges.push([i, end]);
  }
  // **`Task { @MainActor in ... }` 里面也合法。**
  //
  // 这个豁免以前只写在第二段（同文件调 @MainActor 方法）里，第一段
  // （`Type.shared.prop`）漏了 —— 于是 `NearApp` 里
  // `Task { @MainActor in if NearSandboxScan.shared.containers.isEmpty …` 被误报成
  // 跨 actor 读，preflight 一直红。闭包自己声明了 @MainActor，读它是合法的
  const closureRanges = closureRangesOf(lines);

  lines.forEach((line, i) => {
    const t = line.trim();
    if (t.startsWith('//') || t.startsWith('///')) return;
    if (closureRanges.some(([a, b]) => i >= a && i <= b)) return;
    for (const [type, props] of isolated) {
      const re = new RegExp('\\b' + type + '\\.shared\\.([A-Za-z_][A-Za-z0-9_]*)', 'g');
      let m;
      while ((m = re.exec(line))) {
        const prop = m[1];
        if (!props.has(prop)) continue;
        // 这一行在不在某个 @MainActor func 里面
        if (okRanges.some(([a, b]) => i >= a && i <= b)) continue;
        // 带 await 且在 async 上下文里是合法的跨 actor 读，不算问题
        if (/\bawait\b/.test(line)) continue;
        problems.push({ file: f, line: i + 1, type, prop, text: t.slice(0, 110) });
      }
    }
  });
}

if (!problems.length) {
  console.log('✓ 没扫到跨 actor 读');
} else {
  console.log('\n可疑 ' + problems.length + ' 处：');
  for (const p of problems) {
    console.log('  ' + p.file + ':' + p.line + '  ' + p.type + '.shared.' + p.prop);
    console.log('      ' + p.text);
  }
}

// ---------- ② 同类内部：非隔离函数里直接调 @MainActor 方法 ----------
//
// 真实栽过的：`startPollBackupIfReady()` 标了 @MainActor，而 `send()` 是
// nonisolated，直接调下去编译报
//   call to main actor-isolated instance method ... in a synchronous nonisolated context
// 上面那段只扫 `Type.shared.prop`，扫不到这一类 —— 补上
const inClassProblems = [];

for (const f of files) {
  const src = readFileSync(join(DIR, f), 'utf8');
  const lines = src.split('\n');

  // 这个文件里所有 @MainActor func 的名字
  const mainFuncs = new Set();
  for (let i = 0; i < lines.length; i++) {
    if (!/^\s*@MainActor\s*$/.test(lines[i])) continue;
    const m = lines.slice(i + 1, i + 3).join('\n').match(/func\s+([A-Za-z_][A-Za-z0-9_]*)/);
    if (m) mainFuncs.add(m[1]);
  }
  if (!mainFuncs.size) continue;

  // 哪些函数体是 @MainActor 的（行号区间）
  const mainRanges = [];
  for (let i = 0; i < lines.length; i++) {
    if (!/^\s*@MainActor\s*$/.test(lines[i])) continue;
    const m = lines.slice(i + 1, i + 3).join('\n').match(/func\s+([A-Za-z_][A-Za-z0-9_]*)/);
    if (!m) continue;
    let depth = 0, started = false, end = lines.length - 1;
    for (let k = i; k < lines.length; k++) {
      depth += (lines[k].match(/{/g) || []).length - (lines[k].match(/}/g) || []).length;
      if (depth > 0) started = true;
      if (started && depth === 0) { end = k; break; }
    }
    mainRanges.push([i, end]);
  }

  // **哪些行已经被 `Task { @MainActor in` 这类闭包包住了。**
  //
  // 闭包会跨好几十行，只看同一行是查不出来的（会误报）。
  // **直接用 `closureRangesOf`** —— 这段以前是同一份逻辑的第二份拷贝，
  // 改了一处漏另一处（今晚就是），现在只有一处实现
  const closureRanges = closureRangesOf(lines);

  // View 里的 `Button { ... }` action 本身不写 @MainActor，但 `View.body`
  // 是主 actor 隔离的，闭包跟着继承 —— 这类不算问题。
  // 粗略判：这个文件里有 `struct Xxx: View`，且这一行在 `var body` 之后
  const isViewFile = /struct\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*View\b/.test(src);
  const bodyStart = lines.findIndex((l) => /var\s+body\s*:\s*some\s+View/.test(l));
  const viewRange = isViewFile && bodyStart >= 0 ? [bodyStart, lines.length - 1] : null;

  lines.forEach((line, i) => {
    const t = line.trim();
    if (t.startsWith('//') || t.startsWith('///')) return;
    if (mainRanges.some(([a, b]) => i >= a && i <= b)) return;   // 自己在隔离上下文里
    if (closureRanges.some(([a, b]) => i >= a && i <= b)) return; // 在 Task { @MainActor in } 里
    if (viewRange && i >= viewRange[0] && i <= viewRange[1]) return; // View.body 里
    for (const name of mainFuncs) {
      // 直接调、或 self?. 调；带 await 的合法（async 里跳 actor 是允许的）
      //
      // **`func name(` 是定义，不是调用。** `WKNavigationDelegate` 的
      // `func webView(_:didFinish:)` 跟 `NearBrowser.webView()` 撞了名字 ——
      // 只看 `webView(` 会把**定义那一行**当成「非隔离函数里直调 @MainActor 方法」，
      // 报出来的位置还正好是 delegate 方法本身，纯误报。定义要跳过
      if (new RegExp('(?:^|\\s)func\\s+' + name + '\\s*[(<]').test(line)) continue;
      const re = new RegExp('(?:\\.|\\b)' + name + '\\s*\\(');
      if (!re.test(line)) continue;
      if (/\bawait\b/.test(line)) continue;
      // 被 `Task { @MainActor in ... }` 包住的同一行也算安全
      if (/@MainActor/.test(line)) continue;
      inClassProblems.push({ file: f, line: i + 1, name, text: t.slice(0, 110) });
    }
  });
}

if (!inClassProblems.length) {
  console.log('✓ 没扫到「非隔离函数里直调 @MainActor 方法」');
} else {
  console.log('\n可疑 ' + inClassProblems.length + ' 处（补 @MainActor 或包 Task { @MainActor in }）：');
  for (const p of inClassProblems) {
    console.log('  ' + p.file + ':' + p.line + '  ' + p.name + '()');
    console.log('      ' + p.text);
  }
}

// ---------- ③ 非隔离函数接受 @MainActor 类型的参数 ----------
//
// 真实栽过的（2803053 之后的第三次打包）：
//   @MainActor private static func mode(for value: String, in perm: EnginePermission)
// 上一版**没标 @MainActor**，函数体里读 `perm.presets`，编挂：
//   main actor-isolated property 'presets' can not be referenced from a nonisolated context
//
// 上面两段都扫不到 —— 它是**参数**，不是 `Type.shared.x`，也不是调本类方法。
// `static` 更不会自动继承外层类的隔离，标了外层类也没用。
//
// 规则：非 @MainActor 的 func，参数里出现任何 @MainActor 类型 → 可疑。
// 误报豁免：行尾写 `// actor-ok`（真只做 await 调用、不碰属性的那种）
const paramProblems = [];

for (const f of files) {
  const src = readFileSync(join(DIR, f), 'utf8');
  const lines = src.split('\n');

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const m = line.match(/^\s*(?:(?:private|public|internal|fileprivate)\s+)?(?:static\s+)?func\s+([A-Za-z_][A-Za-z0-9_]*)\s*[(<]/);
    if (!m) continue;
    if (/actor-ok/.test(line)) continue;
    // 这个 func 自己是不是 @MainActor（标注在前一行或同行）
    const prev = (lines[i - 1] || '').trim();
    const isMain = /^@MainActor/.test(prev) || /@MainActor/.test(line);
    if (isMain) continue;

    // 把签名拼起来（参数可能跨行）
    let sig = line;
    let k = i;
    while (!/\)/.test(sig) && k < Math.min(i + 8, lines.length - 1)) {
      k++;
      sig += ' ' + lines[k].trim();
    }
    const args = (sig.match(/\(([\s\S]*)\)/) || ['', ''])[1];
    for (const type of isolatedTypes) {
      // 参数类型：`name: Type` 或 `_: Type`，允许 Type? / [Type]
      const re = new RegExp('[:\\[,]\\s*(?:\\[)?' + type + '\\b');
      if (re.test(args)) {
        paramProblems.push({ file: f, line: i + 1, name: m[1], type, text: line.trim().slice(0, 110) });
      }
    }
  }
}

if (!paramProblems.length) {
  console.log('✓ 没扫到「非隔离函数收 @MainActor 类型参数」');
} else {
  console.log('\n可疑 ' + paramProblems.length + ' 处（给它补 @MainActor；确实只 await 就加 // actor-ok）：');
  for (const p of paramProblems) {
    console.log('  ' + p.file + ':' + p.line + '  ' + p.name + '(…: ' + p.type + ')');
    console.log('      ' + p.text);
  }
}

process.exit(problems.length || inClassProblems.length || paramProblems.length ? 1 : 0);
