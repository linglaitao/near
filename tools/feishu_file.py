# -*- coding: utf-8 -*-
"""把本地文件当附件推到主人飞书私聊。

用法: python tools/feishu_file.py <文件路径> [说明文字]

两步（飞书发文件必须这样）：
  1. POST /im/v1/files  上传，拿 file_key
  2. POST /im/v1/messages  msg_type=file，content={"file_key":...}

跟 `feishu_push.py` 共用 feishu.json 里的 app_id / app_secret / open_id。
"""
import json
import os
import sys
import mimetypes
import uuid
import urllib.request

BASE = "https://open.feishu.cn/open-apis"
HERE = os.path.dirname(os.path.abspath(__file__))
# 凭据在工作区根的 tools 下（不在 near-repo/tools 里）。两处都找一下：
# 这个脚本可能被从仓库里直接跑，凭据却在上一层
_CANDIDATES = [
    os.path.join(HERE, "feishu.json"),
    os.path.join(os.path.dirname(os.path.dirname(HERE)), "tools", "feishu.json"),
]
CFG = next((p for p in _CANDIDATES if os.path.isfile(p)), _CANDIDATES[-1])


def conf():
    with open(CFG, "r", encoding="utf-8") as f:
        return json.load(f)


def post_json(url, payload, token=None):
    data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(url, data=data, method="POST")
    req.add_header("Content-Type", "application/json; charset=utf-8")
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read().decode("utf-8"))


def token():
    c = conf()
    r = post_json(BASE + "/auth/v3/tenant_access_token/internal",
                  {"app_id": c["app_id"], "app_secret": c["app_secret"]})
    if r.get("code") != 0:
        raise SystemExit("token failed: %s" % r)
    return r["tenant_access_token"]


def upload(path, token_):
    """上传文件拿 file_key。multipart，字段名必须是 file"""
    name = os.path.basename(path)
    ctype = mimetypes.guess_type(name)[0] or "application/octet-stream"
    boundary = "----dsh" + uuid.uuid4().hex
    chunks = []

    def field(k, v):
        chunks.append(("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n"
                       % (boundary, k, v)).encode("utf-8"))

    # file_type 决定在聊天里怎么展示：stream 是普通文件
    field("file_type", "stream")
    field("file_name", name)
    chunks.append(("--%s\r\nContent-Disposition: form-data; name=\"file\"; "
                   "filename=\"%s\"\r\nContent-Type: %s\r\n\r\n"
                   % (boundary, name, ctype)).encode("utf-8"))
    with open(path, "rb") as f:
        chunks.append(f.read())
    chunks.append(("\r\n--%s--\r\n" % boundary).encode("utf-8"))
    data = b"".join(chunks)

    req = urllib.request.Request(
        BASE + "/im/v1/files", data=data, method="POST",
        headers={"Content-Type": "multipart/form-data; boundary=%s" % boundary,
                 "Authorization": "Bearer " + token_})
    with urllib.request.urlopen(req, timeout=300) as r:
        return json.loads(r.read().decode("utf-8"))


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 1
    path = sys.argv[1]
    for x in ("Stream", "stream"):
        pass
    if not os.path.isfile(path):
        print("文件不存在: %s" % path)
        return 2

    c = conf()
    t = token()
    try:
        up = upload(path, t)
    except urllib.error.HTTPError as e:
        print("上传失败 %s: %s" % (e.code, e.read().decode("utf-8", "ignore")[:300]))
        return 3
    if up.get("code") != 0:
        print("上传失败: %s" % up)
        return 3
    key = up["data"]["file_key"]

    body = {
        "receive_id": c["open_id"],
        "msg_type": "file",
        "content": json.dumps({"file_key": key}, ensure_ascii=False),
    }
    r = post_json(BASE + "/im/v1/messages?receive_id_type=open_id", body, t)
    if r.get("code") != 0:
        print("发送失败: %s" % r)
        return 4
    print("飞书 文件 ok %s" % r["data"]["message_id"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
