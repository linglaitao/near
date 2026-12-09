/* near · 角色表
   大鱼 = 立绘版（站姿全身，适合全屏）
   小鱼 = 桌宠 Q 版（坐着画画，缩成圆脸也清楚）
   换人只改这张表。非 module，直接挂 window。
   授权：CC BY-NC-SA 4.0 — 上善无形 / ZipZipPipe / 氵六青 */

window.CHARACTERS = {
  big: {
    id: "big",
    name: "大鱼",
    call: "主人",
    self: "本鱼",
    model: "./models/big/model.model3.json",
    scale: 0.92,
    offsetY: 0,
    // 大鱼的瞳孔是靠「体型」表情挂上去的。不播这个，眼睛就是两个白圈
    // （实测：默认状态眼白在、瞳孔贴图是空的；播了「默认体型」才对）
    defaultExpr: "默认体型",
    faceZoom: 1.7,
    faceOrigin: "50% 12%",
    motions: ["Idle", "TapBody"],
    // TapBody 是配对开关：先「默认手切举手」，过几秒必须播「举手切默认手」，不然会多出一只手
    tapMotion: { group: "TapBody", enter: 0, exit: 1, hold: 4200 },
    // 圆脸取景：center 是「脸在模型高度里的位置」（0 头顶 / 1 脚），zoom 是放大倍数
    face: { center: 0.10, zoom: 3.6 },
    // 这两块「鼻子」在 Cubism 里画成黑矩形，VTube Studio 靠别的参数压着，这里直接隐藏
    hideParts: ["Part10", "Part46"],
    ready: true
  },
  small: {
    id: "small",
    name: "小鱼",
    call: "老大",
    self: "小鱼",
    model: "./models/small/c_0120.model3.json",
    scale: 0.95,
    offsetY: 0,
    faceZoom: 2.2,
    faceOrigin: "50% 30%",
    motions: ["idle", "aidale", "selfie", "selfieQuick", "ketchup", "openLid", "bubble", "splash"],
    tapMotion: null,
    // 圆脸取景：小鱼这一点特别要紧，她的模型里画板/桌子占了大半高度，
    // 人是低着头的，取景偏下就只剩头顶和桌角，压根看不见脸
    face: { center: 0.13, zoom: 4.6 },
    // 原包 icon 上她是抬着头正脸看人的 —— 说明模型默认姿态本来就对。
    // 之前这些偏移是我硬加的，加的方向还是反的，越加越低。归零，让她保持默认。
    bodyLean: 0,
    lookUp: 0,
    // 之前瞎关部件，把主贴图也关了 —— 圆脸里只剩一块蓝色的方片。
    // 一律回空，要藏哪个先看清它是什么再说
    hideParts: [],
    ready: true
  }
};

window.DEFAULT_CHARACTER = "small";

window.pickCharacter = function (id) {
  var q = id || new URLSearchParams(location.search).get("c");
  var saved = null;
  try { saved = localStorage.getItem("dsh-near.character"); } catch (e) {}
  var key = q || saved || window.DEFAULT_CHARACTER;
  var ch = window.CHARACTERS[key] || window.CHARACTERS[window.DEFAULT_CHARACTER];
  try { localStorage.setItem("dsh-near.character", ch.id); } catch (e) {}
  return ch;
};

window.otherCharacter = function (id) {
  return id === "big" ? window.CHARACTERS.small : window.CHARACTERS.big;
};
