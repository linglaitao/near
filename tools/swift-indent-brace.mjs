// 顶层声明配平：缩进 0 的 `}` 必须配缩进 0 的 `{`，反之亦然。
//
// 为什么要这个：`swift-balance.mjs` 只数总数。删错位置时（把一个对的删了、
// 在别处补一个多余的），总数仍然相等，清清爽爽打「全部平衡」，
// 而 Swift 直接报「static methods may only be declared on a type」。
// cab0ac2 就是这么栽的：toolGroupStack 少一个 }、ChatView 末尾多一个 }。
//
// 只查缩进 0 那一层 —— 结构化缩进在 Swift 里不可靠（`if a,\n b {` 的续行
// 缩进跟 `}` 对不上），查深了全是误报；顶层结构错位则一定抓得住。
//
// 用法: node tools/swift-indent-brace.mjs <file.swift> ...
import { readFileSync } from 'node:fs';

// 扫出所有括号，附带它所在行的行首缩进。跳过字符串与注释
function scan(src) {
    const out = [];
    let i = 0;
    let line = 1;
    let indent = 0;
    let atLineStart = true;
    let state = 'code';

    while (i < src.length) {
        const c = src[i];
        const n = src[i + 1];

        if (c === '\n') {
            line++;
            atLineStart = true;
            indent = 0;
            if (state === 'line') state = 'code';
            i++;
            continue;
        }

        if (atLineStart && (c === ' ' || c === '\t')) {
            indent += c === ' ' ? 1 : 4;
            i++;
            continue;
        }
        atLineStart = false;

        if (state === 'line') { i++; continue; }

        if (state === 'block') {
            if (c === '*' && n === '/') { state = 'code'; i += 2; continue; }
            i++; continue;
        }

        if (state === 'str') {
            if (c === '\\') { i += 2; continue; }
            if (c === '"') state = 'code';
            i++; continue;
        }

        if (c === '/' && n === '/') { state = 'line'; i += 2; continue; }
        if (c === '/' && n === '*') { state = 'block'; i += 2; continue; }
        if (c === '"') {
            if (src.startsWith('"""', i)) {
                const end = src.indexOf('"""', i + 3);
                const chunk = end < 0 ? src.slice(i) : src.slice(i, end + 3);
                const nl = chunk.split('\n').length - 1;
                if (nl > 0) { line += nl; atLineStart = true; }
                i += chunk.length;
                continue;
            }
            state = 'str';
            i++; continue;
        }

        // `#if` / `#endif` 之类的预处理行不参与结构判断
        if (c === '{' || c === '}') out.push({ line, ch: c, indent });
        i++;
    }
    return out;
}

let bad = 0;
for (const f of process.argv.slice(2)) {
    let src;
    try { src = readFileSync(f, 'utf8'); } catch { console.log(`跳过 ${f}（读不到）`); continue; }

    const toks = scan(src);
    const stack = [];
    const errs = [];

    for (const t of toks) {
        if (t.ch === '{') {
            stack.push(t);
            continue;
        }
        const open = stack.pop();
        if (!open) { errs.push(`第 ${t.line} 行: 多余的 '}'`); continue; }
        // 只查顶层这一层
        if (t.indent === 0 && open.indent !== 0) {
            errs.push(
                `第 ${t.line} 行: 顶格的 '}' 却去闭合第 ${open.line} 行（缩进 ${open.indent}）的 '{'` +
                ` —— 多半是某个类型少了一个自己的 '}'`
            );
        }
        if (open.indent === 0 && t.indent !== 0) {
            errs.push(
                `第 ${open.line} 行: 顶格的声明把 '}' 收到了第 ${t.line} 行（缩进 ${t.indent}）` +
                ` —— 多半是多了一个 '}'`
            );
        }
    }
    for (const o of stack) {
        if (o.indent === 0) errs.push(`第 ${o.line} 行: 顶格的 '{' 一直没闭合`);
    }

    if (errs.length) {
        bad++;
        console.log(`✗ ${f}`);
        for (const e of errs) console.log('   ' + e);
    } else {
        console.log(`✓ ${f}`);
    }
}

if (bad) { console.log(`\n${bad} 个文件有问题`); process.exit(1); }
console.log('\n顶层结构配平');
