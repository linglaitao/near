// 反向测试：把比对处改回「拿公开名比裸名列表」，
// 断言自检能发现这类**假警报**写法。
//
// 背景：我真写错过一次 —— 自测直连 App 自己的 /mcp，拿回来是裸名，
// 我却拿 `mcp__near-local__xxx` 去比，结果整页每条都标红，主人以为全废了。
// 假警报比不显示更坏：它把真问题淹掉。
//
// 手动跑：node tools/system-ability-check.probe3.mjs
import { readFileSync, writeFileSync, copyFileSync, unlinkSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const TARGET = 'ios/Near/ToolListPage.swift';
const BAK = TARGET + '.probe-bak';

copyFileSync(TARGET, BAK);
const orig = readFileSync(TARGET, 'utf8');
// 注入一个「拿公开名比」的写法（就是我当时写错的那一行）
const broken = orig.replace(
  'let got = Set(remote)',
  'let got = Set(remote.map { Self.publicName($0) })'
);
if (broken === orig) {
  console.log('FAIL 反向测试：没找到注入点（代码结构变了，得更新这个脚本）');
  unlinkSync(BAK);
  process.exit(1);
}
writeFileSync(TARGET, broken, 'utf8');

const r = spawnSync(process.execPath, ['tools/system-ability-check.mjs'], { encoding: 'utf8' });
copyFileSync(BAK, TARGET);
unlinkSync(BAK);

const out = (r.stdout || '') + (r.stderr || '');
const caught = /FAIL 工具清单页比对用裸名/.test(out);
console.log(caught ? 'PASS 反向测试：假警报写法被抓到了' : 'FAIL 反向测试：没抓到');
if (!caught) console.log(out.slice(-600));
process.exit(caught ? 0 : 1);
