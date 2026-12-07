/* 角色表
   大鱼 = 立绘版（KAMIYA / VGen，站姿全身）
   小鱼 = 桌宠 Q 版（氵六青，坐着画画，大头小身）
   页面只认这张表：换 model 就是换人。 */

window.CHARACTERS = {
  big: {
    id: "big",
    name: "大鱼",
    call: "主人",
    self: "本鱼",
    // 立绘版：把你云电脑那份 zip 解到 models/big/ 里，改这一行就行
    model: "./models/big/model.model3.json",
    scale: 0.92,
    offsetY: 0,
    faceZoom: 1.7,
    faceOrigin: "50% 12%",
    motions: ["Idle", "TapBody"],
    // TapBody 是配对开关：先「默认手切举手」，过几秒必须播「举手切默认手」，不然会多出一只手
    tapMotion: { group: "TapBody", enter: 6, exit: 0, hold: 4200 },
    // 圆脸取景：center 是「脸在模型高度里的位置」，zoom 是放大倍数
    face: { center: 0.26, zoom: 3.0 },
    // 这两块「鼻子」在 Cubism 里画成一块黑矩形，VTube Studio 那边靠别的参数压着，这里直接隐藏
    hideParts: ["Part10", "Part46"],
    ready: true,
  },
  small: {
    id: "small",
    name: "小鱼",
    call: "老大",
    self: "小鱼",
    model: "./dsh-whale-girl-live2d/assets/model/c_0120.model3.json",
    scale: 0.95,
    offsetY: 0.0,
    faceZoom: 2.2,
    faceOrigin: "50% 30%",
    motions: ["idle", "aidale", "selfie", "selfieQuick", "ketchup", "openLid", "bubble", "splash"],
    tapMotion: null,
    face: { center: 0.42, zoom: 2.7 },
    hideParts: [],
    ready: true,
  },
};

window.DEFAULT_CHARACTER = "small";

window.pickCharacter = function pickCharacter() {
  const q = new URLSearchParams(location.search).get("c");
  const saved = localStorage.getItem("dsh-near.character");
  const id = q || saved || DEFAULT_CHARACTER;
  const ch = CHARACTERS[id] || CHARACTERS[DEFAULT_CHARACTER];
  localStorage.setItem("dsh-near.character", ch.id);
  return ch;
}

window.otherCharacter = function otherCharacter(id) {
  return id === "big" ? CHARACTERS.small : CHARACTERS.big;
}

