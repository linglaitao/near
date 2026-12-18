// 反向验证：2026-12-17 这一批（容器发现 / 二进制读写 / 音乐误判 / 小窗拖动 / 新窗口链接）
// 的判据有没有牙齿。

import { readFileSync } from "node:fs";

const wq = readFileSync("ios/Near/NearWorseQuery.swift", "utf8");
const sb = readFileSync("ios/Near/NearSandboxAbility.swift", "utf8");
const store = readFileSync("ios/Near/NearContainerStore.swift", "utf8");
const music = readFileSync("ios/Near/NearMusicAbility.swift", "utf8");
const thumb = readFileSync("ios/Near/NearBrowserWebView.swift", "utf8");
const browser = readFileSync("ios/Near/NearBrowser.swift", "utf8");

const rules = {
  // 容器发现：allowInode 必须打开（否则 MCM/LS 都空时永远拿不到清单）。
  // **查代码行，不查注释** —— 上面注释里也写了 `allowInode: true`
  inodeOn: (s) => {
    const code = s.split("\n").filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join("\n");
    return /listContainersReport\(allowInode: true/.test(code);
  },
  // CSStore 发现层接进来了（查「调用它」，不是查定义/注释）
  csStore: (s) => {
    const code = s.split("\n").filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join("\n");
    // 2026-12-18：findStore 换成 findStoreByGranting（逐容器 grantAccess 兜底）
    return /=\s*csStoreList\(\)/.test(code) &&
      (/NearContainerStore\.findStore/.test(code) || /findStoreByGranting/.test(code));
  },
  // 二进制读：readBytes 存在
  readBytes: (s) => /static func readBytes\(_ path: String/.test(s),
  // write / delete / stat 三件套
  writeTools: (s) =>
    /static func writeFile\(_ path: String, data: Data/.test(s) &&
    /static func deletePath\(_ path: String/.test(s) &&
    /static func statPath\(_ path: String/.test(s),
  // 三条新能力进表（查 all 那行的实际数组）
  newAbilities: (s) =>
    /\[containerList, containerLs, containerRead, containerWrite, containerDelete, containerStat\]/.test(s),
  // 音乐：不能用 assetURL 拦歌了
  musicNoAssetGate: (s) => !/if it\.assetURL == nil \{/.test(s),
  // 音乐 local 不再按 assetURL 判
  musicLocal: (s) => /d\["local"\] = !it\.isCloudItem/.test(s),
  // 小窗：固定盒子（不再按快照算尺寸）
  thumbFixedBox: (s) => /static let box = CGSize\(width: 112, height: 140\)/.test(s),
  // 小窗：拖完停住（resting），不是回零
  thumbRest: (s) => /@State private var resting: CGPoint\?/.test(s),
  // 新窗口：uiDelegate 挂上了 + createWebViewWith 实现了
  newWindow: (s) =>
    /w\.uiDelegate = self/.test(s) && /func webView\(_ webView: WKWebView,\s*\n\s*createWebViewWith/.test(s),
  // 错误粒度：语法错误分支里带阶段标记
  failDetail: (s) => /attemptNotes\.append\(/.test(s) && /\[阶段=swap\]/.test(s) && /\[阶段=query\]/.test(s),
};

const cases = [
  { name: "① 现状", wq, sb, store, music, thumb, browser,
    want: { inodeOn: true, csStore: true, readBytes: true, writeTools: true, newAbilities: true,
            musicNoAssetGate: true, musicLocal: true, thumbFixedBox: true, thumbRest: true,
            newWindow: true, failDetail: true } },
  { name: "② 容器发现回到 allowInode=false（MCM/LS 空时永远拿不到）",
    wq: wq.replace("listContainersReport(allowInode: true,",
                   "listContainersReport(allowInode: false,"),
    sb, store, music, thumb, browser, want: { inodeOn: false } },
  { name: "③ 去掉 CSStore 发现层",
    wq: wq.replace("let csStore = csStoreList()", "let csStore = (list: [Container](), note: \"\")"),
    sb, store, music, thumb, browser, want: { csStore: false } },
  { name: "④ 去掉按字节读",
    wq: wq.replace("static func readBytes(_ path: String", "static func readBytesGone(_ path: String"),
    sb, store, music, thumb, browser, want: { readBytes: false } },
  { name: "⑤ 去掉 write/delete/stat",
    wq: wq.replace("static func writeFile(_ path: String", "static func writeFileGone(_ path: String"),
    sb, store, music, thumb, browser, want: { writeTools: false } },
  { name: "⑥ 三条新能力不进表",
    sb: sb.replace("containerList, containerLs, containerRead, containerWrite, containerDelete, containerStat",
                   "containerList, containerLs, containerRead"),
    wq, store, music, thumb, browser, want: { newAbilities: false } },
  { name: "⑦ 音乐回到 assetURL 拦歌",
    music: music.replace(/let p = NearMusicLibrary\.player/, "if it.assetURL == nil { done(\"x\", true); return }\n            let p = NearMusicLibrary.player"),
    wq, sb, store, thumb, browser, want: { musicNoAssetGate: false } },
  { name: "⑧ 音乐 local 回到 assetURL 判",
    music: music.replace("d[\"local\"] = !it.isCloudItem", "d[\"local\"] = (it.assetURL != nil)"),
    wq, sb, store, thumb, browser, want: { musicLocal: false } },
  { name: "⑨ 小窗回去按快照算尺寸",
    thumb: thumb.replace("static let box = CGSize(width: 112, height: 140)",
                         "static let box = CGSize(width: 0, height: 0)"),
    wq, sb, store, music, browser, want: { thumbFixedBox: false } },
  { name: "⑩ 小窗不记停靠位置（回原位）",
    thumb: thumb.replace("@State private var resting: CGPoint?", "@State private var restingGone: CGPoint?"),
    wq, sb, store, music, browser, want: { thumbRest: false } },
  { name: "⑪ 新窗口回到没 uiDelegate",
    browser: browser.replace("w.uiDelegate = self", "// no uiDelegate")
                  .replace("extension NearBrowser: WKUIDelegate {", "extension NearBrowser {"),
    wq, sb, store, music, thumb, want: { newWindow: false } },
  { name: "⑫ 失败信息回到干巴巴一句",
    wq: wq.replace(/attemptNotes/g, "nope"),
    sb, store, music, thumb, browser, want: { failDetail: false } },
];

let bad = 0;
for (const c of cases) {
  const got = {
    inodeOn: rules.inodeOn(c.wq),
    csStore: rules.csStore(c.wq),
    readBytes: rules.readBytes(c.wq),
    writeTools: rules.writeTools(c.wq),
    newAbilities: rules.newAbilities(c.sb),
    musicNoAssetGate: rules.musicNoAssetGate(c.music),
    musicLocal: rules.musicLocal(c.music),
    thumbFixedBox: rules.thumbFixedBox(c.thumb),
    thumbRest: rules.thumbRest(c.thumb),
    newWindow: rules.newWindow(c.browser),
    failDetail: rules.failDetail(c.wq),
  };
  for (const k of Object.keys(c.want)) {
    const ok = got[k] === c.want[k];
    if (!ok) bad++;
    console.log(`${ok ? "PASS" : "FAIL"}  ${c.name} · ${k} —— 期望 ${c.want[k]}，实得 ${got[k]}`);
  }
}

const sanity = cases.slice(1).map((c, i) => [
  `case${i + 2} 的替换真的改了`,
  c.wq !== wq || c.sb !== sb || c.store !== store || c.music !== music
    || c.thumb !== thumb || c.browser !== browser,
]);

for (const [n, ok] of sanity) { if (!ok) bad++; console.log(`${ok ? "PASS" : "FAIL"}  ${n}`); }

if (bad) { console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`); process.exit(1); }
console.log("\n反向验证通过：去掉容器发现/二进制/音乐修正/小窗停靠/新窗口都会红");
