// 反向测试：往一个 Swift 文件里塞一句 ObjC 名，断言 swift-objc-name 能抓到。
//
// 背景：`FileManager.containerURLForSecurityApplicationGroupIdentifier` 是 ObjC 名，
// Swift 里叫 `containerURL(forSecurityApplicationGroupIdentifier:)`。
// 我直接照 ObjC 名写，本地自检全绿，云端编到 40 秒才报 renamed。
//
// 手动跑：node tools/swift-objc-name.probe.mjs
import { writeFileSync, unlinkSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const PROBE = 'ios/Near/__ProbeObjc.swift';
const bad = [
  'import Foundation',
  'enum __ProbeObjc {',
  '    static func f() -> String? {',
  '        FileManager.default.containerURLForSecurityApplicationGroupIdentifier("x")?.path',
  '    }',
  '}',
  ''
].join('\n');

writeFileSync(PROBE, bad, 'utf8');
const r = spawnSync(process.execPath, ['tools/swift-objc-name.mjs'], { encoding: 'utf8' });
unlinkSync(PROBE);

const out = (r.stdout || '') + (r.stderr || '');
const caught = /ObjC 名不能直接用/.test(out);
console.log(caught ? 'PASS 反向测试：ObjC 名被抓到了' : 'FAIL 反向测试：没抓到');
if (!caught) console.log(out.slice(-600));
process.exit(caught ? 0 : 1);
