// 能力表自检。
//
// 为什么要这一条：`NearAbility` 那一层的设计是「表里没有的能力，模型根本
// 看不见」—— 也就是说**漏登记不会报错，只会静默消失**。加一个能力、忘了
// 往 `NearAbilityRegistry.builtins` 里拼，编译能过、跑起来也没事，就是
// 模型永远不知道这个工具存在。这比崩溃难查一百倍。
//
// 这条自检盯四件事：
//   1. 每个 `NearAbility(name: "...")` 的 name 全局唯一（重复注册时
//      `find` 只返回第一个，后加的那个静默失效）
//   2. 每个声明的 name 都被 builtins 真正拼进去（不是写了个 `static let`
//      就完事）
//   3. 每条能力都在 `run` 里读过自己声明的必填参数（声明了 required 却不
//      读，模型填了也没用）
//   4. 涉及系统权限的，Info.plist 里有对应的 UsageDescription（缺了会
//      直接被系统 kill，不是"拒绝"）
//
// 用法：node tools/system-ability-check.mjs
import { readFileSync, readdirSync } from 'node:fs';

const DIR = 'ios/Near';
const files = readdirSync(DIR).filter((f) => f.endsWith('.swift'));
const src = Object.fromEntries(files.map((f) => [f, readFileSync(DIR + '/' + f, 'utf8')]));
const all = files.map((f) => src[f]).join('\n');

let ok = true;
function check(name, cond, detail) {
  console.log((cond ? 'PASS ' : 'FAIL ') + name + (cond || !detail ? '' : '\n     ' + detail));
  if (!cond) ok = false;
}

