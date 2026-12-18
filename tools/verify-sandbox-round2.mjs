// 反向验证：2026-12-17 第二轮（container_write 的 ENOENT 判错 + 清单 TTL + bundle id + errno）
// 规则要有牙齿：去掉任一条都会红。

import { readFileSync } from "node:fs";

const wq = readFileSync("ios/Near/NearWorseQuery.swift", "utf8");
const sb = readFileSync("ios/Near/NearSandboxAbility.swift", "utf8");
const app = readFileSync("ios/Near/AppStore.swift", "utf8");
const chat = readFileSync("ios/Near/ChatView.swift", "utf8");

const rules = {
  // 只有 EPERM 才算「沙盒拒绝」，ENOENT 不算（写新文件才不卡在 tokenButDenied）
  openErrnoEperm: (s) =>
    /private static func opens\(_ path: String\) -> Bool \{\s*\n\s*openErrno\(path\) != EPERM/.test(s) &&
    /let e = openErrno\(path\)/.test(s) &&
    /let opened = \(e != EPERM\)/.test(s),
  // writeFile 走 open(O_WRONLY|O_CREAT)，失败带 errno
  writeByOpen: (s) =>
    /open\(path, flags, 0o644\)/.test(s) &&
    /O_WRONLY \| O_CREAT/.test(s) &&
    /errnoText\(err\)/.test(s),
  // writeFile 先试父目录授权，再试文件本身
  writeParentFirst: (s) =>
    /grantAccess\(path: parent\)/.test(s),
  // errnoText 在
  errnoText: (s) => /static func errnoText\(_ e: Int32\) -> String/.test(s),
  // 清单 TTL
  snapshotTTL: (s) =>
    /snapshotTTL: TimeInterval/.test(s) &&
    /age < snapshotTTL/.test(s),
  // forceRefresh 参数（2026-12-18 起还带 full）
  forceRefresh: (s) => /currentContainers\(forceRefresh: Bool = false, full: Bool = false\)/.test(s),
  // bundle id 进 Container
  containerBid: (s) => /var bundleID: String = ""/.test(s),
  // 落盘/读盘带 bid
  snapshotBid: (s) => /row\["bid"\] = c\.bundleID/.test(s) && /row\["bid"\] as\? String/.test(s),
  // container_list 分页与 refresh 参数
  listPaging: (s) =>
    /NearParam\("offset", kind: \.integer/.test(s) &&
    /NearParam\("refresh", kind: \.boolean/.test(s) &&
    /"nextOffset"/.test(s) &&
    /bundle_id/.test(s),
  // stat 报错带 errno，不再一刀切「可能不存在或者没有权限」
  statErrno: (s) =>
    /errnoText\(firstErr\)/.test(s) &&
    s.includes('"路径不存在：\\(path)（\\(errnoText(firstErr))）"') &&
    s.includes('"stat 不到 \\(path)：\\(errnoText(firstErr))"'),
  // 自动翻页节流
  autoOlderThrottle: (s) => /takeAutoOlderSlot/.test(s),
};

const cases = [
  { name: "① 现状", wq, sb, app, chat,
    want: { openErrnoEperm: true, writeByOpen: true, writeParentFirst: true, errnoText: true,
            snapshotTTL: true, forceRefresh: true, containerBid: true, snapshotBid: true,
            listPaging: true, statErrno: true, autoOlderThrottle: true } },
  { name: "② opens 回到一刀切 false",
    wq: wq.replace("openErrno(path) != EPERM", "openErrno(path) == 0"), sb, app, chat,
    want: { openErrnoEperm: false } },
  { name: "③ writeFile 回到 data.write(atomic)",
    wq: wq.replace("open(path, flags, 0o644)", "data.write(to: URL(fileURLWithPath: path))"), sb, app, chat,
    want: { writeByOpen: false } },
  { name: "④ 不给父目录授权",
    wq: wq.replace("grantAccess(path: parent)", "grantAccess(path: \"\")"), sb, app, chat,
    want: { writeParentFirst: false } },
  { name: "⑤ 去掉 errnoText",
    wq: wq.replace("static func errnoText(_ e: Int32) -> String", "static func errnoTextGone(_ e: Int32) -> String"),
    sb, app, chat, want: { errnoText: false } },
  { name: "⑥ 去掉快照 TTL",
    wq: wq.replace("age < snapshotTTL", "false"), sb, app, chat,
    want: { snapshotTTL: false } },
  { name: "⑦ currentContainers 不带 forceRefresh",
    wq: wq.replace("currentContainers(forceRefresh: Bool = false, full: Bool = false)",
                   "currentContainers()"),
    sb, app, chat, want: { forceRefresh: false } },
  { name: "⑧ 去掉 bundleID 字段",
    wq: wq.replace("var bundleID: String = \"\"", "var bidGone: String = \"\""),
    sb, app, chat, want: { containerBid: false } },
  { name: "⑨ 落盘不带 bid",
    wq: wq.replace("row[\"bid\"] = c.bundleID", "// gone"),
    sb, app, chat, want: { snapshotBid: false } },
  { name: "⑩ container_list 回到无分页",
    sb: sb.replace("NearParam(\"offset\", kind: .integer", "NearParam(\"offsetGone\"")
           .replace("NearParam(\"refresh\", kind: .boolean", "NearParam(\"refreshGone\""),
    wq, app, chat, want: { listPaging: false } },
  { name: "⑪ stat 报错回到一刀切",
    wq: wq.replaceAll("errnoText(firstErr)", "\"\""),
    sb, app, chat, want: { statErrno: false } },
  { name: "⑫ 去掉自动翻页节流",
    chat: chat.replace("takeAutoOlderSlot()", "true"),
    wq, sb, app, want: { autoOlderThrottle: false } },
];

let bad = 0;
for (const c of cases) {
  const got = {
    openErrnoEperm: rules.openErrnoEperm(c.wq),
    writeByOpen: rules.writeByOpen(c.wq),
    writeParentFirst: rules.writeParentFirst(c.wq),
    errnoText: rules.errnoText(c.wq),
    snapshotTTL: rules.snapshotTTL(c.wq),
    forceRefresh: rules.forceRefresh(c.wq),
    containerBid: rules.containerBid(c.wq),
    snapshotBid: rules.snapshotBid(c.wq),
    listPaging: rules.listPaging(c.sb),
    statErrno: rules.statErrno(c.wq),
    autoOlderThrottle: rules.autoOlderThrottle(c.chat),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

// 反向例的替换得真的改到东西
const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.wq !== wq || c.sb !== sb || c.app !== app || c.chat !== chat,
]);
for (const [n, ok] of sanity) { if (!ok) bad++; console.log(`${ok ? "PASS" : "FAIL"}  ${n}`); }

if (bad) { console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`); process.exit(1); }
console.log("\n反向验证通过：写了打开/授权/errno/缓存/bundle/分页/节流任何一条都会红");
