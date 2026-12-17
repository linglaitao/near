// 沙盒能力（worse_query 那一套）的自检。
//
// 这一类代码有三处会**编挂或静默失效**，本地不上真机根本看不出来：
//   ① `import XPC` —— iOS SDK 里没有这个 module，`no such module 'XPC'` 直接编挂
//   ② 两组 flags 少抄一个 0 —— 值不报错，只是永远拿不到 token
//   ③ 拿 token 就算成功，不实测 open —— token 可以「发了但打不开」
//
// 用法：node tools/wq-check.mjs
import { readFileSync, existsSync, readdirSync } from 'node:fs';

let ok = true;
function check(name, cond, detail) {
  console.log((cond ? 'PASS ' : 'FAIL ') + name + (cond || !detail ? '' : '\n     ' + detail));
  if (!cond) ok = false;
}
function strip(s) {
  return s.split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
}

if (!existsSync('ios/Near/NearWorseQuery.swift')) {
  console.log('SKIP 还没有 NearWorseQuery.swift');
  process.exit(0);
}
const wq = strip(readFileSync('ios/Near/NearWorseQuery.swift', 'utf8'));

console.log('— 编译面 —');
// **iOS SDK 里没有 XPC module。** `import XPC` 是这一夜踩过的坑：
// 本机编不了，只有云端 40 秒后报 no such module 'XPC'
check('没有 import XPC（iOS SDK 里没有这个 module）',
      !/import\s+XPC/.test(wq),
      'import XPC 会编挂；xpc_object_t 用 UnsafeMutableRawPointer? 接');
check('不用 xpc_object_t 这个类型名（同样不在 SDK 里）',
      !/\bxpc_object_t\b/.test(wq));
