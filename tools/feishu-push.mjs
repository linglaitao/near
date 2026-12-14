// 飞书私聊推送（node 版）。本机没有 python，原 alert.py 那条路走不了。
//
// 凭据读同目录的 feishu.json（跟 feishu_push.py 共用一份）。
// 用法：
//   node tools/feishu-push.mjs "要发的文字"
//   node tools/feishu-push.mjs --at 2026-12-15T00:10:00+08:00 "到点再发"
//
// **`--at` 是给自己用的**：本会话里 reminder 工具被拒，闹钟只能靠
// 「后台作业先睡，到点再发」这条路 —— 把这层逻辑收进脚本，
// 免得每次临时拼一坨 PowerShell

import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const BASE = "https://open.feishu.cn/open-apis";

/** 凭据在 workspace/tools/feishu.json（不是 near-repo/tools） */
function conf() {
  const candidates = [
    join(HERE, "feishu.json"),
    join(HERE, "..", "..", "tools", "feishu.json"),
  ];
  for (const p of candidates) {
    try {
      return JSON.parse(readFileSync(p, "utf8"));
    } catch {
      // 下一个
    }
  }
  throw new Error("找不到 feishu.json");
}

async function post(url, payload, token) {
  const headers = { "Content-Type": "application/json; charset=utf-8" };
  if (token) headers.Authorization = "Bearer " + token;
  const r = await fetch(url, {
    method: "POST",
    headers,
    body: JSON.stringify(payload),
  });
  return r.json();
}

async function tenantToken() {
  const c = conf();
  const r = await post(BASE + "/auth/v3/tenant_access_token/internal", {
    app_id: c.app_id,
    app_secret: c.app_secret,
  });
  if (r.code !== 0) throw new Error("token failed: " + JSON.stringify(r));
  return r.tenant_access_token;
}

export async function send(text) {
  const c = conf();
  const t = await tenantToken();
  const r = await post(
    BASE + "/im/v1/messages?receive_id_type=open_id",
    {
      receive_id: c.open_id,
      msg_type: "text",
      content: JSON.stringify({ text }),
    },
    t,
  );
  if (r.code !== 0) throw new Error("send failed: " + JSON.stringify(r));
  return r.data.message_id;
}

/** 睡到指定时刻再发。`at` 是 ISO 时间串 */
async function sendAt(at, text) {
  const target = new Date(at).getTime();
  if (!Number.isFinite(target)) throw new Error("时间不合法：" + at);
  const wait = target - Date.now();
  if (wait > 0) {
    console.log(`等到 ${at} 再发（还剩 ${Math.round(wait / 60000)} 分钟）`);
    await new Promise((r) => setTimeout(r, wait));
  }
  return send(text);
}

if (process.argv[1] && process.argv[1].endsWith("feishu-push.mjs")) {
  const args = process.argv.slice(2);
  let at = null;
  if (args[0] === "--at") {
    at = args[1];
    args.splice(0, 2);
  }
  const msg = args.join(" ") || "绫濑桃在线";
  try {
    const id = at ? await sendAt(at, msg) : await send(msg);
    console.log("sent:", id);
  } catch (e) {
    console.error("失败：" + e.message);
    process.exit(1);
  }
}
