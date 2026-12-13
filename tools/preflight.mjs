// 提交前一键跑完全部静态检查。
//
// 为什么要有它：本机没有 Xcode / swiftc，编不了。每推一趟云端构建
// 要等二十分钟，编挂了才发现就是白烧钱。已经连续因为同一类低级错误
// 白等三趟了（漏定义、跨 actor 读、两句话挤一行）。
//
// 每一项都是「能单独跑、也能一起跑」的小检查，这里只是串起来。
// 任何一项红就退非零 —— 提交前看见红就别推。
//
// 用法：node tools/preflight.mjs
import { spawnSync } from 'node:child_process';
import { readdirSync } from 'node:fs';

const CHECKS = [
  ['Swift 括号平衡', 'tools/swift-balance.mjs', 'ios/Near/AppStore.swift'],
  ['顶层结构配平', 'tools/swift-indent-brace.mjs', null],
  ['两句话挤一行', 'tools/swift-oneline.mjs', null],
  ['continuation 缺 return', 'tools/swift-continuation-return.mjs', null],
  ['ObjC 名直接用', 'tools/swift-objc-name.mjs', null],
  ['私有 API 直接调', 'tools/swift-private-api.mjs', null],
  ['CGRect/CGSize 混用', 'tools/swift-types.mjs', null],
  ['调了但没定义', 'tools/swift-undef.mjs', null],
  ['跨 actor 读', 'tools/swift-actor.mjs', null],
  ['界面与摸头契约', 'tools/ui-check.mjs', null],
  ['能力表登记与权限', 'tools/system-ability-check.mjs', null],
  ['断流回归', 'tools/stream-check.mjs', null],
  ['重复消息回归', 'tools/dup-message-check.mjs', null],
  ['假成功回归', 'tools/success-lie-check.mjs', null],
  ['沙盒能力（worse_query）', 'tools/wq-check.mjs', null],
  ['错误原因字段名', 'tools/finish-reason-check.mjs', null]
];

let bad = 0;
for (const [name, script, extra] of CHECKS) {
  console.log('\n===== ' + name + ' =====');
  const args = [script];
  if (extra) args.push(extra);
  // 括号平衡和顶层配平都要逐个文件跑，这里单独处理
  let r;
  if (script === 'tools/swift-balance.mjs' || script === 'tools/swift-indent-brace.mjs') {
    const files = readdirSync('ios/Near')
      .filter((f) => f.endsWith('.swift'))
      .map((f) => 'ios/Near/' + f);
    r = spawnSync(process.execPath, [script, ...files], { encoding: 'utf8' });
  } else {
    r = spawnSync(process.execPath, args, { encoding: 'utf8' });
  }
  const out = ((r.stdout || '') + (r.stderr || '')).trim();
  console.log(out.split('\n').slice(-14).join('\n'));
  if (r.status !== 0) bad++;
}

console.log('\n' + (bad === 0 ? '全部通过，可以推' : bad + ' 项没过，别推'));
process.exit(bad === 0 ? 0 : 1);