check('xpc_string_create 走 dlsym（不是直接调）',
      /"xpc_string_create"/.test(wq) && /global\("xpc_string_create"/.test(wq),
      '直接调 xpc_string_create 在 SDK 里没声明，编挂');
check('group 名用 withCString 借指针（别把 Swift String 直传 C）',
      /withCString \{ s\.xpcString\(\$0\) \}/.test(wq));

console.log('\n— 常量 —');
// 两组 flags 只差一个 0 的位置，抄错不报错、只是永远失败
check('flags 标准组 = 0x0000008000000000',
      /flagsStandard: UInt64 = 0x0000008000000000/.test(wq));
check('flags 备用组 = 0x0000000800000000（比标准组多一个 0）',
      /flagsAlternate: UInt64 = 0x0000000800000000/.test(wq));
check('class = 7（App Group）', /classAppGroup: UInt64 = 7\b/.test(wq));
check('part = 3（Library/Caches）', /partLibraryCaches: UInt64 = 3\b/.test(wq));
// 照 WQAccess.m:178-182 的原值核对，别凭印象
check('两组 flags 不是同一个值（抄成一个就没意义了）', (() => {
  const a = wq.match(/flagsStandard: UInt64 = (0x[0-9A-Fa-f]+)/);
  const b = wq.match(/flagsAlternate: UInt64 = (0x[0-9A-Fa-f]+)/);
  return a && b && a[1].toLowerCase() !== b[1].toLowerCase();
})());

console.log('\n— 语义 —');
check('八个 container_query 符号全在',
      ['container_query_create', 'container_query_set_class',
       'container_query_set_group_identifiers',
       'container_query_operation_set_part',
       'container_query_operation_set_flags',
       'container_query_get_single_result',
       'container_query_free',
       'container_copy_sandbox_token'].every((s) => wq.includes(s)));
// 最重要的一条：token 不是权限
// **2026-12-17 改口径**：只有 EPERM 才算「沙盒拒绝」。原来 `let opened = opens(path)`
// 把 ENOENT（要新建的文件还不存在）也判成 denied → 新建文件永远失败。
// 现在先取 errno 再判（opens() 仍是「非 EPERM 即通过」，见它的注释）
check('拿到 token 之后实测 open()，不是直接算成功',
      /let token = s\.consume\(rawToken\)[\s\S]{0,1200}?let e = openErrno\(path\)[\s\S]{0,200}?let opened = \(e != EPERM\)/.test(wq),
      'token 可以「发了但打不开」，必须紧跟 open 判 errno');
check('有 tokenButDenied 这个档（别把「有 token」说成「通了」）',
      /case tokenButDenied\(handle: Int64\)/.test(wq));

// **基线判据：交换前就得打一次目标路径。**
// 交换前就打得开 → 这条路径本来就允许访问（自己容器/公开目录），
// 那么「拿到 token 后打开成功」什么也证明不了 ——
// 「本来就能开」和「破开沙盒了」在 fd 上长得一模一样。
// 我第一版没有这一道，拿自己容器去测会一路报「通了」，是假绿
check('申请前先量基线（不然 open 成功证明不了任何事）',
      /let baseline = opens\(path\)/.test(wq),
      '缺基线：拿自己容器测会一路报「通了」');
check('基线能开时不许报 granted（那是在骗人）',
      /if e == 0 && baseline \{[\s\S]{0,600}?return \.failed/.test(wq),
      '交换前就能开还报成功 = 假绿');
check('基线能开时把 handle 放掉（不漏）',
      /if e == 0 && baseline \{[\s\S]{0,300}?_ = s\.release\(token\)/.test(wq));
check('基线能开时告诉用户「换个别的 App 的路径再试」',
      /换一个别的 App 的容器路径再试/.test(wq),
      '只说「验不出」不够，得说下一步做什么');
// 设置页的默认值不许填「本来就能开」的目录 —— 那是假绿的源头
const permPage = readFileSync('ios/Near/SystemPermissionPage.swift', 'utf8');
check('实测路径默认空着（不预填会假绿的目录）',
      /private var probePath: String = ""/.test(permPage),
      '预填 /var/mobile/Containers/Data/Application 会让每次实测都报「通了」');
check('设置页说了「要填别的 App 的容器」',
      /别的 App 的容器路径/.test(permPage));
// **判据只盯「containermanager 那个句柄」。**
//
// 原来这里是 `!/dlclose(h)/.test(wq)` —— 全文件禁 dlclose。可后来加了
// LaunchServices 那一路，它 `dlopen(nil)` 拿 `objc_msgSend` 之后**应当**关掉
// 那个自制句柄（那只是一次符号查找）。一刀切会把正确的写法判红，
// 而「禁 dlclose」真正要防的只有一件事：**装函数指针的那个句柄被关掉**，
// 之后指针全失效
check('containermanager 句柄只取一次、不 dlclose（关掉会让函数指针失效）',
      /static let handle: UnsafeMutableRawPointer\? = dlopen\(managerPath/.test(wq) &&
      (() => {
        // 找 `static let handle:` 那一段（到下一个 `static` 声明为止），
        // dlclose 只在这段里算违规
        const i = wq.indexOf('static let handle: UnsafeMutableRawPointer? = dlopen(managerPath');
        if (i < 0) return false;
        const seg = wq.slice(i, wq.indexOf('static let symbols', i));
        return seg.length > 0 && !/dlclose\(handle\)/.test(seg);
      })(),
      '关掉装函数指针的句柄之后，之前取到的 container_query_* 全失效');
check('LaunchServices 那一路的 objc_msgSend 句柄用完要关（那只是查符号）',
      (() => {
        const i = wq.indexOf('private static let sendNoArg');
        if (i < 0) return false;
        const seg = wq.slice(i, wq.indexOf('private static func obj(', i));
        return /dlclose\(h\)/.test(seg);
      })(),
      '不关就是每次查一遍符号表都漏一个映射');
check('consume/release 从全局符号表取（它们不在 containermanager 里）',
      /global\("sandbox_extension_consume"/.test(wq) &&
      /global\("sandbox_extension_release"/.test(wq),
      '用 sym(...)（容器 dylib 句柄）取会拿不到 —— 这两个在 libsystem_sandbox');
check('返回码有人话对照（-1…-6 / -255）',
      /case -1: return/.test(wq) && /case -255: return/.test(wq));

console.log('\n— 边界 —');
// **机制第③步必须在**：不换 Caches 的话，拿到的 token 是「自己容器」的，
// 那条路本来就不需要私有 API —— 等于什么都没破开。
// 我第一版就是跳过这步，写了个永远返回假结果的实现
check('真的做了 Caches 交换（不换就等于没做）',
      /createSymbolicLink\(atPath: caches\.path,\s*withDestinationPath: target\)/.test(wq),
      '缺这一步：token 是自己容器的，open 会给出假结果');
check('交换前是改名留存，不是删除（原版 clean_symlink 删了就没了）',
      /moveItem\(at: caches, to: preserved\)/.test(wq),
      '直接删 Caches = 内容真丢');
check('每次申请都有对应的换回（defer 式保证任何退路都换回来）',
      /let back = restore\(caches: caches, preserved: preserved\)/.test(wq));
check('换不回来会说出来（-7，不是静默）',
      /code: -7/.test(wq) && /Caches 没换回来/.test(wq),
      'Caches 留着指向别人容器却不说，比自己崩一次严重');
check('有 marker 文件（进程被杀后下次启动能判出残留）',
      /\.wq-caches-swap\.plist/.test(wq) && /writeMarker/.test(wq));
check('启动时会收拾上一轮残留',
      /static func recoverIfNeeded\(\)/.test(wq) &&
      /NearWorseQuery\.recoverIfNeeded\(\)/.test(
        readFileSync('ios/Near/NearApp.swift', 'utf8')),
      '换出去的状态被杀后没人收拾，自己的缓存就写到别人容器里');
check('marker 写在 Caches 的父目录（不写进可能变成软链的那个目录）',
      /caches\.deletingLastPathComponent\(\)\.appendingPathComponent\("\.wq-caches-swap/.test(wq));
check('多个调用串行（换 Caches 是全局状态）',
      /gate\.lock\(\)/.test(wq) && /gate\.unlock\(\)/.test(wq));

// **先换回、再看结果。** 顺序反了的话「拿到了但换不回来」会先 return，
// 那条 handle 漏在外面没人 release
check('换回在判断 outcome 之前',
      (() => {
        const apply = wq.indexOf('let outcome = applyOnce(');
        // **取 apply 之后的那一次 restore。** 前面 `guard swapped.ok` 分支里
        // 还有一个 restore，`indexOf` 会匹配到它 —— 这条判据自己先栽了一次
        const back = wq.indexOf('let back = restore(', apply);
        const use = wq.indexOf('if case .tokenButDenied(let h) = outcome, back.ok', back);
        return apply > 0 && back > apply && use > back;
      })(),
      '先 return 再换回 = 已 consume 的 handle 漏掉');

// **别写永远走不到的分支。** 第一版在 .tokenButDenied 里
// `lastDenied = h` 紧接 `lastDenied = 0`，末尾那句 `if lastDenied > 0` 永远不成立
check('末尾的「两组都拿到 token 但打不开」那条真能走到',
      (() => {
        // **只在 grantAccess 函数体里判** —— `case .tokenButDenied` 在
        // `Outcome.text` 里也有一份同名分支，全文件搜会搜到那个。
        // 这条判据自己先栽了一次：锚点不唯一
        const start = wq.indexOf('static func grantAccess(');
        if (start < 0) return false;
        let depth = 0, started = false, end = wq.length;
        for (let k = start; k < wq.length; k++) {
          if (wq[k] === '{') { depth++; started = true; }
          else if (wq[k] === '}') { depth--; if (started && depth === 0) { end = k; break; } }
        }
        const body = wq.slice(start, end);
        const i = body.indexOf('case .tokenButDenied(let h):');
        if (i < 0) return false;
        // 这个分支里不许把 lastDenied 清零
        if (/lastDenied = 0/.test(body.slice(i, i + 200))) return false;
        // 末尾必须拿 lastDenied 判
        return /if lastDenied > 0 \{ return \.tokenButDenied/.test(body);
      })(),
      'token 有、权限没有时会被报成「没拿到 token」，真原因被盖掉');
check('swap 失败时也试着换回（不是直接 return）',
      (() => {
        const i = wq.indexOf('guard swapped.ok else {');
        if (i < 0) return false;
        return /restore\(caches: caches, preserved: preserved\)/.test(wq.slice(i, i + 400));
      })());

// **纠账冲突时不许删数据。**
// 状态：既有一份「留存」又有个真实 Caches。原版 restore 直接 remove 前者，
// 一旦留存是半截的（上次在 moveItem 中间被杀），主人原本的缓存就永久没了。
// 判据：restore 里对「原位置还有东西」的处理必须是 moveItem 挪走，不是 removeItem
check('纠账时挪走冲突目录，不删',
      (() => {
        const i = wq.indexOf('private static func restore(caches: URL');
        if (i < 0) return false;
        let depth = 0, started = false, end = wq.length;
        for (let k = i; k < wq.length; k++) {
          if (wq[k] === '{') { depth++; started = true; }
          else if (wq[k] === '}') { depth--; if (started && depth === 0) { end = k; break; } }
        }
        const body = wq.slice(i, end);
        // 不许出现「挪不开就删」或「直接删掉原位置后覆盖」
        if (/try\? fm\.removeItem\(at: caches\)[\s\S]{0,80}?try fm\.moveItem\(at: preserved/.test(body)) {
          return false;
        }
        // 必须有 evict 到 .wq-caches-conflict-* 的动作
        return /\.wq-caches-conflict-/.test(body);
      })(),
      '原位置还有东西时直接删 = 半截留存一覆盖，主人的缓存就没了');
check('判「是不是软链」有两条路（悬空链在 attributesOfItem 上可能回 nil）',
      /destinationOfSymbolicLink\(atPath:/.test(wq) &&
      /private static func isSymlink/.test(wq),
      '只靠 attributesOfItem，悬空链会被当成目录去 moveItem');

// **这一步仍然只读**：允许改名/建软链，但**不许写目标文件**。
//
// **判据要分清「写给谁」。** 原来这里是全文件禁 `O_WRONLY|O_CREAT` ——
// 而 inode 那一路照 WQAccess.m:705-744 要**在自己临时目录里建一个探测文件**
// 才能拿到卷的 inode 上界（建完立刻 unlink）。那是给自己写，不是给别人写。
// 2026-12-17：`container_write` 是**故意**开的（开关 `near.sandbox.enabled` 关着时
// 工具不进表），所以写权限现在允许出现在三个地方：volumeMaxInode 探测、
// writeFile、deletePath。别的函数里出现 O_WRONLY/O_RDWR 仍然是不该有的。
const writeFlagsOutsideProbe = (() => {
  const lines = wq.split('\n');
  const bad = [];
  let ctx = '';
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    // **只认**顶层缩进的 func 定义（4 空格）；嵌套在 func 里的局部函
    // （比如 writeFile 里的 attemptOpen）不该覆盖外层上下文
    const fn = line.match(/^    (?:private |internal |public )?(?:static )?func (\w+)/);
    if (fn) ctx = fn[1];
    if (!/\bO_WRONLY\b|\bO_RDWR\b/.test(line)) continue;
    if (/^\s*(\/\/|\*|\/\*)/.test(line.trim())) continue;   // 注释不算
    if (['volumeMaxInode', 'writeFile', 'deletePath'].includes(ctx)) continue;
    bad.push(i + 1);
  }
  return bad;
})();
check('写权限只出现在 inode 探测或写/删函数里（别处不许）',
      writeFlagsOutsideProbe.length === 0,
      '出现在这些行：' + writeFlagsOutsideProbe.join(', ')
        + ' —— 那意味着在没被开关罩住的地方能往别人容器里写');
check('open 带 O_NOFOLLOW（别跟着软链跑到别处）', /O_NOFOLLOW/.test(wq));
// GPL：不许把 Erosion/WQManager 的 .m 搬进来
check('仓库里没有 GPL 的 worse_query.m 副本', (() => {
  const scan = (dir) => {
    let entries;
    try { entries = readdirSync(dir, { withFileTypes: true }); } catch { return false; }
    for (const e of entries) {
      if (e.name === '.git' || e.name === 'node_modules') continue;
      const p = dir + '/' + e.name;
      if (e.isDirectory()) { if (scan(p)) return true; }
      else if (/worse_query\.(m|h)$/.test(e.name)) return true;
    }
    return false;
  };
  return !scan('ios');
})(), '搬 GPL 的 .m 进来 = 整个 near 变 GPL');

// ---------- ⑥·· Result<T, String> 编不过 ----------
//
// **这是这一版第二次云端构建挂掉的直接原因。**
// Swift 的 `Result` 要求失败类型符合 `Error`，而 `String` 不符合：
// `type 'String' does not conform to protocol 'Error'`。
// 四处全中（listContainers / listDirectory / readFile / currentContainers）。
// 换成了自己的 `Fallible<T>`（`.ok` / `.no(String)`）。
console.log('\n— Result<T, String> 不许再出现 —');
check('没有 Result<T, String>（String 不符合 Error，编不过）',
      !/Result<[^>]*,\s*String>/.test(wq),
      'Result 的失败类型必须是 Error；String 不是');
// **判据要容忍泛型约束**：`enum Fallible<T: Sendable>: Sendable {` 也是 Fallible
// （WorkBuddy 审查 建议 7：跨隔离域传它得 Sendable，加约束后这条正则会误红）
check('用 Fallible 代替（.ok / .no）',
      /enum Fallible<[^>\n]*>[^\n{]*\{/.test(wq)
      && /case ok\(T\)/.test(wq) && /case no\(String\)/.test(wq));
check('四处返回都换成了 Fallible',
      (wq.match(/-> Fallible</g) || []).length >= 4,
      '还有地方在用 Result');

// ---------- ⑥··· if let 绑非可选 ----------
//
// **这是第三次云端构建挂掉的直接原因**：
// `if let why = NearWorseQuery.availability(), !why.isEmpty { ... }`
// 而 `availability()` 返回的是**非可选 String**（空的 = 能用）：
// `initializer for conditional binding must have Optional type, not 'String'`
//
// 判据：凡是被 `if let x = ...` 绑的函数，返回值必须是可选的
console.log('\n— if let 只能绑可选 —');
const pageSrc = readFileSync('ios/Near/SandboxPage.swift', 'utf8');
check('availability() 不被 if let 绑（它返回非可选 String）',
      !/if let \w+ = NearWorseQuery\.availability\(\)/.test(pageSrc),
      'availability 返回非可选 String，if let 编不过');
check('versionIssue() 可以被 if let 绑（它返回 String?）',
      /static func versionIssue\(\) -> String\?/.test(wq));
check('availability() 明确返回非可选（空的 = 能用）',
      /static func availability\(\) -> String \{/.test(wq));

// ---------- ⑦ 端口固定（主人：每次重进端口都换，ai 还要扫描才行）----------
console.log('\n— MCP 端口固定 —');
const mcp = readFileSync('ios/Near/NearMCPServer.swift', 'utf8');
check('端口不再绑 .any（每次随机 = 登记失效）',
      !/port: \.any\)\s*\n/.test(mcp.replace(/NWEndpoint\.Port\(rawValue: wanted\) \?\? \.any/g, '')),
      '`.any` 会让每次启动换端口，引擎登记的地址就作废');
check('有一组固定候选端口', /preferredPorts: \[UInt16\] = \[4\d{4}/.test(mcp),
      '没有固定端口表');
check('上次成功的端口存进 UserDefaults（下次先试它）',
      /near\.mcp\.port/.test(mcp) && /lastPortKey/.test(mcp));
check('端口被占用时会试下一个（不是直接放弃）',
      /tryListen\(candidates, index: index \+ 1\)/.test(mcp),
      '固定端口之后必须处理占用');
check('端口 ready 后主动重登记（不然引擎拿着死地址）',
      // 幂等入口改名叫 `ensureRegistered` 之后，这里要跟着认 ——
      // 断言绑的应该是「ready 之后真的去登记了」，不是「调了哪个函数名」
      /self\.port = p[\s\S]{0,1200}?NearMCPRegister\.(sync\(port: p\)|ensureRegistered\(\))/.test(mcp));
// **端口候选表排序。** 原来的条件是 `!candidates.contains(last)` ——
// 「上次那个号不在固定列表里才排前面」，而它十有八九就在列表里，
// 于是每次都被丢掉、又从第一个试起 → 端口每次都换。
// 这条断言就是盯死那个写反的布尔
check('上次端口无条件排第一（不是「不在列表里才排」）',
      /if last > 0 \{\s*\n\s*candidates\.removeAll \{ \$0 == last \}\s*\n\s*candidates\.insert\(last, at: 0\)/
        .test(mcp),
      '写成 `if last > 0, !candidates.contains(last)` 就等于记录白存、端口照漂');
check('端口 rawValue 失败不退回 .any（否则静默变随机端口）',
      !/Port\(rawValue: wanted\) \?\? \.any/.test(mcp),
      '兜到 .any 的症状跟端口漂移一模一样，还更难查');

// ---------- ⑧ 沙盒工具只在开关打开时进表 ----------
console.log('\n— 沙盒工具的开关与风险提示 —');
const abilitySrc = readFileSync('ios/Near/NearAbility.swift', 'utf8');
const sandboxAbility = readFileSync('ios/Near/NearSandboxAbility.swift', 'utf8');
const sandboxPage = readFileSync('ios/Near/SandboxPage.swift', 'utf8');
check('三条容器工具都在表里（开关打开时）',
      /name: "container_list"/.test(sandboxAbility) &&
      /name: "container_ls"/.test(sandboxAbility) &&
      /name: "container_read"/.test(sandboxAbility));
check('开关关着时不进 builtins（模型根本看不见）',
      /if NearSandboxAbilities\.isEnabled \{[\s\S]{0,200}?list \+= NearSandboxAbilities\.all/.test(abilitySrc),
      '关着还挂着 = 模型每次都在调一个必失败的工具');
check('开关是本地 @AppStorage，不发引擎',
      /@AppStorage\("near\.sandbox\.enabled"\)/.test(sandboxPage),
      '这是本机许可，不该进引擎设置');
// **风险提示不许删。** 它不是一个空免责声明，是这个功能唯一的门槛
check('设置页有四类真代价（读别人文件 / 进上下文 / 私有 API / 系统升级封）',
      /AI 能读到别的 App 里的文件内容/.test(sandboxPage) &&
      /会进对话上下文/.test(sandboxPage) &&
      /App Store 必被拒/.test(sandboxPage) &&
      /系统升级可能直接封掉/.test(sandboxPage),
      '风险提示被砍了 —— 那是这功能的唯一门槛');
check('打开要二次确认（不是点一下就直接开）',
      /confirmationDialog/.test(sandboxPage) && /confirmOn/.test(sandboxPage));
check('打开后自动扫一遍', /\.onChange\(of: enabled\)[\s\S]{0,300}?scanState\.start\(\)/.test(sandboxPage));
check('扫描结果落盘（模型不用每次重扫）',
      /persistSnapshot/.test(readFileSync('ios/Near/NearWorseQuery.swift', 'utf8')) &&
      /currentContainers/.test(sandboxAbility),
      '落盘在 NearWorseQuery，工具侧要用 currentContainers 读它');

// ---------- ⑨ 枚举口径三件事（上一版 0 个容器的真根因） ----------
//
// 主人装完上一版报：「系统没回任何容器」。私有符号全取到了 ——
// 错在**口径**：只扫 class 1、2，不分组，不 norm。
// 这三条少任何一条，结果都是「每一条路都成功返回 0 个」，静默失败
console.log('\n— 枚举口径（少一条就是 0 个容器）—');
const wqSrc = readFileSync('ios/Near/NearWorseQuery.swift', 'utf8');
check('class 扫 1...14（不是只扫 1、2）',
      /for cls in UInt64\(1\)\.\.\.UInt64\(14\)/.test(wqSrc),
      'WQManager 原话 "Classes are not relied on: every class is asked"'
        + '（WQAccess.m:1012-1015）：class 号会随版本漂移，只扫 1、2 拿到 0 或 1 个是必然');
check('按三个根过滤（App / PluginKit / InternalDaemon）',
      /rootApplication\s*=/.test(wqSrc) && /rootPluginKit\s*=/.test(wqSrc) && /rootDaemon\s*=/.test(wqSrc) &&
      /roots\.contains\(parent\)/.test(wqSrc),
      '不在三根里的（AppGroup、SystemData）不是 App 容器');
check('路径 norm 到 /private/var（不做就 parent 永远匹配不上）',
      /p\.hasPrefix\("\/var\/"\) \{ p = "\/private" \+ p \}/.test(wqSrc),
      '拿到 /private/var 而根写 /var 时，parent == root 永远不成立 ——'
        + ' 每一条路都"成功"返回 0 个，最难查');
check('roots 本身也是 norm 之后的形态',
      /rootApplication = "\/private\/var/.test(wqSrc),
      '根写 /private/var 是 norm 之后的形态，两边必须一致');
check('判据是 App 容器 > 1（只回自己那一个 = 没放开，要降级）',
      /mcmApps > 1/.test(wqSrc),
      'WQAccess.m:1298 是 `> 1` 不是 `>= 1` —— 差这一格就是 near 现在 0 个的根因之一');
check('扫不到时把每一路的原因交出来（不是一个「不生效」）',
      /listContainersReport/.test(wqSrc) && /trail\.append\(/.test(wqSrc) &&
      /trail/.test(sandboxPage),
      '只说「不生效」等于什么都没说，主人只能再贴一次截图、我这边再猜一轮');

// ---------- ⑫ inode 扫必须多线程（单线程就是「跟卡住一样」）----------
//
// 主人实测：WQManager 一分钟扫完，而 near「跟卡住了一样」。
// 差异就是并发：WQ 按 32768 个 id 切块 + `dispatch_apply` 最多 8 worker
// （`WQAccess.m:774-818`，全盘扫用 cores-2 省两颗核），我第一版写成了单循环 ——
// 千万级 id 单线程就是几十倍时间
console.log('\n— inode 扫的并发 —');
check('inode 扫走 concurrentPerform（不是单线程 for）',
      /DispatchQueue\.concurrentPerform\(iterations:/.test(wqSrc),
      '单线程扫千万级 id = 几十倍时间，主人看到的就是「卡住」');
// **判「块够大」，不钉死 32768。**
// 32768 是 `WQAccess.m:774` 的原值；主人第三次报慢之后跟着实现调到了 131072
// （块数少四倍 → 抢锁和进度写少四倍）。钉死具体数字，改一次实现红一次断言
check('切块且块不小于 32768（照 WQAccess.m:774）',
      (() => {
        const m = wqSrc.match(/let chunk: Int64 = ([\d_]+)/);
        return !!m && Number(m[1].replaceAll('_', '')) >= 32768;
      })(),
      '不切块就没法分工，也没法报进度；块太小则锁和进度写会把 worker 拖住');
// **判「跟着核数缩放」，不钉死 cores-2。**
// 原来的 cores-2 是为了「省两颗核不烤手」，实际放到了 cores-1
check('worker 数跟着核数缩放（不是写死）',
      /let workers = max\(\d+, min\(\d+, cores/.test(wqSrc),
      'WQAccess.m:780 的原话：全盘扫按核数分 worker；写死 1 就等于单线程');
check('共享结果加锁（多 worker 同时写）',
      /let lock = NSLock\(\)[\s\S]{0,2000}?lock\.lock\(\)/.test(wqSrc),
      '不加锁就是数据竞争，可能崩、也可能丢结果');
check('进度是带锁的静态值（不是跨线程写 @State）',
      /private static var progressValue: Double\?/.test(wqSrc) &&
      /static var scanProgress: Double\?/.test(wqSrc) &&
      /progressLock\.lock\(\)/.test(wqSrc),
      'worker 里写 @State 是跨线程改状态');
// **内循环的三道筛子。**（主人第三次报「扫描还是好慢」之后加的）
//
// 全盘扫是千万次 `fsgetpath`，内核那边省不掉；能省的只有用户态包装。
// 这三条是那笔浪费的去处，改回去必须有人喊
check('内循环先做长度预筛（一次整数比较砍掉绝大多数 inode）',
      /guard n >= minPathLen, n <= maxPathLen else \{ continue \}/.test(wqSrc),
      '不做长度预筛，每个不存在的 inode 都要往下走一遍前缀比对');
check('公共前缀用一次 memcmp（不再对三个根各跑一遍逐字节循环）',
      /memcmp\(raw, cp, commonLen\) == 0/.test(wqSrc),
      '三个根的前 36 字节完全一样，跑三遍就是三倍浪费');
check('分支按首字母一跳分流（A / P / I 互不相同）',
      /for nd in needles where nd\.first == head/.test(wqSrc),
      '轮三个根才选中一个，等于白比两个');
check('缓冲区在循环外分配裸指针（不在每个 inode 里套快照闭包）',
      /UnsafeMutablePointer<CChar>\.allocate\(capacity: 1200\)/.test(wqSrc) &&
      !/withUnsafeMutableBufferPointer\s*\{/.test(
        wqSrc.match(/DispatchQueue\.concurrentPerform[\s\S]*$/) ?? ''),
      'withUnsafeMutableBufferPointer 套在千万次循环里 = 千万次闭包构造 + 唯一性检查');
// **边扫边长**：全盘扫头几秒列表是空的，主人看到的就是「慢」。
// worker 每整数百分比变化交一份半路成果，主线程水泵并进列表
const scanSrc2 = readFileSync('ios/Near/NearSandboxScan.swift', 'utf8');
check('扫到一半就把成果摊出来（边扫边长，不是转圈等）',
      /private static var partialValue: \[Container\]/.test(wqSrc) &&
      /static var scanPartial: \[Container\]/.test(wqSrc) &&
      /Self\.scanPartial = snap/.test(wqSrc) &&
      /NearWorseQuery\.scanPartial/.test(scanSrc2),
      '扫完才一次性刷出来 = 主人眼里「转半天圈，不知道在干什么」');
// **进度搬运现在住在单例里**，不在视图里 —— 视图那边只读 `@ObservedObject`。
// 判据跟着搬：轮询必须在 `NearSandboxScan` 里，而视图不许自己写进度
const scanSrc = readFileSync('ios/Near/NearSandboxScan.swift', 'utf8');
check('界面那边轮询搬进度（不直接从后台写 @State）',
      /NearWorseQuery\.scanProgress/.test(scanSrc) &&
      /Task\.sleep\(nanoseconds:/.test(scanSrc),
      'worker 里写 @State 是跨线程改状态');
check('扫描状态不在视图里（退出页面不许断）',
      /@ObservedObject private var scanState = NearSandboxScan\.shared/.test(sandboxPage) &&
      !/@State private var scanning/.test(sandboxPage) &&
      !/private func scan\(allowInode/.test(sandboxPage),
      '状态和 Task 留在视图里，SwiftUI 的 .task 会在视图消失时取消整趟扫描 —'
        + ' 主人原话「我退出那个页面扫描直接断了」');
check('设置页主列表也显示进度（别的地方也能看见）',
      // **剥注释再判。** 我写那个 case 里也有这个名字（解释为什么用它），
      // 不剥的话把代码删掉这条还绿
      (() => {
        const v = readFileSync('ios/Near/SettingsView.swift', 'utf8');
        const code = v.split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
        return /NearSandboxScan\.shared\.summary/.test(code);
      })(),
      '全盘扫要几分钟，主人不可能一直守在那页');
check('进度读数标了 @MainActor（跨隔离域读是编译错）',
      /@MainActor\s*\n\s*private func liveValue/.test(
        readFileSync('ios/Near/SettingsView.swift', 'utf8')),
      'NearSandboxScan 是 @MainActor 类型，非隔离函数里读它编不过');
//
// 主人自签的 p12 里带 5 个 group，**没有** `group.com.near.app.WQ` ——
// 而那个名字得在描述文件白名单里、且签名时被保留。写死它，
// `containerURL(forSecurityApplicationGroupIdentifier:)` 必然 nil，
// 整条路第一行就断：扫不到容器、也读不了任何文件。
//
// WQManager 自己就是现读的（`WQAccess.m:86-101`）：从签名里取全部 group，
// 逐个试容器，**第一个能打开的就是它要用的那个**。名字根本不重要
console.log('\n— group 名现读（不许写死）—');
check('有 resolvedGroupID（从签名名单里挑）',
      /static var resolvedGroupID: String\?/.test(wqSrc),
      '写死 group 名 = 自签机上一行就断');
check('resolvedGroupID 优先首选名、其次挑容器能打开的',
      // **局部变量名是 `signed`，不是 `signedGroups`** —— 我上一版照属性名写，
      // 于是这条永远红。红着的断言会被人当噪音跳过，比没有还坏
      /if signed\.contains\(groupID\) \{ return groupID \}/.test(wqSrc) &&
      /for g in signed where fm\.containerURL\(forSecurityApplicationGroupIdentifier: g\) != nil/.test(wqSrc),
      '照 WQAccess.m:93-101：逐个试，第一个能打开的就是它用的');
check('申请扩展时用现读的 group（不是常量）',
      /guard let gid = resolvedGroupID else \{[\s\S]{0,200}?let ids = gid\.withCString/.test(wqSrc),
      'query 拿一个签名里不存在的 group 去查 → 拿不到 token，看着像「办法失效」');
check('容器路径也用现读的 group',
      // 三个用到 containerURL 的地方都必须先取 gid
      (wqSrc.match(/guard let gid = resolvedGroupID/g) || []).length >= 3,
      '写死常量时这几次必然 nil，残留永远收拾不了');
check('探针判「有任何一个 group」而不是「有那个名字」',
      /var hasAnyGroup: Bool \{ !signedGroups\.isEmpty \}/.test(
        readFileSync('ios/Near/NearSandboxProbe.swift', 'utf8')) &&
      !/signature 里没有 |签名里没有 \\\(NearSandboxProbe\.groupID\)/.test(
        readFileSync('ios/Near/NearSandboxProbe.swift', 'utf8')),
      '按老判据，主人 5 个 group 会被判「走不通」，而这条路实际是通的');
//
// 主人 27.2.1 实测：`containermanager: 0 App / 0 FE / 0 daemon (class none)` ——
// class 1..14 一个都没回。`WQAccess.m:1296-1298` 的判据就是「只回自己那一个
// 也算没放开，必须降级」，而它在 26+ 上经常一个都不回。没有第二路就是死路
console.log('\n— MCM 空时降级 LaunchServices —');
check('有 LaunchServices 这一路（MCM 不给时的第二路）',
      /private static func lsapiList\(\)/.test(wqSrc),
      'MCM 在 iOS 26+ 常回 class none，没有第二路就是死路');
check('用它查 allInstalledApplications / dataContainerURL',
      wqSrc.includes('NSSelectorFromString("allInstalledApplications")') &&
      wqSrc.includes('NSSelectorFromString("dataContainerURL")'));
check('objc_msgSend 走 dlsym + unsafeBitCast（Swift 里没有可引用的符号）',
      /dlsym\(h, "objc_msgSend"\)/.test(wqSrc) &&
      /unsafeBitCast\(p, to: SendNoArg\.self\)/.test(wqSrc));
check('每个 selector 调用前都判 responds（Swift 接不住 NSException）',
      /responds\(to: selApps\)/.test(wqSrc) &&
      /responds\(to: selURL\), o\.responds\(to: selBID\)/.test(wqSrc) &&
      /responds\(to: selPlugins\)/.test(wqSrc),
      '一次没有保护的调用就是一次进程崩');
check('MCM 空时真的会走 lsapi（不是只写了函数没接上）',
      /let m = mcmList\(\)[\s\S]{0,900}?let l = lsapiList\(\)/.test(wqSrc),
      '写了降级函数却没有调用点 = 等于没写');
check('iOS 27 上 lsapi 的清单只当参考（系统域可达性变了）',
      /systemAreasReachable[\s\S]{0,300}?只能当参考/.test(wqSrc),
      'WQAccess.m:1304 在 27 上主动关掉 lsapi 短路：那里的清单不再等于能用的清单');
// **「显示前提」要判到「真的画进 body 里」。**
//
// 只查 `prereqCard` 和 `measure()` 各自在不在不够 —— 它们分别在定义处和
// 函数体里各出现一次，把 body 里那一行删掉照样两条都命中。
// 所以判据是：**`body` 里真的引用了它**，而 `measure()` 在 `prereqCard` 里面
check('沙盒页把前提画进 body（不是只定义了函数）',
      (() => {
        // `var body` 那一段里必须真的引用 prereqCard
        const i = sandboxPage.indexOf('var body: some View');
        if (i < 0) return false;
        const seg = sandboxPage.slice(i, i + 600);
        return /\bprereqCard\b/.test(seg);
      })(),
      '定义了却没画 = 主人还是只看得到「0 个容器」');
check('前提卡真的量了，而且**只量一次**（不在 body 里同步 measure）',
      (() => {
        // 量必须真的发生
        if (!/NearSandboxProbe\.measure\(\)/.test(sandboxPage)) return false;
        // 但**不许**出现在 `prereqCard` 里 —— 那一段是视图 body 的一部分，
        // 而这个页面订阅着扫描单例，扫描期间每秒重算一次 body；
        // `measure()` 里有 `dlopen(RTLD_NOW)` + 8 个 dlsym + `dlclose`，
        // 等于每秒在主线程重载并卸载一份私有 dylib
        const i = sandboxPage.indexOf('private var prereqCard');
        if (i < 0) return false;
        const seg = sandboxPage.slice(i, i + 1200);
        return !/NearSandboxProbe\.measure\(\)/.test(seg);
      })(),
      '卡片画了但没量等于一张空卡；量在 body 里则每帧重载一次 dylib');

console.log(ok ? '\n全部通过' : '\n有失败项');
process.exit(ok ? 0 : 1);
