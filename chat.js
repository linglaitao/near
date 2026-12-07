/* 聊天页 · 浅色（照鱼袋那套）
   大形态 = 角色铺在顶部内容区，白底渐变收边
   小形态 = 标题右边一个圆头像 */

const V = new URL(import.meta.url).searchParams.get("v") || String(Date.now());
const { pickCharacter } = await import(`./characters.js?v=${V}`);

const ch = pickCharacter();
const stageEl = document.getElementById("stage");
const wrapEl = document.getElementById("stage-wrap");

const app = new PIXI.Application({
  resizeTo: stageEl, antialias: true, preserveDrawingBuffer: true,
  backgroundAlpha: 0, resolution: Math.min(devicePixelRatio || 1, 2), autoDensity: true,
});
stageEl.appendChild(app.view);

const model = await PIXI.live2d.Live2DModel.from(ch.model, { autoInteract: false });
app.stage.addChild(model);

const core = model.internalModel.coreModel;
window.__m = model;
const setP = (id, v) => { try { core.setParameterValueById(id, v); } catch {} };
const hiddenParts = ch.hideParts || [];
const hideParts = () => { for (const id of hiddenParts) { try { core.setPartOpacityById(id, 0); } catch {} } };
hideParts();

let baseScale = 1;
const isSmall = () => document.body.classList.contains("small");

/* 两种形态的布局：直接写内联样式，省得和 CSS 权重打架 */
function applyLayout() {
  const el = wrapEl;
  const nv = document.getElementById("nav");
  if (isSmall()) {
    // 用 transform 定位，不受任何 left/top 规则干扰
    Object.assign(el.style, {
      position: "fixed", top: "0", left: "0", right: "auto", bottom: "auto",
      margin: "0", width: "132px", height: "132px",
      transform: "translate(calc(50vw - 66px), calc(64px + env(safe-area-inset-top, 0px)))",
      borderRadius: "50%", overflow: "hidden", zIndex: "40",
      border: "1px solid #EDEFF2", background: "#EAF0F6",
      boxShadow: "0 6px 22px rgba(30,60,90,.10)",
      maskImage: "none", webkitMaskImage: "none",
    });
    if (nv) nv.style.background = "transparent";
    const nm = document.getElementById("her-name");
    if (nm) Object.assign(nm.style, {
      position: "fixed", top: "0", left: "0", margin: "0",
      transform: "translate(calc(50vw - 50%), calc(64px + 132px + 14px + env(safe-area-inset-top, 0px)))",
    });
  } else {
    Object.assign(el.style, {
      position: "fixed", top: "calc(52px + env(safe-area-inset-top, 0px))",
      left: "0", right: "0", bottom: "auto", margin: "0",
      width: "auto", height: "44vh", transform: "none",
      borderRadius: "0", overflow: "hidden", zIndex: "0",
      border: "none", background: "transparent", boxShadow: "none",
      maskImage: "linear-gradient(#000 62%, transparent 100%)",
      webkitMaskImage: "linear-gradient(#000 62%, transparent 100%)",
    });
    if (nv) nv.style.background = "";
    const nm = document.getElementById("her-name");
    if (nm) { nm.style.transform = ""; nm.style.position = ""; nm.style.top = ""; nm.style.left = ""; }
  }
}
applyLayout();

function fit() {
  // 小形态固定 132：过渡动画期间量到的还是旧高度，会把模型放大得只剩头顶
  const w = isSmall() ? 132 : (wrapEl.clientWidth || window.innerWidth);
  const h = isSmall() ? 132 : (wrapEl.clientHeight || window.innerHeight);
  // 宽高都要对：只看宽度会留一个几像素高的画布，人就消失了
  const res = app.renderer.resolution;
  if (app.renderer.width !== Math.round(w * res) || app.renderer.height !== Math.round(h * res)) {
    app.renderer.resize(w, h);
  }
  model.scale.set(1);
  const b = model.getLocalBounds();
  if (!b.width) return;

  if (isSmall()) {
    // 按角色各自的取景参数裁：center 对到圆心，zoom 控放大
    const f = ch.face || { center: 0.26, zoom: 3.6 };
    const s = (h / b.height) * f.zoom;
    model.scale.set(s);
    model.pivot.set(b.x + b.width / 2, b.y + b.height / 2);
    model.position.set(w / 2, h / 2 + b.height * s * (0.5 - f.center));
  } else {
    const s = Math.min(w / b.width, h / b.height) * 0.94;
    model.scale.set(s);
    model.pivot.set(b.x + b.width / 2, b.y + b.height / 2);
    model.position.set(w / 2, h * 0.5);
  }
  baseScale = model.scale.x;
}
fit();
let n = 0;
const fitTimer = setInterval(() => { fit(); if (++n > 8) clearInterval(fitTimer); }, 240);
addEventListener("resize", fit);

