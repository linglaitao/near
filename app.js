/* dsh-near · Live2D 页
   两个角色：大鱼（立绘）/ 小鱼（桌宠 Q 版）
   会跟手、会被摸、会按状态换表情。
   授权：CC BY-NC-SA 4.0 — 上善无形 / ZipZipPipe / 氵六青 */

const V = new URL(import.meta.url).searchParams.get("v") || String(Date.now());
// 动态 import 带版本号，免得浏览器拿旧的 characters.js
const { pickCharacter, otherCharacter } = await import(`./characters.js?v=${V}`);

const ch = pickCharacter();

const MOTIONS = (ch.motions && ch.motions.length ? ch.motions : ["idle"]).slice();
const EXTRA_MOTIONS = MOTIONS.filter((m) => String(m).toLowerCase() !== "idle");

/* 情绪 → 表情候选。找不到就跳过，不报错。 */
const EMOTION = {
  happy: ["开心兴奋", "开心", "调皮", "星星眼", "爱心眼"],
  shy: ["脸红", "害羞", "呆呆眼"],
  annoyed: ["生气", "鼓脸", "黑脸"],
  love: ["爱心眼", "脸红"],
  sad: ["悲伤", "哭", "流泪", "委屈"],
  sleepy: ["闭眼口水", "困", "睡着", "流冷汗", "流泪"],
  thinking: ["圈圈眼", "晕晕", "呆呆眼", "前倾", "问号"],
  writing: ["屑屑眼", "黑框眼镜", "前倾", "调皮", "单边马尾", "圆眼镜"],
  surprised: ["感叹号", "问号", "晕晕", "＞＜", "圈圈眼", "流冷汗"],
  neutral: [],
};

const errBox = document.getElementById("err");
function fail(msg) {
  errBox.style.display = "block";
  errBox.textContent += msg + "\n";
  console.error(msg);
}
window.addEventListener("error", (e) => fail("JS 报错: " + e.message));
window.addEventListener("unhandledrejection", (e) => fail("Promise 拒绝: " + (e.reason?.message || e.reason)));

document.getElementById("who").textContent = ch.name;
document.documentElement.style.setProperty("--face-zoom", String(ch.faceZoom));
document.documentElement.style.setProperty("--face-origin", ch.faceOrigin);

