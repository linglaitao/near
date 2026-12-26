"""python scripts/check_local_plugin.py — exercise the shipped backend and ZIP reader offline."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile

ios = Path(__file__).resolve().parents[1] / "ios"
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp).resolve()
    output = root / "engine-runtime.zip"
    subprocess.run([sys.executable, ios / "PluginSource/compose.py",
                    ios / "Resources/engine-runtime.zip", output], check=True)
    with zipfile.ZipFile(ios / "Resources/engine-runtime.zip") as original:
        old = {f["path"]: f for f in json.loads(original.read("manifest.json"))["files"]}
    with zipfile.ZipFile(output) as z:
        files = json.loads(z.read("manifest.json"))["files"]
        assert {f["path"] for f in files if old.get(f["path"]) != f} == {
            "runtime/ohos/plugins/backend.mjs", "runtime/ohos/plugins/local.mjs"
        }
        assert set(old).issubset(f["path"] for f in files)
        assert z.namelist() == ["manifest.json"] + ["files/" + f["path"] for f in files]
        for f in files:
            name = "files/" + f["path"]
            info = z.getinfo(name)
            assert info.compress_type == 8 and not info.extra and info.file_size == f["size"]
            if f["path"].startswith(("runtime/ohos/plugins/", "runtime/ohos/process/node_modules/modern-tar/",
                                     "node_modules/semver/")):
                assert hashlib.sha256(z.read(name)).hexdigest() == f["sha256"]
                z.extract(name, root)

    incoming = root / ".plugins"
    incoming.mkdir()
    directory = incoming / "8759e813-4e46-4b35-8d2e-9e277728ace1"
    directory.mkdir()
    package = {"name": "@near/local-test", "version": "1.2.3",
               "dsh": {"bundle": {"patch": "./cordis.patch.yml"}}}
    (directory / "package.json").write_text(json.dumps(package))
    (directory / "cordis.patch.yml").write_text("- insert:\n    - id: local-check\n      name: near-local-test\n")
    (directory / "index.js").write_text("module.exports = 1")
    with zipfile.ZipFile(directory.with_suffix(".zip"), "w", zipfile.ZIP_DEFLATED) as z:
        for path in directory.iterdir():
            z.write(path, "wrapper/" + path.name)
    with zipfile.ZipFile(root / "unsafe.zip", "w") as z:
        z.writestr("package.json", json.dumps(package))
        z.writestr("../nested/outside", "invalid")
    subprocess.run(["node", "--input-type=module", "-", directory.name], cwd=root, check=True,
                   encoding="utf-8", input=r"""
import assert from 'node:assert/strict';
import { readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { createPluginBackend } from './files/runtime/ohos/plugins/backend.mjs';
import { localSource } from './files/runtime/ohos/plugins/local.mjs';
import { createRegistry } from './files/runtime/ohos/plugins/registry.mjs';
import { resolveGraph } from './files/runtime/ohos/plugins/graph.mjs';
import { extractPackage } from './files/runtime/ohos/plugins/archive.mjs';
const dir = process.cwd(), path = join(dir, '.plugins', process.argv[2]);
const profile = join(dir, 'package.json');
await writeFile(profile, '{}');
process.env.DSH_HOME = join(dir, '.dsh');
const backend = createPluginBackend();
const offline = () => { throw new Error('unexpected network access'); };
assert.equal(backend.accepts(path), true);
assert.equal(backend.accepts(path + '.zip'), true);
assert.equal(backend.accepts(join(dir, process.argv[2])), false);
assert.equal(backend.accepts('@example/plugin@1.0.0'), true);
async function resolve(spec) {
  const source = await localSource(dir, ['add', spec], offline);
  const client = createRegistry({ fetchImpl: source.fetch });
  const graph = await resolveGraph({ spec: source.args[1], registryClient: client });
  const { resolved, name, version, integrity } = graph.nodes[0];
  const archivePath = join(dir, 'archive.tgz');
  await writeFile(archivePath, new Uint8Array(await (await source.fetch(resolved, {})).arrayBuffer()));
  const result = await extractPackage({ archivePath, integrity, stagingRoot: dir, name, version });
  assert.equal(await readFile(join(result.directory, 'index.js'), 'utf8'), 'module.exports = 1');
}
await resolve(path);
await resolve(path + '.zip');
await writeFile(profile, JSON.stringify({ dependencies: { '@near/local-test': '1.1.0' } }));
await assert.rejects(resolve(path + '.zip'), /已安装/);
await writeFile(profile, '{}');
await assert.rejects(resolve(join(dir, 'unsafe.zip')), /插件路径无效/);
const json = join(path, 'package.json');
const pkg = JSON.parse(await readFile(json, 'utf8'));
await writeFile(json, JSON.stringify({ ...pkg, dsh: { bundle: [] } }));
await assert.rejects(resolve(path), /dsh\.bundle\.patch/);
await writeFile(json, JSON.stringify({ ...pkg, dsh: { bundle: { patch: '../outside.yml' } } }));
await assert.rejects(resolve(path), /dsh\.bundle\.patch/);
await writeFile(json, JSON.stringify({ ...pkg, scripts: { postinstall: 'false' } }));
await assert.rejects(resolve(path), /installation script is unsupported/);
console.log('PASS: incremental runtime, folder, ZIP, scoped name, no network, path guard, existing package and install policy');
""")
