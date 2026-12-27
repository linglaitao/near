# -*- coding: utf-8 -*-
"""打包完把 ipa 推到主人 TG。

自用包在本机生成，只发用户号自己的收藏夹。无密钥的公开包沿用原来的后备路径。

为什么要有后备：Bot API 传文件上限 50MB，而 near 的 ipa 是 120MB —— bot 这条路
注定发不出去，所以「bot 发不了」是常态，直接落到收藏夹。

用法:
    python tools/push_ipa_tg.py <ipa路径> "<说明>"
"""
import asyncio
import hashlib
import json
import os
import sys
import tempfile
import time
import urllib.request
import urllib.parse
from pathlib import Path

from owner_ipa import personalize

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
WS = os.path.dirname(REPO)
TG = os.path.join(WS, "tgbot")

API_ID = 2040
API_HASH = "b18441a1ff607e10a989891a5462e627"
SESSION = os.path.join(TG, "yuxiao_qr")
PROXY_SOCKS = ("socks5", "127.0.0.1", 7897)
# Bot API 的文档上限（官方 50MB；留点余量）
BOT_MAX = 45 * 1024 * 1024


def tg_conf():
    tok = open(os.path.join(TG, "token.txt"), encoding="utf-8-sig").read().strip()
    state = json.load(open(os.path.join(TG, "state.json"), encoding="utf-8"))
    return tok, str(state.get("owner"))


def via_bot(path, caption):
    """Bot API sendDocument。返回 (ok, msg)。"""
    tok, chat = tg_conf()
    if os.path.getsize(path) > BOT_MAX:
        return False, "文件 %.0f MB > bot 上限 50MB" % (os.path.getsize(path) / 1048576)
    boundary = "----near%08x" % int(time.time())
    body = bytearray()
    for k, v in (("chat_id", chat), ("caption", caption)):
        body += ("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n"
                 % (boundary, k, v)).encode("utf-8")
    name = os.path.basename(path)
    body += ("--%s\r\nContent-Disposition: form-data; name=\"document\"; filename=\"%s\"\r\n"
             "Content-Type: application/octet-stream\r\n\r\n" % (boundary, name)).encode("utf-8")
    with open(path, "rb") as f:
        body += f.read()
    body += ("\r\n--%s--\r\n" % boundary).encode("utf-8")
    req = urllib.request.Request(
        "https://api.telegram.org/bot%s/sendDocument" % tok,
        data=bytes(body),
        headers={"content-type": "multipart/form-data; boundary=%s" % boundary})
    try:
        opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({"http": "http://127.0.0.1:7897",
                                          "https": "http://127.0.0.1:7897"}))
        with opener.open(req, timeout=300) as r:
            j = json.loads(r.read().decode("utf-8"))
        return bool(j.get("ok")), str(j)[:160]
    except Exception as e:
        return False, "%s: %s" % (type(e).__name__, str(e)[:160])


async def via_saved(path, caption):
    """用户号（yuxiao_qr）发到自己的收藏夹（Saved Messages）。"""
    from telethon import TelegramClient
    c = TelegramClient(SESSION, API_ID, API_HASH, proxy=PROXY_SOCKS)
    await c.connect()
    if not await c.is_user_authorized():
        await c.disconnect()
        return False, "yuxiao_qr 会话没登录"
    try:
        m = await c.send_file("me", path, caption=caption, force_document=True)
        await c.disconnect()
        return True, "saved msg id=%s" % getattr(m, "id", "?")
    except Exception as e:
        await c.disconnect()
        return False, "%s: %s" % (type(e).__name__, str(e)[:200])


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    path = sys.argv[1]
    caption = sys.argv[2] if len(sys.argv) > 2 else os.path.basename(path)
    if not os.path.isfile(path):
        print("文件不存在:", path)
        return 2
    print("ipa:", path, "%.1f MB" % (os.path.getsize(path) / 1048576))
    if Path(path).suffix.lower() == ".ipa":
        # 自用副本只进账号自己的收藏夹，不走机器人、群组或公开 Release。
        with tempfile.TemporaryDirectory(prefix="near-owner-") as folder:
            private = Path(folder) / "Near-owner-unsigned.ipa"
            if personalize(Path(path), private):
                print("自用副本已回读验证，仅发收藏夹")
                with private.open("rb") as stream:
                    digest = hashlib.file_digest(stream, "sha256").hexdigest()
                note = (caption + "\n自用未签名版 · 内含个人密钥，请勿转发。上方校验值仅适用于公开包。"
                        + "\n自用副本 SHA256 " + digest)
                ok, msg = asyncio.run(via_saved(str(private), note))
                print("收藏夹:", ok, msg)
                return 0 if ok else 1
            print("当前包没有自用密钥封装，换机需手动配置。请核对 Actions 的 DS_KEY。")
    ok, msg = via_bot(path, caption)
    print("bot:", ok, msg)
    if ok:
        return 0
    ok2, msg2 = asyncio.run(via_saved(path, caption))
    print("收藏夹:", ok2, msg2)
    return 0 if ok2 else 1


if __name__ == "__main__":
    sys.exit(main())
