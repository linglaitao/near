#!/usr/bin/env node
// 把 ios/Resources/web/map.html 原样复制一份，往 IIFE 里注入「协议调试层」，
// 产出 web/viz-lab.html —— 一个可以在浏览器里直接打开的攻击可视化调试台。
//
// 为什么不直接改 map.html：
//   map.html 是要打进 ipa 的运行时页面，这儿是调试台。协议没定稿之前不许动它。
//   定稿之后，把 LAB_JS 里「协议 → __event」「字幕队列」两段搬回 map.html 就成，
//   视觉与几何一行都不用重写。
//
// 重跑：node tools/build-vizlab.mjs
//
// 这一版按主人的第二版设计整体重写，不是打补丁：
//   · 弧改成他给的 slerp + lift = 1 + min(ω/π,1)*0.35
//   · 补回 z 裁剪（上一版丢了，背面弧翻到前面像白线穿球）
//   · 新增 tool_start / tool_end / warn / error / result 五类事件
//   · 第八节整套字幕系统（3 条、逐出、打字机、合并、插队、job_end 淡出）
//   · 第六节三条防假动画检查
//   · 战果标签贴在目标 IP 旁，不走字幕

import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const repo = resolve(here, '..');
const SRC = join(repo, 'ios', 'Resources', 'web', 'map.html');
const OUT_DIR = join(repo, 'web');
const OUT = join(OUT_DIR, 'viz-lab.html');

let html = readFileSync(SRC, 'utf8');

