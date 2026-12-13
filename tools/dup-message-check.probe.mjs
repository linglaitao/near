// 反向验证：把每条判据对应的代码故意改坏，检查必须变红。
//
// 为什么必须做：这一夜已经栽过三次「反向测试空转」—— 锚点不唯一、replace
// 只换第一处、查错文件。**空转的检查比没有更糟**，它给人虚假的安全感。
//
// 做法：在临时目录造一份同构的 ios/Near 树，改坏一处，跑检查，看它红不红。
// 真文件一个字都不碰。
//
// 用法：node tools/dup-message-check.probe.mjs
import { readFileSync, writeFileSync, mkdirSync, rmSync, cpSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

const SRC = 'ios/Near';
const CHECK = 'tools/dup-message-check.mjs';
// 检查脚本读的五个文件
const FILES = ['EngineChatService.swift', 'AppStore.swift', 'EngineHistory.swift',
               'EngineEventReducer.swift', 'Models.swift'];

const originals = Object.fromEntries(
  FILES.map((f) => [f, readFileSync(join(SRC, f), 'utf8')])
);
const checkSrc = readFileSync(CHECK, 'utf8');

const root = join(tmpdir(), 'near-dup-probe-' + process.pid);

let ok = true;
function runCase(name, mutate) {
  rmSync(root, { recursive: true, force: true });
  mkdirSync(join(root, SRC), { recursive: true });
  mkdirSync(join(root, 'tools'), { recursive: true });
  // 先写全原样
  for (const f of FILES) writeFileSync(join(root, SRC, f), originals[f]);
  writeFileSync(join(root, CHECK), checkSrc);
  // 再改坏
  const patched = mutate({ ...originals });
  if (!patched) {
    console.log('SKIP ' + name + '（锚点没找到，这条反向验证本身是空的）');
    ok = false;
    return;
  }
  writeFileSync(join(root, SRC, patched.file), patched.text);
  const r = spawnSync(process.execPath, [CHECK], { cwd: root, encoding: 'utf8' });
  const red = r.status !== 0;
  console.log((red ? 'PASS ' : 'FAIL ') + name + (red ? ' → 检查变红 ✓' : ' → 检查仍然全绿，这条判据没咬住'));
  if (!red) ok = false;
}

// 把某段文字精确替换一次；找不到就返回 null
function swap(src, file, from, to) {
  const text = src[file];
  const i = text.indexOf(from);
  if (i < 0) return null;
  const out = text.slice(0, i) + to + text.slice(i + from.length);
  return { file, text: out };
}

runCase('历史不重放给主 reducer（退回 items = page.items）', (s) => {
  // 把重放循环整段删掉，恢复成拿 page.items
  const text = s['AppStore.swift'];
  const a = text.indexOf('for record in page.records {');
  if (a < 0) return null;
  const b = text.indexOf('items = reducer.items', a);
  if (b < 0) return null;
  const out = text.slice(0, a) + 'items = page.items\n' + text.slice(b + 'items = reducer.items'.length);
  return { file: 'AppStore.swift', text: out };
});

runCase('follow 快照不看 seq（整片重放）', (s) =>
  swap(s, 'EngineChatService.swift',
       'if let seq = wire.seq, seq <= base { continue }',
       'if false { continue }'));

runCase('.me 不赋 engineSeq', (s) =>
  swap(s, 'EngineEventReducer.swift',
       'if let seq = event.seq { msg.engineSeq = seq }',
       ''));

runCase('.me 不赋 engineId', (s) =>
  swap(s, 'EngineEventReducer.swift',
       'msg.engineId = event.data["id"] as? String',
       ''));

runCase('upsert 退回只按 UUID 比（批量路径）', (s) =>
  swap(s, 'AppStore.swift',
       'let i = list.firstIndex(where: { Self.sameOwnerMessage($0, m) })',
       'let i = list.firstIndex(where: { $0.id == m.id })'));

// **这条锚点跟着实现改过。** `sameOwnerMessage` 现在先比 engineId、再 rpcId、
// 最后才 seq（seq 跨重启会从 0 再来，单靠它合并会吃掉真消息）。
// 所以「改成比文本」要挂在**第一处**判定上，也就是 engineId 那条
runCase('sameOwnerMessage 改成比文本', (s) =>
  swap(s, 'AppStore.swift',
       'if let a = old.engineId, let b = incoming.engineId, !a.isEmpty, !b.isEmpty {\n            return a == b',
       'if old.text == incoming.text {\n            return true'));

// **顺序判据**：engineId 必须排在 engineSeq 前面。
// 反过来就是「上一条会话第 8 条」和「这条会话第 8 条」被当成同一条
runCase('判定顺序退回「先 seq」（会吃掉真消息）', () => {
  const text = readFileSync('ios/Near/AppStore.swift', 'utf8');
  const seqLine = 'if let a = old.engineSeq, let b = incoming.engineSeq { return a == b }';
  const idLine = 'if let a = old.engineId, let b = incoming.engineId, !a.isEmpty, !b.isEmpty {';
  if (!text.includes(seqLine) || !text.includes(idLine)) return null;
  // 把 seq 那句提到 guard 之后第一行
  let out = text.replace(seqLine, '');
  const guardAt = out.indexOf('guard case .msg(let old) = existing, old.role == .me else { return false }');
  if (guardAt < 0) return null;
  const insertAt = out.indexOf('\n', guardAt) + 1;
  out = out.slice(0, insertAt) + '        ' + seqLine + '\n' + out.slice(insertAt);
  return { file: 'AppStore.swift', text: out };
});

runCase('isIdempotent 退回黑名单', (s) =>
  swap(s, 'EngineChatService.swift',
       'return safe.contains(e)',
       'return true'));

rmSync(root, { recursive: true, force: true });

console.log(ok ? '\n反向验证全部咬住' : '\n有判据没咬住 —— 这些检查是空转的');
process.exit(ok ? 0 : 1);
