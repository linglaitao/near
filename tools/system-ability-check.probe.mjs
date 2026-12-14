// 反向验证：system-ability-check 的「权限说明不许混中文」真咬得住吗。
//
// 上一轮栽过两次同类：判据写得太松，代码坏了它还是绿的。
// 这里把 plist 里那句改回中文，检查必须变红。
//
// 用法：node tools/system-ability-check.probe.mjs
import { readFileSync, writeFileSync, mkdirSync, rmSync, readdirSync, cpSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

const root = join(tmpdir(), 'near-ability-probe-' + process.pid);
let ok = true;

function runCase(name, mutate) {
  rmSync(root, { recursive: true, force: true });
  mkdirSync(join(root, 'tools'), { recursive: true });
  // 把整个 ios 目录拷一份（检查脚本要读 Info.plist + 全部 swift）
  cpSync('ios', join(root, 'ios'), { recursive: true });
  writeFileSync(join(root, 'tools/system-ability-check.mjs'),
                readFileSync('tools/system-ability-check.mjs', 'utf8'));
  const changed = mutate();
  if (!changed) {
    console.log('SKIP ' + name + '（锚点没找到）');
    ok = false;
    return;
  }
  const r = spawnSync(process.execPath, ['tools/system-ability-check.mjs'],
                      { cwd: root, encoding: 'utf8' });
  const red = r.status !== 0;
  console.log((red ? 'PASS ' : 'FAIL ') + name + (red ? ' → 检查变红 ✓' : ' → 仍然全绿，没咬住'));
  if (!red) ok = false;
}

runCase('权限说明改回中文', () => {
  const path = 'ios/Near/Info.plist';
  let plist = readFileSync(path, 'utf8');
  const key = '<key>NSCameraUsageDescription</key>\n\t<string>Take a photo to send to Near</string>';
  if (!plist.includes(key)) return null;
  plist = plist.replace(key,
    '<key>NSCameraUsageDescription</key>\n\t<string>拍一张照片发给在呢</string>');
  writeFileSync(join(root, path), plist);
  return true;
});

// **@available 标注加回去** —— 这版第一次云端构建就挂在这儿：
// `SandboxPage` 标了 @available，引用它的 SettingsView 没标
runCase('SandboxPage 加回 @available（编不过那个坑）', () => {
  const path = 'ios/Near/SandboxPage.swift';
  const src = readFileSync(path, 'utf8');
  const from = '\nstruct SandboxPage: View {';
  if (!src.includes(from)) return null;
  writeFileSync(join(root, path),
                src.replace(from, '\n@available(iOS 16.0, *)\nstruct SandboxPage: View {'));
  return true;
});

rmSync(root, { recursive: true, force: true });
console.log(ok ? '\n反向验证咬住' : '\n没咬住');
process.exit(ok ? 0 : 1);
