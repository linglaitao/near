// 「把 ObjC 的方法名直接写进 Swift」检查。
//
// 为什么单开一条：`FileManager.containerURLForSecurityApplicationGroupIdentifier`
// 是 ObjC 名，Swift 里叫 `containerURL(forSecurityApplicationGroupIdentifier:)`。
// 写错了本地自检全绿，云端编到 40 秒才报：
//   error: 'containerURLForSecurityApplicationGroupIdentifier' has been renamed to
//          'containerURL(forSecurityApplicationGroupIdentifier:)'
//
// ObjC 那套「长名拼一句话」的方法在 Swift 里大量被改写成带参数标签的形式，
// 记不住。这里只抓**已经栽过的**，遇到新的继续往这张表里加。
//
// 用法：node tools/swift-objc-name.mjs
import { readFileSync, readdirSync } from 'node:fs';

const DIR = 'ios/Near';
const files = readdirSync(DIR).filter((f) => f.endsWith('.swift'));

// [ObjC 写法, Swift 里该出现的标签片段]
const RENAMED = [
  ['containerURLForSecurityApplicationGroupIdentifier',
   'forSecurityApplicationGroupIdentifier:'],
  ['URLsForDirectory', 'urls(for:'],
];

// **Swift 里不能手调 CF 的内存管理函数。**
// `CFRelease` / `CFRetain` 在 Swift 里被标成 unavailable：
//   error: 'CFRelease' is unavailable: Core Foundation objects are automatically memory managed
// 想显式管内存得用 `Unmanaged`，但在 ARC 环境里绝大多数时候根本不用管。
const CF_MEMORY = ['CFRelease', 'CFRetain', 'CFAutorelease'];

let bad = 0;
for (const f of files) {
  const lines = readFileSync(DIR + '/' + f, 'utf8').split('\n');
  lines.forEach((line, i) => {
    // 注释里提旧名是正常的（说明为什么不用它），只查代码行
    if (/^\s*(\/\/|\*|\/\*)/.test(line)) return;
    for (const [objc, swiftLabel] of RENAMED) {
      if (!line.includes(objc)) continue;
      // 已经改对的形态：同一行里有那个参数标签
      if (line.includes(swiftLabel)) continue;
      console.log('✗ ' + f + ':' + (i + 1) + ' —— ObjC 名不能直接用');
      console.log('    ' + line.trim());
      bad++;
    }
    for (const fn of CF_MEMORY) {
      if (!new RegExp('(^|[^\\w])' + fn + '\\s*\\(').test(line)) continue;
      console.log('✗ ' + f + ':' + (i + 1) + ' —— ' + fn + ' 在 Swift 里不可用（ARC 自动管）');
      console.log('    ' + line.trim());
      bad++;
    }
  });
}

if (bad === 0) {
  console.log('✓ 没扫到「把 ObjC 方法名直接写进 Swift」的');
  process.exit(0);
}
console.log('\n' + bad + ' 处要改成 Swift 的带标签形态');
process.exit(1);
