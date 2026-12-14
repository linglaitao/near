// 反向验证：`结构体名当函数调` 那条判据有没有牙齿。
//
// 真实栽过：`Darwin.statfs(rootApplication, &sfs) == 0` → 两条编译错
//   argument passed to call that takes no arguments
//   requires that 'statfs' conform to 'BinaryInteger'
// 而 `statfs()` 零参是合法的（造一个空结构体），判据必须分得清两者。

const reStatfs = /\b(?:Darwin\.)?statfs\s*\([A-Za-z_]/;
const reStat = /\b(?:Darwin\.)?\bstat\s*\([A-Za-z_&]/;

const cases = [
  ["① Darwin.statfs(path, &sfs)（必须抓到）", 'Darwin.statfs(rootApplication, &sfs) == 0', reStatfs, true],
  ["② statfs(path, &sfs) 不带前缀（必须抓到）", 'statfs(p, &sfs)', reStatfs, true],
  ["③ var sfs = statfs()（零参合法，不该抓）", 'var sfs = statfs()', reStatfs, false],
  ["④ var st = stat()（零参合法，不该抓）", 'var st = stat()', reStat, false],
  ["⑤ Darwin.stat(path, &st)（必须抓到）", 'Darwin.stat(p, &st) == 0', reStat, true],
  ["⑥ 现在源码里的 dlsym 写法（不该抓）", 'let ok = rootApplication.withCString { statfsCall($0, &sfs) }', reStatfs, false],
];

let bad = 0;
for (const [name, text, re, want] of cases) {
  const got = re.test(text);
  const ok = got === want;
  if (!ok) bad++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name} —— 期望${want ? "命中" : "不命中"}，实得${got ? "命中" : "不命中"}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项`);
  process.exit(1);
}
console.log("\n反向验证通过：带参调用会红，零参与 dlsym 写法不红");
