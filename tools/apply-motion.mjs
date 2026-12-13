// 把 `.spring(response: X, dampingFraction: Y)` 批量换成
// `Motion.spring(response: X, dampingFraction: Y)` —— 让 Reduce Motion 生效。
//
// **为什么用 node 不用 PowerShell**：这个仓库全是 UTF-8 中文源码，
// PowerShell 5.1 的 Get-Content/Set-Content 默认按 GBK 读，改完直接乱码
// （栽过两次，只能 git checkout 回滚）。
//
// **为什么不手改**：33 处，逐处 edit 容易漏、也容易手抖改到别的地方。
// 这里只碰「以 .spring(response: 数字, dampingFraction: 数字) 结尾」那一种形态，
// 别的一概不动。
//
// 用法：node tools/apply-motion.mjs [--dry]
import { readFileSync, writeFileSync, readdirSync } from 'node:fs';

const DRY = process.argv.includes('--dry');

// 只认这种「参数给全了、都是字面量」的形态
const PATTERN = /(?:withAnimation|\.animation|\.transition\.animation)\(\s*\.spring\(response: ([\d.]+), dampingFraction: ([\d.]+)\)/g;

let totalFiles = 0;
let totalHits = 0;

for (const f of readdirSync('ios/Near').filter((n) => n.endsWith('.swift'))) {
  const path = 'ios/Near/' + f;
  const src = readFileSync(path, 'utf8');
  let hits = 0;
  const out = src.replace(PATTERN, (whole, resp, damp) => {
    hits++;
    return whole.replace('.spring(', 'Motion.spring(');
  });
  if (hits > 0) {
    totalFiles++;
    totalHits += hits;
    console.log(`${f}: ${hits} 处`);
    if (!DRY) writeFileSync(path, out);
  }
}

console.log(`\n${DRY ? '[dry] ' : ''}共 ${totalFiles} 个文件 ${totalHits} 处`);
