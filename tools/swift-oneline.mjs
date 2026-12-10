// 扫「两句话挤在一行」的 Swift 代码。
//
// 起因：`edit` 做整段替换时，`old_string` 末尾的换行没跟 `new_string` 对齐，
// 会把下一行接上来。已经栽过两次：
//   · Live2DView.swift  `isReady = true                if let id = ...`
//   · ChatView.swift    `pureNotice("断了：...")            }`
// 编译器报的是 "Consecutive statements on a line must be separated by ';'"
// 和 "expected '}' in ..."，看不出是编辑失误。本地没 swiftc，只能先静态扫。
//
// 判据：同一行里出现两个「本该分行」的模式 ——
//   · `= true` / `= false` / `= nil` 后面还跟着 `if` / `let` / `var` / `guard` / `return`
//   · 字符串字面量收尾 `")` 之后还跟着 `}`
//   · `) {` 之后又出现 `if ` / `let ` / `return `
//
// 用法：node tools/swift-oneline.mjs
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

const DIR = 'ios/Near';
const files = readdirSync(DIR).filter((f) => f.endsWith('.swift'));

/** 去掉行内字符串，避免字符串内容里的关键字误报 */
function stripStrings(s) {
  return s.replace(/"(?:[^"\\]|\\.)*"/g, '""');
}

const PATTERNS = [
  { re: /=\s*(?:true|false|nil)\s{2,}(if|let|var|guard|return|for|while)\s/, what: '赋值后紧跟语句' },
  { re: /\)\s{2,}\}/, what: '括号后紧跟 }' },
  { re: /\}\s{2,}(if|let|var|guard|return)\s/, what: '} 后紧跟语句' },
  { re: /\b(?:isReady|ready)\s*=\s*true\s{2,}\S/, what: 'isReady = true 后紧跟内容' }
];

const problems = [];
for (const f of files) {
  const lines = readFileSync(join(DIR, f), 'utf8').split('\n');
  lines.forEach((raw, i) => {
    if (!raw.includes('  ')) return;                    // 没连续空格就不可能挤
    const t = raw.trim();
    if (t.startsWith('//') || t.startsWith('///') || t.startsWith('*')) return;
    const code = stripStrings(raw);
    for (const p of PATTERNS) {
      if (p.re.test(code)) {
        problems.push({ file: f, line: i + 1, what: p.what, text: t.slice(0, 120) });
        break;
      }
    }
  });
}

if (!problems.length) {
  console.log('✓ 没扫到「两句话挤一行」');
} else {
  console.log('可疑 ' + problems.length + ' 处：');
  for (const p of problems) {
    console.log('  ' + p.file + ':' + p.line + '  [' + p.what + ']');
    console.log('      ' + p.text);
  }
}
process.exit(problems.length ? 1 : 0);
