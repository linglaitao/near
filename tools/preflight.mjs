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
  ['任务恢复、验收凭据和分身派发', 'tools/task-desk-check.mjs', null],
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
  ['直播间字体、角色、消息与投屏指针', 'tools/studio-check.mjs', null],
  ['能力表登记与权限', 'tools/system-ability-check.mjs', null],
  ['断流回归', 'tools/stream-check.mjs', null],
  ['重复消息回归', 'tools/dup-message-check.mjs', null],
  ['假成功回归', 'tools/success-lie-check.mjs', null],
  ['沙盒能力（worse_query）', 'tools/wq-check.mjs', null],
  ['错误原因字段名', 'tools/finish-reason-check.mjs', null],
  // **反向验证也要在 preflight 里跑。** 自检绿了却什么都没查，是这个项目
  // 栽过最多次的坑（`refreshCacheIfNeeded` 顺序写反那次：气泡壳在、字一个没有，
  // 自检全绿）。这几条自己带反向验证，红就是「断言不管用了」
  ['反向验证 · instructions 三个要点', 'tools/verify-instructions-casing.mjs', null],
  ['反向验证 · MCP 端口不漂', 'tools/verify-mcp-port.mjs', null],
  ['反向验证 · MCP 登记走 profile patch', 'tools/verify-mcp-patch.mjs', null],
  ['反向验证 · 切模型', 'tools/verify-model-switch.mjs', null],
  ['反向验证 · 扫描口径', 'tools/verify-scan-scope.mjs', null],
  ['反向验证 · inode 并发', 'tools/verify-inode-concurrency.mjs', null],
  ['反向验证 · 扫描安全（采样/取消/runId）', 'tools/verify-scan-safety.mjs', null],
  ['反向验证 · 引擎 profile 写锁卡死', 'tools/verify-engine-lock.mjs', null],
  ['反向验证 · 容器发现/二进制读写/音乐/小窗', 'tools/verify-container-and-browser.mjs', null],
  ['反向验证 · 容器写入/缓存/bundle/分页/节流', 'tools/verify-sandbox-round2.mjs', null],
  ['反向验证 · inode 增量', 'tools/verify-inode-resume.mjs', null],
  ['反向验证 · 冷启动读回快照', 'tools/verify-snapshot-restore.mjs', null],
  ['反向验证 · 用量全来自引擎', 'tools/verify-token-usage.mjs', null],
  ['反向验证 · 压缩要说一句', 'tools/verify-compaction-notice.mjs', null],
  ['反向验证 · 插件清单页', 'tools/verify-plugin-page.mjs', null],
  ['反向验证 · 主线程块边界', 'tools/verify-mainactor-block.mjs', null],
  ['反向验证 · 流式缺片自愈', 'tools/verify-gap-repair.mjs', null],
  ['反向验证 · 余额', 'tools/verify-balance.mjs', null],
  ['反向验证 · iCTRL 配对页', 'tools/verify-phone-pairing.mjs', null],
  ['反向验证 · 内置浏览器', 'tools/verify-browser.mjs', null],
  ['反向验证 · 必填参数真被读', 'tools/verify-required-params.mjs', null],
  ['反向验证 · 通知四类', 'tools/verify-notify-four.mjs', null],
  // 下面两条是这次云端编挂才补的：参数顺序 + computed property 当函数调 ——
  // 这两种错本地看不到（没有 swiftc，原有静态检查也抓不到），
  // 只能等云端跑二十分钟才发现
  ['反向验证 · SettingRow 参数顺序', 'tools/verify-settingrow-order.mjs', null],
  ['反向验证 · computed property 当函数调', 'tools/verify-computed-call.mjs', null],
  ['反向验证 · 主题开关真生效', 'tools/verify-theme-switches.mjs', null],
  ['反向验证 · 设置页路由完整', 'tools/verify-settings-routes.mjs', null],
  ['反向验证 · 新类成员都存在', 'tools/verify-new-members.mjs', null],
  ['反向验证 · 框架都 import 了', 'tools/verify-imports.mjs', null],
  ['反向验证 · 没有死开关', 'tools/verify-no-dead-toggles.mjs', null],
  ['反向验证 · 非隔离类不裸写 @Published', 'tools/verify-unisolated-published.mjs', null],
  ['反向验证 · 相邻构造器之间不缺逗号', 'tools/verify-missing-comma.mjs', null],
  ['反向验证 · 字符串不拼结构体', 'tools/verify-string-plus-struct.mjs', null],
  ['反向验证 · UI 不冻', 'tools/verify-ui-freeze.mjs', null],
  ['反向验证 · 不存在的属性赋值', 'tools/verify-undefined-assign.mjs', null],
  ['反向验证 · 路线图前三段（压缩/后台任务/定时任务/一键到底/日志/切后台/视口/当前容器）',
   'tools/verify-roadmap-123.mjs', null],
  ['反向验证 · 小组件 + 灵动岛/实时活动（第④段）',
   'tools/verify-widget-liveactivity.mjs', null]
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
