/* near · Live2D 角色页（原生 WebView 专用）
   只负责「她长什么样、动不动、什么表情」，不掺聊天与引擎。
   原生单向调用：dshNear.emotion / state / expression / motion / setConfig / face / setCharacter
   反向回报：window.webkit.messageHandlers.nearHost（ready / tap / error）
   授权：CC BY-NC-SA 4.0 — 上善无形 / ZipZipPipe / 氵六青 */

(function () {
  "use strict";

  var host = null;
  try { host = (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.nearHost) || null; } catch (e) { host = null; }

  function post(obj) {
    try { if (host) host.postMessage(obj); } catch (e) {}
  }

  var errEl = document.getElementById("err");
  var errCount = 0;
  /// 模型是不是真的画出来了。**这一条决定「角色没加载出来」那张卡弹不弹。**
  ///
  /// 以前 `fail()` 里无条件 `post({type:"error"})` —— 任何一个 JS 报错、
  /// 任何一个 Promise 拒绝都会让 App 弹「角色没加载出来」。
  /// 可她明明好好站在那儿（很多时候只是某个无关的 Promise 被拒），
  /// 用户看到的就是「聊天页角色消失了」。
  ///
  /// 现在只有**致命**（Pixi / Cubism Core / 模型加载失败）才往原生报错，
  /// 非致命错误仅记到控制台，避免遮挡模型
  var alive = false;
  function fail(msg, fatal) {
    if (!fatal && errCount > 6) return;
    errCount++;
    if (fatal && !alive && errEl) {
      errEl.style.display = "block";
      errEl.textContent += msg + "\n";
    }
    // 已经画出来了就不再喊「没加载出来」——她在那儿，报什么错都不该把她判死
    if (fatal && !alive) post({ type: "error", message: String(msg) });
    try { console.error(msg); } catch (e) {}
  }

  window.addEventListener("error", function (e) { fail("JS 报错: " + e.message, false); });
  window.addEventListener("unhandledrejection", function (e) {
    fail("Promise 拒绝: " + ((e.reason && e.reason.message) || e.reason), false);
  });

  // 这三条是致命的：没它们就没有模型可画
  if (!window.PIXI) { fail("pixi.min.js 没加载上", true); return; }
  if (!window.Live2DCubismCore) { fail("live2dcubismcore.min.js 没加载上", true); return; }
  if (!PIXI.live2d) { fail("cubism4.min.js 没加载上", true); return; }

  var ch = window.pickCharacter();
  var stageEl = document.getElementById("stage");

  // 嘴型参数（从 LipSync 组读来的，名字各模型不同）。放在这一层是因为
  // load() 里要写、每帧的 tickPose() 也要写 —— 塞进 startLoop 就成了另一个作用域
  var lipIds = [];
  var mouthOpen = 0;

  /// 被摸的反应：歪头 + 眯眼，慢慢回正。
  /// 放在这一层是因为 react() 在 tap 的时候设、tickPose() 每帧衰减 ——
  /// 两边不在同一个作用域里就不能塞进 startLoop
  var touchLean = 0;      // -1 往左歪，1 往右歪
  var touchSquint = 0;    // 0 睁着，1 眯成一条缝
  // TTS 朗读时也张嘴：原生那边在 NearSpeaker 开始/结束朗读时推 dshNear.tts(true/false)。
  // **必须声明在模块顶层** —— `api.tts` 在顶层对象里，之前写在 startLoop 里面 → ReferenceError
  var ttsTalking = false;

  // 标准参数：头、身体、眼、眉、嘴、呼吸、头发。这些由程序层每帧自己写，
  // 动作结束时不能动它们，不然会把待机姿态一起打回原形
  var STANDARD_PARAM = /^(Param)?(Angle|BodyAngle|Eye|Brow|Mouth|Breath|Hair|Arm|Hand)|^(Angle|Position|Lean|EyeBall|ParamEyeBall)/i;

  /// 一次性动作播完，把上一个动作动过、新的不管的参数拉回默认值。
  /// 引擎自己不干这事 —— 大鱼那对 TapBody 的手会一直留在外面
  function restoreDefaults() {
    try {
      var n = core.getParameterCount();
      for (var i = 0; i < n; i++) {
        var id = String(core.getParameterId(i));
        if (STANDARD_PARAM.test(id)) continue;
        var def = core.getParameterDefaultValue(i);
        var cur = core.getParameterValue(i);
        // 这里读的是 getParameterValue(i)（按索引），写也必须用 byIndex，
        // 不然又是一处「按名写、按索引读」的错位
        if (Math.abs(def - cur) > 0.001) {
          if (typeof core.setParameterValueByIndex === "function") {
            core.setParameterValueByIndex(i, def);
          } else {
            core.setParameterValueById(id, def);
          }
        }
      }
    } catch (e) {}
  }

  /* ---------- 外观参数（设置页滑块 → 原生 → 这里） ---------- */
  var cfg = { scale: 65, offsetY: 40, opacity: 100, followFinger: true, idleAnim: true, nativeGaze: false, nativeTap: false, recycleParams: false };
  var faceMode = false;
  // 圆脸取景：设置页那两根滑杆推过来的，没推过就用角色表里的默认值
  var faceOverride = { center: null, zoom: null };

  /* ---------- 状态机 ----------
     这五个是「她正在干什么」。**跟引擎那五种运行态一一对上**，
     不是随便取的：闲置 / 思考 / 调工具 / 回答 / 出错。

     每个状态都带四样东西，缺一样就会「看着像没变」：
       mood   委到哪张脸（走 EMOTION 那张候选表，找不到会自动叠第二层）
       pose   头、身体、眼、呼吸的目标值（tickPose 每帧往这儿滑）
       motion 有就顺手播一下（只在换状态那一刻播，不循环）
       hair   头发 / 缎带 / 裙摆的摆动幅度 —— 光动头不动头发，看着像假人
  */
  var STATES = {
    idle: {
      text: "在呢", mood: "neutral", dot: false, busy: false,
      pose: { headX: 0, headY: 0, bodyX: 0, eyeY: 0, eyeOpen: 1, breath: 1 },
      hair: 1.0
    },
    /* 思考中：头往上偏一点、眼睛往上看、呼吸放浅 ——
       人在想事情的时候是这个姿势，不是僵着 */
    thinking: {
      text: "正在想…", mood: "thinking", dot: true, busy: true,
      pose: { headX: 9, headY: -7, bodyX: 3, eyeY: -0.45, eyeOpen: 1, breath: 0.85 },
      hair: 0.55,
      // **头顶那个转圈的「加载」。** 大鱼 `TapBody` 的 index 5 是
      // `m007.motion3.json`：13 秒，自带 `key8=加载` 转圈 + `key3=圈圈眼`。
      // 按组名随机抽只十次中一两次，所以精确到下标。
      // 换了模型没有 `TapBody` 就跳过（见 `playStateMotion`），不会带崩表情
      motion: "TapBody#5"
    },
    /* 调工具中（跑命令 / 搜文件）：头微低、眼睛向下看手上，
       呼吸压得更浅 —— 在干活，不在发呆。表情走 writing 那一档（专注） */
    tool: {
      text: "在干活…", mood: "writing", dot: true, busy: true,
      pose: { headX: -3, headY: 13, bodyX: -1, eyeY: 0.62, eyeOpen: 0.88, breath: 0.62 },
      hair: 0.4,
      // 干活也用它：主人要的是「在忙」的那个圈，两个工作态都该有
      motion: "TapBody#5"
    },
    /* 回答中：头正回来、眼睛看回屏幕、呼吸放开 */
    writing: {
      text: "写着呢…", mood: "writing", dot: true, busy: true,
      pose: { headX: 0, headY: 11, bodyX: 0, eyeY: 0.5, eyeOpen: 0.92, breath: 0.7 },
      hair: 0.8
    },
    success: {
      text: "办好了", mood: "happy", dot: false, busy: false, back: 2400, backTo: "idle",
      pose: { headX: -4, headY: -5, bodyX: -2, eyeY: -0.2, eyeOpen: 1, breath: 1.2 },
      hair: 1.35
    },
    fail: {
      text: "没弄成", mood: "sad", dot: false, busy: false, back: 2600, backTo: "idle",
      pose: { headX: 3, headY: 15, bodyX: 2, eyeY: 0.55, eyeOpen: 0.8, breath: 0.65 },
      hair: 0.5
    },
    incoming: {
      text: "来消息了", mood: "surprised", dot: true, busy: false, back: 1600, backTo: "idle",
      pose: { headX: 0, headY: -10, bodyX: 0, eyeY: -0.3, eyeOpen: 1.15, breath: 1.1 },
      hair: 1.5
    },
    idleLong: {
      text: "睡着了…", mood: "sleepy", dot: false, busy: false,
      pose: { headX: 13, headY: 17, bodyX: 6, eyeY: 0.6, eyeOpen: 0, breath: 1.5 },
      hair: 0.3
    }
  };

  /* 「办好了」「没弄成」这类过渡状态，`back` 到点之后该回哪一档。
  *
  * **以前是回 `lastWorkState`** —— 那是「上一个工作态」的记忆值。
  * 一轮跑完时 `lastWorkState` 不是 idle，而是这一轮最后停在的那个工作态
  * （thinking / tool / writing）。于是：
  *   pump(success) → 2.4 秒后 setState(lastWorkState) → 「写着呢」那张专注脸
  * 而那张脸的表情是 writing，主人看到的就是「办完了脸还挂在那儿不回正」。
  *
  * 现在显式声明过渡态回 idle。没声明 `backTo` 的（thinking / tool / writing）
  * 还是回 `lastWorkState`，那是同一轮里的正常切换 */
  /* 播一个状态自带的动作。
     
     `st.motion` 支持三种写法（这是 pixi-live2d-display 的 `model.motion` 的
     三种参数形态，不是我们造的）：
       · "TapBody"              —— 组名，随机播这个组里一个
       · { group:"TapBody", index:5 } —— 组名 + 下标，**精确到某一个文件**
       · "TapBody#5"            —— 简写，等价于上一条（我们自己拆开再传）

     **为什么要精确到下标。** 大鱼的 `TapBody` 有七个动作，其中 index 5 是
     `m007.motion3.json`（13 秒，自带 `key8=「加载」` 转圈 + `key3=「圈圈眼」`）——
     主人点名要的就是那一个。按组名随机抽，十次里只有一两次抽得到。

     两个坑：
       · `index` 越界会 throw（库内部直接取数组），先自己夹一遍
       · 组名找不到先跳过，别整块吞掉 —— 换了模型就没有 `TapBody`，
         这时不该连表情一起不设 */
  function playStateMotion(st) {
    if (!st.motion || !model) return;
    var spec = st.motion;
    var group = spec, index = null;
    if (spec && typeof spec === "object") {
      group = spec.group; index = spec.index;
    } else if (typeof spec === "string" && spec.indexOf("#") > 0) {
      var parts = spec.split("#");
      group = parts[0];
      index = parseInt(parts[1], 10);
    }
    if (!group) return;
    // 这个模型有没有这个组（`motions` 存的是组名）
    var has = motions.some(function (m) {
      return String(m).toLowerCase() === String(group).toLowerCase();
    });
    if (!has) return;
    try {
      if (typeof index === "number" && isFinite(index) && index >= 0) {
        model.motion(group, Math.floor(index));
      } else {
        model.motion(group);
      }
    } catch (e) {}
  }

  function backStateOf(st) {
    return (st && st.backTo) ? st.backTo : lastWorkState;
  }

  /* 情绪 → 表情候选，找不到就顺到下一个，全没有返回 false */
  var EMOTION = {
    happy: ["开心兴奋", "开心", "调皮", "星星眼", "爱心眼", "＞＜"],
    shy: ["脸红", "害羞", "呆呆眼", "＞＜"],
    annoyed: ["黑脸", "生气", "鼓脸", "＞＜"],
    love: ["爱心眼", "脸红"],
    sad: ["悲伤", "哭", "流泪", "委屈", "流冷汗"],
    sleepy: ["闭眼口水", "困", "睡着", "流冷汗"],
    thinking: ["圈圈眼", "晕晕", "屑屑眼", "前倾", "问号", "呆呆眼"],
    writing: ["屑屑眼", "黑框眼镜", "前倾", "单边马尾", "圆眼镜"],
    surprised: ["感叹号", "问号", "晕晕", "＞＜", "圈圈眼", "流冷汗"],
    // 被晃晕了（陀螺仪联动，见 dshNear.dizzy）
    dizzy: ["晕晕", "圈圈眼", "＞＜"],
    neutral: []
  };

  /* 情绪的第二层：程序叠的标准参数。
     表情文件在小尺寸下只改一小块（爱心眼、眼泪基本看不出来），
     所以每个情绪再往标准参数上叠一层 —— 脸红、眯眼、歪头、嘴角。
     这一层和文件表情是**叠**的关系，不是替换：
       脸红 / 嘴角走「取大」，文件写得比我们狠就听文件的；
       眯眼走「乘」，跟眨眼一起算，不会互相盖掉。 */
  var EMO = {
    happy:     { cheek: 0.38, squint: 0.34, tilt:  3.2, mouth:  0.70, brow:  0.30 },
    shy:       { cheek: 0.92, squint: 0.18, tilt: -6.0, mouth:  0.15, brow:  0.10 },
    annoyed:   { cheek: 0.12, squint: 0.46, tilt:  4.8, mouth: -0.62, brow: -0.55 },
    love:      { cheek: 0.88, squint: 0.24, tilt:  4.0, mouth:  0.52, brow:  0.22 },
    sad:       { cheek: 0.16, squint: 0.52, tilt: -4.2, mouth: -0.78, brow: -0.70 },
    sleepy:    { cheek: 0.08, squint: 0.88, tilt: -8.0, mouth:  0.08, brow: -0.15 },
    thinking:  { cheek: 0.06, squint: 0.22, tilt:  6.8, mouth: -0.18, brow:  0.34 },
    writing:   { cheek: 0.06, squint: 0.30, tilt: -3.0, mouth: -0.05, brow:  0.24 },
    surprised: { cheek: 0.20, squint: 0.04, tilt:  0.0, mouth:  0.58, brow:  0.78 },
    dizzy:     { cheek: 0.24, squint: 0.60, tilt:  0.0, mouth: -0.30, brow: -0.10 },
    neutral:   { cheek: 0,    squint: 0,    tilt:  0,   mouth:  0,    brow:  0 }
  };
  var EMO_ZERO = EMO.neutral;
  var emoTo = { cheek: 0, squint: 0, tilt: 0, mouth: 0, brow: 0 };
  var emoNow = { cheek: 0, squint: 0, tilt: 0, mouth: 0, brow: 0 };

  var app, model, core, exprs = [], motions = [], idleGroup = "idle";
  var hiddenParts = [];
  var lastHideAt = 0;
  var baseX = 0, baseY = 0, baseScale = 1;
  var ready = false;

  // 隐藏不该露面的部件（大鱼的黑鼻子 Part10 / Part46）
  function applyHiddenParts() {
    if (!core) return;
    for (var i = 0; i < hiddenParts.length; i++) {
      try { core.setPartOpacityById(hiddenParts[i], 0); } catch (e) {}
    }
  }

  // 画布尺寸一律问 #stage，不要直接用 window.innerWidth。
  // App 里 #stage 是 inset:0，两者相等，行为不变；
  // 但调试台（live2d-lab.html）把右边让出 380px 给面板，
  // 这时还按 window 算就会把模型画到面板底下，看着像「取景偏了」。
  function stageW() {
    var el = stageEl;
    var w = el ? el.clientWidth : 0;
    return Math.max(1, w || window.innerWidth || 1);
  }
  function stageH() {
    var el = stageEl;
    var h = el ? el.clientHeight : 0;
    return Math.max(1, h || window.innerHeight || 1);
  }

  function makeApp() {
    app = new PIXI.Application({
      width: stageW(),
      height: stageH(),
      antialias: true,
      backgroundAlpha: 0,
      resolution: Math.min(window.devicePixelRatio || 1, 3),
      autoDensity: true
    });
    app.view.style.display = "block";
    app.view.style.background = "transparent";
    stageEl.appendChild(app.view);
  }

  /* ---------- 取景 ---------- */
  function fit() {
    if (!model || !app) return;
    var w = stageW();
    var h = stageH();
    // 连点形态键的时候，SwiftUI 还在弹簧动画里挪尺寸，中间会读到高度接近 0 的一帧。
    // 那种帧算出来的比例几乎是零，模型就缩成一个点了 —— 直接躲开，等尺寸定下来再算。
    if (w < 40 || h < 40) return;
    var res = app.renderer.resolution;
    if (app.renderer.width !== Math.round(w * res) || app.renderer.height !== Math.round(h * res)) {
      app.renderer.resize(w, h);
    }
    model.scale.set(1);
    // 圆脸得用显示边界来算：这个值直接反映模型此刻画出来有多大，
    // 拿画布尺寸顶替它会算出个位数的比例，人就缩成一个点了
    var b = model.getLocalBounds();

    var cw = (model.internalModel && model.internalModel.width) || model.width || w;
    var chh = (model.internalModel && model.internalModel.height) || model.height || h;

    var k = Math.max(0.05, cfg.scale / 65);

    if (faceMode) {
      if (!b.width || !b.height) return;
      // 圆脸：按角色各自的 center/zoom 取景，zoom 4.6 大概就是一颗头
      var base = ch.face || { center: 0.30, zoom: 3.2 };
      var f = {
        center: faceOverride.center != null ? faceOverride.center : base.center,
        zoom: faceOverride.zoom != null ? faceOverride.zoom : base.zoom
      };
      // 圆脸也得吃「角色大小」那个倍率，之前没乘，圆圈模式下这根滑杆推了等于没推
      var s = (h / b.height) * f.zoom * k;
      var shift = ((cfg.offsetY - 40) / 100) * h * 0.6;
      model.scale.set(s);
      model.pivot.set(b.x + b.width / 2, b.y + b.height / 2);
      // center 是脸在模型高度上的位置（从头顶往下算的比例）
      model.position.set(w / 2, h / 2 + b.height * s * (0.5 - f.center) + shift);
    } else {
      if (!cw || !chh) return;
      var s2 = Math.min(w / cw, h / chh) * (ch.scale || 0.95) * k;
      model.scale.set(s2);
      model.pivot.set(cw / 2, chh / 2);
      model.position.set(w / 2, h * 0.5 + ((cfg.offsetY - 40) / 100) * h * 0.35);
    }

    model.alpha = Math.max(0, Math.min(1, cfg.opacity / 100));
    baseScale = model.scale.x;
    baseX = model.position.x;
    baseY = model.position.y;
  }

  /* ---------- 加载模型 ---------- */
  async function load() {
    try {
      model = await PIXI.live2d.Live2DModel.from(ch.model, { autoInteract: false });
    } catch (e) {
      fail(ch.name + " 的模型没加载上：" + ch.model + "\n" + ((e && e.message) || e));
      return;
    }
    app.stage.addChild(model);
    core = model.internalModel.coreModel;

    // 隐藏不该露面的部件（大鱼的黑鼻子）
    hiddenParts = (ch.hideParts || []).slice();
    applyHiddenParts();

    var mm = model.internalModel.motionManager;
    var em = mm.expressionManager;
    var expDefs = (em && em.definitions) || [];
    exprs = expDefs
      .map(function (d) { return String(d.Name || d.name || "").replace(/\.exp3$/, ""); })
      .filter(Boolean);
    // exp3 里没写 FadeInTime 的时候引擎默认淡入 1 秒 —— 点一下要等一整秒才看见表情，
    // 用起来像「她卡了」。只补没写的，文件里写了的照文件
    try {
      for (var di = 0; di < expDefs.length; di++) {
        var dd = expDefs[di];
        if (dd.FadeInTime == null) dd.FadeInTime = 0.12;
        if (dd.FadeOutTime == null) dd.FadeOutTime = 0.18;
      }
    } catch (e) {}
    motions = (ch.motions || []).slice();
    idleGroup = motions.filter(function (m) { return String(m).toLowerCase() === "idle"; })[0] || motions[0] || "idle";
    try { if (mm.groups) mm.groups.idle = idleGroup; } catch (e) {}

    // 嘴型参数不是固定的：官方示例叫 ParamMouthOpenY，别的模型可能叫 ParamA。
    // 从 LipSync 组里读，读到什么用什么；一个都没有就不做口型
    lipIds = [];
    try {
      var ls = mm.lipSyncIds;
      if (ls && ls.length) lipIds = Array.prototype.slice.call(ls);
    } catch (e) {}

    // 官方 motion3 大多标着 Loop: true，被戳出来的动作会一直循环下去。
    // 除了 idle 那组，其余全部改成播一次就停
    try {
      var mdefs = mm.definitions || {};
      Object.keys(mdefs).forEach(function (g) {
        if (String(g).toLowerCase() === String(idleGroup).toLowerCase()) return;
        (mdefs[g] || []).forEach(function (m) {
          if (m && typeof m === "object") { m.Loop = false; }
        });
      });
    } catch (e) {}

    // 一次性动作结束后，把上一个动作动过、新的不管的参数拉回默认。
    // 引擎自己不会拉 —— 大鱼那个配对道具手就是这么一直留着的
    try {
      if (mm.on) mm.on("motionFinish", function () { restoreDefaults(); });
    } catch (e) {}

    // 参数名换句柄：每帧二十多次字符串查找太亏
    cacheHandles();
    collectParams();

    fit();
    var n = 0;
    var t = setInterval(function () { fit(); if (++n > 8) clearInterval(t); }, 220);
    window.addEventListener("resize", fit);
  // 原生在尺寸动画结束后喊一声，省得我们自己猜什么时候算
  window.__refit = fit;
    // WKWebView 里 window.resize 不一定触发（尤其 SwiftUI 改尺寸走弹簧动画那阵），
    // 之前就出过角色缩成指甲盖那么大的情况：fit 在高度还是 0 的时候算了一次，之后再没重算。
    // 用 ResizeObserver 直接盯画布容器，尺寸一变就重新取景。
    if (window.ResizeObserver) {
      var pending = 0;
      new ResizeObserver(function () {
        if (pending) return;
        pending = requestAnimationFrame(function () {
          pending = 0;
          fit();
        });
      }).observe(stageEl);
    }

    startLoop();
    // 动作播完就收尾巴（技能第 12 条）。
    // 引擎的 onFinish 只在动作带声音时才调，得听 motionManager 的 motionFinish
    try {
      var mm0 = model.internalModel.motionManager;
      if (mm0 && typeof mm0.on === "function") {
        mm0.on("motionFinish", function () { startRecycle(); });
      }
    } catch (e) { hookErr("motion-finish", e); }
    // 有默认表情先挂上。大鱼的眼睛和体型都是靠表情挂载的，
    // 少这一步就是两个白圈瞪着你
    if (ch.defaultExpr) { try { setExpr(ch.defaultExpr); } catch (e) {} }
    setState("idle");
    try { model.motion(idleGroup); } catch (e) {}

    ready = true;
    // 真画出来了。这一刻之后任何 JS 报错都不许再判她「没加载出来」
    alive = true;
    // 画出来了就把之前那条错误清掉 —— 否则 App 那边 `characterError`
    // 一直是非空，那张「角色没加载出来」的卡会一直压在画面上
    if (errCount > 0) {
      post({ type: "recovered" });
      errCount = 0;
      if (errEl) { errEl.style.display = "none"; errEl.textContent = ""; }
    }
    post({
      type: "ready",
      character: ch.id,
      name: ch.name,
      expressions: exprs.slice(),
      motions: motions.slice()
    });
  }

  /* ---------- 表情 ---------- */
  function hasExpr(name) {
    if (!name) return null;
    for (var i = 0; i < exprs.length; i++) { if (exprs[i] === name) return exprs[i]; }
    for (var j = 0; j < exprs.length; j++) { if (exprs[j].indexOf(name) >= 0) return exprs[j]; }
    return null;
  }

  function setExpr(name) {
    var em = model && model.internalModel && model.internalModel.motionManager
      ? model.internalModel.motionManager.expressionManager : null;
    if (!name) {
      try {
        if (em && em.resetExpression) em.resetExpression();
        if (em && em.stopAllExpressions) em.stopAllExpressions();
        if (em) em.currentExpression = undefined;
      } catch (e) {}
      return true;
    }
    var hit = hasExpr(name);
    if (!hit) return false;
    try { model.expression(hit); return true; } catch (e) { return false; }
  }

  function setEmotion(tag) {
    lastMoodTag = tag || "neutral";
    if (!tag) { emoTo = EMO_ZERO; setExpr(null); return true; }
    var list = EMOTION[tag];
    if (!list) { emoTo = EMO_ZERO; return setExpr(tag); }   // 直接传表情名也认
    // 表情文件能找到就播，找不到也照样叠第二层 ——
    // 以前找不到就整个返回 false，结果这个情绪什么都不发生
    emoTo = EMO[tag] || EMO_ZERO;
    if (!list.length) { setExpr(null); return true; }
    for (var i = 0; i < list.length; i++) {
      if (hasExpr(list[i])) return setExpr(list[i]);
    }
    setExpr(null);
    return true;
  }

  // 读当前帧的这个参数（表情、眨眼都已经写过了，物理还没跑）。
  // 优先走**索引**：setP 那边用的是 setParameterValueByIndex，
  // 这里按名字查表的话，每个情绪每帧要查八次名（脸红 / 嘴角 / 六根眉毛），
  // 509 个参数的表上就是每秒二十多万次字符串比较，白烧。
  function getP(name) {
    var h = HANDLES[name];
    if (h === null || h === undefined) return null;
    try {
      if (typeof core.getParameterValueByIndex === "function") {
        var v = core.getParameterValueByIndex(h);
        if (typeof v === "number" && isFinite(v)) return v;
      }
    } catch (e) {}
    try {
      var v2 = core.getParameterValueById(name);
      return (typeof v2 === "number" && isFinite(v2)) ? v2 : null;
    } catch (e) { return null; }
  }
  // 叠加而不是覆盖：文件表情写得比我们狠，就听文件的
  function blendMax(name, want) {
    if (!want) return;
    var cur = getP(name);
    setP(name, cur === null ? want : Math.max(cur, want));
  }
  function blendMin(name, want) {
    if (want >= 1) return;
    var cur = getP(name);
    setP(name, cur === null ? want : Math.min(cur, want));
  }
  // 脸红：把模型里所有 ParamCheek* 一起推上去。
  // 这些是 0/1 开关型的红晕块，给满会变成两块死红，
  // 乘 0.85 让最强的情绪也不会红得像关公
  function blendCheek(amount) {
    if (!amount || !CHEEK_IDS.length) return;
    var v = amount * 0.85;
    for (var i = 0; i < CHEEK_IDS.length; i++) {
      var nm = CHEEK_IDS[i];
      var cur = getP(nm);
      setP(nm, cur === null ? v : Math.max(cur, v));
    }
  }

  /* ---------- 参数 ---------- */
  // 每帧要写二十多个参数，直接用字符串走 setId 的话，Cubism Core 每次都要
  // 按名字查一遍表；60fps 下就是一千多次字符串查找，模型里没有的参数还走异常路径。
  // 加载完一次性换成句柄，缺的置 null 后面直接跳过
  var HANDLES = {};
  // 模型里所有叫 ParamCheek* 的参数（脸红可能是一堆开关，见 cacheHandles）
  var CHEEK_IDS = [];
  // 钩子状态。跟手坏掉时先看这三个数：mode（哪条钩子挂上了）、poseCalls（tickPose 真的在跑吗）、
  // err（里面抛的异常 —— 以前被 catch 吞得一点痕迹都没有，只能靠猜）
  var HOOK = { mode: null, poseCalls: 0, tickCalls: 0, err: null, writeFails: 0, last: null, errCount: 0, custom: 0 };
  function hookErr(where, e) {
    var msg = where + ": " + ((e && (e.stack || e.message)) || e);
    HOOK.err = msg;
    // 只念前三次：一帧抛一次的话，控制台会被刷成瀑布，反而看不见别的
    if (HOOK.errCount++ < 3) { try { console.warn("[live2d] " + msg); } catch (x) {} }
  }
  // 探针要读的这几条：写完之后是什么、画到屏幕上是什么
  var PROBE_NAMES = ["ParamAngleX", "ParamAngleY", "ParamAngleZ",
    "AngleX", "AngleY", "PositionX", "PositionZ",
    "ParamEyeBallX", "ParamBodyAngleX"];

  function cacheHandles() {
    // 名字表放在函数里，别放外面：这个函数在加载阶段就被调，
    // 写在文件后面的 var 那时还是 undefined，.slice() 一抛就把加载整条断了
    var names = [
      "ParamAngleX", "ParamAngleY", "ParamAngleZ",
      "ParamBodyAngleX", "ParamBodyAngleY", "ParamBodyAngleZ",
      "HipAngleX", "HipAngleZ",
      // 物理真正的输入。必须一起缓存 —— setP 找不到句柄会直接跳过，
      // 「跟手不动」就卡在这儿。名字是从模型的 physics3.json 里读出来的：
      // AngleX/Y/Z 驱动头，PositionX/Y/Z 驱动身体和臀部
      "AngleX", "AngleY", "AngleZ",
      "PositionX", "PositionY", "PositionZ",
      "ParamEyeBallX", "ParamEyeBallY", "ParamBreath",
      "ParamEyeLOpen", "ParamEyeROpen",
      // 情绪第二层要写的标准参数。不缓存的话 setP 找不到句柄会直接跳过，
      // 表现就是「表情叠了但脸上什么都没变」
      "ParamCheek", "ParamMouthForm",
      "ParamBrowLY", "ParamBrowRY", "ParamBrowLForm", "ParamBrowRForm",
      "ParamBrowLAngle", "ParamBrowRAngle",
      "ribbonX1", "ribbonX2", "ribbonX3", "ribbonY1", "ribbonY2",
      "LRibbonX1", "RRibbonX1", "ShortPonytailX1", "ShortPonytailX2", "ShortPonytailY"
    ];
    HANDLES = {};
    // 嘴型参数名不固定（可能是 ParamMouthOpenY，也可能叫 ParamA），
    // 从 LipSync 组里读，读到的也一起换句柄
    (lipIds || []).forEach(function (n) { if (names.indexOf(n) < 0) names.push(n); });
    var count = 0;
    try { count = core.getParameterCount(); } catch (e) { count = 0; }
    for (var i = 0; i < names.length; i++) {
      var n = names[i];
      var h = null;
      try {
        if (core && typeof core.getParameterIndex === "function") {
          var idx = core.getParameterIndex(n);
          // CubismModel 对**模型里没有的参数名**不返回 -1，而是临时分配一个「影子槽」
          // （_notExistParameterId），影子槽的值恒 0、写进去不报错、也不影响画面。
          // 拿影子槽当句柄用，表现就是「参数好像写了、模型一点不动」。
          // 所以只认真实索引：必须落在 parameters.count 之内
          h = (typeof idx === "number" && idx >= 0 && (!count || idx < count)) ? idx : null;
        }
      } catch (e) { h = null; }
      HANDLES[n] = h;
    }

    // 脸红只认**精确的** ParamCheek。
    // 试过把 ParamCheek10 / 15 / 20 … 这些前缀变体一起推，结果是灾难：
    // 那一堆不是红晕，是道具开关（墨镜、问号、汗滴、爪印、气泡），
    // 全推到 0.85 之后她脸上糊了十几个贴图。技能第 22 条说的就是这种模型 ——
    // 表情文件和「衣服、道具」在文件层面分不开，名字看着像也信不得。
    // 没有精确 ParamCheek 就不做程序脸红，交给表情文件自己那条。
    CHEEK_IDS = [];
    if (HANDLES["ParamCheek"] !== undefined && HANDLES["ParamCheek"] !== null) {
      CHEEK_IDS.push("ParamCheek");
    }
  }

  function setP(id, v) {
    var h = HANDLES[id];
    if (h === null || h === undefined) return;
    // 按**索引**写，用专门的 byIndex 接口。
    // f234ecd 那次写成 setParameterValueById(index, v)：方法名里带 ById，要的是**参数名**，
    // 传索引进去不抛异常、静默落到影子槽，于是一路「写进去、读回来对、模型就是不转」。
    // 兜底那条也必须传名字（id），不能传句柄
    if (typeof core.setParameterValueByIndex === "function") {
      try { core.setParameterValueByIndex(h, v); return; } catch (e) {}
    }
    try { core.setParameterValueById(id, v); }
    catch (e) { HOOK.writeFails++; }
  }

  var pose = { headX: 0, headY: 0, bodyX: 0, eyeY: 0, eyeOpen: 1, breath: 1 };
  var poseTo = { headX: 0, headY: 0, bodyX: 0, eyeY: 0, eyeOpen: 1, breath: 1 };
  function setPose(p) {
    poseTo.headX = (p && p.headX) || 0;
    poseTo.headY = (p && p.headY) || 0;
    poseTo.bodyX = (p && p.bodyX) || 0;
    poseTo.eyeY = (p && p.eyeY) || 0;
    poseTo.eyeOpen = (p && p.eyeOpen != null) ? p.eyeOpen : 1;
    poseTo.breath = (p && p.breath != null) ? p.breath : 1;
  }

  var stateTimer = null;
  var currentState = "idle";
  /// 头发 / 缎带 / 裙摆的摆幅倍数。跟状态滑过去，不硬跳 ——
  /// 硬跳的时候头发会「啪」地一顿，比不动还假
  var hairNow = 1.0, hairTo = 1.0;
  /// 上一个非终态的状态。终态（success / fail / incoming）收回 idle 时
  /// 要退回到「她本来在干什么」，不能一律回 idle —— 一轮对话里她是在「回答中」
  /// 出了个错，退完还该是回答中
  var lastWorkState = "idle";
  /// 最近一次换状态的时刻。调试台里「3 秒前换的」全靠它
  var lastStateAt = 0;

  function setState(key) {
    var st = STATES[key] || STATES.idle;
    currentState = key;
    lastStateAt = performance.now();
    clearTimeout(stateTimer);
    setPose(st.pose);
    hairTo = (st.hair != null) ? st.hair : 1.0;
    if (st.mood) setEmotion(st.mood);
    // 换状态那一刻顺手播一下动作（有才播）。**不循环** ——
    // 一进「思考」就无限播同一个动作，看着像卡带
    playStateMotion(st);
    if (!st.back) lastWorkState = key;
    if (st.back) {
      var back = st.back;
      // 回哪一档见 `backStateOf`：过渡态显式声明回 idle，
      // 不声明才回「上一个工作态」
      var target = backStateOf(st);
      stateTimer = setTimeout(function () { setState(target); }, back);
    }    startRecycle();   // 换状态顺手把动作留下的自定义参数收一收
    post({ type: "state", state: key, text: st.text, busy: !!st.busy });
  }

  /* ---------- 动作残留回收（技能第 12 条） ----------
     引擎不会把「上一个动作动过、新动作不管」的参数拉回去，
     道具手会一直挂到下一个动作结束。换动作、动作播完、切状态时，
     把**自定义参数**里被改歪的往默认值拉，约 0.1 秒收完。

     标准参数（ParamAngle*、Eye*、Brow*、Mouth*、Cheek*…）一律不碰 ——
     那些是表情和待机在用，回收会把正在演的情绪一起抹掉。 */
  var PARAM_IDS = [], PARAM_DEFAULTS = [], CUSTOM_IDX = [], RECYCLE = null;
  var STD_RE = /^Param(Angle|BodyAngle|Eye|Brow|Mouth|Cheek|Breath|Hair|Arm|Hand|Leg|Hitomi|Teraware|Mayu)/;

  function collectParams() {
    PARAM_IDS = []; PARAM_DEFAULTS = []; CUSTOM_IDX = [];
    try {
      var m = (typeof core.getModel === "function") ? core.getModel() : null;
      var pm = m && m.parameters;
      if (!pm || !pm.ids) return;
      for (var i = 0; i < pm.ids.length; i++) {
        var id = pm.ids[i];
        PARAM_IDS.push(id);
        PARAM_DEFAULTS.push(pm.defaultValues ? pm.defaultValues[i] : 0);
        if (!STD_RE.test(id)) CUSTOM_IDX.push(i);
      }
      HOOK.custom = CUSTOM_IDX.length;
    } catch (e) { hookErr("collect-params", e); }
  }

  function startRecycle() {
    // 默认关。试过无条件回收，大鱼切个状态眼睛就变回白圈 ——
    // 它的体型是靠表情写自定义参数挂上去的，481 个自定义参数里混着
    // 体型、衣服、道具，全往默认值拉等于把人家扒了一层。
    // 真要开（比如某个模型道具手确实收不回去）：
    //   dshNear.setConfig({ recycleParams: true })
    if (!cfg.recycleParams) return;
    if (CUSTOM_IDX.length) RECYCLE = { t: 0 };
  }

  function recycleTick() {
    if (!RECYCLE) return;
    RECYCLE.t++;
    var done = true;
    for (var k = 0; k < CUSTOM_IDX.length; k++) {
      var i = CUSTOM_IDX[k];
      var name = PARAM_IDS[i];
      var cur = getP(name);
      if (cur === null) continue;
      var def = PARAM_DEFAULTS[i];
      if (Math.abs(cur - def) < 0.01) continue;
      done = false;
      setP(name, cur + (def - cur) * 0.3);
    }
    if (done || RECYCLE.t > 10) RECYCLE = null;
  }

  /* ---------- 交互：视线 / 摸她 ---------- */
  var gazeTX = 0, gazeTY = 0, gazeX = 0, gazeY = 0, lastMove = 0;
  var touchedAt = 0, touchCount = 0, touchWindow = 0;
  // 陀螺仪联动：dizzy(秒) 之后到现在为止都算「晕着」（tickPose 里加摆）
  // lastMoodTag / dizzyBackTag：晕完只还原「自己当初那张脸」——期间要是被
  // 别的情绪（state 切换、react）改过，就不能再盖回去（GPT 复审点的）
  var dizzyUntil = 0, dizzyOn = false, lastMoodTag = "neutral", dizzyBackTag = "neutral";

  function pointAt(clientX, clientY) {
    // nativeGaze：原生在驱动视线时，网页这套就不接了 ——
    // 两个源交替写 gazeTX/gazeTY 会让视线一跳一跳
    if (!cfg.followFinger || cfg.nativeGaze) return;
    var w = stageW(), h = stageH();
    gazeTX = Math.max(-1, Math.min(1, (clientX / w) * 2 - 1));
    gazeTY = Math.max(-1, Math.min(1, (clientY / h) * 2 - 1));
    lastMove = performance.now();
  }

  function bumpTouch() {
    var now = performance.now();
    if (now - touchWindow > 6000) { touchCount = 0; touchWindow = now; }
    touchCount++;
    return touchCount;
  }

  function react(part) {
    touchedAt = performance.now();
    var n = bumpTouch();
    // 数一次：调试台和自动化都得确认「这下到底进没进来」。
    // 以前只能靠眼睛看表情变没变，一次点击算两遍也看不出来
    HOOK.pats = (HOOK.pats || 0) + 1;
    HOOK.lastPat = { part: part, n: n, at: Math.round(touchedAt) };
    if (n >= 4) {
      setEmotion("annoyed");
      post({ type: "tap", part: part, count: n, text: "别摸啦" });
      clearTimeout(react._t);
      react._t = setTimeout(function () { if (currentState === "idle") setEmotion("neutral"); }, 2600);
      return;
    }
    if (part === "head") {
      setEmotion("shy");
      // 摸头的反应不能只是换个表情 —— 那张脸本来就靠表情在动，
      // 换成害羞脸跟「被摸到痒」是两回事。要有动作：头往一边歪、眼睛眯起来，
      // 然后自己慢慢回正，像被摸完把头摆回来
      touchLean = (Math.random() < 0.5 ? -1 : 1) * 0.9;
      touchSquint = 1;
      clearTimeout(react._lean);
      react._lean = setTimeout(function () {
        touchSquint = 0;
        touchLean *= 0.25;
      }, 1300);
    } else {
      setEmotion("happy");
    }

    // 有配对动作的角色（大鱼那个 TapBody）必须 enter → hold → exit 成对播。
    // characters.js 里写着「只播一半会多出一只手」，但这段逻辑一直没接上，
    // 所以戳几次真会多手。优先级给 FORCE，别被待机动作顶掉
    var pair = ch.tapMotion;
    if (pair && pair.group) {
      try { model.motion(pair.group, pair.enter, 3); } catch (e) {}
      clearTimeout(react._exit);
      react._exit = setTimeout(function () {
        try {
          if (currentState === "idle") model.motion(pair.group, pair.exit, 3);
        } catch (e) {}
      }, pair.hold || 4000);
      post({ type: "tap", part: part, count: n });
      clearTimeout(react._t);
      react._t = setTimeout(function () { setEmotion("neutral"); }, 2600);
      return;
    }

    if (Math.random() < 0.35) {
      var pool = motions.filter(function (m) { return String(m).toLowerCase() !== "idle"; });
      if (pool.length) {
        var g = pool[Math.floor(Math.random() * pool.length)];
        // 优先级 FORCE：被戳出来的动作不能被随机待机动作打断。
        // 以前一律走 NORMAL，戳一下的动作经常被 idle 顶掉，看着像没反应
        try {
          if (typeof model.startRandomMotion === "function") model.startRandomMotion(g, 3);
          else model.motion(g);
        } catch (e) {}
      }
    }
    post({ type: "tap", part: part, count: n });
    clearTimeout(react._t);
    // 无条件收回默认脸，别管当前是什么状态——挂着脸不散才像坏了
    react._t = setTimeout(function () { setEmotion("neutral"); }, 2600);
  }

  /* ---------- 摸头：一条持续状态，不是一串「点」 ----------

     上一版这里写错了，两件事都出于同一个原因：我把「摸」当成了反复的「点」。

       · 每揉一下就整个走一遍 `react()`，包括 `bumpTouch()`
         → 揉四下正好撞上「别摸啦」的阈值 4，摸一会儿就黑脸
       · `react()` 每次都重设 `touchedAt`，而 `tick()` 里是
         `dip < 200 ? (1 - dip/200) * 3 : 0`
         → 每 260ms 重置一次，模型就在「下沉 → 弹回 → 再下沉」之间抖

     真正的手感应该是：
       点一下   一次性，走 `react()`（换表情 + 歪头），计数照旧
       摸头     按下那一刻判定，之后**整段按住期间**算一次摸
                期间不重复计数、不重复重置下沉，只是让头顺着手指轻微跟

     判据（按下 320ms 内抬起且没位移 = 点，否则 = 摸）在抬起时才分得清，
     所以按下时先什么都不做，等 `up()` 或按住超时才落地。
  */
  var stroke = {
    on: false,        // 现在是不是在摸（整段按住期间为 true）
    part: null,
    startedAt: 0,
    leanTo: 0,        // 摸的时候头往哪边歪
  };

  function beginStroke(part, clientX) {
    if (stroke.on) return;
    stroke.on = true;
    stroke.part = part;
    stroke.startedAt = performance.now();
    // 往手指那一侧歪 —— 她的手在哪边，她就往哪边躲
    var w = stageW();
    stroke.leanTo = part === "head" ? ((clientX / Math.max(1, w)) * 2 - 1) : 0;
    touchedAt = stroke.startedAt;
    // 摸的反应只算**一次**：表情 + 眯眼 + 歪头，不再动 `bumpTouch`
    if (part === "head") {
      setEmotion("shy");
      touchSquint = 1;
      clearTimeout(react._lean);
      react._lean = setTimeout(function () {
        touchSquint = 0;
        touchLean *= 0.25;
      }, 1400);
    } else {
      setEmotion("happy");
    }
    // 配对动作照旧播（大鱼那个 TapBody）
    var pair = ch.tapMotion;
    if (pair && pair.group) {
      try { model.motion(pair.group, pair.enter, 3); } catch (e) {}
      clearTimeout(react._exit);
      react._exit = setTimeout(function () {
        try {
          if (currentState === "idle") model.motion(pair.group, pair.exit, 3);
        } catch (e) {}
      }, pair.hold || 4000);
    }
    HOOK.pats = (HOOK.pats || 0) + 1;
    HOOK.lastPat = { part: part, n: touchCount, at: Math.round(stroke.startedAt), kind: "stroke" };
    post({ type: "tap", part: part, count: touchCount });
  }

  function endStroke() {
    if (!stroke.on) return;
    stroke.on = false;
    stroke.part = null;
    stroke.leanTo = 0;
    // 收回默认脸 —— 但要是在演别的状态就别抢
    clearTimeout(react._t);
    react._t = setTimeout(function () {
      if (currentState === "idle") setEmotion("neutral");
    }, 2400);
  }

  /* ---------- 交互：跟手指 / 点一下 / 摸头 ----------

     三件事，三套手感，别混：

       跟手   move            视线跟着手指走
       点一下 down → up       同一点按下抬起、位移小、时间短 → react()
       摸头   down 之后按住 / 来回揉 → beginStroke()，整段只算一次

     **跟 `nativeTap` 的分工**（全身形态下原生那层才发 pat）：
       圆脸 —— WebView 能接触摸，点与摸都归网页
       全身 —— WebView 不接触摸，那一下只能原生补（它只会「点」，不会「摸」）
  */
  function bindInput() {
    var el = app.view;
    var downAt = 0, downX = 0, downY = 0, downPart = null;
    var moved = 0;
    var holdTimer = null;
    /// 这一下按住已经判成「摸」了吗。判定只做一次
    var decided = false;

    /// 这个 y 落没落在她身上。落在身上返回 part，落在空处返回 null ——
    /// 那一下就不该有反应（画面大半是空的，点哪儿都动一下才假）
    function stampPart(clientY) {
      var h = stageH();
      if (!h) return null;
      var rel = clientY / h;
      if (faceMode) return "head";            // 圆脸：整块都是脸
      if (rel < 0.30) return "head";          // 全身：上 30% 是头
      if (rel < 0.62) return "body";          // 腰以上算身子
      return null;                            // 下半截透明，不接
    }

    function stopHold() {
      clearTimeout(holdTimer);
      holdTimer = null;
    }

    /// 判成「摸」的那一瞬间（按住 420ms，或者揉出了位移）
    function decideStroke(clientX) {
      if (decided || !downPart) return;
      decided = true;
      beginStroke(downPart, clientX);
    }

    function down(clientX, clientY) {
      downAt = performance.now();
      downX = clientX;
      downY = clientY;
      downPart = stampPart(clientY);
      moved = 0;
      decided = false;
      stopHold();
      if (!downPart) return;
      // 按住不放就是摸：420ms 一到就判
      holdTimer = setTimeout(function () {
        if (!downAt) return;
        decideStroke(downX);
      }, 420);
    }

    /// 按住期间的移动。**只用来判「这是不是摸」和让头跟一下，
    /// 绝不重复触发反应** —— 上一版每 4 次移动就调一次 react()，
    /// 于是揉几下就黑脸、模型还在原地抖
    function move(clientX, clientY) {
      if (!downAt) return;
      var d = Math.abs(clientX - downX) + Math.abs(clientY - downY);
      moved = Math.max(moved, d);
      // 揉了超过 18px 就是摸，不用等那 420ms
      if (d > 18) decideStroke(clientX);
      if (stroke.on) {
        // 摸着的时候头轻轻跟着手指歪，幅度小 —— 是「顺着摸」不是「躲」
        var w = stageW();
        var want = ((clientX / Math.max(1, w)) * 2 - 1) * 0.55;
        touchLean += (want - touchLean) * 0.12;
      }
    }

    function up(clientX, clientY) {
      stopHold();
      if (!downAt) return;
      // 坐标可能拿不到（合成事件 / 空点的 changedTouches）。拿不到就按「没动」算
      var hasXY = (typeof clientX === "number" && typeof clientY === "number");
      var dt = performance.now() - downAt;
      downAt = 0;
      var wasStroke = stroke.on || decided;
      if (wasStroke) {
        endStroke();
        return;                       // 摸过了，别再补一个「点」
      }
      // **点一下谁负责，由 nativeTap 说。**
      // 圆脸：网页自己管（原生不再发 pat，否则 bumpTouch 走两遍）
      // 全身：WebView 不接触摸，只能原生补
      if (cfg.nativeTap) return;
      if (dt > 320 || moved > 14) return;    // 拖拽 / 长按：不算点
      if (!downPart) return;
      react(downPart);
    }

    // ---------- 事件绑定 ----------
    //
    // **只绑一套。** iOS 上手指按下去，`pointerdown` 和 `touchstart` 都会到
    // （后者是兼容事件），两套都绑等于一次按下算两遍。优先 Pointer Events
    var usePointer = typeof window.PointerEvent === "function";

    if (usePointer) {
      el.addEventListener("pointermove", function (e) {
        pointAt(e.clientX, e.clientY);
        move(e.clientX, e.clientY);
      }, { passive: true });

      el.addEventListener("pointerdown", function (e) {
        pointAt(e.clientX, e.clientY);
        down(e.clientX, e.clientY);
      }, { passive: true });

      el.addEventListener("pointerup", function (e) {
        var has = (typeof e.clientX === "number" && typeof e.clientY === "number");
        if (has) up(e.clientX, e.clientY); else up();
      }, { passive: true });
      el.addEventListener("pointercancel", function () {
        stopHold(); downAt = 0; endStroke();
      }, { passive: true });
      el.addEventListener("pointerleave", function () {
        stopHold(); downAt = 0; endStroke();
      }, { passive: true });
      return;
    }

    el.addEventListener("touchstart", function (e) {
      var t = e.touches[0]; if (!t) return;
      if (e.cancelable) e.preventDefault();
      pointAt(t.clientX, t.clientY);
      down(t.clientX, t.clientY);
    }, { passive: false });

    el.addEventListener("touchmove", function (e) {
      var t = e.touches[0]; if (!t) return;
      if (e.cancelable) e.preventDefault();
      pointAt(t.clientX, t.clientY);
      move(t.clientX, t.clientY);
    }, { passive: false });

    el.addEventListener("touchend", function (e) {
      var t = e.changedTouches && e.changedTouches[0];
      if (t) up(t.clientX, t.clientY); else up();
    }, { passive: true });

    el.addEventListener("touchcancel", function () {
      stopHold(); downAt = 0; endStroke();
    }, { passive: true });
  }

  /* ---------- 主循环 ---------- */
  function startLoop() {
    var rnd = function (a, b) { return a + Math.random() * (b - a); };
    var TWO_PI = Math.PI * 2;
    var ph = { breath: rnd(0, TWO_PI), x: rnd(0, TWO_PI), y: rnd(0, TWO_PI), z: rnd(0, TWO_PI), body: rnd(0, TWO_PI) };
    var fr = {
      breath: TWO_PI / rnd(2.8, 4.2),
      x: TWO_PI / rnd(6.5, 9.0),
      y: TWO_PI / rnd(8.0, 11.0),
      z: TWO_PI / rnd(10.0, 15.0),
      body: TWO_PI / rnd(12.0, 18.0)
    };

    try { model.internalModel.eyeBlink = undefined; } catch (e) {}

    var nextBlink = performance.now() + rnd(1800, 4200);
    var blinkStart = 0, blinkDur = 0, blinkDouble = false;
    var nz = 0, nzTarget = 0, nzNext = 0;
    var glanceTX = 0, glanceTY = 0, glanceUntil = 0, nextGlance = performance.now() + 3000;
    var lastWordAt = 0, nextIdleMotion = performance.now() + rnd(12000, 24000);
    var lastZ = 0;
    /// 物理跑完之后要补写的那批参数（物理把它们当输出覆盖了）
    var physEcho = null;
    /// 帧序号：tick() 靠它保证一帧只补写一次
    var frameSeq = 0, tickedFrame = -1;

    // 参数这一层必须写在物理之前。
    // 引擎一帧的顺序是：动作 → 存参数 → 表情 → 眨眼 → 物理 → Pose → beforeModelUpdate
    // 写在 beforeModelUpdate 里的值进不了物理，头发、裙子、身体都不跟着动——
    // 看着就是「只有头在晃」。所以要包住 physics.evaluate，在它里面先叠完再算物理
    function tickPose() {
      HOOK.poseCalls++;
      if (!model || !core) return;
      var now = performance.now();
      var t = now / 1000;

      // **晕完了自己恢复表情。** dizzy(秒) 把表情换成「晕晕」，
      // 到点要按当前状态把脸换回来（不然会一直晕着）
      var wasDizzy = dizzyOn;
      dizzyOn = now < dizzyUntil;
      if (wasDizzy && !dizzyOn && lastMoodTag === "dizzy") {
        setEmotion(dizzyBackTag);
      }

      if (now - lastMove > 6000) { gazeTX *= 0.97; gazeTY *= 0.97; }

      // 没人理就自己瞟一眼别处。原来 2.6~6.4 秒一次，太勤了 ——
      // 眼睛一直在扫，看着像紧张，不像闲着。拉到 9~20 秒一次，每次 1 秒左右回来
      if (now > nextGlance) {
        glanceTX = (Math.random() - 0.5) * 1.2;
        glanceTY = (Math.random() - 0.5) * 0.7;
        glanceUntil = now + 900 + Math.random() * 700;
        nextGlance = now + 9000 + Math.random() * 11000;
      }
      var extra = now < glanceUntil ? 1 : 0;
      var tx = Math.max(-1, Math.min(1, gazeTX + glanceTX * extra * 0.35));
      var ty = Math.max(-1, Math.min(1, gazeTY + glanceTY * extra * 0.35));
      gazeX += (tx - gazeX) * 0.07;
      gazeY += (ty - gazeY) * 0.07;

      // 姿态平滑
      pose.headX += (poseTo.headX - pose.headX) * 0.055;
      pose.headY += (poseTo.headY - pose.headY) * 0.055;
      pose.bodyX += (poseTo.bodyX - pose.bodyX) * 0.05;
      pose.eyeY += (poseTo.eyeY - pose.eyeY) * 0.08;
      pose.eyeOpen += (poseTo.eyeOpen - pose.eyeOpen) * 0.12;
      pose.breath += (poseTo.breath - pose.breath) * 0.04;
      // 头发摆幅也滑，别硬跳
      hairNow += (hairTo - hairNow) * 0.05;

      // 情绪第二层：慢慢滑过去，别一下跳。
      // 拽得太快（0.3 以上）看着像被人按了一下开关，不像表情
      emoNow.cheek  += (emoTo.cheek  - emoNow.cheek)  * 0.085;
      emoNow.squint += (emoTo.squint - emoNow.squint) * 0.10;
      emoNow.tilt   += (emoTo.tilt   - emoNow.tilt)   * 0.06;
      emoNow.mouth  += (emoTo.mouth  - emoNow.mouth)  * 0.09;
      emoNow.brow   += (emoTo.brow   - emoNow.brow)   * 0.08;

      // 说话：嘴开合 + 头跟着点。
      // 以前只在第一个字来的时候喊一声 word()，之后嘴一动不动 ——
      // 一张脸动、嘴不动，是最容易看出来「是假的」的地方
      var sinceWord = now - lastWordAt;
      var talking = sinceWord < 1600 || ttsTalking;
      var mouthTo = talking ? (0.28 + Math.abs(Math.sin(t * 8.5)) * 0.55) : 0;
      mouthOpen += (mouthTo - mouthOpen) * (talking ? 0.4 : 0.18);
      for (var li = 0; li < lipIds.length; li++) setP(lipIds[li], mouthOpen);

      // 说话时轻轻点头
      var nod = sinceWord < 340 ? Math.sin((sinceWord / 340) * Math.PI) * 3.2 : 0;

      // 噪声漂移
      if (now > nzNext) { nzTarget = rnd(-1, 1); nzNext = now + rnd(1200, 2400); }
      nz += (nzTarget - nz) * 0.012;

      lastZ = gazeX * -3 + Math.sin(t * fr.z + ph.z) * 1.0 + pose.headX * 0.2;
      // 待机微动的幅度以前只有 1~2 度，肉眼等于没动，看着就死板。
      // 放到 5~7 度，配上物理演算的头发裙摆，人才活过来
      var ax = gazeX * 26 + Math.sin(t * fr.x + ph.x) * 6 + nz * 3 + pose.headX;
      var ay = -gazeY * 18 + Math.sin(t * fr.y + ph.y) * 5 + nz * 3.5 + nod + pose.headY + (ch.lookUp || 0);
      var az = lastZ * 1.8 + emoNow.tilt;

      // 被摸完的歪头：慢慢回正，不是一下弹回去
      touchLean += (0 - touchLean) * 0.022;
      touchSquint += (0 - touchSquint) * 0.035;
      az += touchLean * 9;
      var bx = gazeX * 9 + Math.sin(t * fr.body + ph.body) * 4 + pose.bodyX;
      var by = -gazeY * 3.2 + Math.sin(t * fr.body * 0.6) * 2 + (ch.bodyLean || 0);
      var bz = Math.sin(t * fr.body * 0.7 + ph.z) * 2.4;
      var hx = gazeX * 4.0;
      var hz = -gazeX * 1.8;

      // **被晃晕的摆**：脑袋左右画圈、身子跟着晃（dshNear.dizzy 开了才有）
      if (dizzyOn) {
        var dk = Math.min(1, (dizzyUntil - now) / 600);
        ax += Math.sin(t * 9.5) * 9 * dk;
        ay += Math.cos(t * 8.5) * 4 * dk;
        az += Math.sin(t * 7.3) * 10 * dk;
        bx += Math.sin(t * 8.1) * 4 * dk;
      }

      setP("ParamAngleX", ax);
      setP("ParamAngleY", ay);
      setP("ParamAngleZ", az);
      setP("ParamBodyAngleX", bx);
      setP("ParamBodyAngleY", by);
      setP("ParamBodyAngleZ", bz);
      setP("HipAngleX", hx);
      setP("HipAngleZ", hz);

      // 光写 Param* 不够。这类模型（大鱼的 physics3.json 就是）
      // 把 ParamAngle* / ParamBodyAngle* / HipAngle* 全交给物理当**输出**算，
      // 我写进去的值物理一跑就盖掉了 —— 表现是：表情能动、点她会抖，
      // 头和身体一动不动。
      //
      // 物理真正的**输入**是 AngleX / AngleY / AngleZ / BodyAngleX ...，
      // 写这些它才会照着算（写完头发、裙子、身体都会跟着）。模型没有的参数
      // setP 会自己跳过，所以两边一起写是安全的
      setP("AngleX", ax);
      setP("AngleY", ay);
      setP("AngleZ", az);
      // 身体和臀部吃的是 PositionX / PositionY / PositionZ（不是 BodyAngle*）。
      // 直接从模型的 physics3.json 里读出来的对应关系：
      //   PositionX → ParamBodyAngleX、PositionZ → ParamBodyAngleZ、PositionX → HipAngleX
      setP("PositionX", bx);
      setP("PositionY", by);
      setP("PositionZ", bz);

      physEcho = { ax: ax, ay: ay, az: az, bx: bx, by: by, bz: bz, hx: hx, hz: hz };
      setP("ParamEyeBallX", gazeX * 0.95);
      setP("ParamEyeBallY", -gazeY * 0.9 + pose.eyeY);
      setP("ParamBreath", ((Math.sin(t * fr.breath + ph.breath) + 1) / 2) * pose.breath * 1.25);

      // ---- 情绪第二层：文件表情之外再叠一层 ----
      // 脸红：这个模型没有 ParamCheek，是一堆 ParamCheek10/15/…/83，
      // 所以走 blendCheek 统一推，取大不覆盖文件表情
      blendCheek(emoNow.cheek);
      // 嘴角：正值上扬、负值下撇
      setP("ParamMouthForm", emoNow.mouth);
      // 眉毛：抬 / 压，四个参数一起走，单写 LY 会一边高一边低
      if (emoNow.brow !== 0) {
        setP("ParamBrowLY", emoNow.brow);
        setP("ParamBrowRY", emoNow.brow);
        setP("ParamBrowLForm", emoNow.brow * 0.8);
        setP("ParamBrowRForm", emoNow.brow * 0.8);
        setP("ParamBrowLAngle", -emoNow.brow * 0.35);
        setP("ParamBrowRAngle", -emoNow.brow * 0.35);
      }

      // 眨眼。被摸的时候眼睛一起眯起来（touchSquint），情绪的眯眼也乘进来。
      // 三条是乘的关系：谁都不盖掉谁，困 + 被摸 + 正在眨眼 能叠在一起
      var squint = (1 - touchSquint * 0.55) * (1 - emoNow.squint * 0.62);
      if (now > nextBlink && !blinkDur) {
        blinkDur = rnd(90, 150);
        blinkStart = now;
        blinkDouble = Math.random() < 0.28;
      }
      if (blinkDur) {
        var p = (now - blinkStart) / blinkDur;
        if (p >= 1) {
          blinkDur = 0;
          setP("ParamEyeLOpen", pose.eyeOpen * squint);
          setP("ParamEyeROpen", pose.eyeOpen * squint);
          nextBlink = now + (blinkDouble ? rnd(120, 220) : rnd(2400, 6400));
        } else {
          var o = (1 - Math.sin(Math.min(1, p) * Math.PI)) * Math.max(0.02, pose.eyeOpen);
          setP("ParamEyeLOpen", o * squint);
          setP("ParamEyeROpen", o * squint);
        }
      } else {
        // 不眨眼的时候也得每帧写一次：眯眼是靠这个值叠出来的，
        // 只在眨眼那两帧写的话，被摸完眼睛一直是睁着的
        setP("ParamEyeLOpen", pose.eyeOpen * squint);
        setP("ParamEyeROpen", pose.eyeOpen * squint);
      }

      // 缎带 / 马尾带动静（小鱼专有参数，没有就跳过）。
      //
      // 摆幅跟状态走（`STATES[..].hair`）：想事情的时候人是静的，头发几乎不动；
      // 报完了松一口气，头发晃得多一点。所有状态都用一个 1.0 的话，
      // 不管她"在干嘛"头发都一个节奏，看着就是一段循环动画在自转
      var swayV = Math.sin(t * 0.55) * 1.2 * hairNow;
      setP("ribbonX1", swayV);
      setP("ribbonX2", swayV * 1.35);
      setP("ribbonX3", swayV * 1.6);
      setP("ribbonY1", Math.sin(t * 1.35) * 1.8 * hairNow);
      setP("ribbonY2", Math.sin(t * 1.35 + 0.4) * 2.0 * hairNow);
      setP("LRibbonX1", swayV * 0.9);
      setP("RRibbonX1", swayV * 0.9);
      setP("ShortPonytailX1", swayV * 0.85);
      setP("ShortPonytailX2", swayV * 1.1);
      setP("ShortPonytailY", Math.sin(t * 1.05) * 1.4 * hairNow);

      // 动作残留回收放最后：这一帧该写的都写完了，再把动作留下的尾巴收掉
      recycleTick();
    }

    // 位置、隐藏部件、随机小动作——不碰参数，放物理之后没关系
    function tick() {
      // 一帧只跑一次。物理之后的补写（跟手能不能动全靠它）不能只挂在
      // beforeModelUpdate 上 —— 那个事件要是不发，参数就白写了，而且外面一点看不出来。
      // 现在物理包装里调一次，beforeModelUpdate 再喊一次也会被这里挡掉
      if (tickedFrame === frameSeq) return;
      tickedFrame = frameSeq;
      HOOK.tickCalls++;
      if (!model || !core) return;
      var now = performance.now();

      // 物理刚才把 ParamAngle* / HipAngle* 覆盖掉了（这两个模型把它们声明成输出），
      // 在这里补回去，模型这一帧才算真的转头
      if (physEcho) {
        setP("ParamAngleX", physEcho.ax);
        setP("ParamAngleY", physEcho.ay);
        setP("ParamAngleZ", physEcho.az);
        setP("ParamBodyAngleX", physEcho.bx);
        setP("ParamBodyAngleY", physEcho.by);
        setP("ParamBodyAngleZ", physEcho.bz);
        setP("HipAngleX", physEcho.hx);
        setP("HipAngleZ", physEcho.hz);
      }

      if (hiddenParts.length) applyHiddenParts();

      // 跟手的重心偏移只作用在模型位置，别整只扭
      // 模型每帧会重算部件透明度，隐藏得隔一会儿重新压一次，否则一会儿又冒出来
      if (hiddenParts.length && now - lastHideAt > 120) {
        lastHideAt = now;
        applyHiddenParts();
      }

      var lean = gazeX * Math.min(8, window.innerWidth * 0.010);
      model.position.x = baseX + lean;
      // 「被戳到」的那一下下沉。**只在点的时候发生，摸的时候不要。**
      //
      // `touchedAt` 是 `react()`（点）和 `beginStroke()`（摸）都会设的，
      // 但摸是一整段持续的：要是照着 `dip < 200` 算，每揉一下就重设一次，
      // 模型就在「下沉 3pt → 弹回 → 再下沉」之间以揉的频率抖。
      // 摸的时候改成按开始时间做一次缓慢的呼吸式位移，不跟着手指频率跳
      if (stroke.on && stroke.part === "head") {
        // 摸着的时候轻轻按下去一点，然后停在那儿 —— 像手压在她头上
        var holdFor = now - stroke.startedAt;
        var press = Math.min(1, holdFor / 260);
        model.position.y = baseY + press * 1.6;
      } else {
        var dip = now - touchedAt;
        model.position.y = baseY - (dip < 200 ? (1 - dip / 200) * 3 : 0);
      }

      // 隔一阵随机播个自带动作，光靠参数微动不够看。
      // 优先级压到 IDLE：随机小动作不许把用户戳出来的动作打断
      if (cfg.idleAnim && now > nextIdleMotion && currentState === "idle") {
        nextIdleMotion = now + rnd(15000, 30000);
        var pool = motions.filter(function (m) { return String(m).toLowerCase() !== "idle"; });
        if (pool.length) {
          var gp = pool[Math.floor(Math.random() * pool.length)];
          try {
            if (typeof model.startRandomMotion === "function") model.startRandomMotion(gp, 1);
            else model.motion(gp);
          } catch (e) {}
        }
      }

      // 存一份「这一帧真正画出去的值」。帧与帧之间引擎会把参数恢复成保存值，
      // 外面 probe 在帧间隙读模型，读到的常常是 0 —— 看着像没写进去，其实是读早了
      var snap = HOOK.last || (HOOK.last = {});
      for (var pi = 0; pi < PROBE_NAMES.length; pi++) {
        var pn = PROBE_NAMES[pi], ph2 = HANDLES[pn];
        if (ph2 === null || ph2 === undefined) { snap[pn] = null; continue; }
        try { snap[pn] = Math.round(core.getParameterValueByIndex(ph2) * 100) / 100; }
        catch (e) { snap[pn] = "err"; }
      }
      HOOK.last = snap;
    }
    // 钩子：物理之前叠参数，物理之后补写被物理覆盖的头部参数 + 收位置
    var wired = false;
    try {
      var im = model.internalModel;
      if (im.physics && typeof im.physics.evaluate === "function") {
        var origEval = im.physics.evaluate.bind(im.physics);
        im.physics.evaluate = function (m, dt) {
          frameSeq++;
          try { tickPose(); } catch (e) { hookErr("tickPose", e); }
          var r = origEval(m, dt);
          // 物理跑完：这类模型把 ParamAngle* / HipAngle* 声明成物理**输出**，
          // 刚写进去的值被覆盖了。补写必须紧跟在物理后面、渲染之前 ——
          // 只挂在 beforeModelUpdate 上的话，那个事件一不发，头就不转，而且没有报错
          try { tick(); } catch (e) { hookErr("tick", e); }
          return r;
        };
        wired = true;
        HOOK.mode = "physics";
      }
    } catch (e) { hookErr("physics-hook", e); }

    // 兜底：拿不到 physics 就退回原来那一条路，参数和位置一起在帧尾补
    if (!wired) {
      var legacy = function () {
        frameSeq++;
        try { tickPose(); } catch (e) { hookErr("tickPose", e); }
        try { tick(); } catch (e) { hookErr("tick", e); }
      };
      var hooked = false;
      try { model.internalModel.on("beforeModelUpdate", legacy); hooked = true; HOOK.mode = "legacy-event"; } catch (e) {}
      if (!hooked) { app.ticker.add(legacy); HOOK.mode = "legacy-ticker"; }
    } else {
      // 幂等，两边都挂上：哪条先跑都行，一帧只补一次
      try { model.internalModel.on("beforeModelUpdate", tick); } catch (e) {}
    }

    // 外面要手动推一帧的时候，两层都得走
    window.__tick = function () {
      frameSeq++;
      try { tickPose(); } catch (e) { hookErr("tickPose", e); }
      try { tick(); } catch (e) { hookErr("tick", e); }
    };
    window.__notifyWord = function () { lastWordAt = performance.now(); };

    // 调试探针：直接把「画上去的参数值」读出来。
    // 光截图对比不算数 —— 待机动画自己也在动，看着有差异就以为跟手成了，
    // 其实全是呼吸和眨眼。要比就比这几个数。
    //
    // 注意读法：CubismModel 的 by-id 接口只认**参数名**，把索引传进去会被当成
    // 「一个从没见过的不存在参数」，另建一个恒 0 的影子槽 —— 之前探针读出来一片 0、
    // 于是把好好的跟手判成「没修好」，就是栽在这儿
    window.__probe = function () {
      var out = {};
      if (HOOK.last) {
        // 优先给「上一帧渲染时用的值」。这是唯一不会被帧间恢复骗到的读数
        Object.keys(HOOK.last).forEach(function (k) { out[k] = HOOK.last[k]; });
      } else {
        PROBE_NAMES.forEach(function (n) {
          var h = HANDLES[n];
          if (h === null || h === undefined) { out[n] = null; return; }
          try { out[n] = Math.round(core.getParameterValueById(n) * 100) / 100; }
          catch (e) { out[n] = "err"; }
        });
      }
      out.gazeTX = Math.round(gazeTX * 100) / 100;
      out.gazeX = Math.round(gazeX * 100) / 100;
      // 钩子自检：跟手不对时先看这两项 —— 挂上了哪条、tickPose 到底跑没跑
      out.hook = HOOK.mode;
      out.poseCalls = HOOK.poseCalls;
      if (HOOK.err) out.hookErr = HOOK.err;
      // 模型位移和「现在是不是在摸」。
      //
      // 摸头抖不抖只能看这个：位置每帧被改一次，抖的表现就是
      // `modelY` 在相邻帧反复上下跳。光看画面看不出是 0.5pt 还是 3pt
      try { out.modelY = Math.round(model.position.y * 100) / 100; } catch (e) { out.modelY = null; }
      out.stroke = stroke.on ? (stroke.part || "?") : false;
      // 情绪第二层现在滑到什么值 —— 「黑脸」就是 annoyed 那组参数（cheek 0.12 / mouth -0.62）
      out.emo = {
        cheek: Math.round(emoNow.cheek * 100) / 100,
        squint: Math.round(emoNow.squint * 100) / 100,
        mouth: Math.round(emoNow.mouth * 100) / 100,
        brow: Math.round(emoNow.brow * 100) / 100
      };
      out.pats = HOOK.pats || 0;
      return out;
    };

    // 把一个模型认的所有参数名吐出来。参数写了、读回来也对，头就是不转 ——
    // 那多半是这个模型的头压根不吃这个参数名。
    // 参数名表在 core 底下的 Live2DCubismCore.Model.parameters.ids
    window.__params = function () {
      try {
        var m2 = (typeof core.getModel === "function") ? core.getModel() : null;
        var ids = (m2 && m2.parameters && m2.parameters.ids) || [];
        return Array.prototype.slice.call(ids);
      } catch (e) { return ["ERR:" + e.message]; }
    };

    // 地址带 ?debug=1 就在左上角挂一行读数。
    // 手机上光看「她动不动」分不清是跟手坏了还是待机动画，看数字最直接：
    // 手指划的时候 gaze 那一列应该跟着变，不变就是触摸没进到 JS 里
    if (location.search.indexOf("debug=1") >= 0) {
      var dbg = document.createElement("div");
      dbg.style.cssText = "position:fixed;left:8px;top:8px;z-index:99;pointer-events:none;" +
        "font:11px/1.4 ui-monospace,Menlo,monospace;color:#123;background:rgba(255,255,255,.85);" +
        "padding:5px 7px;border-radius:7px;white-space:pre";
      document.body.appendChild(dbg);
      setInterval(function () {
        var p = window.__probe();
        dbg.textContent = "gaze " + p.gazeTX +
          "\nAngleX " + p.AngleX +
          "\nBody " + p.ParamBodyAngleX;
      }, 150);
    }
  }

  /* ---------- 启动 ---------- */
  makeApp();
  bindInput();
  load();

  /* ---------- 对外接口 ---------- */
  var api = {
    // TTS 口型联动：朗读时张嘴（原生在 NearSpeaker 开始/结束念时调）
    tts: function (on) { ttsTalking = !!on; return true; },
    emotion: function (tag) { return setEmotion(tag); },
    expression: function (name) { return setExpr(name); },
    state: function (name) { setState(name || "idle"); return true; },
    motion: function (name) {
      try { model.motion(name || idleGroup); return true; } catch (e) { return false; }
    },
    face: function (on) {
      faceMode = on === true;
      try { document.body.classList.toggle("face", faceMode); } catch (e) {}
      fit();
      // 这一步立即算没有意义：宽高还在 SwiftUI 的弹簧动画里，读到的是中间某一帧。
      // 等它落定再补几次，圆圈模式的取景才对得上
      [120, 420, 900].forEach(function (d) { setTimeout(fit, d); });
      return true;
    },
    setConfig: function (obj) {
      obj = obj || {};
      if (obj.scale != null) cfg.scale = +obj.scale;
      if (obj.offsetY != null) cfg.offsetY = +obj.offsetY;
      if (obj.opacity != null) cfg.opacity = +obj.opacity;
      if (obj.followFinger != null) cfg.followFinger = !!obj.followFinger;
      if (obj.nativeGaze != null) cfg.nativeGaze = !!obj.nativeGaze;
      if (obj.nativeTap != null) cfg.nativeTap = !!obj.nativeTap;
      if (obj.idleAnim != null) cfg.idleAnim = !!obj.idleAnim;
      if (obj.recycleParams != null) cfg.recycleParams = !!obj.recycleParams;
      if (Object.prototype.toString.call(obj.hideParts) === "[object Array]") {
        hiddenParts = obj.hideParts.slice();
        applyHiddenParts();
      }
      if (obj.faceCenter != null) faceOverride.center = +obj.faceCenter;
      if (obj.faceZoom != null) faceOverride.zoom = +obj.faceZoom;
      fit();
      return true;
    },
    gaze: function (x, y) {
      // 原生传进来的是 0..1000 的归一化坐标
      if (!cfg.followFinger) return true;
      gazeTX = Math.max(-1, Math.min(1, (x / 500) - 1));
      gazeTY = Math.max(-1, Math.min(1, (y / 500) - 1));
      lastMove = performance.now();
      return true;
    },
    // **陀螺仪倾角**（NearMotion.swift 30fps 推）：x/y 是 -1..1，跟 gaze 各自独立走
    // 同一套 gazeTX/gazeTY —— 手机往哪边歪，她的视线就往哪边偏
    tilt: function (x, y) {
      gazeTX = Math.max(-1, Math.min(1, +x || 0));
      gazeTY = Math.max(-1, Math.min(1, +y || 0));
      lastMove = performance.now();
      return true;
    },
    // **被晃晕了**：晕 sec 秒（表情换「晕晕」+ 脑袋画圈晃），到点自己恢复
    // 只还记得住「晕之前那张脸」——期间情绪被别的调用改过就不抢回来
    dizzy: function (sec) {
      var d = sec == null ? 3 : Math.max(0.5, Math.min(8, +sec || 3));
      dizzyBackTag = (lastMoodTag && lastMoodTag !== "dizzy") ? lastMoodTag : "neutral";
      dizzyUntil = performance.now() + d * 1000;
      dizzyOn = true;
      setEmotion("dizzy");
      return true;
    },
    // 摸她：带表情和自动收回，跟手不算
    pat: function (part) {
      react(part === "body" ? "body" : "head");
      return true;
    },
    // 现在是什么状态。调试台和原生拿它核对「推过去的那个状态到底生没生效」
    current: function () {
      return { state: currentState, hair: Math.round(hairNow * 100) / 100, since: lastStateAt };
    },
    // 调姿态。这六个值原来是 states 表里写死的，想改只能动源码重打包；
    // 有了这个口子，调试台和以后的「表情联动」都能实时推。
    // 只覆盖传进来的键，没传的保持滑到目标值，不会把别的轴带偏。
    pose: function (obj) {
      obj = obj || {};
      ["headX", "headY", "bodyX", "eyeY", "eyeOpen", "breath"].forEach(function (k) {
        var v = obj[k];
        if (v != null && isFinite(+v)) poseTo[k] = +v;
      });
      return true;
    },
    // 读当前**已经滑到**的值（不是目标值），调试台拿它回填滑杆
    readPose: function () {
      return {
        headX: Math.round(pose.headX * 100) / 100,
        headY: Math.round(pose.headY * 100) / 100,
        bodyX: Math.round(pose.bodyX * 100) / 100,
        eyeY: Math.round(pose.eyeY * 100) / 100,
        eyeOpen: Math.round(pose.eyeOpen * 100) / 100,
        breath: Math.round(pose.breath * 100) / 100
      };
    },
    // 有哪些状态可以切，在调试台里铺成一排按钮
    states: function () { return Object.keys(STATES); },
    // 钩子挂在哪儿、tick 跑没跑 —— 头不转的时候先看这两个
    hook: function () {
      return {
        mode: HOOK.mode, poseCalls: HOOK.poseCalls, writeFails: HOOK.writeFails,
        custom: HOOK.custom,                       // 自定义参数个数（回收只碰这些）
        recycle: RECYCLE ? RECYCLE.t : -1,         // -1 = 没在回收
        pats: HOOK.pats || 0,                      // react() 被调过几次
        lastPat: HOOK.lastPat || null,             // 最后一次摸的是哪儿、第几下了
        err: HOOK.err || null
      };
    },
    // 手动触发一次回收，调试用
    recycleNow: function () { startRecycle(); return !!RECYCLE; },
    word: function () { try { window.__notifyWord && window.__notifyWord(); } catch (e) {} return true; },
    setCharacter: function (id) {
      var next = window.CHARACTERS[id];
      if (!next || next.id === ch.id) return false;
      try {
        next.tapMotion; // 存在性检查
        ch = window.pickCharacter(id);
        location.search = "?c=" + encodeURIComponent(id);
        return true;
      } catch (e) { return false; }
    },
    reset: function () { setState("idle"); setExpr(null); fit(); return true; },
    expressions: function () { return exprs.slice(); },
    motions: function () { return motions.slice(); },
    character: function () { return ch.id; },
    isReady: function () { return ready; }
  };

  Object.defineProperty(window, "dshNear", {
    value: api, writable: false, enumerable: false, configurable: true
  });
})();
