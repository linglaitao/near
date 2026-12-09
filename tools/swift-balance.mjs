// 粗查 Swift 文件的括号平衡。不是编译器，但能挡住「手滑少一个 }」这种。
// 跳过：字符串字面量、"\" 转义、行注释、块注释（可嵌套）
import { readFileSync } from 'node:fs';

const files = process.argv.slice(2);
if (!files.length) { console.log('用法: node tools/swift-balance.mjs <file.swift> ...'); process.exit(2); }

let bad = 0;

for (const f of files) {
  let s;
  try { s = readFileSync(f, 'utf8'); } catch { console.log('✗ 读不到 ' + f); bad++; continue; }

  const stack = [];
  const pairs = { '}': '{', ')': '(', ']': '[' };
  let i = 0, line = 1;
  let inLine = false, inBlock = 0, inStr = false;
  let firstErr = null;

  while (i < s.length) {
    const c = s[i], n = s[i + 1];

    if (c === '\n') { line++; inLine = false; i++; continue; }
    if (inLine) { i++; continue; }

    if (inBlock > 0) {
      if (c === '/' && n === '*') { inBlock++; i += 2; continue; }
      if (c === '*' && n === '/') { inBlock--; i += 2; continue; }
      i++; continue;
    }

    if (inStr) {
      if (c === '\\') { i += 2; continue; }
      if (c === '"') { inStr = false; i++; continue; }
      i++; continue;
    }

    if (c === '/' && n === '/') { inLine = true; i += 2; continue; }
    if (c === '/' && n === '*') { inBlock = 1; i += 2; continue; }
    if (c === '"') {
      // 三引号
      if (s.slice(i, i + 3) === '"""') {
        const end = s.indexOf('"""', i + 3);
        if (end < 0) { line += s.slice(i).split('\n').length - 1; i = s.length; continue; }
        line += s.slice(i, end).split('\n').length - 1;
        i = end + 3;
        continue;
      }
      inStr = true; i++; continue;
    }

    if (c === '{' || c === '(' || c === '[') {
      stack.push({ c, line });
      i++; continue;
    }
    if (c === '}' || c === ')' || c === ']') {
      const top = stack.pop();
      if (!top || top.c !== pairs[c]) {
        if (!firstErr) firstErr = `第 ${line} 行: 遇到 '${c}'，栈顶是 ${top ? `'${top.c}'(第 ${top.line} 行)` : '空'}`;
        // 继续扫，尽量把问题收集全
      }
      i++; continue;
    }
    i++;
  }

  if (!firstErr && stack.length) {
    const top = stack[stack.length - 1];
    firstErr = `文件结束还有 ${stack.length} 个没闭合，最外层是 '${top.c}'(第 ${top.line} 行)`;
  }
  if (inBlock > 0) firstErr = firstErr || '块注释没闭合';
  if (inStr) firstErr = firstErr || '字符串没闭合';

  if (firstErr) { console.log('✗ ' + f + '\n   ' + firstErr); bad++; }
  else console.log('✓ ' + f);
}

console.log(bad ? `\n${bad} 个文件有问题` : '\n全部平衡');
process.exit(bad ? 1 : 0);
