"""Add the local source to the packaged iOS plugin backend, retaining RuntimeArchive's ZIP32 layout."""
import argparse
import hashlib
import json
from pathlib import Path
import zipfile

PLUGINS = "runtime/ohos/plugins/"
PROCESS = "runtime/ohos/process/"


def adapt_shell(source):
    # Keep the original host/session roots for DSH, Linux, owned Git and directory grants.
    # Only the per-command virtual shell and its Node worker see the migration mount.
    edits = {
        "          const cwd = grant ? resolve(spec.cwd) : realpathSync(resolve(spec.cwd));": """
          const cwd = grant ? resolve(spec.cwd) : realpathSync(resolve(spec.cwd));
          const migration = migrationRoot(this.workspaceRoots, name, policy, grant);
          const allowed = migration ? [...this.roots, migration] : this.roots;""",
        "!this.roots.some(root => isInside(root, cwd))": "!allowed.some(root => isInside(root, cwd))",
        "          if (!grant && !roots.some(root => isInside(root, cwd))) {": """
          const shellRoots = migration ? distinctRoots([migration, ...roots]) : roots;
          const shellPolicy = migration ? { ...policy, workspaceRoot: migration } : policy;
          if (!grant && !shellRoots.some(root => isInside(root, cwd))) {""",
        "args: argv.slice(1), cwd, roots,": "args: argv.slice(1), cwd, roots: shellRoots,",
        "workspaceRoots: [policy?.workspaceRoot ?? cwd]": "workspaceRoots: [shellPolicy?.workspaceRoot ?? cwd]",
        "argv: [name, ...argv.slice(1)], cwd, policy,\n                roots, linuxCommands:":
            "argv: [name, ...argv.slice(1)], cwd, policy: shellPolicy,\n                roots: shellRoots, linuxCommands:",
    }
    for old, new in edits.items():
        if source.count(old) != 1:
            raise ValueError("Review shell migration against the new OHOS runtime: " + old)
        source = source.replace(old, new)
    # The iOS loader preserves the URL of the original OHOS module.
    return ("import { migrationRoot } from './near-shell.mjs';\n" + source).encode()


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


def ios_reply_format(archive, files):
    # 每次模型请求组装系统提示的公共路径。保留用户消息原文，也不依赖 MCP 在线。
    path = "node_modules/@deepseek-ai/dsh-agent-loop/lib/index.js"
    data = archive.read("files/" + path)
    anchor = b"const renderedPrompt = renderPrompt(assembly);"
    if hashlib.sha256(data).hexdigest() != files[path]["sha256"] or data.count(anchor) != 1:
        raise ValueError("Review iOS reply format placement in agent loop")
    rules = """Markdown by default (## headings, lists, tasks, quotes, code, **bold**, links). Compare in tables. Math: $x$ or $$x$$. Embed direct HTTPS image (png/jpg/jpeg/gif/webp/heic) or video (mp4/mov/m4v/m3u8) URLs one per line. Rare emphasis: <span style="color:#e11d48">Warning</span>. Never invent URLs or data.
Follow user format. Choose JSON fences as needed.
Chart: line=trend, bar=amounts, pie=shares (max 8, >=0, sum>0). Unique labels, numeric values. Chart/timeline: title optional, max 32 rows.
```near-chart
{"type":"line","title":"Sales","data":[["Jan",3],["Feb",5]]}
```
Ordered milestones [time,event]:
```near-timeline
{"title":"Trip","events":[["09:00","Meet"],["10:00","Go"]]}
```
Tappable tasks (only title required):
```near-card
{"title":"Pack","body":"Trip","items":["Keys"],"url":"https://example.org"}
```"""
    suffix = "\n\n" + rules
    if len(suffix.encode("utf-8")) > 900:
        raise ValueError("Near reply instructions exceed 900 bytes")
    literal = json.dumps(suffix).encode()
    return path, data.replace(anchor, anchor[:-1] + b" + " + literal + b";")


def ios_plugin_modules(archive, files):
    # 只给 iOS 包接通已有的纯 JS 安装器和 profile 解析器。
    # 不改全局 process.platform，不放开 pnpm、构建脚本或原生模块。
    scope = "node_modules/@deepseek-ai/"
    boot, = (p for p in files if p.startswith(scope + "dsh/lib/profile-boot-") and p.endswith(".js"))
    gates = {
        PLUGINS + "preload.mjs": 1,
        scope + "dsh-plugin-manager/lib/index.js": 8,
        scope + "dsh-app-boot/lib/index.js": 4,
        scope + "dsh-app-boot/lib/worker/profile-resolution-bootstrap.js": 1,
        boot: 1,
    }
    for path, expected in gates.items():
        data = archive.read("files/" + path)
        if hashlib.sha256(data).hexdigest() != files[path]["sha256"]:
            raise ValueError("Unexpected plugin module digest: " + path)
        gate = b"process.platform === 'openharmony'" if path == PLUGINS + "preload.mjs" else b'process.platform === "openharmony"'
        if data.count(gate) != expected:
            raise ValueError("Review plugin platform gates: " + path)
        yield path, data.replace(gate, b'(["darwin", "ios", "openharmony"].includes(process.platform))')
    path = PLUGINS + "graph.mjs"
    data = archive.read("files/" + path)
    os_field = b"['os', 'openharmony']"
    if hashlib.sha256(data).hexdigest() != files[path]["sha256"] or data.count(os_field) != 1:
        raise ValueError("Review plugin OS compatibility check")
    yield path, data.replace(os_field, b"['os', process.platform]")


def compose(src, dst, *, guest_migration=False, ios_plugins=False):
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
        if ios_plugins:
            additions.update(ios_plugin_modules(original, files))
            path, data = ios_reply_format(original, files)
            additions[path] = data
        if guest_migration:
            additions[PROCESS + "near-shell.mjs"] = Path(__file__).with_name("shell-migration.mjs").read_bytes()
            for prefix in ("", "runtime/ios/guest/overrides/"):
                path = prefix + PROCESS + "runtime.mjs"
                data = original.read("files/" + path)
                if hashlib.sha256(data).hexdigest() != files[path]["sha256"]:
                    raise ValueError("Unexpected OHOS runtime digest")
                additions[path] = adapt_shell(data.decode())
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
    parser = argparse.ArgumentParser()
    parser.add_argument("src", type=Path)
    parser.add_argument("dst", type=Path)
    parser.add_argument("--guest-migration", action="store_true")
    parser.add_argument("--ios-plugins", action="store_true")
    args = parser.parse_args()
    compose(args.src, args.dst, guest_migration=args.guest_migration, ios_plugins=args.ios_plugins)