/* 待机：呼吸、眨眼、轻微晃、跟手 */
const rnd = (a, b) => a + Math.random() * (b - a);
const TWO_PI = Math.PI * 2;
const ph = { breath: rnd(0, TWO_PI), x: rnd(0, TWO_PI), y: rnd(0, TWO_PI), body: rnd(0, TWO_PI) };
const fr = { breath: TWO_PI / rnd(2.8, 4.2), x: TWO_PI / rnd(7, 10), y: TWO_PI / rnd(8, 12), body: TWO_PI / rnd(12, 18) };

try { model.internalModel.eyeBlink = undefined; } catch {}
let nextBlink = performance.now() + rnd(1800, 4200), blinkStart = 0, blinkDur = 0, dbl = false;
let lastWordAt = 0, idleKind = 0, idleUntil = 0, nextIdle = performance.now() + rnd(3000, 6000);

let gx = 0, gy = 0, tx = 0, ty = 0;
addEventListener("pointermove", (e) => {
  tx = Math.max(-1, Math.min(1, (e.clientX / innerWidth) * 2 - 1));
  ty = Math.max(-1, Math.min(1, (e.clientY / innerHeight) * 2 - 1));
}, { passive: true });

function tick() {
  const now = performance.now(), t = now / 1000;
  gx += (tx - gx) * 0.07; gy += (ty - gy) * 0.07;

  // 说话时轻轻点头：每次收到文字就点一下，然后衰减
  const sinceWord = now - lastWordAt;
  const nod = sinceWord < 340 ? Math.sin((sinceWord / 340) * Math.PI) * 7 : 0;

  // 待机小动作：隔几秒歪个头、看看旁边
  if (now > nextIdle && !idleKind) {
    idleKind = Math.random() < 0.5 ? 1 : 2;
    idleUntil = now + rnd(1100, 1900);
    nextIdle = now + rnd(2600, 5600);
  }
  let idleZ = 0, idleX = 0;
  if (idleKind && now < idleUntil) {
    const k = Math.min(1, (idleUntil - now) / 300);
    if (idleKind === 1) idleZ = Math.sin((now - (idleUntil - 1600)) / 480) * 6.5 * k;
    else idleX = Math.sin((now - (idleUntil - 1600)) / 480) * 9 * k;
  } else if (idleKind && now >= idleUntil) idleKind = 0;

  // 呼吸幅度自己会变，不是死板的正弦
  const breathAmp = 0.86 + Math.sin(t * 0.17) * 0.14;

  window.__liv = { nod: +nod.toFixed(2), idleZ: +idleZ.toFixed(2), idleX: +idleX.toFixed(2), amp: +breathAmp.toFixed(2), kind: idleKind };
  setP("ParamAngleX", gx * 34 + Math.sin(t * fr.x + ph.x) * 2.2 + idleX);
  setP("ParamAngleY", -gy * 20 + Math.sin(t * fr.y + ph.y) * 2.4 + nod);
  setP("ParamAngleZ", gx * -3 + idleZ);
  setP("ParamBodyAngleX", gx * 10 + Math.sin(t * fr.body + ph.body) * 1.4 + nod * 0.25);
  setP("ParamBodyAngleY", -gy * 3);
  setP("HipAngleX", gx * 3.5);
  setP("ParamEyeBallX", gx * 0.9);
  setP("ParamEyeBallY", -gy * 0.9);
  setP("ParamBreath", ((Math.sin(t * fr.breath + ph.breath) + 1) / 2) * breathAmp);

  if (now > nextBlink && !blinkDur) { blinkDur = rnd(90, 150); blinkStart = now; dbl = Math.random() < 0.28; }
  if (blinkDur) {
    const p = (now - blinkStart) / blinkDur;
    if (p >= 1) {
      blinkDur = 0;
      setP("ParamEyeLOpen", 1); setP("ParamEyeROpen", 1);
      nextBlink = now + (dbl ? rnd(120, 220) : rnd(2400, 6400));
    } else {
      const o = 1 - Math.sin(Math.min(1, p) * Math.PI);
      setP("ParamEyeLOpen", o); setP("ParamEyeROpen", o);
    }
  }
  if (hiddenParts.length) hideParts();
}
// 必须赶在模型更新之前写参数，否则被 idle 动作盖掉（身体不动、只剩眼睛）
window.__tick = tick;
let hooked = false;
try { model.internalModel.on("beforeModelUpdate", tick); hooked = true; } catch {}
if (!hooked) app.ticker.add(tick);

