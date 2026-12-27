"""Offline synthetic fixtures only. No requests to GitHub, Telegram or DeepSeek."""
import os
from pathlib import Path
import plistlib
import secrets
import shutil
import subprocess
import sys
import tempfile
import zipfile

repo = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(repo / "tools"))
import owner_ipa as owner


def reject(fn, *args):
    try:
        fn(*args)
    except (ValueError, FileExistsError):
        return
    raise AssertionError("unexpected success")


with tempfile.TemporaryDirectory() as folder:
    base = Path(folder)
    os.environ.update(HOME=folder, USERPROFILE=folder, GITHUB_SHA="abcdef12345")
    token = "test-" + secrets.token_hex(24)
    os.environ.pop("DS_KEY", None)
    owner.HELPER = Path(shutil.copy(owner.HELPER, base))
    subprocess.run(["node", owner.HELPER, "init"], check=True)
    source = base / "Info.plist"
    release = base / "public.zip"
    private = base / "owner.zip"
    for enabled in (False, True):
        if enabled:
            os.environ["DS_KEY"] = token + "\n"
        shutil.copy(repo / "ios/Near/Info.plist", source)
        owner.prepare(source)
        assert token.encode() not in source.read_bytes()
        reject(owner.prepare, source)
        with zipfile.ZipFile(release, "w", zipfile.ZIP_DEFLATED) as dst:
            dst.write(source, owner.INFO)
            dst.writestr("Payload/Near.app/Near", b"fixture")
            symlink = zipfile.ZipInfo("Payload/Near.app/test-link")
            symlink.external_attr = 0o120777 << 16
            dst.writestr(symlink, b"Near")
        owner.verify(source, release)
        before = release.read_bytes()
        assert owner.personalize(release, private) == enabled
        assert private.exists() == enabled and release.read_bytes() == before
    reject(owner.personalize, release, private)
    with zipfile.ZipFile(private) as check:
        meta = owner.metadata(check)
        assert meta["DSKey"] == token and owner.SEALED not in meta
        assert check.read("Payload/Near.app/Near") == b"fixture"
        assert check.getinfo("Payload/Near.app/test-link").external_attr == symlink.external_attr
    os.environ["GITHUB_SHA"] = "1234567"
    reject(owner.verify, source, release)
    print("PASS public metadata, missing secret, private round-trip, commit, links and overwrite guard")
