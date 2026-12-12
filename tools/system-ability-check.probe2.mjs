// 反向测试：故意把 pages 里的 "tools" 那一行删掉，
// 断言 ⑨ 号检查能报「悬空」。
//
// 手动跑：node tools/system-ability-check.probe2.mjs
import { readFileSync, writeFileSync, copyFileSync, unlinkSync, existsSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { readdirSync } from 'node:fs';

const TARGET = 'ios/Near/SettingsData.swift';
const BAK = TARGET + '.probe-bak';

copyFileSync(TARGET, BAK);
const orig = readFileSync(TARGET, 'utf8');
writeFileSync(TARGET, orig.replace(/\n\s*"tools": toolsPage,/, ''), 'utf8');

const r = spawnSync(process.execPath, ['tools/system-ability-check.mjs'], { encoding: 'utf8' });
copyFileSync(BAK, TARGET);
unlinkSync(BAK);

const out = (r.stdout || '') + (r.stderr || '');
// 删掉 pages 里的 key 后，首页那一行 go:"tools" 就悬空了
const caught = /FAIL 设置首页的每一行都指向存在的页面/.test(out);
console.log(caught ? 'PASS 反向测试：悬空路由被抓到了' : 'FAIL 反向测试：悬空路由没被抓');
if (!caught) console.log(out.slice(-800));
process.exit(caught ? 0 : 1);