/* 点她：大形态 ⇄ 小形态 */
model.interactive = true;
model.buttonMode = true;
/* 摸她：直接听 canvas 的 DOM 事件，坐标转成模型本地坐标算命中 */
let touchCount = 0, touchWindow = 0;

app.view.addEventListener("pointerdown", (ev) => {
  window.__tapN = (window.__tapN || 0) + 1;
  let local;
  try {
    local = model.toLocal({ x: ev.clientX, y: ev.clientY });
  } catch (e) { window.__tapErr = String(e.message); return; }
  const b = model.getLocalBounds();
  const rel = Math.max(0, Math.min(1, (local.y - b.y) / Math.max(1, b.height)));
  const now = performance.now();
  if (now - touchWindow > 6000) { touchCount = 0; touchWindow = now; }
  touchCount++;

  if (touchCount >= 4) { emo("annoyed"); setState("戳烦了"); return; }
  // 摸头脸红，摸身子换个表情；哪档没有就退回脸红，总之要有反应
  emo(rel < 0.26 ? "shy" : "happy");
  if (!model.internalModel.motionManager.expressionManager?.currentExpression) emo("shy");
}, { passive: true });

/* ── UI ── */
const logEl = document.getElementById("log");
const sayEl = document.getElementById("say");
const sendEl = document.getElementById("send");
const stateEl = document.getElementById("state");
const chipEl = document.getElementById("chip");

const EMOTION = {
  happy: ["开心兴奋", "调皮", "爱心眼", "＞＜"],
  shy: ["脸红", "害羞", "＞＜"],
  annoyed: ["黑脸", "生气", "＞＜"],
  love: ["爱心眼", "脸红"],
  sad: ["流泪", "悲伤", "流冷汗"],
  sleepy: ["闭眼口水", "流冷汗"],
  thinking: ["圈圈眼", "屑屑眼", "前倾"],
  writing: ["屑屑眼", "黑框眼镜", "前倾"],
  surprised: ["＞＜", "圈圈眼", "流冷汗"],
};
const exprs = (model.internalModel.motionManager.expressionManager?.definitions || [])
  .map((d) => String(d.Name || d.name || "").replace(/\.exp3$/, "")).filter(Boolean);

function emo(tag) {
  if (tag === "neutral") {
    const em = model.internalModel.motionManager.expressionManager;
    try { em?.stopAllExpressions?.(); if (em) em.currentExpression = undefined; } catch {}
    return;
  }
  const list = Array.isArray(EMOTION[tag]) ? EMOTION[tag] : [EMOTION[tag] || tag];
  const exps = (model.internalModel.motionManager.expressionManager?.definitions || [])
    .map((d) => String(d.Name || d.name || "").replace(/\.exp3$/, "")).filter(Boolean);
  for (const name of list) {
    const hit = exps.find((e) => e === name) || exps.find((e) => e.includes(name));
    if (hit) { try { model.expression(hit); return; } catch {} }
  }
}

let t0 = 0, timer = null;
function setState(s) {
  if (s === "thinking" || s === "writing") {
    if (!timer) {
      t0 = Date.now();
      timer = setInterval(() => {
        const sec = Math.floor((Date.now() - t0) / 1000);
        stateEl.textContent = `${s === "thinking" ? "深度求索中" : "写着呢"}，用时 ${Math.floor(sec / 60)} 分 ${sec % 60} 秒 ·`;
      }, 1000);
    }
    sendEl.classList.add("stop");
    sendEl.textContent = "■";
    if (s === "thinking") emo("thinking");
  } else {
    clearInterval(timer); timer = null;
    stateEl.textContent = "在呢 ·";
    sendEl.classList.remove("stop");
    sendEl.textContent = "▶";
  }
}

