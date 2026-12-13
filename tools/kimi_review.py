#!/usr/bin/env python3
"""把改动发给 Kimi 做代码审查。只审，不改代码。

用法：
    python tools/kimi_review.py 说明.md
    python tools/kimi_review.py 说明.md ios/Near/ChatView.swift ios/Near/AppStore.swift

key 来源：环境变量 KIMI_API_KEY，或 tools/.kimi.key（不进 git）。
输出：终端 + tools/.kimi-last.md
"""
import json
import os
import sys
import urllib.request
import urllib.error
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KEY_FILE = ROOT / "tools" / ".kimi.key"
OUT_FILE = ROOT / "tools" / ".kimi-last.md"
ENDPOINT = "https://api.moonshot.cn/v1/chat/completions"
# 这把 key 能用的只有 kimi-k3 / kimi-k3.1-pro（问 /v1/models 得到的就是这两条）。
# 两个都是 100 万上下文，审整份 Swift 文件够用。
# **别写 moonshot-v1-8k 那种老名字**：那把 key 没权限，回 404 resource_not_found。
MODELS = ["kimi-k3.1-pro", "kimi-k3"]

SYSTEM = """你是代码审查员。只审，不改。不要输出整份文件。

审什么：
1. 编译一定会挂的错（类型、actor 隔离、签名不匹配、switch 不全）
2. SwiftUI 正确性问题（ForEach 的 id 是否唯一稳定、@State 用错、渲染期改状态）
3. 和这套引擎的语义不符：引擎是唯一真相源，App 不许留引擎值的本地副本
4. 逻辑错：状态机漏分支、竞态、丢失订阅

输出格式，只写这几节：
- 必挂（不修就编不过）
- 会出错（编得过但行为错）
- 可疑（需要问作者）
- 没问题的地方（一句话）

没发现问题就说没发现，别硬凑。每条指到文件和行号或函数名。"""


def read_key() -> str:
    k = os.environ.get("KIMI_API_KEY", "").strip()
    if k:
        return k
    if KEY_FILE.exists():
        return KEY_FILE.read_text(encoding="utf-8").strip()
    return ""


def call(key: str, model: str, prompt: str, max_tokens: int = 20000) -> tuple[int, str]:
    """发一次请求。

    **`max_tokens` 必须给。** 不给的话模型会一路输出到自己的上限，
    审一份两千行的文件时能写几十秒甚至几分钟，中途被读超时掐断 ——
    现象就是「HTTP 0: TimeoutError」，看着像服务挂了，其实是我们没设边界。
    （2026-12-13 连续三次超时，查下来服务正常、小请求 200。）

    超时也要给够：这是个长输出请求，60 秒不够。
    """
    body = json.dumps({
        "model": model,
        "messages": [
            {"role": "system", "content": SYSTEM},
            {"role": "user", "content": prompt},
        ],
        "temperature": 1,
        "max_tokens": max_tokens,
    }).encode("utf-8")
    req = urllib.request.Request(
        ENDPOINT, data=body,
        headers={"Authorization": "Bearer " + key,
                 "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=600) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        choice = data["choices"][0]
        text = choice["message"].get("content") or ""
        # 截断了要如实说，别让人以为审完了
        if choice.get("finish_reason") == "length":
            text += "\n\n（⚠️ 输出被 max_tokens 截断，这一轮只审到一半）"
        return 200, text
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as e:  # noqa: BLE001
        return 0, repr(e)


def main() -> int:
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        return 2

    key = read_key()
    if not key:
        print("没拿到 key。设环境变量 KIMI_API_KEY，或写进 tools/.kimi.key")
        return 2

    parts: list[str] = []
    for a in args:
        p = Path(a)
        if not p.is_absolute():
            p = ROOT / a
        if not p.exists():
            print(f"跳过（读不到）：{a}")
            continue
        text = p.read_text(encoding="utf-8", errors="replace")
        # 单份超 120k 字符就截，接口吃不下
        if len(text) > 120_000:
            text = text[:120_000] + "\n\n…（后面截掉了）"
        parts.append(f"===== {a} =====\n{text}")

    if not parts:
        print("没有可审的内容")
        return 2

    prompt = "审下面这些。主人的项目叫 near（iOS SwiftUI 客户端，连本机 DSH 引擎）。\n\n" + "\n\n".join(parts)

    last = ""
    for model in MODELS:
        code, out = call(key, model, prompt)
        if code == 200:
            print(f"[用 {model} 审完]\n")
            print(out)
            OUT_FILE.write_text(f"# {model}\n\n{out}", encoding="utf-8")
            return 0
        last = f"{model} → HTTP {code}: {out[:300]}"
        print(f"[{model} 不通] {out[:160]}")

    print("\n全都不通。最后一次：" + last)
    return 1


if __name__ == "__main__":
    # **控制台是 GBK 的，模型的输出里什么符号都可能有。**
    # 不改的话 `print(out)` 会在 `⚠`、各种 emoji、甚至某些中文引号上抛
    # UnicodeEncodeError —— 那时审已经审完了，只是打不出来，
    # 但退出码是 1、看上去像失败（踩过一次，白重跑一遍六分钟的请求）。
    # 换成 backslashreplace，编不了的就写成转义，正文一个字不丢。
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="backslashreplace")
        sys.stderr.reconfigure(encoding="utf-8", errors="backslashreplace")
    except Exception:  # noqa: BLE001
        pass
    raise SystemExit(main())
