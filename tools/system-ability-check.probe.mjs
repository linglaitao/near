// 反向测试：往真源码后面塞一个「主线程里裸写文件」的坏块，
// 断言 system-ability-check 的 ⑧ 号检查能抓到它。
//
// 这个文件不参与自检串行列表，手动跑：node tools/system-ability-check.probe.mjs
import { readFileSync, writeFileSync, unlinkSync } from 'node:fs';

const PROBE = 'ios/Near/__ProbeBad.swift';
const bad = [
  'import Foundation',
  'enum __ProbeBad {',
  '    static func bad(_ data: Data) {',
  '        Task { @MainActor in',
  '            try? data.write(to: URL(fileURLWithPath: "/tmp/x"))',
  '        }',
  '    }',
  '}',
  ''
].join('\n');

writeFileSync(PROBE, bad, 'utf8');
const { spawnSync } = await import('node:child_process');
const r = spawnSync(process.execPath, ['tools/system-ability-check.mjs'], { encoding: 'utf8' });
unlinkSync(PROBE);

const out = (r.stdout || '') + (r.stderr || '');
const caught = /FAIL 主线程上没跑同步重活/.test(out);
console.log(caught ? 'PASS 反向测试：坏块被抓住了' : 'FAIL 反向测试：坏块没被抓（断言是空转的）');
process.exit(caught ? 0 : 1);
