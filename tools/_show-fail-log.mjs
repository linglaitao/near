import { readFileSync } from "node:fs";
import { execFileSync } from "node:child_process";

const token = readFileSync("../.codemagic.token", "utf8").trim();
const id = process.argv[2];
const api = (p) =>
  execFileSync("curl.exe", ["-sS", "-x", "http://127.0.0.1:7897", "-m", "90",
    "-H", "x-auth-token: " + token, "https://api.codemagic.io" + p],
    { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });

const b = JSON.parse(api("/builds/" + id)).build;
for (const a of b.buildActions || []) {
  if (a.status !== "failed") continue;
  console.log("=== 失败步骤:", a.name, "===");
  const urls = [];
  if (a.logUrl) urls.push(a.logUrl);
  for (const s of a.subactions || []) if (s.logUrl) urls.push(s.logUrl);
  if (!urls.length) { console.log("（没有 logUrl）"); continue; }
  for (const u of urls) {
    let log = "";
    try {
      log = execFileSync("curl.exe", ["-sS", "-x", "http://127.0.0.1:7897", "-m", "120",
        "-H", "x-auth-token: " + token, u], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
    } catch (e) { console.log("拉日志失败", String(e).slice(0, 100)); continue; }
    const lines = log.split("\n");
    console.log("（日志", lines.length, "行，尾部 60 行）");
    console.log(lines.slice(-60).join("\n"));
  }
}
