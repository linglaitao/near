// 反向测试：把去重从 rpcId 改回按文本，断言自检能抓到。
//
// 背景：主人报「发消息有几率把上句消息一起发出来，后端只有一条」。
// 根因是 optimistic 用文本当键 —— 连说两句一样的话，后一句把前一句的键顶掉，
// 引擎推回来时 removeValue 拿到的是后一句的 id，删错对象。
//
// 手动跑：node tools/system-ability-check.probe4.mjs
import { readFileSync, writeFileSync, copyFileSync, unlinkSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const TARGET = 'ios/Near/AppStore.swift';
const BAK = TARGET + '.probe-bak';

copyFileSync(TARGET, BAK);
const orig = readFileSync(TARGET, 'utf8');
// 把 rpcId 优先那一行换回文本当键（就是当时的错法）
const broken = orig.replace(
  'if let rid = m.rpcId, !rid.isEmpty, let pid = map.removeValue(forKey: rid) {',
  'if let pid = map.removeValue(forKey: m.text) {'
);
if (broken === orig) {
  console.log('FAIL 反向测试：没找到注入点（代码结构变了，得更新这个脚本）');
  unlinkSync(BAK);
  process.exit(1);
}
writeFileSync(TARGET, broken, 'utf8');

const r = spawnSync(process.execPath, ['tools/ui-check.mjs'], { encoding: 'utf8' });
copyFileSync(BAK, TARGET);
unlinkSync(BAK);

const out = (r.stdout || '') + (r.stderr || '');
const caught = /FAIL 乐观气泡按 rpcId 去重/.test(out);
console.log(caught ? 'PASS 反向测试：按文本去重的写法被抓到了' : 'FAIL 反向测试：没抓到');
if (!caught) console.log(out.slice(-600));
process.exit(caught ? 0 : 1);
