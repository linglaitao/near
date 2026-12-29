// Run in files/ from the composed runtime. Exercise the actual manager with a
// minimal no-HMR host. No registry or external engine is required.
import assert from 'node:assert/strict';
import { mkdir, mkdtemp, readFile, writeFile, copyFile, unlink } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { registerHooks } from 'node:module';
import { pathToFileURL } from 'node:url';

const windows = process.platform === 'win32';
if (windows) {
  // Windows cannot open directories for fsync, and path.relative uses '\'.
  // Adapt only these POSIX filesystem operations in the disposable fixture.
  registerHooks({ load(url, context, next) {
    const result = next(url, context);
    if (!url.includes('/runtime/ohos/plugins/')) return result;
    let source = result.source.toString();
    if (url.endsWith('/store.mjs')) source = source
      .replace('function syncDirectory(path) {', 'function syncDirectory(path) { return;')
      .replace("relative(join(root, 'generations'), destination)", "relative(join(root, 'generations'), destination).split(sep).join('/')");
    if (url.endsWith('/installer.mjs')) source = source.replace('const file = await open(path, constants.O_RDONLY', 'if (info.isDirectory()) return; const file = await open(path, constants.O_RDONLY');
    if (url.endsWith('/store.mjs') || url.endsWith('/installer.mjs'))
      source = source.replaceAll('constants.O_RDONLY', 'constants.O_RDWR');
    return { ...result, source };
  } });
}
Object.defineProperty(process, 'platform', { value: 'darwin' });
const fromRuntime = path => import(pathToFileURL(resolve(path)).href);
const root = await mkdtemp(resolve('fixture-'));
const home = join(root, '.dsh'), dir = join(home, 'profiles', 'web');
const incoming = join(root, '.plugins');
await mkdir(dir, { recursive: true });
await mkdir(incoming);
process.env.DSH_HOME = home;
globalThis.fetch = () => { throw new Error('unexpected network request'); };
await fromRuntime('runtime/ohos/plugins/preload.mjs');
const backend = globalThis[Symbol.for('dsh.go.ohos.plugins')];
assert.equal(typeof backend?.run, 'function');
const { PluginManager } = await fromRuntime('node_modules/@deepseek-ai/dsh-plugin-manager/lib/index.js');
const boot = await fromRuntime('node_modules/@deepseek-ai/dsh-app-boot/lib/index.js');
const installAnchor = resolve('package.json');
const profile = { name: 'web', home, dir, installAnchor, patchPath: join(dir, 'cordis.patch.yml'),
  startedBundles: [], skippedBundles: [], overlays: [] };
const ctx = { get() {}, emit() {}, async parallel() {}, loader: { entries: () => [] } };
const manager = Object.assign(Object.create(PluginManager.prototype), {
  ownerContext: ctx, ctx, profile, abort: new AbortController(), packageOperations: new Set(),
  managementBundles: new Set(), installedFrom: new Map(), installs: new Map(),
  configuredRegistries: { registry: null, fallbackRegistries: [] },
});
const manifest = join(dir, 'package.json');
const read = async () => JSON.parse(await readFile(manifest, 'utf8'));
await writeFile(manifest, JSON.stringify({ name: 'fixture', private: true, dsh: { profile: { bundles: [] } } }));
const spec = join(incoming, '8759e813-4e46-4b35-8d2e-9e277728ace1.zip');
await copyFile(process.argv[2], spec);
assert(backend.accepts(spec));
const receipt = await manager.installBundle(spec, { requestId: 'test', enabled: false });
assert.equal(receipt.application, 'restart-required', JSON.stringify(receipt));
const name = 'near-offline-test';
assert.equal(receipt.bundle, name);
assert.equal((await read()).dependencies[name], '1.2.3');
const row = async () => (await manager.listBundles()).find(b => b.name === name);
assert.equal((await row()).enabled, false);
for (const enabled of [true, false, true]) {
  const change = await manager.setBundleEnabled(name, enabled);
  assert.equal(change.application, 'restart-required', JSON.stringify(change));
  assert.equal((await row()).enabled, enabled);
  assert.equal((await read()).private, true);
  assert.equal(boot.readProfilePatches('dsh', profile).length > 0, enabled);
}
assert.equal((await manager.installBundle(spec, { enabled: false })).application, 'failed');
assert.equal((await row()).enabled, true);
await unlink(spec);
const loaded = boot.loadProfileDirectory('dsh', dir, installAnchor);
const resolution = await boot.createRuntimeResolution({ installAnchor, home, profile: { ...profile, ...loaded } });
assert(resolution.localPackageNames.includes(name));
const pkg = loaded.layers.find(layer => layer.packageName === name);
assert.equal(await readFile(join(pkg.packageDir, 'index.js'), 'utf8'), 'module.exports = {}');
assert.equal((await row()).rows[0].rowId, 'near-test');
assert.equal(boot.readProfilePatches('dsh', profile).length, 1);
console.log('PASS iOS preload, ZIP, profile transaction, install/list, enable/disable, patch reload, duplicate rollback, resolution after staging cleanup');

// Exercise the public agent tool, including the manager's generation transaction.
const { apply } = await fromRuntime('node_modules/@deepseek-ai/dsh-plugin-manager/lib/types/tools.js');
const { packTar } = await fromRuntime('runtime/ohos/process/node_modules/modern-tar/dist/web/index.js');
const { gzipSync } = await import('node:zlib');
let tool;
apply({ tools: { register(t) { tool = t; } }, pluginManager: manager, get() {},
  sandboxPolicy: { resolve: () => ({ mode: 'danger-full-access' }) } });
const invoke = async args => JSON.parse(await tool.execute(args, { signal: new AbortController().signal }));
const workspace = join(root, 'workspace');
await mkdir(workspace);
assert(!backend.accepts(join(root, '.dsh', 'profiles')));
assert(!backend.accepts('file:../outside'));
for (const [i, suffix] of ['.tar.gz', '.tgz', ''].entries()) {
  const bundle = 'near-workspace-' + i, file = join(workspace, 'local package' + suffix);
  const contents = {
    'package.json': JSON.stringify({ name: bundle, version: '1.3.3', dsh: { bundle: { patch: './cordis.patch.yml' } } }),
    'cordis.patch.yml': '- insert:\n    - id: local-' + i + '\n      name: ' + bundle + '\n',
    'index.js': 'module.exports = {}',
  };
  if (suffix) {
    const entries = Object.entries(contents).map(([name, value]) => ({
      header: { name: 'package/' + name, size: Buffer.byteLength(value), type: 'file' }, data: Buffer.from(value),
    }));
    await writeFile(file, gzipSync(await packTar(entries)));
  } else {
    await mkdir(file);
    for (const [name, data] of Object.entries(contents)) await writeFile(join(file, name), data);
  }
  const target = i === 0 ? file : i === 1 ? pathToFileURL(file).href : 'file:local package';
  const result = await invoke({ action: 'install_bundle', target });
  assert.equal(result.bundle, bundle, JSON.stringify(result).slice(0, 700));
  assert((await invoke({ action: 'list_bundles' })).entries.some(row => row.name === bundle && row.enabled));
  assert.equal((await read()).dependencies[bundle], '1.3.3');
}
assert.equal((await invoke({ action: 'reload' })).application, 'restart-required');
console.log('PASS plugin_manager install_bundle tar.gz, file URL TGZ, file: directory, list_bundles, reload');
