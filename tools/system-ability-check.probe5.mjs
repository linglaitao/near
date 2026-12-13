// 反向测试：把 entitlements 里的 group 名改掉一处（模拟"改了文件忘改代码"），
// 断言自检能抓到。这类不一致最坑：探针永远报"拿不到 App Group"，
// 而人会以为是自己签名工具的问题，白查半天。
//
// 手动跑：node tools/system-ability-check.probe5.mjs
import { readFileSync, writeFileSync, copyFileSync, unlinkSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const TARGET = 'ios/Near/Near.entitlements';
const BAK = TARGET + '.probe-bak';

copyFileSync(TARGET, BAK);
const orig = readFileSync(TARGET, 'utf8');
const broken = orig.replace('group.com.near.app.WQ', 'group.com.near.app.OTHER');
if (broken === orig) {
  console.log('FAIL 反向测试：没找到注入点');
  unlinkSync(BAK);
  process.exit(1);
}
writeFileSync(TARGET, broken, 'utf8');

const r = spawnSync(process.execPath, ['tools/system-ability-check.mjs'], { encoding: 'utf8' });
copyFileSync(BAK, TARGET);
unlinkSync(BAK);

const out = (r.stdout || '') + (r.stderr || '');
const caught = /FAIL entitlements 和探针里的 group 名一致/.test(out);
console.log(caught ? 'PASS 反向测试：group 名不一致被抓到了' : 'FAIL 反向测试：没抓到');
if (!caught) console.log(out.slice(-600));
process.exit(caught ? 0 : 1);