// ---------- ① name 唯一 ----------
// 抓 `name: "xxx",` 这种声明。只会命中 NearAbility 的构造（别处没有这个键）
const declared = [...all.matchAll(/NearAbility\(\s*\n\s*name:\s*"([a-z0-9_]+)"/g)].map((m) => m[1]);
const dupes = declared.filter((n, i) => declared.indexOf(n) !== i);
check('能力名全局唯一', dupes.length === 0, '重复：' + [...new Set(dupes)].join(', '));
check('至少扫到 20 条能力（现在这个规模）', declared.length >= 20, '只扫到 ' + declared.length + ' 条');

// ---------- ② 每个声明都真的拼进 builtins ----------
// builtins 的写法是 `[a, b, c] + NearSystemAbilities.all + [d, e]`。
// 直接找每个声明的变量名是否出现在 builtins 段落或某个 `all` 清单里。
//
// 现在有两个 `all` 清单：`NearSystemAbilities.all`（时间/设备/内容/反馈）
// 和 `NearMusicAbilities.all`（音乐那四条）。**不能靠 extension 挂** ——
// extension 不许放 `static let`，那条下面单独查。
//
// **别用固定长度切块。** 这里是踩过的：截 900 字，加了注释和 `list +=`
// 之后真正的内容跑到窗口外，判据就报了一堆假 FAIL。
// 按大括号配平切到函数尾才可靠
function blockAt(src, anchor) {
  const i = src.indexOf(anchor);
  if (i < 0) return '';
  let depth = 0, started = false;
  for (let k = i; k < src.length; k++) {
    if (src[k] === '{') { depth++; started = true; }
    else if (src[k] === '}') {
      depth--;
      if (started && depth === 0) return src.slice(i, k + 1);
    }
  }
  return src.slice(i);
}
const builtinsBlock = blockAt(all, 'static var builtins');
// 12-21 鱼袋做法：device 单入口单独暴露（exposed = [device]）—— 也算已登记
const exposedBlock = blockAt(all, 'static var exposed');
const allBlocks = ['enum NearSystemAbilities', 'enum NearMusicAbilities', 'enum NearSandboxAbilities']
  .map((marker) => blockAt(all, marker))
  .join('\n');
// 每条声明所在的 static let 名字
const letNames = [...all.matchAll(/static let ([A-Za-z0-9_]+) = NearAbility\(/g)].map((m) => m[1]);
const registered = new Set();
for (const n of letNames) {
  // 出现在 builtins 的字面量里，或者出现在某个 all 清单里
  if (new RegExp('\\b' + n + '\\b').test(builtinsBlock)) { registered.add(n); continue; }
  if (new RegExp('\\b' + n + '\\b').test(exposedBlock)) { registered.add(n); continue; }
  if (new RegExp('\\b' + n + '\\b').test(allBlocks)) registered.add(n);
}
const unregistered = letNames.filter((n) => !registered.has(n));
check('每条 static let 都拼进了注册表',
      unregistered.length === 0,
      '没拼进去：' + unregistered.join(', ') + '（模型看不见它们）');

// ---------- ③ required 参数真被读了 ----------
// 每条能力切一段出来：从 `static let X = NearAbility(` 到下一个 `static let` / 块尾。
//
// **最后一块不能切到 `all.length`（整个仓的末尾）。** 以前就是这么写的：
// 文件是拼起来的（`files.map(src).join('\n')`），最后一个 `static let` 的
// 「下一段」其实是**后面所有文件** —— 于是别的文件里任何 `a.str("x")`
// 都会被算进它头上，反过来它自己没读的参数永远查不出来。
// 更糟的是动态生成的能力（`NearBrowserAbility.all` 在 `.map` 里现造
// `NearAbility(name:...)`）根本没有 `static let` 块，就被并进了最后一个静态块，
// 报成「phoneScreenshot 的 idx / text 没读」—— 纯误报。
//
// 所以：**只在同一个文件里找下一个 `static let`**，找不到就切到那个文件的尾
const chunks = [];
const fileRanges = [];   // [start, end) 每个文件在 all 里的区间
{
  let cursor = 0;
  for (const f of files) {
    const len = src[f].length;
    fileRanges.push({ f, start: cursor, end: cursor + len });
    cursor += len + 1;    // join('\n') 那一个换行
  }
}
for (const r of fileRanges) {
  const text = src[r.f];
  const marks = [...text.matchAll(/static let ([A-Za-z0-9_]+) = NearAbility\(/g)];
  for (let i = 0; i < marks.length; i++) {
    const start = marks[i].index;
    const next = i + 1 < marks.length ? marks[i + 1].index : text.length;
    chunks.push([marks[i][1], text.slice(start, next)]);
  }
}
const badParams = [];
for (const [varName, body] of chunks) {
  // 从 params 里捡 required: true 的那些键
  const req = [...body.matchAll(/NearParam\("([a-z0-9_]+)"[^)]*required:\s*true\)/g)].map((m) => m[1]);
  for (const k of req) {
    // 读参数的三种写法：a.int("k") / a.str("k") / a.flag("k") / a.strings("k") / a.num("k")
    const read = new RegExp('a\\.(str|num|int|flag|strings)\\("' + k + '"\\)').test(body);
    if (!read) badParams.push(varName + ' 的 ' + k);
  }
}
check('声明的必填参数都在实现里读了',
      badParams.length === 0,
      '声明了却没读：' + badParams.join(', ') + '（模型填了也不生效）');

// ---------- ④ 权限描述齐不齐 ----------
const plist = readFileSync('ios/Near/Info.plist', 'utf8');
const need = [
  ['EventKit', 'EKEventStore', ['NSCalendarsUsageDescription', 'NSCalendarsFullAccessUsageDescription']],
  ['EventKit 提醒', 'predicateForIncompleteReminders',
   ['NSRemindersUsageDescription', 'NSRemindersFullAccessUsageDescription']],
  ['CoreLocation', 'requestWhenInUseAuthorization', ['NSLocationWhenInUseUsageDescription']],
  ['Photos', 'PHPhotoLibrary.requestAuthorization', ['NSPhotoLibraryUsageDescription']],
  ['MediaPlayer 音乐资料库', 'MPMediaLibrary.requestAuthorization', ['NSAppleMusicUsageDescription']]
];
for (const [label, marker, keys] of need) {
  if (!all.includes(marker)) continue;
  const miss = keys.filter((k) => !plist.includes('<key>' + k + '</key>'));
  check('Info.plist 有 ' + label + ' 的权限说明', miss.length === 0, '缺：' + miss.join(', '));
}

// **所有 UsageDescription 都不许混中文。**
//
// 系统弹的授权框是给用户看的，而这个 App 的界面文案已经全改英语了
// （`CFBundleDisplayName = Near`、Siri 意图名、相机/相册说明都是英语）。
// `NSLocalNetworkUsageDescription` 原来是一整句中文，混在一堆英语里很割裂。
// 这里按「有没有汉字」判，不按具体的哪一句 —— 以后新增能力也自动被守住
const cnUsage = [];
for (const m of plist.matchAll(/<key>(NS\w+UsageDescription)<\/key>\s*\n\s*<string>([^<]*)<\/string>/g)) {
  if (/[\u4e00-\u9fff]/.test(m[2])) cnUsage.push(m[1]);
}
check('所有权限说明都是英语（不混中文）',
      cnUsage.length === 0,
      '还是中文：' + cnUsage.join(', ') + '（界面文案已经全英语了）');

// ---------- ⑤ 不许无条件回报成功 ----------
// 「授权失败也 done(..., false)」是这一层最坑的错：模型以为做成了，接着错下去。
// 每个权限闸门后面必须跟着 done(..., true)
const gates = [...all.matchAll(/guard await Near(?:EventStore|MusicLibrary)\.(ensure\w+)\(\) else \{\s*\n/g)];
const gateBad = gates.filter((g) => {
  const tail = all.slice(g.index, g.index + 300);
  return !/done\([^)]*,\s*true\)/.test(tail);
});
check('权限闸门失败时不回报成功', gateBad.length === 0, gateBad.length + ' 处闸门后面没 done(..., true)');

// ---------- ⑥ extension 里不许有存储属性 ----------
// 这次栽过一次：`extension NearSystemAbilities { static let xxx = ... }`
// 编译期报 `extensions must not contain stored properties`。
// 云端排队二十分钟才发现，所以补一条静态检查
const extBlocks = [...all.matchAll(/extension\s+([A-Za-z0-9_]+)\s*\{/g)];
const extBad = [];
for (const m of extBlocks) {
  // 从 extension 开头往后找到第一个顶层 `}`（按花括号配平扫）
  let depth = 0, end = all.length;
  for (let i = m.index + m[0].length - 1; i < all.length; i++) {
    if (all[i] === '{') depth++;
    else if (all[i] === '}') { depth--; if (depth === 0) { end = i; break; } }
  }
  const body = all.slice(m.index, end);
  // `static let` / `let` / `var`（带 = 或 : 的存储属性）出现在花括号深度 1 就是违规。
  // 计算属性 `var x: T { ... }` 是合法的，所以要求它后面不是 `{`
  const hit = [...body.matchAll(/^\s{4}(?:static\s+)?(?:let|var)\s+([A-Za-z0-9_]+)/gm)]
    .filter((h) => {
      const after = body.slice(h.index + h[0].length, h.index + h[0].length + 80);
      // 以 `{` 开头的是计算属性带 getter，合法
      return !/^\s*:\s*[^=\n]+\{/.test(after.trimStart()) && !after.trimStart().startsWith('{');
    });
  for (const h of hit) extBad.push('extension ' + m[1] + ' 里的 ' + h[1]);
}
check('extension 里没有存储属性', extBad.length === 0, extBad.join(', '));

// ---------- ⑦ Int(Double) 不许裸调 ----------
// `Int(someDouble)` 在非有限值/超范围时是**运行时 trap**，不是返回 nil。
// 参数来自模型，随手一个 1e30 就能把 App 打崩。所有 Double→Int 都得先夹范围
const rawIntCasts = [...all.matchAll(/Int\(\s*(?!\d)[a-zA-Z_][A-Za-z0-9_.]*\s*\)/g)]
  .map((m) => m[0])
  // `Int(Date().timeIntervalSince1970)` 这种是安全的（时间戳永远有限），
  // 但同一行必须有 random 或已夹过范围，靠人工注释说不清 —— 这里只拦
  // 「把可能来自模型的参数直接转」的写法，靠变量名认
  .filter((s) => /Int\(\s*(a\.|args|params|raw\[)/.test(s));
check('参数没有被裸 Int(Double) 转', rawIntCasts.length === 0,
      '裸转：' + rawIntCasts.join(', '));

// ---------- ⑧ 主线程上不许有同步的重活 ----------
// 这一层栽过三次同一类：`Task { @MainActor in }` 里调同步 API
// （`events(matching:)` / `q.items` / `data.write`），数据一多就卡 UI。
//
// 块边界必须按**花括号配平**扫，不能靠缩进猜 —— 缩进正则会在嵌套
// `Task.detached { ... }` 的收尾处提前断开，把已经包好的代码误判成裸调
const mainBlocks = [];
// 跳过 `Task` 和 `{` 之间的空白，直接指向那个 `{`
// **不能停在 `m[0].length - 1`。** 那个下标是 `in` 的结尾，`{` 在它**前面**，
// 于是扫描从 `in` 之后开始、漏掉配对的左花括号，接着先碰到一个 `}` 把
// 深度打到 -1 —— 再也回不到 0，一直吃到文件末尾。撞出来的是个几十万字符的
// 「块」，把整个文件后半段都算进主线程，报出一条假红。
// 单行写法 `Task { @MainActor in xxx }` 一多就必然踩到（`PluginPage` 那个
// `Task { @MainActor in await toggle(...) }` 就是这么触发的）
for (const m of all.matchAll(/Task\s*\{\s*@MainActor in/g)) {
  let i = all.indexOf('{', m.index);     // 指向真正的 `{`
  if (i < 0 || i > m.index + m[0].length) continue;
  let depth = 0, end = all.length;
  for (; i < all.length; i++) {
    if (all[i] === '{') depth++;
    else if (all[i] === '}') { depth--; if (depth === 0) { end = i; break; } }
  }
  mainBlocks.push(all.slice(m.index, end));
}
const heavy = [];
for (const body of mainBlocks) {
  const guarded = /Task\.detached/.test(body);
  if (/\.events\(matching:/.test(body) && !guarded) heavy.push('events(matching:)');
  if (/MPMediaQuery\.songs\(\)/.test(body) && !guarded) heavy.push('MPMediaQuery.songs()');
  if (/MPMediaQuery[\s\S]{0,400}?\.items\b/.test(body) && !guarded) heavy.push('MPMediaQuery.items');
  if (/data\.write\(to:/.test(body) && !guarded) heavy.push('data.write(to:)');
}
check('主线程上没跑同步重活', heavy.length === 0, heavy.join(', '));

// ---------- ⑨ 设置页的路由键都得有页面 ----------
// `SettingsData.pages` 里的键、`SettingsData.page(_:)` 能查到的、
// 以及 `SettingsView.content` 里 `current == "xxx"` 判断的三个集合必须对得上。
// 漏一个的现象是：设置首页那一行点进去，显示的还是首页 —— 而且不报错
const sd = readFileSync('ios/Near/SettingsData.swift', 'utf8');
const sv = readFileSync('ios/Near/SettingsView.swift', 'utf8');
const declaredKeys = [...sd.matchAll(/^\s{8}"([A-Za-z0-9_]+)":\s*[a-zA-Z]/gm)].map((m) => m[1]);
const homeGoes = [...sd.matchAll(/\.sub\(go:\s*"([A-Za-z0-9_]+)"\)/g)].map((m) => m[1]);
const routedKeys = new Set(declaredKeys);
const dangling = [...new Set(homeGoes)].filter((k) => !routedKeys.has(k));
check('设置首页的每一行都指向存在的页面', dangling.length === 0,
      '悬空：' + dangling.join(', ') + '（点进去会退回首页）');

// 整页自绘的那几个，`pages` 里得有同名 key（给标题用），SettingsView 里得有分支
const customPages = ['character', 'engine', 'model', 'engineconfig', 'system', 'tools'];
const noKey = customPages.filter((k) => !routedKeys.has(k));
check('自绘页面在 pages 里都有标题条目', noKey.length === 0, '缺：' + noKey.join(', '));
const noBranch = customPages.filter((k) => k !== 'character' || true)
  .filter((k) => !sv.includes('current == "' + k + '"'));
check('自绘页面在 SettingsView 里都有分支', noBranch.length === 0,
      '缺分支：' + noBranch.join(', ') + '（点进去会掉回静态渲染）');

// ---------- ⑩ 工具名必须说清「公开名带前缀」 ----------
//
// 真实踩到的：模型收到 phone_info，跑去 shell 找同名可执行文件，找不到就回
// 主人「命令不存在、工具列表无此项」—— 它明明有这个工具。
// 根因是引擎给模型的公开名是 `mcp__<serverName>__<rawName>`
// （`dsh-mcp-client/lib/index.js:97`），裸名只是内部叫法。
// 三处都得对上，缺一处模型就会绕弯路：
const mcp = readFileSync('ios/Near/NearMCPServer.swift', 'utf8');
const toolsPage = (() => {
  const p = 'ios/Near/ToolListPage.swift';
  try { return readFileSync(p, 'utf8'); } catch { return ''; }
})();
check('MCP initialize 带 instructions（唯一能单独喂模型的通道）',
      mcp.includes('result["instructions"] = Self.instructions') &&
      mcp.includes('static var instructions: String'));
// 只查「三个要点在不在」，不查原句 —— 原句以后会改措辞，
// 绑死原句等于每次改文案都要跟着改断言（那反过来会让人不愿意改文案）
check('instructions 三个要点齐（工具不是命令 / 前缀 / 权限怎么说）',
      // **判"要点在不在"，不绑死原句。**
      // 这条原来写 `Call them as tools`，我一改成 `Call them as \`mcp__…\``
      // 它就红了 —— 而那个要点（「是工具不是 shell 命令」）还在。
      // 绑死句式 = 每次改文案都要改断言，反过来让人不愿意改文案
      /Call them as/i.test(mcp) &&
      mcp.includes('not in PATH') &&
      mcp.includes('mcp__near-local__') &&
      /no permission/i.test(mcp));
// **instructions 要报出「你到底有哪几条工具」。**
//
// 主人问：「你想过没有，ai 知不知道自己能用？每次都要我引导」。
// 上一版说明只讲"怎么调"，没讲"你有什么" —— 模型只能靠 `tools/list`，
// 而那个在上下文里排得远，一忙就当不存在，然后去 shell 找命令。
// 12-21 按鱼袋改成单入口 device（37 条常驻工具描述每轮都在最前面烧 token，
// 一改还整段 prompt cache 失效）——这里盯的是「说明里真的说了那个入口」，
// 而且**不许**再把 37 个名字整串抄进 instructions
check('instructions 说了 device 单入口（不再列 37 条名单，鱼袋做法）',
      /You have one MCP tool/.test(mcp) &&
      /mcp__near-local__device/.test(mcp) &&
      !/NearAbilityRegistry\.all\.map\(\\\.name\)/.test(mcp),
      '不说入口 = 模型不知道自己能调用，每次都要主人引导');
// **长度盯住**：这段话进每一轮请求，涨一倍就是账单涨一倍
const instr = (() => {
  const i = mcp.indexOf('static var instructions: String {');
  const j = mcp.indexOf('let full = """', i);
  const k = mcp.indexOf('"""', j + 13);
  return j < 0 || k < 0 ? '' : mcp.slice(j + 13, k);
})();
check('instructions 足够短（不进上下文白烧钱）',
      instr.length > 0 && Buffer.byteLength(instr.trim()) < 900,
      '实际 ' + Buffer.byteLength(instr.trim()) + ' 字节');

// **instructions 必须写「直接调工具、别自己写 HTTP 客户端」。**
// 主人的原话：「ai 调用系统 api 好慢」。实测端点是几十毫秒级 ——
// 慢的是模型每调一次都去写 .mjs、跑 node、读回，白白多花两轮推理。
// 这段话是唯一能让它一步直接调的地方，删了就退回三轮
check('instructions 讲了「直接调工具，别自己写 HTTP」',
      /never hand-roll an HTTP client/i.test(instr) ||
      /directly.*never.*HTTP/i.test(instr),
      '没有这句，模型会写脚本 POST /mcp，每次多两轮推理');
check('instructions 讲了「一次意图一次调用，不要一项一次」',
      /per intent, not per item/i.test(instr),
      '没有这句，模型会一个表情一次调用，20 个就是 20 轮');

// **批次入口必须真的在表里。** instructions 里点了名，表里没有等于骗模型
check('character_apply 在能力表里（instructions 点了它的名）',
      /name: "character_apply"/.test(all) &&
      /characterApply/.test(builtinsBlock),
      'instructions 说「用 character_apply」，表里没有 → 模型照着调会回「没有这个工具」');
check('character_apply 支持四样参数（expression/motion/emotion/state）',
      ['expression', 'motion', 'emotion', 'state'].every((k) =>
        new RegExp('NearParam\\("' + k + '"').test(all)),
      '缺一样就摆不全');

// ---------- ⑦ @available 标注不能「两边不一致」----------
//
// **这一版第一次云端构建就栽在这儿**：`SandboxPage` 标了
// `@available(iOS 16.0, *)`，而引用它的 `SettingsView` 没标 ——
// 报 `'SandboxPage' is only available in iOS 16.0 or newer`，编不过。
// 项目部署目标本来就是 16.0，这种标注纯属自找麻烦：标了没收益，
// 漏包一处就挂。判据：**引用方没有 @available 的话，被引用方也不许有**
const settingsView = readFileSync('ios/Near/SettingsView.swift', 'utf8');
for (const [file, typeName] of [
  ['ios/Near/SandboxPage.swift', 'SandboxPage'],
  ['ios/Near/NearSandboxAbility.swift', 'NearSandboxAbilities'],
  ['ios/Near/NearWorseQuery.swift', 'NearWorseQuery'],
]) {
  const src = readFileSync(file, 'utf8');
  const declaredAvailable = new RegExp('@available\\(iOS 16\\.0, \\*\\)\\s*\\n(struct|enum|final class) ' + typeName).test(src);
  const refAvailable = /@available\(iOS 16\.0, \*\)\s*\nstruct SettingsView/.test(settingsView);
  check(typeName + ' 的 @available 标注跟引用方一致',
        !(declaredAvailable && !refAvailable),
        '它标了 @available 但 SettingsView 没标 = 直接引用会编不过');
}
check('工具清单页显示公开名（模型实际用它调）',
      toolsPage.includes('static func publicName(') &&
      toolsPage.includes('模型用它调：'));
// 自测比对必须用**裸名**：`NearMCPServer` 是 App 自己的端点，自测直连它，
// 拿回来的名字没经过引擎那层 `mcp__<server>__<raw>` 重命名。
// 这条曾经写反过一次 —— 拿公开名比裸名列表，结果整页全红，主人一头雾水。
//
// 判据：`if let remote = remoteNames {` 到那一段结束之间**不许出现 publicName**。
// 别只搜某个具体表达式 —— 我当时写错的形态跟现在的正确写法长得不像，
// 按表达式搜是抓不到的（第一版断言就是这么空转的）
const compareBlock = (() => {
  const i = toolsPage.indexOf('if let remote = remoteNames {');
  if (i < 0) return '';
  // 从那个 `{` 往后按花括号配平切出整块
  let depth = 0, end = toolsPage.length;
  for (let k = toolsPage.indexOf('{', i); k < toolsPage.length; k++) {
    if (toolsPage[k] === '{') depth++;
    else if (toolsPage[k] === '}') { depth--; if (depth === 0) { end = k; break; } }
  }
  return toolsPage.slice(i, end);
})();
check('工具清单页比对用裸名（自测直连 App 端点，不经引擎重命名）',
      compareBlock.length > 0 &&
      !compareBlock.includes('publicName') &&
      compareBlock.includes('got.contains($0)'));

// ---------- ⑪ ForEach 的 id 不许指向元组元素 ----------
//
// `ForEach(grouped(), id: \.name)` 里 grouped() 返回元组数组时**编不过**：
//   error: key path cannot refer to tuple element 'name'
// 同一类错也出在 `ForEach(Array(x.enumerated()), id: \.element.xxx)`。
// 这条错云端要等 20 分钟才报，所以本地拦一道
const tupleKeyPath = [
  ...all.matchAll(/ForEach\([^)]*id:\s*\\\.(?:element|offset)\.[A-Za-z0-9_]+/g)
].map((m) => m[0].slice(0, 90));
check('ForEach 的 id 没有指向元组元素', tupleKeyPath.length === 0,
      tupleKeyPath.join(' ｜ '));

// instructions 的位置
check('instructions 自留余量（引擎上限 32768，超了整条 server 连不上）',
      mcp.includes('instructionBudget') &&
      /instructionBudget = (\d+)/.exec(mcp) &&
      Number(/instructionBudget = (\d+)/.exec(mcp)[1]) < 32768);

// ---------- ⑫ 沙盒扩展探针的前提 ----------
//
// `worse_query` 第一步就是 `containerURLForSecurityApplicationGroupIdentifier`，
// 拿不到 App Group 直接 -1。而**自签工具会静默剥掉 entitlements** ——
// ipa 里写着、装上去没了、运行时不报错只是返回 nil。
// 所以三件事必须在代码里对得上，缺一条这条路就是空谈：
const probe = (() => {
  const p = 'ios/Near/NearSandboxProbe.swift';
  try { return readFileSync(p, 'utf8'); } catch { return ''; }
})();
const entPath = 'ios/Near/Near.entitlements';
const ent = (() => { try { return readFileSync(entPath, 'utf8'); } catch { return ''; } })();
const proj = readFileSync('ios/project.yml', 'utf8');

check('entitlements 文件存在且声明了 App Group', ent.includes('application-groups'));
check('project.yml 指向 entitlements（否则文件写了也不打包）',
      /CODE_SIGN_ENTITLEMENTS:\s*Near\/Near\.entitlements/.test(proj));
// **group 名必须两边一模一样**：改一处忘另一处，探针永远报"拿不到"，
// 而人会以为是签名的问题，白查半天
const entGroup = (/<string>(group\.[^<]+)<\/string>/.exec(ent) || [])[1];
const probeGroup = (/"([^"]*group\.[^"]*)"/.exec(probe) || [])[1];
check('entitlements 和探针里的 group 名一致',
      !!entGroup && entGroup === probeGroup,
      `文件里是 ${entGroup}，探针里是 ${probeGroup}`);
// **硬门必须是「签名里有没有 group」，不是「容器能不能打开」。**
//
// 我第一版就判错在这儿：拿 containerURL != nil 当死条件。WQManager 自己
// （WorseQuerySwift.swift:41-51）写得很清楚 —— 容器打不开也照样往下走，
// worse_query 会自己给 Library/Caches 建符号链接。所以：
//   · looksViable 里不许出现 groupContainer（那是「能打开」的容器路径）
//   · 必须看 signedGroups 非空
check('可行性判据看签名里的 group，不看容器能不能打开', (() => {
  const code = probe.split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
  const i = code.indexOf('var looksViable');
  if (i < 0) return false;
  const body = code.slice(i, i + 200);
  return /signedGroups\.isEmpty/.test(body) && !/groupContainer/.test(body);
})());
// **探针只许 dlsym 查符号在不在，不许真调。** 判定：
// 把 neededSymbols 那个字符串数组整段剔掉之后，代码里不许再出现
// `container_query_xxx(` 这种带左括号的调用形态（dlsym 里是字符串，不带括号）
const probeCode = (() => {
  const src = probe.split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
  return src.replace(/neededSymbols[\s\S]*?\]/, '');
})();
check('探针只探测不利用（只 dlsym 查符号，不调私有 API）',
      !/container_query_\w+\s*\(/.test(probeCode) &&
      !/sandbox_extension_consume\s*\(/.test(probeCode));
check('探针用 dlopen(nil) 取全局符号表，不硬编码句柄数值', (() => {
  const code = probe.split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
  // `bitPattern` 在 Mach-O 解析里是正常用法（cpu_type 那些要按位转），
  // 只拦**喂给 dlsym 的句柄**被写成裸数字那种
  const badHandle = /dlsym\(\s*UnsafeMutableRawPointer\(\s*bitPattern:/.test(code);
  return code.includes('dlopen(nil, RTLD_LAZY)') && !badHandle;
})());

// **探针不许在封堵的系统上还报「前提都在」。**
//
// 这是最坑的一类错：签名 / 符号 / consume 全齐，但苹果早就把这个洞堵了。
// 老版 `looksViable` 只看那三项 → 封堵的 build 上也全绿，
// 人照着结论去查签名，方向从第一步就错。
check('探针判定里带了系统版本门（封堵版本不许绿）', (() => {
  const code = probe.split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
  // looksViable 必须把 osPatched 算进去
  const viable = code.slice(code.indexOf('var looksViable'), code.indexOf('var looksViable') + 400);
  return viable.includes('osPatched');
})(), 'looksViable 没算系统版本 —— 封堵的 build 上会假绿');
check('版本封堵边界照 Erosion 那份（26.7.3+ / 27.3 beta2+ / 27.4+ / 28+）', (() => {
  const code = probe.split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
  return code.includes('isPatched(version:') &&
         code.includes('24C503') &&                       // 27.3 beta1 放行的 build 前缀
         /minorVersion == 7 && version\.patchVersion >= 3/.test(code);   // 26.7.3
})());
check('探针页把「第一条断在哪儿」说出来（不是一个 blocker 字符串都列）', (() => {
  const page = readFileSync('ios/Near/SystemPermissionPage.swift', 'utf8');
  return /r\.blocker/.test(page);
})());

console.log('\n' + (ok ? '全部通过' : '有失败项'));
process.exit(ok ? 0 : 1);
