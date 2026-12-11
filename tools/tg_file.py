# -*- coding: utf-8 -*-
"""把一个文件当文档推到主人 TG。

用法: python tools/tg_file.py <文件路径> [说明文字]

为什么单独写一个：`push.py` 的 `call()` 只发 urlencode 表单，
发文档要 multipart（`sendDocument`），不是一回事。
"""
import json
import os
import sys
import mimetypes
import uuid
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
WS = os.path.dirname(REPO)


def load_push():
    """按绝对路径加载 tgbot/push.py。

    不能直接 `import push` —— sys.path 插进去也不一定生效（Windows 上
    工作目录和 sys.path[0] 的关系很容易被搞乱）。按文件路径加载最稳
    """
    import importlib.util
    p = os.path.join(WS, "tgbot", "push.py")
    if not os.path.isfile(p):
        raise SystemExit("找不到 %s" % p)
    spec = importlib.util.spec_from_file_location("dsh_push", p)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 1
    path = sys.argv[1]
    caption = sys.argv[2] if len(sys.argv) > 2 else ""
    if not os.path.isfile(path):
        print("文件不存在: %s" % path)
        return 2

    push = load_push()

    boundary = "----dsh" + uuid.uuid4().hex
    body = []

    def field(name, value):
        body.append(("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n"
                     % (boundary, name, value)).encode("utf-8"))

    field("chat_id", push.CHAT)
    if caption:
        field("caption", caption)

    name = os.path.basename(path)
    ctype = mimetypes.guess_type(name)[0] or "application/octet-stream"
    body.append(("--%s\r\nContent-Disposition: form-data; name=\"document\"; "
                 "filename=\"%s\"\r\nContent-Type: %s\r\n\r\n"
                 % (boundary, name, ctype)).encode("utf-8"))
    with open(path, "rb") as f:
        body.append(f.read())
    body.append(("\r\n--%s--\r\n" % boundary).encode("utf-8"))

    data = b"".join(body)
    req = urllib.request.Request(
        "https://api.telegram.org/bot%s/sendDocument" % push.TOKEN,
        data=data,
        headers={"content-type": "multipart/form-data; boundary=%s" % boundary})
    try:
        with push.opener.open(req, timeout=300) as r:
            j = json.loads(r.read().decode("utf-8"))
        print("TG 文档 ok=%s" % j.get("ok"))
        return 0 if j.get("ok") else 3
    except Exception as e:
        print("TG 文档 FAIL %s: %s" % (type(e).__name__, str(e)[:200]))
        return 4


if __name__ == "__main__":
    sys.exit(main())
