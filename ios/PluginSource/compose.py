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
      if (nearImportPath(spec)) return true;""",
        "      return runProfileOperation(context, args, { ...options, fetchImpl, hostPackages });": """
      const local = args[0] === 'add' && nearImportPath(args[1]);
      if (local) {
        const { localSource } = await import('./local.mjs');
        const source = await localSource(context.dir, ['add', local, ...args.slice(2)], fetchImpl, options.signal);
        return runProfileOperation(context, source.args, { ...options, fetchImpl: source.fetch, hostPackages });
      }
      return runProfileOperation(context, args, { ...options, fetchImpl, hostPackages });""",
    }
    for anchor, replacement in anchors.items():
        if backend.count(anchor) != 1:
            raise ValueError("Review local plugin source for the new engine backend")
        backend = backend.replace(anchor, replacement)
    return (backend + r"""
import { dirname, join, basename, resolve, sep, isAbsolute } from 'node:path';
import { fileURLToPath } from 'node:url';
function nearImportPath(spec) {
  const home = process.env.DSH_HOME;
  if (!home || typeof spec !== 'string' || !spec || spec.includes('\0')) return;
  const root = dirname(home), workspace = join(root, 'workspace');
  let path = spec;
  if (spec.startsWith('file:')) {
    try {
      path = spec.startsWith('file://') ? fileURLToPath(spec) : decodeURIComponent(spec.slice(5));
    } catch { return; }
  } else if (!isAbsolute(spec) && !spec.startsWith('./')) return;
  if (path.startsWith('/root/workspace/')) path = path.slice('/root/workspace/'.length);
  const file = resolve(workspace, path);
  if (file.startsWith(workspace + sep)) return file;
  if (file === join(root, '.plugins', basename(file)) &&
      /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}(?:\.zip|\.tgz|\.tar\.gz)?$/.test(basename(file))) return file;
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
        if path.endswith("dsh-plugin-manager/lib/index.js"):
            source = data.decode()
            old = 'parsed.kind !== "registry") return refused("invalid-spec", "鸿蒙'
            if source.count(old) != 1:
                raise ValueError("Review local plugin precheck")
            source = source.replace(old, 'parsed.kind !== "registry" && !ohosPluginPackages()?.accepts(spec)) return refused("invalid-spec", "iOS')
            source = source.replace("仅支持注册表中的纯 JS 插件；Git、本地路径和直接归档请交给已连接的电脑安装。", "支持注册表、工作区目录和本地 ZIP/TGZ 纯 JS 插件。")
            source = source.replace("鸿蒙本机仅支持注册表纯 JS 包，不运行安装脚本", "iOS 本机支持注册表、工作区目录和本地 ZIP/TGZ 纯 JS 包，不运行安装脚本")
            data = source.replace("OHOS_PLUGIN_", "IOS_PLUGIN_").encode()
        yield path, data.replace(gate, b'(["darwin", "ios", "openharmony"].includes(process.platform))')
    # 仅改 iOS 生成物。保留原存储路径和后端符号以兼容既有 generations。
    for leaf in ("archive", "installer", "registry", "resolution", "store"):
        path = PLUGINS + leaf + ".mjs"
        data = archive.read("files/" + path)
        if hashlib.sha256(data).hexdigest() != files[path]["sha256"]:
            raise ValueError("Unexpected plugin installer digest: " + path)
        yield path, data.decode().replace("OHOS_PLUGIN_", "IOS_PLUGIN_").replace("鸿蒙", "iOS").encode()
    path = scope + "dsh-plugin-manager/lib/types/tools.js"
    data = archive.read("files/" + path)
    if hashlib.sha256(data).hexdigest() != files[path]["sha256"] or data.count(b"case 'install_bundle':") != 1:
        raise ValueError("Review plugin_manager actions")
    source = data.decode().replace("'install_bundle', 'remove_bundle'", "'install_bundle', 'reload', 'remove_bundle'")
    source = source.replace("List plugins or bundles", "Use reload to refresh the active profile. install_bundle accepts workspace directories, ZIP, TGZ and file: paths. List plugins or bundles")
    source = source.replace("case 'install_bundle':", """case 'reload': {
                    const outcome = await manager.publishAndReload();
                    const restartReason = outcome.restartReason ?? (ctx.get('hmr') ? undefined : 'no-hmr');
                    return JSON.stringify({ ...outcome, restartReason,
                        application: restartReason ? 'restart-required' : 'applied' });
                }
                case 'install_bundle':""")
    yield path, source.encode()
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
            # 只在主引擎的 preload 采样，不给每个插件 worker 再装定时器。
            path = "runtime/ohos/preload.mjs"
            data = original.read("files/" + path)
            if hashlib.sha256(data).hexdigest() != files[path]["sha256"]:
                raise ValueError("Unexpected engine preload digest")
            additions[path] = data + b"\n" + Path(__file__).with_name("heap-sample.mjs").read_bytes()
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