// ── 1. CSS ────────────────────────────────────────────────────────────────
const LAB_CSS = `
  /* ===================== LAB 调试台样式 ===================== */
  body.lab #gear, body.lab #panel, body.lab #stat { display: none !important; }
  body.lab #top { top: 16px; left: 18px; }
  body.lab #targets { top: 16px; right: 404px; display: none; }
  body.lab #targets.on { display: block; }
  body.lab #feed { bottom: 14px; left: 18px; max-width: min(330px, 36vw); max-height: 118px; overflow: hidden; }
  /* 左下那条流水也不该一直杵着：9 秒后自己走掉 */
  body.lab #feed .row { animation: in .45s forwards, feedDie .9s 9s forwards; }
  @keyframes feedDie { to { opacity: 0; height: 0; margin: 0; padding: 0; } }
  body.lab #legend { right: 404px; bottom: 14px; }
  body.lab #hint { display: none; }
  body.lab #warn { bottom: 210px; right: 404px; left: auto; transform: none; }
  body.lab canvas { cursor: crosshair; }

  /* ---------- 右侧控制台 ---------- */
  #lab {
    position: fixed; top: 0; right: 0; bottom: 0; width: 384px;
    background: linear-gradient(180deg, rgba(6,16,28,.975), rgba(4,10,18,.995));
    border-left: 1px solid rgba(110,225,255,.20);
    box-shadow: -18px 0 60px rgba(0,0,0,.55);
    display: flex; flex-direction: column;
    font: 12px/1.55 -apple-system, "PingFang SC", system-ui, sans-serif;
    color: #cfe9ff; z-index: 40;
  }
  #lab .hd { padding: 11px 14px 9px; border-bottom: 1px solid rgba(110,225,255,.13);
    display: flex; align-items: center; gap: 8px; }
  #lab .hd b { font-size: 12px; letter-spacing: 2.4px; color: #bff4ff; font-weight: 600; }
  #lab .hd .cnt { margin-left: auto; font: 10.5px ui-monospace, Menlo, monospace; opacity: .62; }
  #lab .hd .cnt em { font-style: normal; color: #ff8fa8; }

  /* 第五节三个按钮：暂停 / 插话 / 停止，物理分开 */
  #lab .ctl { display: flex; gap: 5px; padding: 9px 14px 4px; }
  #lab .ctl button {
    flex: 1; padding: 7px 0; border-radius: 8px; cursor: pointer; font-size: 11px;
    border: 1px solid rgba(110,225,255,.22); background: rgba(14,40,66,.6); color: #9fe9ff;
  }
  #lab .ctl button:hover { background: rgba(24,66,104,.8); }
  #lab .ctl button:active { transform: scale(.97); }
  #lab .ctl button.pause { color: #ffce5c; border-color: rgba(255,206,92,.34); }
  #lab .ctl button.stop { color: #ff8fa8; border-color: rgba(255,90,120,.32); }
  #lab .ctl button.on { background: rgba(255,206,92,.22); color: #fff; }

  #lab .bar { display: flex; gap: 6px; padding: 6px 14px 10px; }
  #lab .bar button {
    flex: 1; padding: 8px 0; border-radius: 9px; cursor: pointer; font-size: 11.5px;
    border: 1px solid rgba(110,225,255,.24); background: rgba(14,40,66,.62); color: #9fe9ff;
  }
  #lab .bar button.primary {
    background: linear-gradient(180deg, rgba(0,180,240,.90), rgba(0,120,190,.90));
    color: #02121e; font-weight: 600; border-color: transparent;
  }
  #lab .bar button.danger { color: #ff9ab0; border-color: rgba(255,90,120,.28); }

  #lab .sec { padding: 0 14px 10px; }
  #lab .sec > .t { font-size: 9.5px; letter-spacing: 1.8px; opacity: .48; margin: 0 0 6px; }
  #lab .sec > .t span { float: right; letter-spacing: 0; opacity: .8; }

  #lab textarea {
    width: 100%; box-sizing: border-box; height: 76px; resize: vertical;
    padding: 8px 9px; border-radius: 9px; outline: none;
    border: 1px solid rgba(110,225,255,.22); background: rgba(0,10,20,.72);
    color: #dff6ff; font: 11px/1.6 ui-monospace, Menlo, monospace;
  }
  #lab textarea:focus { border-color: rgba(150,240,255,.55); }
  #lab textarea::placeholder { color: rgba(150,200,230,.30); }

  #lab .opts { display: flex; flex-wrap: wrap; gap: 5px; margin-top: 6px; }
  #lab .opts label {
    display: flex; align-items: center; gap: 4px; padding: 3px 7px; border-radius: 7px;
    background: rgba(30,64,96,.5); border: 1px solid rgba(110,225,255,.13);
    font-size: 10px; cursor: pointer; user-select: none;
  }
  #lab .opts input { margin: 0; accent-color: #29b6f6; }

  #lab .jobs { padding: 0 14px 8px; min-height: 54px; max-height: 206px; overflow-y: auto; flex: none; }
  #lab .jobs:empty::after {
    content: '还没 job。点「播放示例」或粘一条 job_start。';
    display: block; padding: 16px 0; text-align: center;
    font-size: 10px; color: rgba(150,200,230,.30);
  }
  #lab .job {
    padding: 7px 9px; margin-bottom: 5px; border-radius: 9px; cursor: pointer;
    background: rgba(12,30,50,.66); border: 1px solid rgba(110,225,255,.11);
    transition: border-color .15s, background .15s;
  }
  #lab .job:hover { border-color: rgba(110,225,255,.30); background: rgba(16,40,64,.8); }
  #lab .job .l1 { display: flex; align-items: center; gap: 7px; }
  #lab .job .id { font: 10.5px ui-monospace, Menlo, monospace; color: #fff; }
  #lab .job .tg { font: 10px ui-monospace, Menlo, monospace; opacity: .58;
    overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  #lab .job .rs { margin-left: auto; font-size: 9.5px; letter-spacing: .6px; }
  #lab .job .steps { display: flex; gap: 2px; margin-top: 5px; }
  #lab .job .sp { flex: 1; height: 3px; border-radius: 2px; background: rgba(255,255,255,.08); }
  #lab .job .cmd { margin-top: 5px; font: 9.5px/1.5 ui-monospace, Menlo, monospace; color: #8fe4ff;
    opacity: .8; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  #lab .job .sum { font: 9.5px/1.5 ui-monospace, Menlo, monospace; color: #a9cfe4; opacity: .66;
    overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  #lab .job.dead { opacity: .5; }
  /* 防假③：只 think 没 line 的 job 不给颜色 */
  #lab .job.fake .id { color: #9aa8b4; }
  #lab .job.fake .steps .sp { background: rgba(255,255,255,.055) !important; box-shadow: none !important; }
  #lab .job .flag { font-size: 9px; color: #ffce5c; letter-spacing: .4px; }

  #lab .log { flex: 1; overflow-y: auto; padding: 4px 14px 10px;
    font: 10.5px/1.68 ui-monospace, Menlo, monospace;
    scrollbar-width: thin; scrollbar-color: rgba(110,225,255,.28) transparent; }
  #lab .log::-webkit-scrollbar { width: 6px; }
  #lab .log::-webkit-scrollbar-thumb { background: rgba(110,225,255,.24); border-radius: 3px; }
  #lab .log .ev { display: flex; gap: 6px; padding: 2px 0;
    border-bottom: 1px solid rgba(110,225,255,.05); animation: labIn .26s ease-out; }
  @keyframes labIn { from { opacity: 0; transform: translateY(-3px); } }
  #lab .log .t { flex: none; width: 42px; opacity: .38; }
  #lab .log .k { flex: none; width: 62px; color: #8fe4ff; }
  #lab .log .k.warn { color: #ffce5c; }
  #lab .log .k.err  { color: #ff6b8f; }
  #lab .log .j { flex: none; width: 24px; opacity: .55; }
  #lab .log .m { flex: 1; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; color: #bfe0f5; }
  #lab .log .ev.bad { background: rgba(255,70,110,.09); }
  #lab .log .ev.bad .m { color: #ff9ab0; }
  #lab .log .why { padding: 1px 0 3px 80px; color: #ff7d9c; opacity: .85; font-size: 9.5px; }

  #lab .foot { padding: 7px 14px 9px; border-top: 1px solid rgba(110,225,255,.10);
    font: 9.5px ui-monospace, Menlo, monospace; opacity: .45; display: flex; gap: 10px; }
  #lab .foot .on { color: #5ee7a8; opacity: 1; }

  /* ---------- 左下字幕（第八节） ---------- */
  /* 字幕只吃协议里的 think；模型的原始推理走上面那个折叠面板，两条别混 */
  #subsWrap {
    position: fixed; left: 18px; bottom: 138px; width: min(366px, 39vw);
    display: none; flex-direction: column; z-index: 30;
  }
  body.lab #subsWrap { display: flex; }

  #thinkToggle {
    pointer-events: auto; align-self: flex-start; margin-bottom: 5px;
    font: 10px/1.4 ui-monospace, Menlo, monospace; color: #6f8397; cursor: pointer;
    padding: 3px 8px; border-radius: 6px;
    border: 1px solid rgba(110,225,255,.14); background: rgba(8,20,32,.62);
    transition: color .15s, border-color .15s;
  }
  #thinkToggle:hover { color: #9fd8f0; border-color: rgba(110,225,255,.34); }
  #thinkToggle .n { opacity: .55; margin-left: 3px; }

  #reasonPanel {
    display: none; max-height: 132px; overflow-y: auto; margin-bottom: 6px;
    padding: 6px 8px; border-radius: 7px; background: rgba(4,12,20,.82);
    border: 1px solid rgba(110,225,255,.10);
    font: 10px/1.62 ui-monospace, Menlo, monospace; color: #7f93a6;
    scrollbar-width: thin; scrollbar-color: rgba(110,225,255,.2) transparent;
  }
  #reasonPanel.on { display: block; }
  #reasonPanel .r { margin-bottom: 4px; word-break: break-word; }
  #reasonPanel .r b { color: #54718a; font-weight: 400; margin-right: 5px; }

  #subs {
    position: static; display: flex; flex-direction: column; gap: 3px;
    pointer-events: none;
  }
  #subs .cap {
    font: 11.5px/1.5 -apple-system, "PingFang SC", system-ui, sans-serif;
    color: #c8dbe8; text-shadow: 0 0 8px rgba(0,180,255,.35);
    max-width: 26em; overflow: hidden; display: -webkit-box;
    -webkit-line-clamp: 2; -webkit-box-orient: vertical;
    transition: opacity .3s ease;
  }
  /* 每个 job 前面一个色点：批量任务时字幕混在一起，靠它分家 */
  #subs .cap .dot {
    display: inline-block; width: 5px; height: 5px; border-radius: 50%;
    margin-right: 6px; vertical-align: middle; transform: translateY(-1px);
  }
  #subs .cap.think  { color: #b7c9d6; }
  #subs .cap.ts     { font-family: ui-monospace, Menlo, monospace; color: #6f8397; }
  #subs .cap.te     { font-family: ui-monospace, Menlo, monospace; color: #5ee7a8; }
  #subs .cap.te.bad { color: #ff8fa8; }
  #subs .cap.warn   { color: #ffce5c; animation: capFlash .5s ease 1; }
  #subs .cap.error  { color: #ff6b8f; font-weight: 600; }
  @keyframes capFlash { 0%, 100% { opacity: .55; } 40% { opacity: 1; } }
  #subs .cap .mk { opacity: .6; margin-right: 4px; }
  #subs .cap .more { opacity: .5; font-size: 9px; margin-left: 5px; }

  /* ---------- 战果标签（贴在目标旁，不走字幕） ---------- */
  #bounties { position: fixed; inset: 0; pointer-events: none; z-index: 25; display: none; }
  body.lab #bounties { display: block; }
  #bounties .bt {
    position: absolute; transform: translate(-50%, -100%);
    padding: 4px 9px; border-radius: 8px; white-space: nowrap;
    font: 12px/1.35 ui-monospace, Menlo, monospace; font-weight: 600;
    background: rgba(4,14,24,.86); border: 1px solid rgba(94,231,168,.42);
    color: #8dffc8; box-shadow: 0 0 22px rgba(94,231,168,.28);
    animation: btIn .4s cubic-bezier(.2,1.4,.5,1);
  }
  @keyframes btIn { from { opacity: 0; transform: translate(-50%,-60%) scale(.85); } }

  /* ---------- 详情抽屉（防假②：能复制去重放） ---------- */
  #drawer {
    position: fixed; top: 0; right: 384px; bottom: 0; width: 430px;
    background: rgba(5,12,20,.97); border-left: 1px solid rgba(110,225,255,.16);
    box-shadow: -14px 0 50px rgba(0,0,0,.5);
    transform: translateX(calc(100% + 390px)); transition: transform .28s cubic-bezier(.3,.9,.3,1);
    display: flex; flex-direction: column; z-index: 45;
    font: 11px/1.6 ui-monospace, Menlo, monospace; color: #cfe9ff;
  }
  #drawer.on { transform: none; }
  #drawer .dh { padding: 12px 14px 10px; border-bottom: 1px solid rgba(110,225,255,.13);
    display: flex; align-items: center; gap: 8px; }
  #drawer .dh b { font: 12px/1.4 -apple-system, "PingFang SC", sans-serif; letter-spacing: 1px; color: #bff4ff; }
  #drawer .dh button { margin-left: auto; background: none; border: none; cursor: pointer;
    color: #7ee7ff; font-size: 15px; line-height: 1; padding: 4px 6px; }
  #drawer .db { flex: 1; overflow-y: auto; padding: 10px 14px 16px; }
  #drawer .blk { margin-bottom: 13px; }
  #drawer .blk .h {
    font: 9.5px/1.4 -apple-system, "PingFang SC", sans-serif; letter-spacing: 1.6px;
    opacity: .45; margin-bottom: 4px; display: flex; align-items: center; gap: 6px;
  }
  #drawer .blk .h button {
    margin-left: auto; background: rgba(30,64,96,.6); border: 1px solid rgba(110,225,255,.2);
    color: #9fe9ff; border-radius: 5px; font-size: 9px; padding: 1px 6px; cursor: pointer;
  }
  #drawer pre {
    margin: 0; padding: 7px 9px; border-radius: 7px; white-space: pre-wrap; word-break: break-all;
    background: rgba(0,12,22,.8); border: 1px solid rgba(110,225,255,.12);
    color: #dff6ff; font: 10.5px/1.6 ui-monospace, Menlo, monospace;
  }
  #drawer pre.res { color: #9fe0c4; }
  #drawer pre.badres { color: #ff9ab0; }
  #drawer .empty { opacity: .4; text-align: center; padding: 30px 0; font-size: 10.5px; }

  /* ===================== 手机尺寸 =====================
     这东西最后是嵌进 near 的，主人在 iPhone 上看，不是 1440 宽的显示器。
     窄屏时右侧面板改成底部抽屉，画布收到上面，字幕贴到抽屉顶上。 */
  @media (max-width: 940px) {
    body.lab #top { top: 10px; left: 12px; }
    body.lab #top h1 { font-size: 12px; letter-spacing: 2px; }
    body.lab #top .sub { font-size: 9px; }
    body.lab #targets { top: 54px; right: 10px; text-align: right;
      background: rgba(4,10,18,.74); padding: 7px 9px; border-radius: 9px; }
    body.lab #targets .ip { font-size: 11px; }
    body.lab #targets .where { font-size: 9px; }
    body.lab #targets .dist { font-size: 9.5px; padding-top: 4px; }
    body.lab #feed { display: none; }
    /* 手机上那块地方放不下图例，颜色靠字幕和战果标签认就够了 */
    body.lab #legend { display: none !important; }

    #lab {
      top: auto; bottom: 0; left: 0; right: 0; width: 100vw;
      height: 54vh; min-height: 320px;
      border-left: none; border-top: 1px solid rgba(110,225,255,.22);
      box-shadow: 0 -14px 44px rgba(0,0,0,.6);
      border-radius: 14px 14px 0 0;
    }
    #lab .hd { padding: 8px 12px 6px; }
    #lab .ctl { padding: 6px 12px 2px; gap: 4px; }
    #lab .ctl button { font-size: 10.5px; padding: 6px 0; }
    #lab .bar { padding: 5px 12px 7px; gap: 4px; }
    #lab .bar button { font-size: 10.5px; padding: 7px 0; }
    #lab .sec { padding: 0 12px 6px; }
    /* 真机上事件是 AI 自己吐的，没人手打：输入框收起来，把地方让给 jobs 和日志 */
    #lab textarea { display: none; }
    #lab .sec > .t span { display: none; }
    #lab .opts { margin-top: 0; gap: 4px; }
    #lab .opts label { font-size: 9px; padding: 2px 6px; }
    #lab .jobs { max-height: 108px; min-height: 0; padding: 0 12px 6px; }
    #lab .log { padding: 2px 12px 8px; font-size: 9.5px; }
    #lab .job { padding: 5px 7px; }
    #lab .job .cmd, #lab .job .sum { font-size: 8.5px; }
    #lab .foot { padding: 5px 12px 7px; font-size: 8.5px; }
    /* iPhone 上抽屉贴到底边，最下面那行字会被 home indicator 压住。
       记着 box-sizing —— 这个页面没有全局 border-box，不给它的话
       padding 会叠在 54vh 外面，抽屉凭空长高 34pt */
    #lab { box-sizing: border-box; padding-bottom: env(safe-area-inset-bottom, 0px); }
    #bounties .bt { font-size: 10px; padding: 3px 7px; }

    #subsWrap { left: 12px; bottom: calc(54vh + 8px); width: calc(100vw - 24px); }
    #reasonPanel { max-height: 88px; }
    #subs .cap { max-width: none; font-size: 11px; }

    #drawer { right: 0; left: 0; width: 100vw; top: auto; bottom: 0; height: 62vh;
      border-left: none; border-top: 1px solid rgba(110,225,255,.2);
      border-radius: 14px 14px 0 0;
      transform: translateY(110%); }
    #drawer.on { transform: none; }
  }
`;
if (!html.includes('</style>')) throw new Error('map.html 里找不到 </style>');
html = html.replace('</style>', LAB_CSS + '\n</style>');

// ── 2. 注入到 IIFE 里（必须在启动分支之前，这样能改 MODE / lookup） ─────────
const ANCHOR = `  updateStatus();\n  if (MODE === 'target') {`;
if (!html.includes(ANCHOR)) throw new Error('锚点没找到：启动分支被改过了？');

