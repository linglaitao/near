// 「调了 SDK 里没声明的私有 API」检查。
//
// 为什么单开一条：`SecTaskCreateFromSelf` / `SecTaskCopyValueForEntitlement`
// 是私有 API，SDK 没声明。直接写会编挂：
//   error: cannot find 'SecTaskCreateFromSelf' in scope
//
// 这类名字的共同点：它们不在任何公开头文件里，**iOS 项目里一出现就得先想
// 「这是私有的吗」**。私有 API 只能 `dlsym` 取，不能直接调用。
//
// 这条检查抓「直接调用」：`名字(` 出现在代码里，而这个文件没有 dlsym 取它。
//
// 用法：node tools/swift-private-api.mjs
import { readFileSync, readdirSync } from 'node:fs';

const DIR = 'ios/Near';
const files = readdirSync(DIR).filter((f) => f.endsWith('.swift'));

// 已知的、SDK 里没有声明的名字。遇到新的往这里加
const PRIVATE_API = [
  'SecTaskCreateFromSelf',
  'SecTaskCopyValueForEntitlement',
  'SecTaskCreateWithAuditToken',
  'container_query_create',
  'container_query_set_class',
  'container_query_set_group_identifiers',
  'container_query_operation_set_part',
  'container_query_operation_set_flags',
  'container_query_get_single_result',
  'container_query_free',
  'container_copy_sandbox_token',
  'sandbox_extension_consume',
  'sandbox_extension_release'
];

let bad = 0;
for (const f of files) {
  const src = readFileSync(DIR + '/' + f, 'utf8');
  // 注释行不查（说明里会写这些名字）
  const code = src.split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
  for (const name of PRIVATE_API) {
    // 直接调用：`name(` 出现
    const call = new RegExp('(^|[^"\\w])' + name + '\\s*\\(', 'm');
    if (!call.test(code)) continue;
    // 但 dlsym 之后经 unsafeBitCast 拿到函数指针再调是合法的 ——
    // 判定：这个文件里有没有 `dlsym(..., "name")`
    const viaDlsym = code.includes('"' + name + '"');
    if (viaDlsym) continue;
    console.log('✗ ' + f + ' —— ' + name + ' 是私有 API，SDK 没声明，不能直接调');
    bad++;
  }
}

if (bad === 0) {
  console.log('✓ 没有「直接调 SDK 未声明的私有 API」的');
  process.exit(0);
}
console.log('\n' + bad + ' 处要改成 dlsym 取指针');
process.exit(1);
