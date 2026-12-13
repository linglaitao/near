// 反向验证：ui 那两条新判据真的咬得住吗。
//
// 上一轮 `RichText` 的检查是绿的而代码是坏的 —— 只查「有没有赋值」，
// 没查「赋值的顺序」。这里把顺序改回去，检查必须变红。
//
// 用法：node tools/ui-check.probe.mjs
import { readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

const CHAT = 'ios/Near/ChatView.swift';
const original = readFileSync(CHAT, 'utf8');
const root = join(tmpdir(), 'near-ui-probe-' + process.pid);

let ok = true;
function runCase(name, mutate) {
  rmSync(root, { recursive: true, force: true });
  mkdirSync(join(root, 'ios/Near'), { recursive: true });
  mkdirSync(join(root, 'tools'), { recursive: true });
  // ui-check 会读一堆文件，这里只造它必须能读到的：先整体拷一份 ios/Near
  for (const f of ['ChatView.swift', 'Theme.swift', 'AppStore.swift',
                   'RootView.swift', 'NearApp.swift', 'SessionsView.swift',
                   'SettingsView.swift', 'EngineSettingsView.swift',
                   'CharacterSettingsPage.swift', 'SystemPermissionPage.swift',
                   'ToolListPage.swift', 'EnginePage.swift']) {
    try {
      writeFileSync(join(root, 'ios/Near', f), readFileSync('ios/Near/' + f, 'utf8'));
    } catch { /* 缺的那份由 ui-check 自己判 */ }
  }
  writeFileSync(join(root, 'tools/ui-check.mjs'), readFileSync('tools/ui-check.mjs', 'utf8'));
  const mutated = mutate();
  if (!mutated) {
    console.log('SKIP ' + name + '（锚点没找到）');
    ok = false;
    return;
  }
  // mutate 可以返回字符串（改 ChatView）或 { file, text }（改指定文件）
  if (typeof mutated === 'string') {
    writeFileSync(join(root, CHAT), mutated);
  } else {
    writeFileSync(join(root, 'ios/Near', mutated.file), mutated.text);
  }
  const r = spawnSync(process.execPath, ['tools/ui-check.mjs'], { cwd: root, encoding: 'utf8' });
  const red = r.status !== 0;
  console.log((red ? 'PASS ' : 'FAIL ') + name + (red ? ' → 检查变红 ✓' : ' → 检查仍然全绿，没咬住'));
  if (!red) ok = false;
}

// 把 refreshCacheIfNeeded 里的顺序改回「先改键再赋值」
runCase('缓存的键改回先赋值（整段正文不渲染那个坑）', () => {
  const i = original.indexOf('let fresh = Self.splitBlocks(text)');
  const j = original.indexOf('cacheKey = text', i);
  if (i < 0 || j < 0) return null;
  // 把 cacheKey = text 挪到 let fresh 之前
  let text = original.slice(0, i) + 'cacheKey = text\n        ' + original.slice(i);
  // 删掉原来那句（位置后移了，重新定位最后一次出现）
  const last = text.lastIndexOf('cacheKey = text');
  text = text.slice(0, last) + text.slice(last + 'cacheKey = text'.length);
  return text;
});

// 切块退回计算属性里（自己读缓存）
runCase('切块退回计算属性（自己读自己）', () => {
  const i = original.indexOf('private static func splitBlocks(_ text: String)');
  if (i < 0) return null;
  return original.slice(0, i)
    + 'private static func splitBlocks(_ text: String) -> [(table: Bool, body: String)] { return [] }\n'
    + original.slice(i);
});

// 假选择器：把「开始」里传模型那句删掉，检查必须红
runCase('新会话假选择器（选了不传）', () => {
  const from = readFileSync('ios/Near/SessionsView.swift', 'utf8');
  const marker = 'if let picked {';
  const at = from.indexOf(marker);
  if (at < 0) return null;
  const end = from.indexOf('}', from.indexOf('selectModel(picked)', at));
  if (end < 0) return null;
  return { file: 'SessionsView.swift', text: from.slice(0, at) + from.slice(end + 1) };
});

// 权限档退回写死「完全权限」，检查必须红
runCase('新会话面板写死「完全权限」', () => {
  const from = readFileSync('ios/Near/SessionsView.swift', 'utf8');
  const marker = 'Text(store.currentMode.shortName)';
  if (from.indexOf(marker) < 0) return null;
  return { file: 'SessionsView.swift', text: from.replace(marker, 'Text("完全权限")') };
});

// 动画退回裸 .spring，检查必须红
runCase('动画面包退回裸 .spring（Reduce Motion 失效）', () => {
  const from = readFileSync('ios/Near/ChatView.swift', 'utf8');
  const marker = 'withAnimation(Motion.spring(response: 0.24, dampingFraction: 0.86))';
  if (from.indexOf(marker) < 0) return null;
  return {
    file: 'ChatView.swift',
    text: from.replace(marker, 'withAnimation(.spring(response: 0.24, dampingFraction: 0.86))')
  };
});

rmSync(root, { recursive: true, force: true });
console.log(ok ? '\n反向验证全部咬住' : '\n有判据没咬住');
process.exit(ok ? 0 : 1);
