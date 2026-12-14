// 反向验证：`用到的框架都 import 了` 这条有没有牙齿。
//
// 今晚真踩到两次：
//   · `VoicePage` 用了 `AVSpeechSynthesizer`，只 import 了 SwiftUI
//     → `cannot find type 'AVSpeechSynthesizer' in scope`
//   · `NearBrowser` 用了 `CGRect`，只 import 了 Foundation/WebKit/Combine
//
// 这类错本地没有 swiftc 完全看不到，只能靠扫。
// **判据只查「符号 → 框架」的确定对应**，不做推断 —— 宁可少查，不要误报淹掉真问题。

import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const DIR = "ios/Near";
const files = readdirSync(DIR).filter((f) => f.endsWith(".swift"));

/// 符号 → 必须 import 的框架。
/// **只列「SwiftUI/Foundation 不转发」的那些** —— 转发的不列，免得误报
const NEEDS = [
  // AVFoundation
  { sym: /\bAVSpeechSynthesizer\b|\bAVSpeechSynthesisVoice\b|\bAVSpeechUtterance\b/, fw: "AVFoundation" },
  { sym: /\bAVCaptureDevice\b/, fw: "AVFoundation" },
  // WebKit
  { sym: /\bWKWebView\b|\bWKWebViewConfiguration\b|\bWKWebsiteDataStore\b|\bWKNavigationDelegate\b|\bWKUserScript\b/, fw: "WebKit" },
  // Vision
  { sym: /\bVNRecognizeTextRequest\b|\bVNImageRequestHandler\b|\bCGImagePropertyOrientation\b/, fw: "Vision" },
  // EventKit
  { sym: /\bEKEventStore\b|\bEKEvent\b|\bEKReminder\b/, fw: "EventKit" },
  // Photos
  { sym: /\bPHPhotoLibrary\b|\bPHAsset\b|\bPHImageManager\b/, fw: "Photos" },
  // CoreLocation
  { sym: /\bCLLocationManager\b|\bCLLocation\b/, fw: "CoreLocation" },
  // UIKit（SwiftUI 会转发大部分，但 UIApplication/UIColor 这类要显式）
  { sym: /\bUIApplication\b|\bUIDevice\b|\bUIViewControllerRepresentable\b|\bUIBackgroundTaskIdentifier\b/, fw: "UIKit" },
  // **CoreGraphics 不列。** `CGRect` / `CGFloat` 这些被 SwiftUI 全量转发 ——
  // 一列就报了 6 个文件（`ChatView` / `GazeTracker` / `Live2DBridge` …），
  // 它们一直都编得过。`NearBrowser` 那行显式 import 是防万一，不是必需。
  // 宁可少查一条，不要一条误报把真问题淹掉
];

/** 扫一批文件，返回缺 import 的 */
function scan(map) {
  const hits = [];
  for (const [f, text] of Object.entries(map)) {
    // 只看代码：去掉注释行 + **去掉字符串字面量**。
    // 说明书里会写 `AVSpeechSynthesizer` 这种符号名（`SettingsData` 的
    // desc 里就有一句「AVSpeechUtterance 的 rate」），不剥字符串会误报
    const code = text.split("\n")
      .filter((l) => !/^\s*(\/\/|\/\*|\*)/.test(l))
      .map((l) => l.replace(/"(?:[^"\\]|\\.)*"/g, '""'))
      .join("\n");
    const imports = new Set(
      [...text.matchAll(/^\s*import\s+([A-Za-z_][A-Za-z0-9_]*)/gm)].map((m) => m[1])
    );
    for (const { sym, fw } of NEEDS) {
      if (!sym.test(code)) continue;
      if (!imports.has(fw)) hits.push(`${f}  用了 ${sym.source.slice(0, 30)}… 但没 import ${fw}`);
    }
  }
  return hits;
}

const real = Object.fromEntries(files.map((f) => [f, readFileSync(join(DIR, f), "utf8")]));

let bad = 0;

// ① 现状
const now = scan(real);
if (now.length) {
  bad++;
  console.log("FAIL  ① 现状就缺 import：");
  for (const h of now.slice(0, 6)) console.log("     " + h);
} else {
  console.log("PASS  ① 现状没缺（" + NEEDS.length + " 条对应关系）");
}

// ② 注入：删掉 AVFoundation 的 import，必须抓到
const inj = { ...real };
inj["VoicePage.swift"] = real["VoicePage.swift"].replace(/^import AVFoundation\n/m, "");
const got2 = scan(inj);
if (got2.length >= 1 && got2.some((h) => h.includes("VoicePage") && h.includes("AVFoundation"))) {
  console.log("PASS  ② 删掉 AVFoundation 被抓到");
} else {
  bad++;
  console.log("FAIL  ② 删掉 AVFoundation 没抓到（实得 " + got2.length + " 条）");
}

// ③ 注入：删掉 WebKit 的 import（NearBrowser 用了 WKWebView），必须抓到
const inj3 = { ...real };
inj3["NearBrowser.swift"] = real["NearBrowser.swift"].replace(/^import WebKit\n/m, "");
const got3 = scan(inj3);
if (got3.some((h) => h.includes("NearBrowser") && h.includes("WebKit"))) {
  console.log("PASS  ③ 删掉 WebKit 被抓到");
} else {
  bad++;
  console.log("FAIL  ③ 删掉 WebKit 没抓到（实得 " + got3.length + " 条）");
}

// ④ 没用到符号的文件不该误报
const clean = { "Fake.swift": "import SwiftUI\n\nstruct A: View { var body: some View { Text(\"x\") } }\n" };
if (scan(clean).length === 0) {
  console.log("PASS  ④ 干净文件不误报");
} else {
  bad++;
  console.log("FAIL  ④ 干净文件被误报：" + scan(clean).join(" | "));
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log("\n反向验证通过：缺框架 import 会被抓到");