const LAB_JS = String.raw`
  // ====================== LAB 调试层（注入，见 tools/build-vizlab.mjs） ======================
  var LAB = QS.get('lab') === '1';

  // ---------- 阶段 → 颜色（协议七值，直接对到 map.html 的 COLORS 键） ----------
  var STAGES = ['recon', 'probe', 'trial', 'upload', 'hit', 'takeover', 'exfil'];
  var STAGE_KEY = { recon:'scout', probe:'probe', trial:'brute', upload:'load',
                    hit:'hit', takeover:'own', exfil:'data' };
  var STAGE_CN  = { recon:'侦察', probe:'探测', trial:'试探', upload:'上载',
                    hit:'命中', takeover:'拿下', exfil:'外传' };
  var SEQ = { recon:0, probe:1, trial:2, upload:3, hit:4, takeover:5, exfil:6 };
  function stageColor(s) { return COLORS[STAGE_KEY[s] || 'hit']; }
  function stageHex(s) { return (stageColor(s) || COLORS.hit).hex; }

  // ---------- 离线地理：不联网也要能把弧画出来 ----------
  var LAB_SELF = { ip: '192.168.1.5', city: '商丘', country: 'CN', lat: 34.41, lng: 115.66 };
  var FAKE_GEO = [
    ['8.8.8.8',    '山景城',     'US', 37.42, -122.08],
    ['1.1.1.1',    '悉尼',       'AU', -33.87, 151.21],
    ['1.2.3.4',    '法兰克福',   'DE', 50.11, 8.68],
    ['45.33.',     '阿姆斯特丹', 'NL', 52.37, 4.90],
    ['185.220.',   '柏林',       'DE', 52.52, 13.41],
    ['104.16.',    '旧金山',     'US', 37.77, -122.42],
    ['13.107.',    '西雅图',     'US', 47.61, -122.33],
    ['52.84.',     '都柏林',     'IE', 53.35, -6.26],
    ['103.21.',    '新加坡',     'SG', 1.35, 103.82],
    ['203.0.113.', '东京',       'JP', 35.68, 139.69]
  ];
  function geoFor(q) {
    q = String(q || '').trim();
    if (!q) return LAB_SELF;
    if (q === LAB_SELF.ip || q === 'self' || q === '127.0.0.1' || q === 'localhost') return LAB_SELF;
    for (var i = 0; i < FAKE_GEO.length; i++) {
      var r = FAKE_GEO[i];
      if (q === r[0] || (r[0].slice(-1) === '.' && q.indexOf(r[0]) === 0)) {
        return { ip: q, city: r[1], country: r[2], lat: r[3], lng: r[4] };
      }
    }
    var h = 0;
    for (var k = 0; k < q.length; k++) h = (h * 31 + q.charCodeAt(k)) >>> 0;
    var c = CITIES[h % CITIES.length];
    return { ip: q, city: c[0], country: '', lat: c[1], lng: c[2] };
  }

  // ---------- 大圆插值 ----------
  // 主人的公式：lift = 1 + min(ω/π, 1) * 0.35
  //
  // 但那个 lift 是整条统一乘的，t=0 和 t=1 的端点也会被乘上 1.35 ——
  // 端点就不在球面上了，投影出来落在目标钉子旁边，看着就是"线没打到点上"。
  //
  // 所以把它拆成两半：0.35 这个**高度**照用（拱起来的部分一点没动），
  // 但要乘一个钟形包络 sin(πt)，两端归 1、中间才鼓。
  // 这样线照样离开球皮，两头精确落在 SELF / TARGET 两个钉子上。
  function slerpPoint(p0, p1, t) {
    var a = norm(p0), b = norm(p1);
    var dot = Math.max(-1, Math.min(1, a.x * b.x + a.y * b.y + a.z * b.z));
    var omega = Math.acos(dot);
    var peak = Math.min(omega / Math.PI, 1) * 0.35;   // 鼓多高
    var env = Math.sin(Math.PI * t);                  // 0 → 1 → 0
    var lift = 1.0 + peak * env;
    var so = Math.sin(omega);
    var s1, s2;
    if (Math.abs(so) < 1e-6) { s1 = 1 - t; s2 = t; }
    else { s1 = Math.sin((1 - t) * omega) / so; s2 = Math.sin(t * omega) / so; }
    return {
      x: (s1 * a.x + s2 * b.x) * lift,
      y: (s1 * a.y + s2 * b.y) * lift,
      z: (s1 * a.z + s2 * b.z) * lift
    };
  }

  if (LAB) {
    var _bezier = bezier;
    window.__arcMode = 'greatcircle';
    bezier = function (p0, p1, ctrl, t) {
      if (window.__arcMode === 'greatcircle') return slerpPoint(p0, p1, t);
      return _bezier(p0, p1, ctrl, t);
    };

    // ---------- 彩虹弧：一条 job 沿途收集走过的阶段色 ----------
    function lerpHex(a, b, t) {
      a = String(a).replace('#', ''); b = String(b).replace('#', '');
      var ar = parseInt(a.substr(0,2),16), ag = parseInt(a.substr(2,2),16), ab = parseInt(a.substr(4,2),16);
      var br = parseInt(b.substr(0,2),16), bg = parseInt(b.substr(2,2),16), bb = parseInt(b.substr(4,2),16);
      var r = Math.round(ar + (br-ar)*t), g = Math.round(ag + (bg-ag)*t), bl = Math.round(ab + (bb-ab)*t);
      return (r<16?'0':'') + r.toString(16) + (g<16?'0':'') + g.toString(16) + (bl<16?'0':'') + bl.toString(16);
    }
    function colorAt(arc, t) {
      var st = arc.stops;
      if (!st || !st.length) return (arc.kind.c && arc.kind.c.hex) || '7EE7FF';
      if (st.length === 1) return st[0];
      var f = Math.max(0, Math.min(0.999999, t)) * (st.length - 1);
      var i = Math.floor(f);
      return lerpHex(st[i], st[i + 1], f - i);
    }

    // 重写绘制：分段取色 + z 裁剪 + 外发光；没跑过工具的弧画灰色虚线
    var _drawArcLine = drawArcLine;
    drawArcLine = function (arc, tail, head, colRGB, width) {
      if (!arc.stops) { _drawArcLine(arc, tail, head, colRGB, width); return; }
      var SEG = 30;
      if (head - tail <= 0) return;
      // 结束态：job 收线之后整条压暗，让新线站出来，但轨迹不消失
      var al = (arc.alpha === undefined ? 1 : arc.alpha);
      if (al <= 0.02) return;
      ctx.lineCap = 'round';
      var prev = null, prevT = 0;
      for (var i = 0; i <= SEG; i++) {
        var tt = tail + (head - tail) * (i / SEG);
        var q = project(bezier(arc.p0, arc.p1, arc.ctrl, tt));
        if (prev && prev.z > 0 && q.z > 0) {
          var rgb = hexToRgb(arc.provisional ? '7A8794' : colorAt(arc, (prevT + tt) / 2));
          var a = (0.16 + 0.84 * (i / SEG)) * al;
          // 外发光只给还没收线的真弧；收线之后不再发光，免得一片糊
          if (!arc.provisional && al > 0.8) {
            ctx.setLineDash([]);
            ctx.beginPath(); ctx.moveTo(prev.x, prev.y); ctx.lineTo(q.x, q.y);
            ctx.strokeStyle = 'rgba(' + rgb + ',' + (a * 0.15).toFixed(3) + ')';
            ctx.lineWidth = width * 5.5; ctx.stroke();
          }
          ctx.setLineDash(arc.provisional ? [5, 6] : []);
          ctx.beginPath(); ctx.moveTo(prev.x, prev.y); ctx.lineTo(q.x, q.y);
          ctx.strokeStyle = 'rgba(' + rgb + ',' + (a * 0.94).toFixed(3) + ')';
          ctx.lineWidth = width * (0.55 + 0.45 * (i / SEG));
          ctx.stroke();
        }
        prev = q; prevT = tt;
      }
      ctx.setLineDash([]);
      var hrgb = hexToRgb(arc.provisional ? '7A8794' : colorAt(arc, head));
      var hq = project(bezier(arc.p0, arc.p1, arc.ctrl, head));
      if (hq.z > 0 && head < 1) {
        var gg = ctx.createRadialGradient(hq.x, hq.y, 0, hq.x, hq.y, 11);
        gg.addColorStop(0, 'rgba(' + hrgb + ',' + (0.8 * al).toFixed(3) + ')');
        gg.addColorStop(1, 'rgba(' + hrgb + ',0)');
        ctx.fillStyle = gg;
        ctx.beginPath(); ctx.arc(hq.x, hq.y, 11, 0, Math.PI * 2); ctx.fill();
        ctx.fillStyle = 'rgba(' + hrgb + ',' + al.toFixed(3) + ')';
        ctx.beginPath(); ctx.arc(hq.x, hq.y, 2.1, 0, Math.PI * 2); ctx.fill();
      }
    };

    // 持久弧：走到哪一步就停在哪儿，不回收
    drawArcs = function (dt) {
      for (var i = arcs.length - 1; i >= 0; i--) {
        var arc = arcs[i];
        if (arc.t < 1) arc.t += arc.speed * dt * 60;
        // 收线之后压暗 → 再退场。轨迹不该一直杵在球上挡视线，
        // 但战果（result / hit 的标签）留在目标旁边不走，那才是"战果"
        if (arc.alpha === undefined) arc.alpha = 1;
        if (arc.done && !arc.doneAt) arc.doneAt = Date.now();
        var want = 1;
        if (arc.done) {
          var age = (Date.now() - arc.doneAt) / 1000;
          var peakA = arc.provisional ? 0.22 : 0.46;
          if (age < 3.5) want = peakA;
          else want = Math.max(0, peakA * (1 - (age - 3.5) / 2.5));
        }
        arc.alpha += (want - arc.alpha) * Math.min(1, dt * 4);
        if (arc.done && arc.alpha < 0.02) { arcs.splice(i, 1); continue; }
        var head = Math.min(1, arc.t);
        var tail = arc.persist ? 0 : Math.max(0, arc.t - 0.44);
        var colRGB = hexToRgb(arc.kind.c && arc.kind.c.hex);
        drawArcLine(arc, tail, head, colRGB, arc.persist ? 1.8 : 1.4);
        if (head < 1) {
          var hc = arc.stops ? colorAt(arc, head) : ((arc.kind.c && arc.kind.c.hex) || '7EE7FF');
          var hRGB = hexToRgb(hc);
          var hp = project(bezier(arc.p0, arc.p1, arc.ctrl, head));
          if (hp.z > 0) {
            var rg = ctx.createRadialGradient(hp.x, hp.y, 0, hp.x, hp.y, 10);
            rg.addColorStop(0, 'rgba(' + hRGB + ',0.95)');
            rg.addColorStop(1, 'rgba(' + hRGB + ',0)');
            ctx.fillStyle = rg;
            ctx.beginPath(); ctx.arc(hp.x, hp.y, 10, 0, Math.PI * 2); ctx.fill();
          }
        }
        if (arc.fixed && arc.t >= 1 && !arc.hit) { arc.hit = true; hitPulse = 1; }
        if (!arc.fixed) {
          var sp = project(arc.p0);
          if (sp.z > 0) {
            ctx.beginPath(); ctx.arc(sp.x, sp.y, 2.2, 0, Math.PI * 2);
            ctx.fillStyle = 'rgba(' + hexToRgb(arc.kind.c && arc.kind.c.hex) + ',0.9)';
            ctx.fill();
          }
        }
        if (!arc.persist && arc.t >= 1.15) arcs.splice(i, 1);
      }
    };
  }

  // ---------- 流式解析：真接 AI 时正文是一段段来的，一行很可能被切成两半 ----------
  // 引擎吐的是 chunk，不是整行。所以必须自己缓冲：
  // 只有遇到 \n 才切出一行，剩下的尾巴留着等下一片。
  // 这是"能不能接实时联动"的关键——按行解析的实现在这里一定会丢事件。
  var StreamStats = { lines: 0, events: 0, skipped: 0, partial: 0 };
  var AttackStream = {
    buf: '',
    onEvent: null,
    feed: function (chunk) {
      this.buf += String(chunk || '');
      var idx;
      while ((idx = this.buf.indexOf('\n')) >= 0) {
        var line = this.buf.slice(0, idx);
        this.buf = this.buf.slice(idx + 1);
        this._line(line);
      }
      StreamStats.partial = this.buf.length;      // 缓冲区里剩下的是不完整的一行
      if (this.buf.length > 16384) this.buf = ''; // 防爆：一行不该这么长
    },
    _line: function (line) {
      if (!line.trim()) return;
      StreamStats.lines++;
      var ev = parseEvLine(line);
      if (!ev) { StreamStats.skipped++; return; }  // 正文里的普通文字，跳过不报错
      StreamStats.events++;
      if (this.onEvent) this.onEvent(ev);
    },
    flush: function () {
      if (this.buf.trim()) this._line(this.buf);
      this.buf = '';
      StreamStats.partial = 0;
    },
    reset: function () {
      this.buf = '';
      StreamStats.lines = 0; StreamStats.events = 0;
      StreamStats.skipped = 0; StreamStats.partial = 0;
    }
  };
  AttackStream.onEvent = function (ev) { applyEvent(ev); };

  // 模拟 AI 边想边吐 token：每次喂 5~37 个字符，几乎必然从某一行中间切断
  var liveTimer = null;
  function simulateLive(gap) {
    if (liveTimer) {
      clearInterval(liveTimer); liveTimer = null;
      var b0 = document.getElementById('labLive');
      if (b0) b0.textContent = '⟳ 实时流';
      return;
    }
    stopPlay();
    AttackStream.reset();
    var b = document.getElementById('labLive');
    if (b) b.textContent = '■ 停流';
    // 正文里掺几句解释文字，验证 @@EV 和普通正文混在一起也能分得开
    var script = '看到了，先探 22。\n' + DEMO.join('\n') +
                 '\n上面就是这一轮的全部动作，没跑的通通标出来了。\n';
    var i = 0;
    liveTimer = setInterval(function () {
      var n = 5 + Math.floor(Math.random() * 33);
      AttackStream.feed(script.slice(i, i + n));
      i += n;
      var st = document.getElementById('streamStat');
      if (st) {
        st.textContent = '流 ' + StreamStats.events + '/' + (StreamStats.lines - StreamStats.skipped) +
                         ' · 半行 ' + StreamStats.partial;
      }
      if (i >= script.length) {
        clearInterval(liveTimer); liveTimer = null;
        AttackStream.flush();
        if (b) b.textContent = '⟳ 实时流';
      }
    }, gap || 40);
  }

  // ---------- 连真引擎：SSE / WebSocket 两条路都留 ----------
  // near 里引擎是 NodeMobile 起的本地 HTTP（带 token），网页在同一个 WKWebView 里，
  // 只要 Swift 把 baseUrl + token 注进来，这段就能直接用。
  // 事件照旧走 AttackStream.feed，所以半行缓冲、正文过滤全都不变。
  var engineLink = { on: false, url: '', type: '', msg: '未连接' };

  function setLinkUI() {
    var b = document.getElementById('labLink');
    var st = document.getElementById('linkStat');
    if (b) b.textContent = engineLink.on ? '⇄ 断开' : '⇄ 连引擎';
    if (st) {
      st.textContent = engineLink.on ? '● ' + engineLink.type : '';
      st.style.color = engineLink.on ? '#5ee7a8' : '';
    }
  }

  function connectEngine(url) {
    if (engineLink.on) { disconnectEngine(); return; }
    // ws:// wss:// 走 WebSocket，其余按 SSE（text/event-stream）处理
    var isWs = /^wss?:\/\//i.test(url);
    engineLink.url = url;
    engineLink.type = isWs ? 'WS' : 'SSE';

    if (isWs) {
      var ws = new WebSocket(url);
      engineLink.sock = ws;
      ws.onopen = function () {
        engineLink.on = true; setLinkUI();
        Cap.push('warn', '已连上 ' + url, { priority: 2, instant: true });
      };
      ws.onmessage = function (e) { AttackStream.feed(String(e.data) + '\n'); };
      ws.onerror = function () { Cap.push('error', 'WS 连不上：' + url, { priority: 3 }); };
      ws.onclose = function () { engineLink.on = false; setLinkUI(); };
    } else {
      // 不用 EventSource：实测它在页面里连上又被浏览器悄悄断开，
      // 服务端收到的 close 一来就把 agent 子进程杀了，表现是「连上了但一条也没有」。
      // 改成 fetch + ReadableStream 自己按行切，跟服务器吐什么就收什么。
      engineLink.on = true; setLinkUI();
      Cap.push('warn', '已连上 ' + url, { priority: 2, instant: true });
      var abort = new AbortController();
      engineLink.abort = abort;
      fetch(url, { signal: abort.signal }).then(function (r) {
        var reader = r.body.getReader();
        var dec = new TextDecoder();
        var buf = '';
        function pump() {
          reader.read().then(function (res) {
            if (res.done) {
              engineLink.on = false;
              Cap.push('warn', '流结束', { priority: 2, instant: true });
              setLinkUI();
              return;
            }
            buf += dec.decode(res.value, { stream: true });
            var idx;
            while ((idx = buf.indexOf('\n\n')) >= 0) {
              var block = buf.slice(0, idx);
              buf = buf.slice(idx + 2);
              var m = block.match(/^data: (.*)$/m);
              if (!m) continue;
              var chunk = m[1];
              try { var o = JSON.parse(chunk); if (typeof o.c === 'string') chunk = o.c; } catch (_) {}
              AttackStream.feed(chunk);
            }
            pump();
          }).catch(function () {
            engineLink.on = false; setLinkUI();
          });
        }
        pump();
      }).catch(function (e) {
        Cap.push('error', '连不上：' + e.message, { priority: 3 });
        engineLink.on = false; setLinkUI();
      });
    }
    setLinkUI();
  }

  function disconnectEngine() {
    try {
      if (engineLink.sock) engineLink.sock.close();
      if (engineLink.abort) engineLink.abort.abort();
    } catch (_) {}
    engineLink.sock = null;
    engineLink.abort = null;
    engineLink.on = false;
    setLinkUI();
  }

  // ---------- 协议：@@EV 一行一个 JSON ----------
  var VALID_T = ['job_start','plan','think','reason','line','tool_start','tool_end','stage',
                 'hit','result','warn','error','job_end','paused'];

  function parseEvLine(raw) {
    var line = String(raw || '').trim();
    if (!line) return null;
    var i = line.indexOf('@@EV');
    if (i < 0) return null;
    var json = line.slice(i + 4).trim();
    if (!json) return null;
    var o;
    try { o = JSON.parse(json); } catch (e) { return { __err: 'JSON 解析失败：' + e.message, __raw: line }; }

    // 模型会漏字段。实测真 AI 吐的第一条是
    //   {"job":"job-001","target":"1.2.3.4","port":22}
    // —— 内容明明是 job_start，可 t 没了。
    // 整条丢掉太亏，按剩下的字段反推一个出来，并且标明这是猜的。
    if (!o.t) {
      if (o.jobs) o.t = 'plan';
      else if (o.stage && o.summary) o.t = 'stage';
      else if (o.stage) o.t = 'line';
      else if (o.result) o.t = 'job_end';
      else if (o.target) o.t = 'job_start';
      else if (typeof o.ok === 'boolean') o.t = 'tool_end';
      else if (o.text) o.t = 'think';
      if (o.t) o.__inferred = true;
    }
    o.__raw = line;
    return o;
  }

  // ---------- 校验 ----------
  function validate(ev, jobs) {
    var bad = [];
    if (ev.__err) { bad.push(ev.__err); return bad; }
    if (!ev.t) bad.push('缺 t 字段');
    else if (VALID_T.indexOf(ev.t) < 0) bad.push('t 不认识：' + ev.t);

    if (ev.t === 'job_start') {
      if (!ev.job) bad.push('job_start 缺 job');
      if (!ev.target) bad.push('job_start 缺 target');
    }
    if (ev.t === 'stage') {
      if (!ev.stage) bad.push('stage 缺 stage');
      else if (SEQ[ev.stage] === undefined) bad.push('stage 不认识：' + ev.stage);
      if (typeof ev.ok !== 'boolean') bad.push('stage 缺 ok');
      if (!ev.summary) bad.push('stage 缺 summary');
      if (ev.summary && String(ev.summary).length > 160) bad.push('summary 太长');
      var j = jobs[ev.job];
      if (j && ev.stage && SEQ[ev.stage] !== undefined && SEQ[ev.stage] < j.seq) {
        bad.push('阶段倒退：' + STAGE_CN[j.stage] + ' → ' + STAGE_CN[ev.stage]);
      }
    }
    if (ev.t === 'line' && !ev.tool) bad.push('line 缺 tool');
    if (ev.t === 'tool_start' && !ev.text) bad.push('tool_start 缺 text');
    if (ev.t === 'tool_end' && typeof ev.ok !== 'boolean') bad.push('tool_end 缺 ok');
    if ((ev.t === 'warn' || ev.t === 'error' || ev.t === 'result' || ev.t === 'hit' ||
         ev.t === 'reason') && !ev.text) {
      bad.push(ev.t + ' 缺 text');
    }
    // think 是给字幕写的一句话，超过 40 字就说明模型把完整推理塞进来了
    if (ev.t === 'think' && ev.text && String(ev.text).length > 40) {
      bad.push('think 超 40 字（' + String(ev.text).length + '）：完整推理该走 reason，不该进字幕');
    }
    // reason 是系统级的推理流，不属于某一条 job，不要求 job 字段
    if (ev.t !== 'job_start' && ev.t !== 'plan' && ev.t !== 'paused' &&
        ev.t !== 'reason' && !ev.job) {
      bad.push(ev.t + ' 缺 job');
    }
    return bad;
  }

  // ---------- 防假①：summary 跟上一行 tool 对不上就是编的 ----------
  // 不做"任意数字都要在命令里"这种粗暴比对 —— 301、uid=0、41MB 全是命令的**输出**，
  // 这么查只会天天误报，误报一多这条检查就没人看了。
  //
  // 只查两件真能露馅的事：
  //   ① summary 里冒出个 IP，而这个 IP 不是这个 job 的目标 —— 张冠李戴，典型编造
  //   ② summary 说 "22/tcp open"，可命令里根本没提 22 —— 端口是命令自己给的，对不上就是编
  function crossCheck(ev, j) {
    var w = [];
    if (!j) return w;
    var last = j.lastLine;
    if (!last) { w.push('这条 stage 前面没有 line：AI 可能在编'); return w; }
    var s = String(ev.summary || '');
    var tool = String(last.tool || '') + ' ' + String(last.detail || '');

    var ips = s.match(/\b\d{1,3}(?:\.\d{1,3}){3}\b/g) || [];
    ips.forEach(function (ip) {
      if (!j.target) return;
      if (ip.indexOf(j.target) < 0 && j.target.indexOf(ip) < 0) {
        w.push('summary 里的 IP ' + ip + ' 不是这个 job 的目标 ' + j.target);
      }
    });

    var re = /(\d{1,5})\/tcp/g, m;
    while ((m = re.exec(s))) {
      if (tool.indexOf(m[1]) < 0) w.push('summary 说 ' + m[1] + '/tcp，命令里却没有 ' + m[1]);
    }
    return w;
  }

  // ---------- 状态机 ----------
  var jobs = {};
  var evCount = 0, badCount = 0, fakeCount = 0;
  var rawLog = [];
  var playing = false, paused = false;

  function newJob(id, target) {
    return {
      id: id, target: target || '', stage: 'recon', seq: -1,
      done: false, result: '', summary: '',
      tool: '', lastLine: null, hasLine: false,
      line: [], stages: [], arc: null
    };
  }

  // ---------- 字幕队列（第八节） ----------
  var Cap = {
    MAX: 3,
    visible: [],
    queue: [],
    uid: 0,
    push: function (kind, text, opts) {
      opts = opts || {};
      var id = 'c' + (++this.uid);
      var len = String(text).length;
      var ttl = Math.min(6.0, 2.0 + 0.012 * len);
      // 同类合并：连着三条以上 think 折成一条
      var last = this.visible[this.visible.length - 1];
      if (kind === 'think' && last && last.kind === 'think' && last.merging) {
        last.merged += 1;
        last.text = String(text);
        last.shown = String(text).length;   // 合并进来的句子直接整句显出，不再打一遍字
        last.expiresAt = Date.now() + ttl * 1000;
        renderCaps();
        return;
      }
      var c = {
        id: id, kind: kind, text: String(text), shown: 0,
        priority: opts.priority || 0,
        expiresAt: Date.now() + ttl * 1000,
        merging: kind === 'think', merged: 0, job: opts.job || '',
        instant: kind === 'error' || !!opts.instant
      };
      if (c.priority >= 2) {
        // 插队：error / hit 跳过队列，把当前可见的往下压
        this.visible.unshift(c);
        while (this.visible.length > this.MAX) this.visible.pop();
      } else {
        this.queue.push(c);
        this.drain();
      }
      renderCaps();
      if (c.instant) c.shown = c.text.length;
    },
    drain: function () {
      while (this.visible.length < this.MAX && this.queue.length) {
        this.visible.push(this.queue.shift());
      }
      renderCaps();
    },
    // 打字机：每秒 40 字
    tick: function () {
      var changed = false;
      for (var i = 0; i < this.visible.length; i++) {
        var c = this.visible[i];
        if (c.shown < c.text.length) {
          c.shown = Math.min(c.text.length, c.shown + 2);   // 每 50ms 两个字符 ≈ 40 字/秒
          changed = true;
        }
      }
      var now = Date.now();
      for (var k = this.visible.length - 1; k >= 0; k--) {
        if (now > this.visible[k].expiresAt && this.visible[k].shown >= this.visible[k].text.length) {
          this.visible.splice(k, 1);
          changed = true;
          this.drain();
        }
      }
      if (changed) renderCaps();
    },
    // job_end：该 job 的字幕全淡出，不留残影
    // 多个 job 同时吐字幕会混成一团，每条前面挂一个 job 色点
    clearJob: function (job) {
      this.visible = this.visible.filter(function (c) { return c.job !== job; });
      this.queue = this.queue.filter(function (c) { return c.job !== job; });
      renderCaps();
    },
    // 暂停必须把队列和可见列表一起清掉，不然字幕还在往外冒，看着像没停
    clearAll: function () {
      this.visible = [];
      this.queue = [];
      renderCaps();
    },
    reset: function () { this.visible = []; this.queue = []; renderCaps(); }
  };

  var CAP_MK = { think: '', tool_start: '›', tool_end: '✓', warn: '!', error: '✕' };

  function renderCaps() {
    var host = document.getElementById('subs');
    if (!host) return;
    host.innerHTML = '';
    for (var i = 0; i < Cap.visible.length; i++) {
      var c = Cap.visible[i];
      var d = document.createElement('div');
      var cls = 'cap ';
      if (c.kind === 'think') cls += 'think';
      else if (c.kind === 'tool_start') cls += 'ts';
      else if (c.kind === 'tool_end') cls += 'te' + (c.ok === false ? ' bad' : '');
      else cls += c.kind;
      d.className = cls;
      var body = c.text.slice(0, c.shown);
      var mk = CAP_MK[c.kind] || '';
      var more = c.merged > 0 ? '<span class="more">+' + c.merged + '</span>' : '';
      var dot = '';
      if (c.job && jobs[c.job]) {
        dot = '<i class="dot" style="background:' + stageHex(jobs[c.job].stage) +
              ';box-shadow:0 0 6px rgba(' + hexToRgb(stageHex(jobs[c.job].stage)) + ',.8)"></i>';
      }
      d.innerHTML = dot + (mk ? '<span class="mk">' + esc(mk) + '</span>' : '') +
                    esc(body) + (c.shown < c.text.length ? '<span class="mk">▌</span>' : '') + more;
      host.appendChild(d);
    }
  }

  // ---------- 模型的原始推理：不进字幕，进左下那个折叠面板 ----------
  // 带 reasoning 的模型，推理流又长又绕，直接倒进字幕会瞬间刷爆；
  // 而协议里的 think 是模型自己压过的一句话，专门给字幕用。两条分开走。
  var reasons = [];
  function pushReason(job, text) {
    reasons.push({ at: new Date().toTimeString().slice(0, 8), job: job || '', text: String(text) });
    if (reasons.length > 40) reasons.shift();
    renderReason();
  }
  function renderReason() {
    var n = document.getElementById('reasonCnt');
    if (n) n.textContent = reasons.length ? String(reasons.length) : '';
    var el = document.getElementById('reasonPanel');
    if (!el) return;
    el.innerHTML = reasons.map(function (r) {
      return '<div class="r"><b>' + esc(r.at) + '</b>' + esc(r.text) + '</div>';
    }).join('');
    el.scrollTop = el.scrollHeight;
  }

  // ---------- 战果标签（result / hit 必须留在界面上） ----------
  var bounties = [];
  function setBounty(job, text, kind) {
    var idx = -1;
    for (var i = 0; i < bounties.length; i++) if (bounties[i].job === job) idx = i;
    if (idx < 0) bounties.push({ job: job, text: text, kind: kind, el: null, live: true });
    else { bounties[idx].text = text; bounties[idx].kind = kind; bounties[idx].live = true; }
    renderBounties();
  }
  // job 收线后标签还在（战果不能滚走），但不再发光、缩一号，退到背景里
  function settleBounty(job) {
    bounties.forEach(function (b) { if (b.job === job) b.live = false; });
    renderBounties();
  }
  function clearBounty(job) {
    bounties = bounties.filter(function (b) { return b.job !== job; });
    renderBounties();
  }
  function renderBounties() {
    var host = document.getElementById('bounties');
    if (!host) return;
    // 清掉已经没主的
    Array.prototype.slice.call(host.children).forEach(function (el) {
      var keep = bounties.some(function (b) { return b.job === el.getAttribute('data-job'); });
      if (!keep) host.removeChild(el);
    });
    bounties.forEach(function (b) {
      if (!b.el || !b.el.parentNode) {
        b.el = document.createElement('div');
        b.el.className = 'bt';
        b.el.setAttribute('data-job', b.job);
        host.appendChild(b.el);
      }
      var col = b.kind === 'result' ? '#8dffc8' : '#ff64a0';
      b.el.style.color = col;
      b.el.style.borderColor = col;
      b.el.style.opacity = b.live ? '1' : '0.6';
      b.el.style.boxShadow = b.live ? '0 0 22px ' + col + '48' : 'none';
      b.el.style.fontSize = b.live ? '' : '10.5px';   // 空串=交回 CSS，别内联盖掉手机断点
      b.el.textContent = b.text;
    });
  }
  // 每帧把标签挪到目标点上方
  (function syncBounty() {
    requestAnimationFrame(syncBounty);
    if (!LAB) return;
    bounties.forEach(function (b, i) {
      if (!b.el) return;
      var j = jobs[b.job];
      if (!j) return;
      var g = geoFor(j.target);
      var q = project(toVec(g.lat, g.lng, 1));
      if (q.z <= 0) { b.el.style.opacity = '0'; return; }
      b.el.style.opacity = '1';
      b.el.style.left = q.x + 'px';
      b.el.style.top = (q.y - 16 - i * 26) + 'px';
    });
  })();

  // ---------- 日志 ----------
  function labLog(ev, bad, warn) {
    var el = document.getElementById('labLog');
    if (!el) return;
    var d = document.createElement('div');
    d.className = 'ev' + (bad.length ? ' bad' : '');
    var t = String(ev.t || (ev.__err ? 'ERR' : '?'));
    var kc = bad.length ? 'err' : ((t === 'warn' || t === 'error') ? 'warn' : (t === 'think' ? 'warn' : ''));
    var msg = '';
    if (ev.__err) msg = ev.__err;
    else if (t === 'reason') msg = '→思考面板 · ' + String(ev.text || '').slice(0, 26) + '…';
    else if (t === 'think' || t === 'warn' || t === 'error' || t === 'result' || t === 'hit') msg = ev.text || '';    else if (t === 'line' || t === 'tool_start') msg = ev.tool || ev.text || '';
    else if (t === 'tool_end') msg = (ev.ok ? 'ok' : 'FAIL') + ' · ' + (ev.text || '');
    else if (t === 'stage') msg = (ev.stage || '') + ' · ' + (ev.ok ? 'ok' : 'FAIL') + ' · ' + (ev.summary || '');
    else if (t === 'job_start') msg = (ev.target || '') + ' · ' + (ev.label || '');
    else if (t === 'job_end') msg = (ev.result || '') + ' · ' + (ev.summary || '');
    else if (t === 'plan') msg = (ev.jobs || []).length + ' 个 job';
    else msg = JSON.stringify(ev).slice(0, 90);
    if (ev.__inferred) msg = '（模型漏了 t，按字段推断）' + msg;

    var hhmmss = new Date().toTimeString().slice(0, 8);
    d.innerHTML = '<span class="t">' + hhmmss + '</span>' +
                  '<span class="k ' + kc + '">' + esc(t) + '</span>' +
                  '<span class="j">' + esc(ev.job || '') + '</span>' +
                  '<span class="m">' + esc(msg) + '</span>';
    el.appendChild(d);
    var all = [];
    if (bad.length) all = all.concat(bad.map(function (x) { return '✗ ' + x; }));
    if (warn && warn.length) all = all.concat(warn.map(function (x) { return '⚠ ' + x; }));
    if (all.length) {
      var w = document.createElement('div');
      w.className = 'why';
      w.textContent = all.join('；');
      el.appendChild(w);
    }
    while (el.children.length > 300) el.removeChild(el.firstChild);
    el.scrollTop = el.scrollHeight;

    var c = document.getElementById('labCnt');
    if (c) c.innerHTML = '收 ' + evCount + ' 条' + (badCount ? ' · <em>异常 ' + badCount + '</em>' : '');
  }

  // ---------- job 面板 ----------
  function renderJobs() {
    var el = document.getElementById('labJobs');
    if (!el) return;
    el.innerHTML = '';
    Object.keys(jobs).forEach(function (id) {
      var j = jobs[id];
      var d = document.createElement('div');
      var fake = !j.hasLine;
      d.className = 'job' + (j.done ? ' dead' : '') + (fake ? ' fake' : '');
      var steps = '';
      for (var i = 0; i < STAGES.length; i++) {
        var s = STAGES[i];
        var on = !fake && j.seq !== undefined && SEQ[s] <= j.seq;
        var col = on ? stageHex(s) : 'rgba(255,255,255,.08)';
        steps += '<i class="sp" style="background:' + col +
                 (on ? ';box-shadow:0 0 6px rgba(' + hexToRgb(stageHex(s)) + ',.7)' : '') + '"></i>';
      }
      var rs = j.done
        ? '<span class="rs" style="color:' + (j.result === 'success' ? '#5ee7a8' : '#ff8fa8') + '">' +
          esc(j.result || 'end') + '</span>'
        : '<span class="rs" style="color:' + stageHex(j.stage) + '">' + esc(STAGE_CN[j.stage] || '—') + '</span>';
      d.innerHTML =
        '<div class="l1"><span class="id">' + esc(id) + '</span>' +
        '<span class="tg">' + esc(j.target || '') + '</span>' + rs + '</div>' +
        '<div class="steps">' + steps + '</div>' +
        (fake ? '<div class="flag">没跑过工具 · 不算战果</div>' : '') +
        (j.tool ? '<div class="cmd">$ ' + esc(j.tool) + '</div>' : '') +
        (j.summary ? '<div class="sum">' + esc(j.summary) + '</div>' : '');
      d.addEventListener('click', function () { openDrawer(id); });
      el.appendChild(d);
    });
  }

  // ---------- 详情抽屉（防假②：原文可复制去重放） ----------
  function openDrawer(job) {
    var j = jobs[job];
    if (!j) return;
    var dr = document.getElementById('drawer');
    var body = document.getElementById('drawerBody');
    var title = document.getElementById('drawerTitle');
    if (!dr || !body) return;
    title.textContent = job + ' · ' + (j.target || '');
    body.innerHTML = '';
    if (!j.line.length) {
      body.innerHTML = '<div class="empty">这个 job 一条命令都没跑过<br>只有 think 不算战果</div>';
    } else {
      j.line.forEach(function (ln, i) {
        var b = document.createElement('div');
        b.className = 'blk';
        b.innerHTML = '<div class="h">LINE ' + (i + 1) + '<button data-copy="' + i + '">复制</button></div>' +
                      '<pre>' + esc(ln.tool) + '</pre>' +
                      (ln.summary
                        ? '<div class="h" style="margin-top:7px">RESULT' +
                          (ln.ok === false ? ' · FAILED' : '') + '</div>' +
                          '<pre class="' + (ln.ok === false ? 'badres' : 'res') + '">' + esc(ln.summary) + '</pre>'
                        : '');
        body.appendChild(b);
      });
      body.querySelectorAll('[data-copy]').forEach(function (btn) {
        btn.addEventListener('click', function () {
          var i = Number(btn.getAttribute('data-copy'));
          var ln = j.line[i];
          var txt = ln.tool + (ln.summary ? '\n---\n' + ln.summary : '');
          navigator.clipboard.writeText(txt).then(function () {
            btn.textContent = '已复制';
            setTimeout(function () { btn.textContent = '复制'; }, 1200);
          });
        });
      });
    }
    var allBtn = document.getElementById('drawerAll');
    allBtn.onclick = function () {
      var txt = j.line.map(function (ln) {
        return '$ ' + ln.tool + (ln.summary ? '\n' + ln.summary : '');
      }).join('\n\n');
      navigator.clipboard.writeText(txt).then(function () {
        allBtn.textContent = '已复制整条链';
        setTimeout(function () { allBtn.textContent = '复制整条链'; }, 1200);
      });
    };
    dr.classList.add('on');
  }
  function closeDrawer() {
    var dr = document.getElementById('drawer');
    if (dr) dr.classList.remove('on');
  }

  // ---------- 事件 → 弧 / 字幕 / 战果 ----------
  function ensureJob(id, target) {
    if (!jobs[id]) jobs[id] = newJob(id, target);
    else if (target && !jobs[id].target) jobs[id].target = target;
    return jobs[id];
  }

  function arcFor(j, ev) {
    var a = toVec(LAB_SELF.lat, LAB_SELF.lng, 1);
    var g = geoFor(j.target || (ev && ev.target) || '');
    var b = toVec(g.lat, g.lng, 1);
    return {
      p0: a, p1: b, ctrl: ctrlBetween(a, b), t: 0, speed: 0.010,
      kind: { tag: STAGE_CN[j.stage] || 'line', c: stageColor(j.stage || 'recon') },
      fixed: true, real: true, stops: [stageHex('recon')], persist: true,
      provisional: true, job: j.id
    };
  }

  function applyEvent(ev) {
    if (!ev) return;
    evCount++;
    var bad = validate(ev, jobs);
    var warn = [];
    if (ev.t === 'stage') warn = crossCheck(ev, jobs[ev.job]);
    if (warn.length) fakeCount++;
    if (bad.length) badCount++;
    labLog(ev, bad, warn);

    var id = ev.job;
    var j = id ? ensureJob(id, ev.target) : null;

    switch (ev.t) {
      case 'job_start': {
        j.done = false; j.result = ''; j.summary = '';
        j.tool = ''; j.lastLine = null; j.hasLine = false;
        j.line = []; j.stages = []; j.seq = -1; j.stage = 'recon';
        if (j.arc) { var ai = arcs.indexOf(j.arc); if (ai >= 0) arcs.splice(ai, 1); }
        j.arc = arcFor(j, ev);
        arcs.push(j.arc);
        Cap.push('think', '开始打 ' + (ev.target || '') + (ev.label ? '（' + ev.label + '）' : ''), { job: id });
        break;
      }
      case 'plan':
        (ev.jobs || []).forEach(function (p) { ensureJob(p.job, p.target); });
        Cap.push('think', '批量：' + (ev.jobs || []).length + ' 个目标', { job: '' });
        break;
      case 'think':
        if (ev.text) Cap.push('think', ev.text, { job: id });
        break;
      case 'reason':
        pushReason(id, ev.text || '');
        break;
      case 'line': {
        j.hasLine = true;
        j.tool = ev.tool || '';
        j.lastLine = { tool: ev.tool || '', detail: ev.detail || '' };
        j.line.push({ tool: ev.tool || '', summary: '', ok: null, stage: ev.stage || j.stage });
        if (ev.stage && SEQ[ev.stage] !== undefined && SEQ[ev.stage] >= j.seq) {
          j.stage = ev.stage; j.seq = SEQ[ev.stage];
        }
        if (j.arc) {
          j.arc.provisional = false;
          var col = stageHex(j.stage);
          if (j.arc.stops[j.arc.stops.length - 1] !== col) j.arc.stops.push(col);
        }
        pushFeed(LAB_SELF.ip, j.target || '', { tag: STAGE_CN[j.stage] || '', c: stageColor(j.stage) });
        break;
      }
      case 'tool_start':
        j.hasLine = true;
        j.tool = ev.text || '';
        j.lastLine = { tool: ev.text || '', detail: '' };
        Cap.push('tool_start', ev.text || '', { job: id });
        break;
      case 'tool_end': {
        var lastLn = j.line[j.line.length - 1];
        if (lastLn && lastLn.summary === '') { lastLn.summary = ev.text || ''; lastLn.ok = !!ev.ok; }
        Cap.push('tool_end', (ev.text || ''), { job: id, instant: true });
        var capLast = Cap.visible[Cap.visible.length - 1];
        if (capLast && capLast.kind === 'tool_end') capLast.ok = !!ev.ok;
        renderCaps();
        break;
      }
      case 'stage': {
        j.ok = ev.ok;
        j.summary = ev.summary || '';
        if (ev.stage && SEQ[ev.stage] !== undefined && SEQ[ev.stage] >= j.seq) {
          j.stage = ev.stage; j.seq = SEQ[ev.stage];
        }
        var ln = j.line[j.line.length - 1];
        if (ln) { ln.summary = ev.summary || ''; ln.ok = !!ev.ok; }
        j.stages.push({ stage: ev.stage, ok: ev.ok, summary: ev.summary });
        if (j.arc) {
          j.arc.provisional = !j.hasLine;
          var c2 = stageHex(ev.stage || j.stage);
          if (j.arc.stops[j.arc.stops.length - 1] !== c2) j.arc.stops.push(c2);
        }
        pushFeed(LAB_SELF.ip, j.target || '', { tag: STAGE_CN[ev.stage] || '', c: stageColor(ev.stage) });
        // 战果：takeover / exfil 成功也贴标签
        if (ev.ok && (ev.stage === 'takeover' || ev.stage === 'exfil')) {
          setBounty(id, (ev.stage === 'takeover' ? '拿下 · ' : '外传 · ') + shortSum(ev.summary), 'hit');
        }
        break;
      }
      case 'hit':
        setBounty(id, j.target + ' 命中', 'hit');
        Cap.push('think', '命中：' + (ev.text || ''), { job: id, priority: 2 });
        break;
      case 'result':
        setBounty(id, ev.text || '有结果', 'result');
        break;
      case 'warn':
        Cap.push('warn', ev.text || '', { job: id, priority: 2, instant: true });
        break;
      case 'error':
        Cap.push('error', ev.text || '', { job: id, priority: 3 });
        var dot = document.getElementById('errDot');
        if (dot) dot.style.display = 'block';
        break;
      case 'paused':
        Cap.push('warn', '用户叫停 · ' + (ev.text || '停在安全边界'), { job: id, priority: 2, instant: true });
        break;
      case 'job_end':
        j.done = true;
        j.result = ev.result || 'end';
        j.summary = ev.summary || j.summary;
        if (j.arc) j.arc.done = true;   // 收线：弧还在，但压暗、不发光
        settleBounty(id);
        Cap.clearJob(id);
        if (ev.result === 'success') setBounty(id, '拿下 · ' + shortSum(ev.summary), 'result');
        else clearBounty(id);
        break;
    }
    renderJobs();
  }

  function shortSum(s) {
    s = String(s || '');
    return s.length > 18 ? s.slice(0, 18) + '…' : s;
  }

  // ---------- 点弧看详情 ----------
  (function bindArcClick() {
    if (!LAB) return;
    cv.addEventListener('click', function (e) {
      var rect = cv.getBoundingClientRect();
      var mx = e.clientX - rect.left, my = e.clientY - rect.top;
      var best = null, bestD = 26;
      arcs.forEach(function (arc) {
        for (var i = 0; i <= 24; i++) {
          var q = project(bezier(arc.p0, arc.p1, arc.ctrl, i / 24));
          if (q.z <= 0) continue;
          var d = Math.hypot(q.x - mx, q.y - my);
          if (d < bestD) { bestD = d; best = arc; }
        }
      });
      if (best && best.job) openDrawer(best.job);
      else closeDrawer();
    });
  })();

  // ---------- 播放器 ----------
  var playTimer = null;
  function stopPlay() {
    if (playTimer) { clearTimeout(playTimer); playTimer = null; }
    playing = false;
    var b = document.getElementById('labPlay');
    if (b) { b.textContent = '▶ 播放示例'; b.classList.add('primary'); }
  }
  function playLines(lines, i, gap) {
    if (i >= lines.length) { stopPlay(); return; }
    var ev = parseEvLine(lines[i]);
    if (ev) applyEvent(ev);
    playTimer = setTimeout(function () { playLines(lines, i + 1, gap); }, gap);
  }
  function play(lines, gap) {
    stopPlay();
    playing = true;
    var b = document.getElementById('labPlay');
    if (b) { b.textContent = '■ 停止'; b.classList.remove('primary'); }
    playLines(lines, 0, gap || 800);
  }

  // ---------- 内置示例 ----------
  var DEMO = [
    '@@EV {"t":"job_start","job":"j1","target":"1.2.3.4","port":22,"label":"SSH 弱口令","from":"192.168.1.5"}',
    '@@EV {"t":"think","job":"j1","text":"先看 22 开没开"}',
    '@@EV {"t":"reason","job":"j1","text":"目标是 1.2.3.4。先只探 22，别一上来全扫，容易被 fail2ban 记住。如果开的是 OpenSSH 7.4 以下，可以试两个常见组合；高版本就换思路。"}',
    '@@EV {"t":"tool_start","job":"j1","text":"nmap -sV -p22 1.2.3.4"}',
    '@@EV {"t":"line","job":"j1","stage":"recon","tool":"nmap -sV -p22 1.2.3.4","detail":"端口扫描"}',
    '@@EV {"t":"stage","job":"j1","stage":"recon","ok":true,"summary":"22/tcp open ssh OpenSSH 7.4"}',
    '@@EV {"t":"tool_end","job":"j1","ok":true,"text":"22/tcp open ssh OpenSSH 7.4"}',
    '@@EV {"t":"think","job":"j1","text":"7.4，老版本，试几个弱口令"}',
    '@@EV {"t":"tool_start","job":"j1","text":"hydra -l root -P pass.txt ssh://1.2.3.4"}',
    '@@EV {"t":"line","job":"j1","stage":"trial","tool":"hydra -l root -P pass.txt ssh://1.2.3.4","detail":"弱口令"}',
    '@@EV {"t":"hit","job":"j1","text":"root:Passw0rd"}',
    '@@EV {"t":"stage","job":"j1","stage":"trial","ok":true,"summary":"1 valid password found root:Passw0rd"}',
    '@@EV {"t":"tool_end","job":"j1","ok":true,"text":"1 valid password found"}',
    '@@EV {"t":"think","job":"j1","text":"进去了，换 ssh 拿权限"}',
    '@@EV {"t":"line","job":"j1","stage":"takeover","tool":"ssh root@1.2.3.4","detail":"拿权限"}',
    '@@EV {"t":"stage","job":"j1","stage":"takeover","ok":true,"summary":"uid=0(root) gid=0(root)"}',
    '@@EV {"t":"tool_end","job":"j1","ok":true,"text":"uid=0(root)"}',
    '@@EV {"t":"result","job":"j1","text":"root@1.2.3.4"}',
    '@@EV {"t":"job_end","job":"j1","result":"success","summary":"拿到 root"}',

    '@@EV {"t":"job_start","job":"j2","target":"45.33.12.7","port":80,"label":"Web 打点","from":"192.168.1.5"}',
    '@@EV {"t":"think","job":"j2","text":"80 先探一下版本"}',
    '@@EV {"t":"line","job":"j2","stage":"probe","tool":"whatweb http://45.33.12.7","detail":"指纹"}',
    '@@EV {"t":"stage","job":"j2","stage":"probe","ok":true,"summary":"nginx 1.24.0 PHP 7.4"}',
    '@@EV {"t":"warn","job":"j2","text":"WAF 拦了路径枚举，换低频"}',
    '@@EV {"t":"line","job":"j2","stage":"trial","tool":"ffuf -u http://45.33.12.7/FUZZ -w common.txt -rate 20","detail":"目录爆破"}',
    '@@EV {"t":"stage","job":"j2","stage":"trial","ok":true,"summary":"admin 301"}',
    '@@EV {"t":"tool_start","job":"j2","text":"sqlmap -u http://45.33.12.7/item?id=1 --batch"}',
    '@@EV {"t":"line","job":"j2","stage":"trial","tool":"sqlmap -u http://45.33.12.7/item?id=1 --batch","detail":"注入探测"}',
    '@@EV {"t":"stage","job":"j2","stage":"trial","ok":false,"summary":"connection refused"}',
    '@@EV {"t":"error","job":"j2","text":"sqlmap 未安装"}',
    '@@EV {"t":"job_end","job":"j2","result":"failed","summary":"目标不可达"}',

    '@@EV {"t":"job_start","job":"j3","target":"203.0.113.55","label":"只有想法的假 job"}',
    '@@EV {"t":"think","job":"j3","text":"这个我打算先扫 3389"}',
    '@@EV {"t":"think","job":"j3","text":"然后试试弱口令"}',
    '@@EV {"t":"job_end","job":"j3","result":"failed","summary":"没跑任何命令"}'
  ];

  // ---------- 面板 ----------
  function buildLab() {
    document.body.classList.add('lab');
    var t1 = document.querySelector('#top h1');
    if (t1) t1.textContent = 'VIZ LAB';
    var sub0 = document.querySelector('#top .sub');
    if (sub0) sub0.textContent = 'ATTACK VIZ · 协议调试台';

    var wrap = document.createElement('div');
    wrap.id = 'lab';
    wrap.innerHTML = [
      '<div class="hd"><b>VIZ LAB</b><span class="cnt" id="labCnt">收 0 条</span></div>',
      // 第五节：三件事分开做
      '<div class="ctl">',
      '  <button id="btnPause" class="pause">⏸ 暂停</button>',
      '  <button id="btnInterrupt">↑ 插话</button>',
      '  <button id="btnStop" class="stop">■ 停止</button>',
      '</div>',
      '<div class="bar">',
      '  <button id="labPlay" class="primary">▶ 播放</button>',
      '  <button id="labLive">⟳ 实时流</button>',
      '  <button id="labLink">⇄ 连引擎</button>',
      '  <button id="labClear" class="danger">清空</button>',
      '</div>',
      '<div class="sec">',
      '  <div class="t">事件流 <span>@@EV 一行一个</span></div>',
      '  <textarea id="labInput" spellcheck="false" placeholder=\'把 AI 吐的 @@EV 行粘进来，一行一个。\n手打也行，回车就画：\n@@EV {"t":"think","job":"j1","text":"先看 22 活不活"}\'></textarea>',
      '  <div class="opts">',
      '    <label><input type="checkbox" id="optGC" checked> 大圆弧</label>',
      '    <label><input type="checkbox" id="optRain" checked> 彩虹</label>',
      '    <label><input type="checkbox" id="optSlow"> 慢放</label>',
      '    <label><input type="checkbox" id="optAuto"> 自动跑</label>',
      '  </div>',
      '</div>',
      '<div class="sec"><div class="t">Jobs <span id="errDot" style="display:none;color:#ff6b8f">● 有错误</span></div>',
      '  <div class="jobs" id="labJobs"></div></div>',
      '<div class="sec" style="padding-bottom:2px"><div class="t">事件日志</div></div>',
      '<div class="log" id="labLog"></div>',
      '<div class="foot"><span id="labMode">待命</span><span id="linkStat"></span><span id="streamStat"></span><span id="labStat">—</span></div>'
    ].join('');
    document.body.appendChild(wrap);

    var sw = document.createElement('div');
    sw.id = 'subsWrap';
    sw.innerHTML = '<button id="thinkToggle"><span id="tgArrow">▸</span> 思考过程<span class="n" id="reasonCnt"></span></button>' +
                   '<div id="reasonPanel"></div>' +
                   '<div id="subs"></div>';
    document.body.appendChild(sw);
    document.getElementById('thinkToggle').addEventListener('click', function () {
      var p = document.getElementById('reasonPanel');
      var on = p.classList.toggle('on');
      document.getElementById('tgArrow').textContent = on ? '▾' : '▸';
      if (on) p.scrollTop = p.scrollHeight;
    });

    var bo = document.createElement('div');
    bo.id = 'bounties';
    document.body.appendChild(bo);

    var dr = document.createElement('div');
    dr.id = 'drawer';
    dr.innerHTML = '<div class="dh"><b id="drawerTitle">—</b>' +
                   '<button id="drawerAll" style="margin-left:auto;font-size:9px;background:rgba(30,64,96,.6);border:1px solid rgba(110,225,255,.2);color:#9fe9ff;border-radius:5px;padding:2px 7px;">复制整条链</button>' +
                   '<button id="drawerClose">✕</button></div>' +
                   '<div class="db" id="drawerBody"></div>';
    document.body.appendChild(dr);
    document.getElementById('drawerClose').addEventListener('click', closeDrawer);

    // 按钮
    document.getElementById('labPlay').addEventListener('click', function () {
      if (playTimer) { stopPlay(); return; }
      var src = document.getElementById('labInput').value.trim();
      play(src ? src.split('\n') : DEMO, document.getElementById('optSlow').checked ? 1400 : 800);
    });
    document.getElementById('labClear').addEventListener('click', clearAll);
    document.getElementById('labLive').addEventListener('click', function () {
      simulateLive(40);
    });
    // 连引擎：点一下弹地址框。?sse= 带进来就直接连
    document.getElementById('labLink').addEventListener('click', function () {
      if (engineLink.on) { disconnectEngine(); return; }
      var d = engineLink.url || QS.get('sse') || QS.get('ws') || '';
      var url = prompt('引擎流地址（SSE 或 WebSocket）', d || 'http://127.0.0.1:8898/stream');
      if (url) connectEngine(url.trim());
    });
    // 整段粘进来：失焦时一次性解析（流式那条走 AttackStream，这条走整行）
    document.getElementById('labInput').addEventListener('change', function () {
      var src = this.value.trim();
      if (!src) return;
      stopPlay();
      src.split('\n').forEach(function (l) { var e = parseEvLine(l); if (e) applyEvent(e); });
    });
    document.getElementById('labInput').addEventListener('input', function () {
      var lines = this.value.split('\n');
      var last = lines[lines.length - 1];
      if (!last.trim()) return;
      if (this.__lastLine === last) return;
      var ev = parseEvLine(last);
      if (ev) { this.__lastLine = last; applyEvent(ev); }
    });

    // 第五节：暂停真的停（网页里停的是播放，iOS 那边要 kill 子进程）
    var btnPause = document.getElementById('btnPause');
    btnPause.addEventListener('click', function () {
      var wasPlaying = !!playTimer;
      if (wasPlaying) {
        clearTimeout(playTimer); playTimer = null;
        paused = true;
        // 暂停要把字幕队列一起清掉：不清的话字幕还在往外冒，看着像没停
        Cap.clearAll();
        btnPause.classList.add('on');
        btnPause.textContent = '▶ 继续';
        Cap.push('warn', '已暂停 · stop = true（iOS 那边要 kill 子进程）', { priority: 2, instant: true });
      } else if (btnPause.classList.contains('on')) {
        paused = false;
        btnPause.classList.remove('on');
        btnPause.textContent = '⏸ 暂停';
        Cap.push('warn', '继续跑', { priority: 2, instant: true });
        playLines(DEMO, 0, 800);
      }
    });
    document.getElementById('btnInterrupt').addEventListener('click', function () {
      Cap.push('think', '插话：停掉当前，改为…', { priority: 2 });
      applyEvent({ t: 'paused', job: '', text: '用户插话，切任务', __raw: '' });
    });
    document.getElementById('btnStop').addEventListener('click', function () {
      stopPlay();
      Cap.push('warn', '用户叫停，立刻停在安全边界', { priority: 2, instant: true });
      applyEvent({ t: 'paused', job: '', text: '全部停止', __raw: '' });
    });

    document.getElementById('optGC').addEventListener('change', function () {
      window.__arcMode = this.checked ? 'greatcircle' : 'bezier';
      showWarn(this.checked ? '大圆插值（slerp + lift）' : '贝塞尔（map.html 原样）');
    });
    document.getElementById('optSlow').addEventListener('change', function () {
      showWarn(this.checked ? '慢放 1.4s/条' : '0.8s/条');
    });
    document.getElementById('optAuto').addEventListener('change', function () {
      if (this.checked) document.getElementById('labPlay').click();
      else stopPlay();
    });
    document.getElementById('optRain').addEventListener('change', function () {
      arcs.forEach(function (a) {
        if (this.checked) { if (!a.stops) a.stops = [stageHex('recon')]; }
        else a.stops = null;
      }, this);
    });

    setInterval(function () { Cap.tick(); }, 25);
    setInterval(function () {
      var m = document.getElementById('labMode');
      var s = document.getElementById('labStat');
      if (!m) return;
      m.innerHTML = '<span class="on">●</span> ' + (window.__arcMode === 'greatcircle' ? '大圆' : '贝塞尔');
      s.textContent = (paused ? '暂停' : '运行') + ' · 弧 ' + arcs.length +
                      ' · 字幕 ' + Cap.visible.length + ' · 假 ' + fakeCount;
    }, 400);
  }

  function clearAll() {
    stopPlay();
    jobs = {}; evCount = 0; badCount = 0; fakeCount = 0; rawLog = [];
    arcs.length = 0; bounties = []; reasons = [];
    paused = false;
    Cap.reset();
    renderReason();
    closeDrawer();
    ['labLog', 'labJobs', 'subs', 'bounties', 'reasonPanel'].forEach(function (id) {
      var el = document.getElementById(id);
      if (el) el.innerHTML = '';
    });
    var inp = document.getElementById('labInput');
    if (inp) { inp.value = ''; inp.__lastLine = ''; }
    var c = document.getElementById('labCnt');
    if (c) c.textContent = '收 0 条';
    var d = document.getElementById('errDot');
    if (d) d.style.display = 'none';
    feedEl.innerHTML = '';
    total = 0; updateStatus();
  }

  if (LAB) {
    // 两道保险，都是为了那一帧异常不至于把整个渲染循环弄死：
    //   ① 脉冲值夹在 [0,1]。原版 dt = Math.min(0.05, (now-last)/1000) 只限上界，
    //      时间戳一回退 dt 就是负的，hitPulse - dt*1.6 反而变大，
    //      于是 (1 - hitPulse) * 44 算出负半径，ctx.arc 抛 IndexSizeError。
    //   ② frame 包一层 try/catch。异常发生在 frame 内部时，末尾那句
    //      requestAnimationFrame(frame) 根本执行不到，画面就冻在那一帧了。
    (function clampPulse() {
      requestAnimationFrame(clampPulse);
      if (hitPulse > 1) hitPulse = 1;
      if (hitPulse < 0) hitPulse = 0;
      if (selfPulse > 1) selfPulse = 1;
      if (selfPulse < 0) selfPulse = 0;
    })();

    var _frame = frame;
    frame = function (now) {
      try { _frame(now); } catch (e) { /* 单帧画错不许带走整个循环 */ }
    };

    buildLab();

    // 给外部探针：弧和 job 在 IIFE 里，控制台拿不到
    window.__lab = {
      arcs: function () {
        return arcs.map(function (a) {
          return { job: a.job, provisional: !!a.provisional, stops: a.stops, t: +a.t.toFixed(2) };
        });
      },
      jobs: function () {
        var o = {};
        Object.keys(jobs).forEach(function (k) {
          var j = jobs[k];
          o[k] = { stage: j.stage, hasLine: j.hasLine, done: j.done, lines: j.line.length, stops: j.arc && j.arc.stops };
        });
        return o;
      },
      caps: function () {
        return Cap.visible.map(function (c) { return c.kind + ':' + c.text; });
      },
      reasons: function () { return reasons.length; },

      // 喂一条事件进来。**App 里那个调试台靠这个活着** ——
      // 原生收到引擎的 @@EV 就原样丢进来，跟手粘一行是一回事。
      // 认字符串（含 @@EV 前缀的整行）也认已经解好的对象
      apply: function (x) {
        try {
          if (typeof x === 'string') {
            var e = parseEvLine(x);
            if (!e) return false;
            if (e.__err) { labLog(e, [e.__err], []); badCount++; return false; }
            applyEvent(e);
            return true;
          }
          if (x && typeof x === 'object') {
            if (!x.__raw) x.__raw = JSON.stringify(x);
            applyEvent(x);
            return true;
          }
        } catch (err) { /* 一条坏事件不许把调试台弄死 */ }
        return false;
      },

      // 调试台现在收了多少条 / 几条坏
      info: function () {
        return { ev: evCount, bad: badCount, fake: fakeCount, arcs: arcs.length,
                 jobs: Object.keys(jobs).length, paused: paused };
      },

      // 原生那边把整个球清掉重来用
      clear: function () { clearAll(); }
    };

    // 左下那条流水只留 6 条，多了会顶到字幕带上
    var _pushFeed = pushFeed;
    pushFeed = function (a, b, kind) {
      _pushFeed(a, b, kind);
      while (feedEl.children.length > 6) feedEl.removeChild(feedEl.firstChild);
    };

    // 画布尺寸：宽屏时让出右侧面板；手机宽度时面板改成底部抽屉，画布只占上面
    resize = function () {
      var narrow = window.innerWidth <= 940;
      if (narrow) {
        W = window.innerWidth;
        H = Math.round(window.innerHeight * 0.46);
      } else {
        W = Math.max(320, window.innerWidth - 384);
        H = window.innerHeight;
      }
      cv.style.width = W + 'px';
      cv.style.height = H + 'px';
      cv.width = Math.round(W * DPR);
      cv.height = Math.round(H * DPR);
      ctx.setTransform(DPR, 0, 0, DPR, 0, 0);
    };
    window.addEventListener('resize', resize);
    resize();

    lookup = function (q) { return Promise.resolve(geoFor(q)); };
    TARGET_ARG = (QS.get('target') || '1.2.3.4').trim();
    MODE = 'target';
    REAL = true;
    document.getElementById('targets').classList.add('on');
    document.getElementById('labLog').innerHTML = '';

    if (QS.get('sse') || QS.get('ws')) {
      setTimeout(function () { connectEngine(QS.get('sse') || QS.get('ws')); }, 600);
    } else if (QS.get('auto') === '1') {
      document.getElementById('optAuto').checked = true;
      setTimeout(function () { play(DEMO, 800); }, 700);
    }
  }
`;

html = html.replace(ANCHOR, LAB_JS + '\n' + ANCHOR);
html = html.replace('<title>CYBER · 攻击态势</title>', '<title>VIZ LAB · 攻击可视化调试台</title>');

mkdirSync(OUT_DIR, { recursive: true });
writeFileSync(OUT, html, 'utf8');

const lines = html.split('\n').length;
console.log('生成 →', OUT);
console.log('行数', lines, '· 大小', (Buffer.byteLength(html) / 1024).toFixed(1), 'KB');
