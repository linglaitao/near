"""Add the local source to the packaged iOS plugin backend, retaining RuntimeArchive's ZIP32 layout."""
import hashlib
import json
from pathlib import Path
import sys
import zipfile

PLUGINS = "runtime/ohos/plugins/"


def adapt(backend):
    # Fail at build time if the upstream package backend changes its contract.
    anchors = {
        "    accepts(spec) {": """    accepts(spec) {
      if (isNearImport(spec)) return true;""",
        "      return runProfileOperation(context, args, { ...options, fetchImpl, hostPackages });": """
      if (args[0] === 'add' && isNearImport(args[1])) {
        const { localSource } = await import('./local.mjs');
        const source = await localSource(context.dir, args, fetchImpl, options.signal);
        return runProfileOperation(context, source.args, { ...options, fetchImpl: source.fetch, hostPackages });
      }
      return runProfileOperation(context, args, { ...options, fetchImpl, hostPackages });""",
    }
    for anchor, replacement in anchors.items():
        if backend.count(anchor) != 1:
            raise ValueError("Review local plugin source for the new engine backend")
        backend = backend.replace(anchor, replacement)
    return (backend + r"""
import { dirname, join, basename } from 'node:path';
function isNearImport(spec) {
  const home = process.env.DSH_HOME;
  return home && typeof spec === 'string' &&
    /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}(?:\.zip)?$/.test(basename(spec)) &&
    spec === join(dirname(home), '.plugins', basename(spec));
}
""").encode()


def compose(src, dst):
    if src.resolve() == dst.resolve():
        raise ValueError("Runtime output must be a separate file")
    with zipfile.ZipFile(src) as original:
        manifest = json.loads(original.read("manifest.json"))
        backend = PLUGINS + "backend.mjs"
        additions = {
            backend: adapt(original.read("files/" + backend).decode()),
            PLUGINS + "local.mjs": Path(__file__).with_name("local.mjs").read_bytes(),
        }
        files = {f["path"]: f for f in manifest["files"]}
        if hashlib.sha256(original.read("files/" + backend)).hexdigest() != files[backend]["sha256"]:
            raise ValueError("Unexpected plugin backend digest")
        for path, data in additions.items():
            files[path] = dict(path=path, size=len(data), sha256=hashlib.sha256(data).hexdigest())
        manifest["files"] = list(files.values())
        dst.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(dst, "w", allowZip64=False) as output:
            output.writestr("manifest.json", json.dumps(manifest).encode())
            for path, item in files.items():
                data = additions[path] if path in additions else original.read("files/" + path)
                if len(data) != item["size"] or hashlib.sha256(data).hexdigest() != item["sha256"]:
                    raise ValueError("Corrupt runtime entry: " + path)
                output.writestr("files/" + path, data, zipfile.ZIP_DEFLATED)


if __name__ == "__main__":
    compose(Path(sys.argv[1]), Path(sys.argv[2]))
