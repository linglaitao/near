"""Build the shipped runtime and exercise both OHOS dispatchers with Node 24."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile

repo = Path(__file__).resolve().parents[1]
src = repo / "ios/Resources/engine-runtime.zip"
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory).resolve()
    dst = root / "runtime.zip"
    subprocess.run([sys.executable, repo / "ios/PluginSource/compose.py", src, dst, "--guest-migration"], check=True)
    with zipfile.ZipFile(src) as old, zipfile.ZipFile(dst) as archive:
        def entries(z):
            return {f["path"]: f for f in json.loads(z.read("manifest.json"))["files"]}

        before, after = entries(old), entries(archive)
        assert before.keys() <= after.keys()
        assert {p for p in after if before.get(p) != after[p]} == {
            "runtime/ohos/plugins/backend.mjs", "runtime/ohos/plugins/local.mjs",
            "runtime/ohos/process/near-shell.mjs", "runtime/ohos/process/runtime.mjs",
            "runtime/ios/guest/overrides/runtime/ohos/process/runtime.mjs",
        }
        for path, entry in after.items():
            if path.startswith(("runtime/ohos/", "runtime/ios/", "node_modules/@deepseek-ai/dsh-subprocess",
                                "node_modules/@deepseek-ai/cordis/", "node_modules/@deepseek-ai/cosmokit/",
                                "node_modules/@deepseek-ai/dsh-timeout/", "node_modules/@deepseek-ai/dsh-http-proxy/")):
                name = "files/" + path
                assert hashlib.sha256(archive.read(name)).hexdigest() == entry["sha256"]
                archive.extract(name, root)
    for flavor in ("default", "ios"):
        preload = ["--import", "./runtime/ios/guest/overrides.mjs"] if flavor == "ios" else []
        subprocess.run(["node", *preload, repo / "scripts/test_guest_migration.mjs", flavor],
                       cwd=root / "files", check=True)
