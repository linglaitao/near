"""Prepare public build metadata and personalize an unsigned copy before private signing."""
import argparse
import base64
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import zipfile

INFO = "Payload/Near.app/Info.plist"
SEALED = "NearSealedDSKey"
HELPER = Path(__file__).with_name("owner-key.mjs")


def envelope(action, commit, data):
    result = subprocess.run(["node", HELPER, action, commit], input=data, stdout=subprocess.PIPE,
                            env={k: v for k, v in os.environ.items() if k != "DS_KEY"})
    if result.returncode:
        raise ValueError("无法处理自用包密钥，请核对本机分发私钥和构建版本")
    return result.stdout


def validate(key):
    if not key or key.startswith("__") or not key.isascii() or not key.isprintable() or " " in key:
        raise ValueError("DS_KEY 为空、含空白或仍为占位符")
    return key


def prepare(path):
    meta = plistlib.loads(path.read_bytes())
    if meta.get("DSKey") != "__DS_KEY__" or meta.get("NearBuildCommit") != "__BUILD_COMMIT__" or SEALED in meta:
        raise ValueError("Info.plist 构建占位符已改变")
    commit = os.environ["GITHUB_SHA"][:7]
    if not re.fullmatch("[0-9a-f]{7}", commit):
        raise ValueError("无效的构建版本")
    meta.update(DSKey="", NearBuildCommit=commit)
    key = os.environ.get("DS_KEY", "").strip()
    if key:
        blob = envelope("seal", commit, validate(key).encode())
        meta[SEALED] = base64.b64encode(blob).decode("ascii")
        print("DS_KEY 已加密，公开 IPA 不含明文，需在分发机生成自用副本")
    else:
        print("::warning::本次构建无法取得 DS_KEY，未包含自用密钥。请核对仓库 Actions secrets。")
    path.write_bytes(plistlib.dumps(meta, sort_keys=False))


def metadata(archive):
    if archive.namelist().count(INFO) != 1:
        raise ValueError("缺少或重复的 Near.app/Info.plist")
    return plistlib.loads(archive.read(INFO))


def verify(source, ipa):
    expected = plistlib.loads(source.read_bytes())
    with zipfile.ZipFile(ipa) as archive:
        actual = metadata(archive)
    if actual.get("DSKey") != "" or actual.get("NearBuildCommit") != os.environ["GITHUB_SHA"][:7]:
        raise ValueError("公开 IPA 密钥或版本校验失败")
    if actual.get(SEALED) != expected.get(SEALED):
        raise ValueError("打包后自用密钥封装不匹配")
    print("公开 IPA 校验通过，分发密钥封装", "已包含" if SEALED in actual else "未配置")


def personalize(ipa, destination):
    """Return False for builds with no secret. Never modify the release or a signed app."""
    with zipfile.ZipFile(ipa) as src:
        meta = metadata(src)
        if meta.get("DSKey"):
            raise ValueError("包已含密钥，禁止作为公开包处理")
        if SEALED not in meta:
            return False
        if "Payload/Near.app/_CodeSignature/CodeResources" in src.namelist():
            raise ValueError("请在重签之前使用未签名包")
        key = validate(envelope("open", meta["NearBuildCommit"],
                                base64.b64decode(meta.pop(SEALED), validate=True)).decode("ascii"))
        meta["DSKey"] = key
        # Exclusive creation prevents overwriting the release or any previous copy.
        fd = os.open(destination, os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_BINARY", 0), 0o600)
        try:
            with os.fdopen(fd, "wb") as stream, zipfile.ZipFile(stream, "w") as dst:
                for entry in src.infolist():
                    if entry.filename == INFO:
                        dst.writestr(entry, plistlib.dumps(meta, fmt=plistlib.FMT_BINARY, sort_keys=False))
                    else:
                        with src.open(entry) as original, dst.open(entry, "w") as copy:
                            shutil.copyfileobj(original, copy, 1024 * 1024)
            with zipfile.ZipFile(destination) as check:
                if metadata(check) != meta or check.testzip() is not None:
                    raise ValueError("自用副本校验失败")
        except BaseException:
            destination.unlink(missing_ok=True)
            raise
    return True


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "verify", "personalize"))
    parser.add_argument("source", type=Path)
    parser.add_argument("target", type=Path, nargs="?")
    args = parser.parse_args()
    if args.action == "prepare":
        prepare(args.source)
    elif args.target is None:
        parser.error("请指定目标 IPA")
    elif args.action == "verify":
        verify(args.source, args.target)
    elif not personalize(args.source, args.target):
        parser.error("构建没有取得 DS_KEY，未生成自用副本")
    else:
        print("自用 IPA 已校验。仅限私下重签安装，切勿公开。")
