// 「async 函数最后一句是 withChecked*Continuation 却没写 return」检查。
//
// 为什么会单开一条：
//
//   `323a3c1` 那版 `NearLocationProbe.current() -> CLLocation` 的最后一句是
//   `try await withCheckedThrowingContinuation { ... }`，没写 `return`。
//   本地九项自检全绿，云端编到 24 秒才炸：
//
//     error: missing return in instance method expected to return 'CLLocation'
//
//   原因是**这不是普通表达式**：`withChecked*Continuation` 的结果是泛型 T，
//   编译器不把「函数体最后一句」当隐式返回（它只对单表达式体的函数这么干）。
//   凡是返回非 Void 的 async 函数，用这个组最后一句必须显式 `return try await`。
//
// 这条检查：找 `try await withChecked(Throwing)?Continuation` 出现的位置，
// 看它前面（同行或上一行）有没有 `return`。
//
// 用法：node tools/swift-continuation-return.mjs
import { readFileSync, readdirSync } from 'node:fs';

const DIR = 'ios/Near';
const files = readdirSync(DIR).filter((f) => f.endsWith('.swift'));

let bad = 0;
let scanned = 0;
for (const f of files) {
  const text = readFileSync(DIR + '/' + f, 'utf8');
  const lines = text.split('\n');
  lines.forEach((line, i) => {
    if (!/withChecked(Throwing)?Continuation|withUnsafe(Throwing)?Continuation/.test(line)) return;
    scanned++;
    // 同行前面有 return（`return try await withChecked...`）就算过
    const beforeOnSameLine = line.slice(0, line.indexOf('withChecked') >= 0
      ? line.indexOf('withChecked')
      : line.indexOf('withUnsafe'))
      .replace(/[A-Za-z0-9_]/g, ' ');
    if (/\breturn\b/.test(line)) return;
    // 上一行的行尾是 `return` / `return try await` / `= return` 这类也算过
    const prev = (lines[i - 1] || '').trim();
    if (/\breturn\b\s*(try\s+await)?$/.test(prev)) return;
    // 赋值给变量（`let x = try await withChecked...`）不算「函数最后一句」，安全：
    // 它后面一定还有 done/return。判定方式是这一行里有 `=` 且在 `withChecked` 之前
    const eqBefore = beforeOnSameLine.includes('=');
    if (eqBefore) return;
    // 排除注释行
    if (/^\s*(\/\/|\*|\/\*)/.test(line)) return;

    console.log('✗ ' + f + ':' + (i + 1) + ' —— continuation 前没写 return');
    console.log('    ' + line.trim());
    bad++;
  });
}

if (bad === 0) {
  console.log('✓ 扫了 ' + scanned + ' 处 continuation，都有 return 或赋值');
  process.exit(0);
}
console.log('\n' + bad + ' 处要补 return（返回非 Void 的 async 函数里，' +
            'withChecked*Continuation 不会隐式返回）');
process.exit(1);
