import assert from 'node:assert/strict';
import { mkdirSync, readFileSync, realpathSync, symlinkSync } from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import threads from 'node:worker_threads';

const flavor = process.argv[2];
const base = realpathSync(process.cwd());
const home = join(base, flavor, 'guest', 'root');
const ws = join(home, 'workspace');
const tmp = join(base, flavor, 'tmp');
const outside = join(base, flavor, 'guest', 'root-other');
for (const path of [ws, tmp, outside]) mkdirSync(path, { recursive: true });
symlinkSync(outside, join(ws, 'escape'), process.platform === 'win32' ? 'junction' : 'dir');
const load = path => import(pathToFileURL(join(base, 'runtime', path)));
process.env.NEAR_GUEST_MIGRATION_ROOT = home;
process.env.NEAR_GUEST_MIGRATION_UNTIL = String(Date.now() + 60000);

// Observe the real Worker's mounts. just-bash uses POSIX paths even on Windows.
let dispatched;
threads.Worker = class extends threads.Worker {
  constructor(file, options) {
    super(file, options);
    dispatched = options.workerData;
  }
};
syncBuiltinESMExports();
if (flavor === 'ios') {
  globalThis[Symbol.for('dsh.go.ios.guest.owner')] = {
    temporaryRoot: tmp, prepareRootGrant() {}, activateRootGrant() {}, dispose() {},
  };
}
const { VirtualSubprocessRuntime } = await load('ohos/process/runtime.mjs');
const { migrationRoot } = await load('ohos/process/near-shell.mjs');
const runtime = new VirtualSubprocessRuntime({ workspaceRoots: [ws], temporaryRoot: tmp });
const writable = { workspaceRoot: ws, mode: 'workspace-write' };
const run = async (cwd, policy, script = 'true') => {
  const cmd = ['bash', '-c', script];
  const argv = policy ? runtime.prepare(cmd, policy) : cmd;
  const handle = runtime.spawn({ argv, cwd, graceMs: 2000, env: { NEAR_GUEST_MIGRATION_ROOT: outside },
    stdio: { stdin: 'ignore', stdout: 'inherit', stderr: 'inherit' } });
  return (await handle.done).exitCode;
};
try {
  assert.equal(migrationRoot([ws], 'node', writable), home);
  assert.equal(migrationRoot([ws], 'git', writable), undefined);
  assert.equal(migrationRoot([ws], 'bash', writable, {}), undefined);
  assert.equal(migrationRoot([ws], 'sh', { ...writable, workspaceRoot: outside }), undefined);
  assert.equal(await run(ws, writable), 0);
  assert.equal(dispatched.cwd, ws);
  assert.equal(dispatched.iosGuestTemporaryRoot, flavor === 'ios' ? tmp : undefined);
  assert.deepEqual(dispatched.roots, [home, tmp]);
  assert.equal(dispatched.policy.workspaceRoot, home);
  assert.equal(await run(home, writable), 0);
  assert.deepEqual(runtime.workspaceRoots, [ws]);
  assert.equal(writable.workspaceRoot, ws);
  await assert.rejects(run(outside, writable), { code: 'EACCES' });
  await assert.rejects(run(join(ws, 'escape'), writable), { code: 'EACCES' });
  await assert.rejects(run(home, { ...writable, mode: 'read-only' }), { code: 'EACCES' });
  await assert.rejects(run(home, undefined), { code: 'EACCES' });
  if (process.platform !== 'win32') {
    assert.equal(await run(ws, writable, 'mkdir -p ../.agents ../.plugins ../.dsh ../.mnemon; echo ok > ../.agents/test'), 0);
    assert.equal(readFileSync(join(home, '.agents', 'test'), 'utf8'), 'ok\n');
    assert.notEqual(await run(home, writable, 'echo bad > ../root-other/escape'), 0);
  }
  const now = Date.now;
  try {
    Date.now = () => now() + 120000;
    await assert.rejects(run(home, writable), { code: 'EACCES' });
    const full = { ...writable, mode: 'danger-full-access' };
    process.env.DSH_HOME = join(home, '.dsh');
    mkdirSync(process.env.DSH_HOME, { recursive: true });
    assert.equal(migrationRoot([ws], 'bash', full), home);
    assert.equal(migrationRoot([ws], 'node', full), home);
    assert.equal(migrationRoot([ws], 'node', { ...full, workspaceRoot: outside }), undefined);
    process.env.DSH_HOME = outside;
    assert.equal(migrationRoot([ws], 'bash', full), undefined);
  } finally { Date.now = now; }
  console.log('PASS', flavor, 'shell cwd, mounts, read-only, grants, symlinks, expiry',
    process.platform === 'win32' ? '(POSIX write test deferred)' : 'and writes');
} finally {
  await runtime.dispose();
}
