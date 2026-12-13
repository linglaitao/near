// 反向测试：往 Swift 文件里塞一句直接调私有 API，断言能抓到。
//
// 背景：`SecTaskCreateFromSelf` 是私有 API，SDK 没声明。我直接调用，
// 本地自检全绿，云端编到 40 秒才报 cannot find ... in scope。
//
// 手动跑：node tools/swift-private-api.probe.mjs
import { writeFileSync, unlinkSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const PROBE = 'ios/Near/__ProbePrivate.swift';
const bad = [
  'import Foundation',
  'enum __ProbePrivate {',
  '    static func f() {',
  '        if let t = SecTaskCreateFromSelf(nil) { _ = t }',
  '    }',
  '}',
  ''
].join('\n');

writeFileSync(PROBE, bad, 'utf8');
const r = spawnSync(process.execPath, ['tools/swift-private-api.mjs'], { encoding: 'utf8' });
unlinkSync(PROBE);

const out = (r.stdout || '') + (r.stderr || '');
const caught = /私有 API，SDK 没声明/.test(out);
console.log(caught ? 'PASS 反向测试：直接调私有 API 被抓到了' : 'FAIL 反向测试：没抓到');
if (!caught) console.log(out.slice(-600));
process.exit(caught ? 0 : 1);
