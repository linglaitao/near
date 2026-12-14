// 反向验证：`不许留死开关` 这条有没有牙齿。
//
// 今晚盘出来 12 个「摆了控件但没人读」的字段：
//   statusBar / fontSize / themeMode / colorHex / engineMode / engineAuto
//   l2dName / l2dCall / l2dFace / part10 / part46 / partTail / partSkirt
//
// 主人点了什么也不发生，还以为自己改了什么 —— 比不摆那个控件更糟。
// 这条把它们钉住：`SettingsData` 里每个 `toggle/segment/radio/input(key:)`
// 的 key，必须在别的文件里真被读到（`"key"` 这个串出现），
// 或者在白名单里（确实由 `store.role.*` 这类非字符串路径读写）。
//
// **不做推断**：只查「这个字符串在别处出现过没有」。宁可漏报一个，
// 不要误报把真问题淹掉。

import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const DIR = "ios/Near";
const files = readdirSync(DIR).filter((f) => f.endsWith(".swift"));
const data = readFileSync(join(DIR, "SettingsData.swift"), "utf8");
const others = files
  .filter((f) => f !== "SettingsData.swift")
  .map((f) => readFileSync(join(DIR, f), "utf8"))
  .join("\n");

/// 白名单：确实真生效、但读的时候不用那个字符串 key 的
/// （走 `$store.role.xxx` 这种强类型绑定，或者走 UserDefaults 的 `near.xxx`）
const ALLOWED = new Set([
  // 角色页那几个滑块直接绑 `$store.role.scale` 这类，不经过 key 字符串
  "scale", "opacity", "offsetY", "followFinger", "idleAnim",
  "followMood", "quickSwitch", "fullBody", "faceCenter", "faceZoom",
  // 工作步骤三档读的是 picks["transcript.xxx"]，串里有
  "transcript.level", "transcript.collapse",
]);

function unusedKeys(map) {
  const keys = [...map.SettingsData.matchAll(/\.(?:toggle|segment|radio|input)\(key:\s*"([A-Za-z0-9_.]+)"/g)]
    .map((m) => m[1]);
  const uniq = [...new Set(keys)];
  return uniq.filter((k) => {
    if (ALLOWED.has(k)) return false;
    return !map.others.includes('"' + k + '"');
  });
}

const real = { SettingsData: data, others };

let bad = 0;

// ① 现状
const now = unusedKeys(real);
if (now.length) {
  bad++;
  console.log("FAIL  ① 现状就有没人读的开关：" + now.join(", "));
} else {
  console.log("PASS  ① 现状没有死开关");
}

// ② 注入一个没人读的 key，必须抓到
const injected = {
  SettingsData: data.replace(
    'SettingRow(label: "版本", kind: .readonly(value: "v0.1.0"), value: "v0.1.0"),',
    'SettingRow(label: "版本", kind: .readonly(value: "v0.1.0"), value: "v0.1.0"),\n' +
    '            SettingRow(label: "假的", kind: .toggle(key: "totallyFakeKey", on: true), value: "开"),'),
  others,
};
const got2 = unusedKeys(injected);
if (got2.includes("totallyFakeKey")) {
  console.log("PASS  ② 注入假开关被抓到");
} else {
  bad++;
  console.log("FAIL  ② 注入假开关没抓到（实得 " + got2.join(",") + "）");
}

// ③ 真被读的 key 不该误报
const injected3 = {
  SettingsData: data.replace(
    'SettingRow(label: "版本", kind: .readonly(value: "v0.1.0"), value: "v0.1.0"),',
    'SettingRow(label: "版本", kind: .readonly(value: "v0.1.0"), value: "v0.1.0"),\n' +
    '            SettingRow(label: "真开关", kind: .toggle(key: "statusBar", on: true), value: "开"),'),
  others,
};
if (unusedKeys(injected3).length === 0) {
  console.log("PASS  ③ 真被读的 key 不误报");
} else {
  bad++;
  console.log("FAIL  ③ 真 key 被误报：" + unusedKeys(injected3).join(","));
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：摆了没人读的开关会被抓到");