(async function main() {
  if (!window.PIXI) return fail("pixi.min.js 没加载上");
  if (!window.Live2DCubismCore) return fail("live2dcubismcore.min.js 没加载上");
  if (!PIXI.live2d) return fail("cubism4.min.js 没加载上");

  const app = new PIXI.Application({
    resizeTo: window,
    antialias: true,
    preserveDrawingBuffer: true,
    backgroundAlpha: 0,
    resolution: Math.min(window.devicePixelRatio || 1, 2),
    autoDensity: true,
  });
  document.getElementById("stage").appendChild(app.view);

  let model;
  try {
    model = await PIXI.live2d.Live2DModel.from(ch.model, { autoInteract: false });
  } catch (e) {
    return fail(`${ch.name} 的模型没加载上：${ch.model}\n${e?.message || e}`);
  }
  app.stage.addChild(model);

  let baseScale = 1, baseX = 0, baseY = 0;
  const fit = () => {
    const w = window.innerWidth;
    const h = window.innerHeight;
    // 画布跟着视口走：手机上 DPR 高，首帧尺寸常常对不上
    if (app.renderer.width !== Math.round(w * app.renderer.resolution) ||
        app.renderer.height !== Math.round(h * app.renderer.resolution)) {
      app.renderer.resize(w, h);
    }
    model.scale.set(1);
    const b = model.getLocalBounds();
    if (!b.width || !b.height) return;
    const s = Math.min(w / b.width, h / b.height) * ch.scale;
    model.scale.set(s);
    model.pivot.set(b.x + b.width / 2, b.y + b.height / 2);
    model.position.set(w / 2, h / 2 + h * ch.offsetY);
    baseScale = s;
    baseX = model.position.x;
    baseY = model.position.y;
  };
  fit();
  // 布局前几帧尺寸会变，多对几次
  let fits = 0;
  const fitTimer = setInterval(() => {
    fit();
    if (++fits >= 8) clearInterval(fitTimer);
  }, 250);
  window.addEventListener("resize", () => { app.resize?.(); fit(); });

  // 隐藏模型里几块不该露面的部件（比如大鱼的黑鼻子）
  const hiddenParts = ch.hideParts || [];
  const hideParts = () => {
    for (const id of hiddenParts) {
      try { model.internalModel.coreModel.setPartOpacityById(id, 0); } catch {}
    }
  };
  hideParts();

  const mm = model.internalModel.motionManager;
  const em = mm.expressionManager;
  const exprs = (em?.definitions || []).map((d) => String(d.Name || d.name || "").replace(/\.exp3$/, "")).filter(Boolean);
  const hasExpr = (n) => !!n && exprs.some((e) => e === n || e.includes(n));

  // 大鱼的组叫 Idle（大写），小鱼的叫 idle，按实际名字来
  const idleGroup = MOTIONS.find((m) => String(m).toLowerCase() === "idle") || MOTIONS[0];
  if (mm.groups) mm.groups.idle = idleGroup;
  model.motion(idleGroup).catch(() => {});

  /* ---------- 表情 ---------- */
  function setExpr(name) {
    if (!name) {
      try { em?.resetExpression?.(); } catch {}
      return true;
    }
    const hit = exprs.find((e) => e === name) || exprs.find((e) => e.includes(String(name)));
    if (!hit) return false;
    try { model.expression(hit); } catch { return false; }
    flash("表情 · " + hit);
    return true;
  }

  function setEmotion(tag) {
    const list = EMOTION[tag];
    if (!list) return setExpr(tag);           // 直接传表情名也认
    if (!list.length) { setExpr(null); return true; }
    const pick = list.find(hasExpr);
    if (!pick) return false;
    return setExpr(pick);
  }

  /* ---------- 参数 ---------- */
  const core = model.internalModel.coreModel;
  const setP = (id, v) => { try { core.setParameterValueById(id, v); } catch {} };
  const t0 = performance.now();

  /* 视线：指针位置 → 头/身/眼球 */
  let gazeTX = 0, gazeTY = 0, gazeX = 0, gazeY = 0, lastMove = 0;
  const pointAt = (clientX, clientY) => {
    const r = app.view.getBoundingClientRect();
    gazeTX = Math.max(-1, Math.min(1, ((clientX - r.left) / r.width) * 2 - 1));
    gazeTY = Math.max(-1, Math.min(1, ((clientY - r.top) / r.height) * 2 - 1));
    lastMove = performance.now();
  };
  window.addEventListener("pointermove", (e) => pointAt(e.clientX, e.clientY), { passive: true });
  window.addEventListener("mousemove", (e) => pointAt(e.clientX, e.clientY), { passive: true });
  // 手机上 Safari 会把触摸当滚动，必须先阻止默认行为，指针才跟得上
  const onTouch = (e) => {
    // 只有摸在角色区域才吃掉手势，按钮得能点
    const inStage = e.target && e.target.closest ? !!e.target.closest("#stage") : false;
    const t = e.touches[0] || e.changedTouches[0];
    if (!t) return;
    if (inStage) {
      if (e.cancelable) e.preventDefault();
      pointAt(t.clientX, t.clientY);
    }
  };
  document.addEventListener("touchstart", onTouch, { passive: false });
  document.addEventListener("touchmove", onTouch, { passive: false });

  /* 摸她：短暂的「被碰到」反应 */
  let touchedAt = 0, moodExpr = null;
  /* 摸头 = 害羞，摸身子 = 调皮。别乱给反应。 */
  const firstExpr = (list) => list.find(hasExpr) || null;

  /* 摸多了会烦：短时间里连续被碰三次以上，就给她脸色看 */
  let touchCount = 0, touchWindow = 0;
  const bumpTouch = () => {
    const now = performance.now();
    if (now - touchWindow > 6000) { touchCount = 0; touchWindow = now; }
    touchCount++;
    return touchCount;
  };

  const reactHead = () => {
    touchedAt = performance.now();
    if (bumpTouch() >= 4) {
      const angry = firstExpr(["黑脸", "生气", "＞＜"]);
      if (angry) setExpr(angry);
      flash("别摸啦");
      return;
    }
    const shy = firstExpr(["脸红", "害羞", "＞＜", "爱心眼"]);
    if (shy) setExpr(shy);
    flash("摸头");
  };

  const reactBody = () => {
    touchedAt = performance.now();
    if (bumpTouch() >= 4) {
      const angry = firstExpr(["黑脸", "生气", "＞＜"]);
      if (angry) setExpr(angry);
      flash("戳烦了");
      return;
    }
    const pick = firstExpr(["调皮", "开心兴奋", "＞＜", "黑脸"]);
    if (pick) setExpr(pick);
    if (Math.random() < 0.35) {
      const g = EXTRA_MOTIONS[Math.floor(Math.random() * EXTRA_MOTIONS.length)] || MOTIONS[0];
      model.motion(g).catch(() => {});
    }
    flash("戳一下");
  };

  model.interactive = true;
  model.buttonMode = true;

  // 有 HitAreas 的模型走 hit；大肥鱼没定义 HitAreas，就按坐标分头身
  const hasHitAreas = (model.internalModel.settings?.hitAreas?.length ?? 0) > 0;
  if (hasHitAreas) {
    model.on("hit", (areas) => {
      const list = Array.isArray(areas) ? areas : [];
      if (list.some((a) => String(a).toLowerCase().includes("head"))) reactHead();
      else reactBody();
    });
  }
  /* 点空白不算点她：直接读那块像素的 alpha，透明就忽略 */
  const hitSolid = (clientX, clientY) => {
    try {
      const rect = app.view.getBoundingClientRect();
      const gl = app.renderer.gl;
      const dpr = app.renderer.resolution || 1;
      const px = Math.round((clientX - rect.left) * dpr);
      const py = Math.round((clientY - rect.top) * dpr);
      const buf = new Uint8Array(4);
      gl.readPixels(px, gl.drawingBufferHeight - py, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, buf);
      return buf[3] > 24;
    } catch { return true; }
  };

  model.on("pointerdown", (e) => {
    if (hasHitAreas) return;
    const g = e.data.global;
    if (!hitSolid(g.x, g.y)) return;          // 点在空气里，没反应
    try {
      const local = e.data.getLocalPosition(model);
      const b = model.getLocalBounds();
      const rel = (local.y - b.y) / Math.max(1, b.height);
      if (rel < 0.24) reactHead(); else reactBody();
    } catch { reactBody(); }
  });

  /* 跟手 + 活气：交给引擎自己的 focus / breath，只做平滑和偶发小动作 */
  const focusCtl = model.internalModel.focusController;
  let glanceTX = 0, glanceTY = 0, glanceUntil = 0, nextGlance = performance.now() + 3000;

  /* 每条参数自己的周期和相位，别让它们一起晃 */
  const rnd = (a, b) => a + Math.random() * (b - a);
  const TWO_PI = Math.PI * 2;
  const ph = { breath: rnd(0, TWO_PI), x: rnd(0, TWO_PI), y: rnd(0, TWO_PI), z: rnd(0, TWO_PI), body: rnd(0, TWO_PI) };
  const fr = {
    breath: TWO_PI / rnd(2.8, 4.2),
    x: TWO_PI / rnd(6.5, 9.0),
    y: TWO_PI / rnd(8.0, 11.0),
    z: TWO_PI / rnd(10.0, 15.0),
    body: TWO_PI / rnd(12.0, 18.0),
  };
  /* 慢速随机游走，比纯正弦有生气 */
  let nz = 0, nzTarget = 0, nzNext = 0;

  /* 接管眨眼：引擎那套太规律 */
  try { model.internalModel.eyeBlink = undefined; } catch {}
  let nextBlink = performance.now() + rnd(1800, 4200);
  let blinkStart = 0, blinkDur = 0, blinkDouble = false;

  /* 她在听你：任何输入都算“被听到” */
  let heardAt = 0;
  const notice = () => { heardAt = performance.now(); };
  // 只有你真的在打字才算“在听”，点她不算，不然每次摸她都点头
  ["keydown", "input"].forEach((ev) =>
    document.addEventListener(ev, notice, { passive: true }));

  let lastZ = 0;
  const getAngleZ = () => lastZ;
  const sway = () => {
    const now = performance.now();
    if (hiddenParts.length) hideParts();
    if (now - lastMove > 6000) { gazeTX *= 0.97; gazeTY *= 0.97; }

    // 没人动的时候自己东看西看，别像立牌
    if (now > nextGlance) {
      glanceTX = (Math.random() - 0.5) * 1.2;
      glanceTY = (Math.random() - 0.5) * 0.7;
      glanceUntil = now + 900 + Math.random() * 700;
      nextGlance = now + 2600 + Math.random() * 3800;
    }
    const extra = now < glanceUntil ? 1 : 0;

    const tx = Math.max(-1, Math.min(1, gazeTX + glanceTX * extra * 0.35));
    const ty = Math.max(-1, Math.min(1, gazeTY + glanceTY * extra * 0.35));
    gazeX += (tx - gazeX) * 0.07;
    gazeY += (ty - gazeY) * 0.07;

    setP("ParamEyeBallX", gazeX * 0.95);
    // 探身 + 极小整体侧转：只为了让脖子那点角度看着像在跟，重心不飘
    const lean = gazeX * Math.min(8, window.innerWidth * 0.010);
    model.position.x = baseX + lean;
    model.position.y = baseY - Math.abs(gazeX) * 2;
    // 头自己会转，就不整只扭了
    setP("ParamEyeBallY", -gazeY * 0.95);

    // 呼吸
    const t = now / 1000;
    setP("ParamBreath", (Math.sin(t * fr.breath + ph.breath) + 1) / 2);

    // 噪声：每 1.2~2.4 秒换一个目标，慢慢漂过去
    if (now > nzNext) { nzTarget = rnd(-1, 1); nzNext = now + rnd(1200, 2400); }
    nz += (nzTarget - nz) * 0.012;

    // 头和身体各自晃，别同步
    lastZ = gazeX * -3 + Math.sin(t * fr.z + ph.z) * 1.0;
    setP("ParamAngleX", gazeX * 30 + Math.sin(t * fr.x + ph.x) * 1.6 + nz * 1.2);
    setP("ParamAngleY", -gazeY * 20 + Math.sin(t * fr.y + ph.y) * 1.8 + nz * 1.4);
    setP("ParamAngleZ", lastZ);
    setP("ParamBodyAngleX", gazeX * 11 + Math.sin(t * fr.body + ph.body) * 1.0);
    setP("ParamBodyAngleY", -gazeY * 3.5);
    setP("HipAngleX", gazeX * 4.5);
    setP("HipAngleZ", -gazeX * 2 + Math.sin(t * fr.body * 0.6 + ph.body) * 0.8);
    // 不整只转：只让头动，最多加一点点重心偏移，不然像陀螺
    setP("ParamBodyAngleZ", Math.sin(t * fr.body * 0.7 + ph.z) * 0.5);

    // 你在打字/点她，她点头回应
    const heard = now - heardAt;
    if (heard < 1400) {
      const k = 1 - heard / 1400;
      setP("ParamAngleY", -gazeY * 18 - Math.sin(heard / 1000 * Math.PI * 6) * 3.2 * k);
    }

    // 眨眼：自己控制，偶尔连眨两下
    if (now > nextBlink && !blinkDur) {
      blinkDur = rnd(90, 150);
      blinkStart = now;
      blinkDouble = Math.random() < 0.28;
    }
    if (blinkDur) {
      const p = (now - blinkStart) / blinkDur;
      if (p >= 1) {
        blinkDur = 0;
        setP("ParamEyeLOpen", 1); setP("ParamEyeROpen", 1);
        nextBlink = now + (blinkDouble ? rnd(120, 220) : rnd(2200, 6200));
      } else {
        const open = 1 - Math.sin(Math.min(1, p) * Math.PI);
        setP("ParamEyeLOpen", open); setP("ParamEyeROpen", open);
      }
    }

    // 被摸一下：轻轻一沉
    const dt = now - touchedAt;
    if (dt < 200) {
      const k = 1 - dt / 200;
      model.position.y = baseY - 3 * k;
    } else if (model.position.y !== baseY) {
      model.position.y = baseY;
    }
  };

  // beforeModelUpdate 是唯一赶得上这一帧渲染的钩子；ticker 里写只会留到下一帧再被覆盖
  let hookedSway = false;
  try { model.internalModel.on("beforeModelUpdate", sway); hookedSway = true; } catch {}
  if (!hookedSway) app.ticker.add(sway);

  /* ---------- 状态 ---------- */
  let stateTimer = null;
  function setState(name) {
    clearInterval(stateTimer);
    if (!name || name === "idle") {
      setEmotion("neutral");
      model.motion(idleGroup).catch(() => {});
      return;
    }
    setEmotion(name);                       // thinking / writing 都在 EMOTION 里
    if (name === "thinking") {
      model.motion(idleGroup).catch(() => {});
    }
    if (name === "writing") {
      // 写入：头微微低下去，配上极小的手部晃动，别抢 focus
      let k = 0;
      stateTimer = setInterval(() => {
        k++;
        setP("ParamBodyAngleZ", Math.sin(k / 5) * 0.8);
        setP("ParamAngleZ", Math.sin(k / 7) * 1.2);
      }, 120);
    }
  }

  /* ---------- 提示条 ---------- */
  const tip = document.getElementById("tip");
  function flash(text) {
    tip.textContent = text;
    tip.style.opacity = "1";
    clearTimeout(flash._t);
    flash._t = setTimeout(() => {
      tip.textContent = `点她试试 · ${ch.call}说了算`;
      tip.style.opacity = ".6";
    }, 1400);
  }
  tip.textContent = `点她试试 · ${ch.call}说了算`;

  /* ---------- 按钮 ---------- */
  document.getElementById("btn-face").onclick = () => document.body.classList.toggle("face");
  let tapTimer = null;
  const playTapMotion = () => {
    const t = ch.tapMotion;
    if (t) {
      clearTimeout(tapTimer);
      model.motion(t.group, t.enter).catch(() => {});
      tapTimer = setTimeout(() => {
        model.motion(t.group, t.exit).catch(() => {});
      }, t.hold);
      flash("动作 · 举手");
      return true;
    }
    const pool = EXTRA_MOTIONS.length ? EXTRA_MOTIONS : MOTIONS;
    const g = pool[Math.floor(Math.random() * pool.length)];
    if (!g) return false;
    model.motion(g).catch(() => {});
    flash("动作 · " + g);
    return true;
  };

  document.getElementById("btn-motion").onclick = () => {
    if (!playTapMotion()) flash("这模型只有待机动作");
  };
  document.getElementById("btn-expr").onclick = () => {
    if (!exprs.length) return flash("这版模型没有表情");
    const next = exprs[Math.floor(Math.random() * exprs.length)];
    setExpr(next);
  };
  document.getElementById("btn-swap").onclick = () => {
    location.search = `?c=${otherCharacter(ch.id).id}`;
  };
  document.getElementById("btn-reset").onclick = () => {
    document.body.classList.remove("face");
    setState("idle");
    fit();
    flash("复位");
  };

  /* ---------- 对外接口 ---------- */
  const api = {
    expression: setExpr,                     // 精确表情名
    emotion: setEmotion,                     // happy/shy/annoyed/love/sad/sleepy/thinking/writing/surprised/neutral
    state: setState,                         // 同一套状态机，带循环
    motion(name) { try { model.motion(name || "idle"); return true; } catch { return false; } },
    face(on) { document.body.classList.toggle("face", on !== false); },
    status(text) {
      const el = document.getElementById("who");
      el.textContent = text ? `${ch.name} · ${text}` : ch.name;
    },
    expressions: () => exprs.slice(),
    motions: () => MOTIONS.slice(),
    character: () => ch.id,
    ready: true,
  };
  // 挂成不可枚举，免得宿主读页面时被函数绊住
  Object.defineProperty(window, "dshNear", { value: api, writable: false, enumerable: false, configurable: true });
  Object.defineProperty(window, "__m", { value: model, writable: true, enumerable: false, configurable: true });
  console.log(`${ch.name} 就绪`, "表情", exprs.length, "个");
})();
