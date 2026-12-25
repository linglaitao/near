# -*- coding: utf-8 -*-
"""PreToolUse 守卫：危险 shell 命令要求确认/拒绝；保护关键文件（检查脚本、更新清单）。"""
import json
import re
import sys

DANGEROUS = [
    (r"\brm\s+-rf?\b.*(?:/|\\\\)\s*$", "递归删除根目录"),
    (r"\brm\s+-rf?\s+(?:~|\$HOME|C:\\\\|/)\b", "递归删除用户目录或根目录"),
    (r"git\s+push\s+(?:--force|-f)\b", "强推远端"),
    (r"git\s+reset\s+--hard\b", "硬重置工作区"),
    (r"\bformat\s+[a-z]:", "格式化磁盘"),
    (r"\b(?:diskpart|bcdedit|shutdown|Restart-Computer)\b", "系统级操作"),
    (r"\bRemove-Item\b.*-Recurse.*(?:C:\\\\|C:/|~|\\$HOME)", "递归删除系统/用户目录"),
    (r"\bgit\s+checkout\s+--\s+\.\b", "丢弃全部本地改动"),
]

# 这些文件不允许 agent 擅自改
PROTECTED = [r"tools[/\\]preflight\.mjs", r"tools[/\\]verify-[^/\\]+\.mjs"]


def main():
    try:
        ev = json.load(sys.stdin)
    except Exception:
        return 0
    tool = ev.get("tool_name", "")
    inp = ev.get("tool_input") or {}
    cmd = inp.get("command") or ""
    if isinstance(cmd, list):
        cmd = " ".join(str(x) for x in cmd)
    cmd = str(cmd)

    if tool == "Bash":
        for pat, why in DANGEROUS:
            if re.search(pat, cmd):
                print(json.dumps({
                    "hookSpecificOutput": {
                        "hookEventName": "PreToolUse",
                        "permissionDecision": "deny",
                        "permissionDecisionReason": "危险命令被 hook 拦下（%s）：%s。确需执行请由用户手动操作。" % (why, cmd[:200]),
                    }
                }, ensure_ascii=False))
                return 0
    if tool == "apply_patch":
        for p in PROTECTED:
            if re.search(p, cmd):
                print(json.dumps({
                    "hookSpecificOutput": {
                        "hookEventName": "PreToolUse",
                        "permissionDecision": "deny",
                        "permissionDecisionReason": "检查脚本不允许由 agent 擅自修改（%s）。确实要改请先征得用户同意。" % p,
                    }
                }, ensure_ascii=False))
                return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
