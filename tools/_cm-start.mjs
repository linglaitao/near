// 手动触发 Codemagic 的 ios-unsigned（codemagic.yaml 里定义的那条）。
//
// **别用 applications[0].workflowIds[0]** —— 那是面板上的 "Default Workflow"
// （跑 Flutter 那套，`Install Flutter dependencies` 必挂，因为仓库根没有 pubspec.yaml）。
// yaml 里定义的 workflow 用**名字**当 id。
//
// 用法：node tools/_cm-start.mjs [workflow名，默认 ios-unsigned]
import { readFileSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";

const token = readFileSync("../.codemagic.token", "utf8").trim();
const appId = "6b16e85ee2ebdad8c2ae2bfb";
const workflowId = process.argv[2] || "ios-unsigned";

// **先直连，直连失败再走代理。**
// 主人说「高峰期梯子特别卡」—— 代理抽风时 curl 报
// `schannel: failed to receive handshake`，触发请求直接失败。
// api.codemagic.io 直连是通的，省掉那层本来不需要的代理
function post(body) {
  const args = [
    "-sS", "-m", "120",
    "-X", "POST",
    "-H", "x-auth-token: " + token,
    "-H", "Content-Type: application/json",
    "-d", JSON.stringify(body),
    "https://api.codemagic.io/builds",
  ];
  try {
    return execFileSync("curl.exe", ["--noproxy", "*", ...args],
      { encoding: "utf8", maxBuffer: 16 * 1024 * 1024 });
  } catch (e) {
    return execFileSync("curl.exe", ["-x", "http://127.0.0.1:7897", ...args],
      { encoding: "utf8", maxBuffer: 16 * 1024 * 1024 });
  }
}

const out = post({ appId, workflowId, branch: "main" });

console.log(out);
try {
  const j = JSON.parse(out);
  const id = j.buildId || (j.build && j.build._id) || j._id;
  if (id) {
    writeFileSync("../.codemagic.buildid", id, "utf8");
    console.log("buildId =", id);
  }
} catch { /* 回包不是 JSON，上面已经打了原文 */ }
