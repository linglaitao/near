# -*- coding: utf-8 -*-
"""PostToolUse：改完文件后检查 git diff 是否有冲突标记、空白错误，只提示不阻断。"""
import json
import subprocess
import sys


def main():
    try:
        ev = json.load(sys.stdin)
    except Exception:
        return 0
    tool = ev.get("tool_name", "")
    if tool not in ("apply_patch", "Bash"):
        return 0
    cwd = ev.get("cwd") or "."
    try:
        diff = subprocess.run(
            ["git", "-c", "core.autocrlf=false", "diff", "--check"],
            cwd=cwd, capture_output=True, text=True, timeout=20,
            encoding="utf-8", errors="replace")
    except Exception:
        return 0
    out = (diff.stdout or "").strip()
    if out:
        print(json.dumps({
            "systemMessage": "git diff --check 发现问题（空白/冲突标记）：\n" + out[:800]
        }, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
