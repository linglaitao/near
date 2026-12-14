// 反向验证：wq-check 那几条回滚判据真咬得住吗。
//
// 栽过太多次同类：判据写松了，代码坏了它还是绿的。
// 这里把三处关键代码逐个改坏，检查必须变红。
//
// 用法：node tools/wq-check.probe.mjs
import { readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

const WQ = 'ios/Near/NearWorseQuery.swift';
const APP = 'ios/Near/NearApp.swift';
// wq-check 还会读这几个文件（端口 / 沙盒工具 / 设置页），
// 反向验证要能改到它们，所以一起拷进临时树
const EXTRA = ['ios/Near/NearMCPServer.swift',
               'ios/Near/NearAbility.swift',
               'ios/Near/NearSandboxAbility.swift',
               'ios/Near/SandboxPage.swift'];
const original = readFileSync(WQ, 'utf8');
const appOriginal = readFileSync(APP, 'utf8');
const root = join(tmpdir(), 'near-wq-probe-' + process.pid);

let ok = true;
function runCase(name, mutate) {
  rmSync(root, { recursive: true, force: true });
  mkdirSync(join(root, 'ios/Near'), { recursive: true });
  mkdirSync(join(root, 'tools'), { recursive: true });
  writeFileSync(join(root, WQ), original);
  writeFileSync(join(root, APP), appOriginal);
  for (const f of EXTRA) writeFileSync(join(root, f), readFileSync(f, 'utf8'));
  writeFileSync(join(root, 'tools/wq-check.mjs'), readFileSync('tools/wq-check.mjs', 'utf8'));
  const m = mutate();
  if (!m) {
    console.log('SKIP ' + name + '（锚点没找到）');
    ok = false;
    return;
  }
  // mutate 可以返回字符串（改 WQ）或 { file, text }（改指定文件）
  if (typeof m === 'string') {
    writeFileSync(join(root, WQ), m);
  } else {
    writeFileSync(join(root, 'ios/Near', m.file), m.text);
  }
  const r = spawnSync(process.execPath, ['tools/wq-check.mjs'], { cwd: root, encoding: 'utf8' });
  const red = r.status !== 0;
  console.log((red ? 'PASS ' : 'FAIL ') + name + (red ? ' → 检查变红 ✓' : ' → 仍然全绿，没咬住'));
  if (!red) ok = false;
}

runCase('Caches 交换删掉（退回「什么都没破开」那版）', () => {
  const from = 'try fm.createSymbolicLink(atPath: caches.path, withDestinationPath: target)';
  if (!original.includes(from)) return null;
  return original.replace(from, '// 交换删掉了');
});

runCase('交换前直接删除（原版 clean_symlink 那个错）', () => {
  const from = 'try fm.moveItem(at: caches, to: preserved)';
  if (!original.includes(from)) return null;
  return original.replace(from, 'try fm.removeItem(at: caches)');
});

runCase('换不回来时静默（去掉 -7）', () => {
  if (!original.includes('code: -7')) return null;
  return original.replace('code: -7', 'code: -4').replace(/Caches 没换回来/g, '交换失败');
});

runCase('marker 去掉（被杀后没人知道有残留）', () => {
  if (!original.includes('.wq-caches-swap.plist')) return null;
  return original.replace(/\.wq-caches-swap\.plist/g, '.tmp-marker');
});

// M4 挑出来的那条：`lastDenied = h` 紧接 `lastDenied = 0`，
// 末尾 `if lastDenied > 0` 永远不成立 —— 写了行永远走不到的路
runCase('tokenButDenied 分支把 lastDenied 清零（死路回来了）', () => {
  const from = 'case .tokenButDenied(let h):\n                lastDenied = h';
  if (!original.includes(from)) return null;
  return original.replace(from, from + '\n                lastDenied = 0');
});

// 先 return 再换回：已 consume 的 handle 会漏
runCase('把换回挪到 outcome 判断之后（handle 漏掉）', () => {
  const from = 'let back = restore(caches: caches, preserved: preserved)\n            if case .tokenButDenied(let h) = outcome, back.ok';
  if (!original.includes(from)) return null;
  return original.replace(from, 'let back = Step.done\n            if case .tokenButDenied(let h) = outcome, back.ok');
});

// 纠账冲突时退回「直接删」（数据会永久没）
runCase('纠账时退回直接删除（会丢数据）', () => {
  const from = 'let side = caches.deletingLastPathComponent()\n                    .appendingPathComponent(".wq-caches-conflict-';
  if (!original.includes(from)) return null;
  return original.replace(from, 'let side = caches\n                    .appendingPathComponent(".unused-');
});

// **基线去掉**：退回「交换前就能开也报 granted」那版假绿
runCase('基线去掉（假绿回来了）', () => {
  const from = 'let baseline = opens(path)';
  if (!original.includes(from)) return null;
  return original.replace(from, 'let baseline = false');
});

// **if let 绑非可选** —— 第三次云端构建挂在这
runCase('availability() 被 if let 绑（编不过那个坑）', () => {
  const path = 'ios/Near/SandboxPage.swift';
  const src = readFileSync(path, 'utf8');
  const from = 'let blockReason = NearWorseQuery.availability()\n            if !blockReason.isEmpty {';
  if (!src.includes(from)) return null;
  return {
    file: 'SandboxPage.swift',
    text: src.replace(from,
      'if let blockReason = NearWorseQuery.availability(), !blockReason.isEmpty {')
  };
});
runCase('Result<[Container], String> 加回去（编不过那个坑）', () => {
  const from = 'static func listContainers(classes: [UInt64] = [1, 2]) -> Fallible<[Container]>';
  if (!original.includes(from)) return null;
  return original.replace(from,
    'static func listContainers(classes: [UInt64] = [1, 2]) -> Result<[Container], String>');
});
runCase('端口改回 .any（每次重进换号）', () => {
  const path = 'ios/Near/NearMCPServer.swift';
  const src = readFileSync(path, 'utf8');
  // 真实写法是跨行的（`port: NWEndpoint.Port(rawValue: wanted) ?? .any`），
  // 锚点必须照它原样写 —— 第一版按单行找，SKIP 了
  const from = 'port: NWEndpoint.Port(rawValue: wanted) ?? .any';
  if (!src.includes(from)) return null;
  return { file: 'NearMCPServer.swift', text: src.replace(from, 'port: .any') };
});

// **开关去掉**：关着也进表，模型每次都在调一个必失败的工具
runCase('沙盒工具无条件进表（关着也挂）', () => {
  const path = 'ios/Near/NearAbility.swift';
  const from = readFileSync(path, 'utf8');
  const marker = 'if NearSandboxAbilities.isEnabled {';
  if (!from.includes(marker)) return null;
  return { file: 'NearAbility.swift', text: from.replace(marker, 'if true {') };
});

rmSync(root, { recursive: true, force: true });
console.log(ok ? '\n反向验证全部咬住' : '\n有判据没咬住');
process.exit(ok ? 0 : 1);