function toolLine(text, kind = "run") {
  const d = document.createElement("div");
  d.className = "tool " + (kind === "fail" ? "fail" : "");
  d.innerHTML = `<span class="ico">▤</span><span class="txt"></span>` +
    (kind === "fail" ? `<span class="bad">失败</span>` : "") + `<span class="arrow">›</span>`;
  d.querySelector(".txt").textContent = text;
  logEl.appendChild(d);
  toBottom();
  return d;
}

function toBottom() {
  requestAnimationFrame(() => {
    logEl.scrollTop = logEl.scrollHeight;
  });
  setTimeout(() => { logEl.scrollTop = logEl.scrollHeight; }, 120);
  setTimeout(() => { logEl.scrollTop = logEl.scrollHeight; }, 420);
}

function bubble(cls, text) {
  const d = document.createElement("div");
  d.className = cls;
  d.textContent = text;
  logEl.appendChild(d);
  toBottom();
  return d;
}

/* 对外接口 */
window.dshNear = Object.assign(window.dshNear || {}, {
  emotion: emo,
  state: setState,
  status: (t) => { stateEl.textContent = t ? `${t} ·` : "在呢 ·"; },
  face(on) { document.body.classList.toggle("small", on === true); applyLayout(); setTimeout(fit, 80); },
  tool: toolLine,
});

/* 真回复：POST /chat，SSE 流式；服务端没配 key 就退回假回复 */
const history = [];
let busy = false;

async function realReply(text) {
  history.push({ role: "user", content: text });
  emo("neutral");
  setState("thinking");

  const res = await fetch("/chat", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ messages: history }),
  });

  if (!res.ok || !res.body) {
    const msg = res.status === 503
      ? "服务端还没配 key，先用假的顶着"
      : `接口出错 ${res.status}`;
    setState("idle");
    bubble("her", msg);
    return;
  }

  setState("writing");
  const reader = res.body.getReader();
  const dec = new TextDecoder();
  let buf = "", full = "";
  let bubbleEl = null;

  while (true) {
    const { value, done } = await reader.read();
    if (done) break;
    buf += dec.decode(value, { stream: true });
    const parts = buf.split("\n\n");
    buf = parts.pop() ?? "";
    for (const block of parts) {
      const line = block.split("\n").find((l) => l.startsWith("data:"));
      if (!line) continue;
      try {
        const j = JSON.parse(line.slice(5).trim());
        if (j.text) {
          lastWordAt = performance.now();
          full += j.text;
          if (!bubbleEl) { bubbleEl = bubble("her", ""); }
          bubbleEl.textContent = full;
          toBottom();
        }
      } catch {}
    }
  }

  // 最后一行是情绪词，剥出来给角色，气泡里不显示
  const MOODS = ["happy", "shy", "annoyed", "love", "sad", "sleepy", "thinking", "surprised"];
  let mood = null, shown = full;
  const lines = full.split("\n").map((l) => l.trim()).filter(Boolean);
  const lastLine = (lines[lines.length - 1] || "").toLowerCase().replace(/[^a-z]/g, "");
  if (MOODS.includes(lastLine)) {
    mood = lastLine;
    shown = full.replace(/\n?\s*[a-zA-Z]+\s*$/, "").trim();
  }
  if (bubbleEl) {
    bubbleEl.textContent = shown;
    toBottom();
  }
  if (shown) history.push({ role: "assistant", content: shown });

  if (mood) emo(mood);   // 保持到下一条消息，不自己清
  setState("idle");
}

sendEl.onclick = async () => {
  if (busy) return;
  const text = sayEl.value.trim();
  if (!text) return;
  busy = true;
  bubble("me", text);
  sayEl.value = "";
  sayEl.focus();
  try { await realReply(text); }
  catch (e) { bubble("her", "断线了：" + e.message); setState("idle"); }
  busy = false;
};
sayEl.addEventListener("keydown", (e) => { if (e.key === "Enter") sendEl.click(); });
setState("idle");

/* 底部导航：中间那个就是切形态 */
document.querySelectorAll("#tabbar .tab").forEach((el) => {
  el.onclick = () => {
    const tab = el.dataset.tab;
    document.querySelectorAll("#tabbar .tab").forEach((x) => x.classList.toggle("on", x === el));
    if (tab === "her") {
      document.body.classList.toggle("small");
      applyLayout();
      setTimeout(fit, 80);
    }
  };
});
