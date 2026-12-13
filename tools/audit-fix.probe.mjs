// 反向测试：把这次修的四处逐一改回错法，断言 ui-check 能抓到。
//
// **每条都要真的把断言赖以成立的东西改掉。** 这里栽过两次：
//   · 锚点不唯一 → 替换到了别的函数上，被改的那处断言还是绿的
//   · `String.replace` 只换第一处 → 变量出现 5 次，改 1 次等于没改
// 所以：锚点必须唯一，多处出现的用 replaceAll，改完自己核一遍残留。
//
// 手动跑：node tools/audit-fix.probe.mjs
import { readFileSync, writeFileSync, copyFileSync, unlinkSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const CASES = [
  {
    name: 'merge 拼两遍',
    file: 'ios/Near/EngineEventReducer.swift',
    find: 'return new\n    }',
    replace: 'return old + new\n    }',
    expect: /FAIL merge 互不为前缀时取新的/,
  },
  {
    name: '附件占位被删',
    file: 'ios/Near/EngineEventReducer.swift',
    find: 'unknownParts',
    replace: 'droppedParts',
    all: true,          // 出现 5 次，必须全换
    expect: /FAIL 认不出的 part 给占位/,
  },
  {
    name: 'cancel 又吞错',
    file: 'ios/Near/AppStore.swift',
    find: 'if let why = await EngineChatService.shared.cancelTurn() {',
    replace: 'if let why: String? = nil {',
    expect: /FAIL cancel 会说出「停止没送出去」/,
  },
  {
    name: '取消又提前停兜底',
    file: 'ios/Near/AppStore.swift',
    // **锚点要唯一**：`applyRunState(.idle, ...)` 文件里出现好几次，
    // 上一次就是锚到了别的函数上、替换到别处去了（反向测试自己空转）
    find: '        // 被打断时那条还没吐字的空气泡留在列表里很难看，收掉',
    replace: '        EngineChatService.shared.stopPollBackup()\n        // 被打断时那条还没吐字的空气泡留在列表里很难看，收掉',
    // **这条断言在 stream-check.mjs 里，不在 ui-check.mjs** ——
    // 上一次就查错了文件，怎么注入都不"失败"（反向测试自己的 bug）
    script: 'tools/stream-check.mjs',
    expect: /FAIL 取消不再提前停兜底/,
  },
  {
    name: '回前台不重连',
    file: 'ios/Near/RootView.swift',
    find: 'EngineChatService.shared.connect()',
    replace: '// connect 被删',
    expect: /FAIL 回前台会 connect 并重对齐运行态/,
  },
];

let pass = 0, fail = 0;
for (const c of CASES) {
  const orig = readFileSync(c.file, 'utf8');
  const hits = orig.split(c.find).length - 1;
  if (hits === 0) {
    console.log(`SKIP ${c.name}：找不到注入点（结构变了，得更新本脚本）`);
    fail++;
    continue;
  }
  if (!c.all && hits > 1) {
    console.log(`SKIP ${c.name}：锚点出现 ${hits} 次，不唯一（得换锚点，否则改错地方）`);
    fail++;
    continue;
  }
  const bak = c.file + '.probe-bak';
  copyFileSync(c.file, bak);
  const mutated = c.all
    ? orig.split(c.find).join(c.replace)
    : orig.replace(c.find, c.replace);
  writeFileSync(c.file, mutated, 'utf8');

  const r = spawnSync(process.execPath, [c.script || 'tools/ui-check.mjs'], { encoding: 'utf8' });
  copyFileSync(bak, c.file);
  unlinkSync(bak);

  const out = (r.stdout || '') + (r.stderr || '');
  if (c.expect.test(out)) {
    console.log(`PASS 反向测试：${c.name} 被抓到了`);
    pass++;
  } else {
    console.log(`FAIL 反向测试：${c.name} 没被抓到（断言是空转的）`);
    fail++;
  }
}
console.log(`\n${pass} 条抓到，${fail} 条没抓到`);
process.exit(fail === 0 ? 0 : 1);
