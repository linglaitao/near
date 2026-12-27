import { realpathSync } from 'node:fs';
import { basename, dirname, isAbsolute, join } from 'node:path';

// These are host startup values, never the subprocess's spec.env or cwd.
const root = process.env.NEAR_GUEST_MIGRATION_ROOT;
const deadline = Number(process.env.NEAR_GUEST_MIGRATION_UNTIL);

export function migrationRoot(workspaces, command, policy, grant) {
  if (grant || !policy || !['workspace-write', 'danger-full-access'].includes(policy.mode)
      || !['bash', 'sh', 'node'].includes(command)
      || !Number.isSafeInteger(deadline) || Date.now() >= deadline
      || !root || !isAbsolute(root) || basename(root) !== 'root' || basename(dirname(root)) !== 'guest') return;
  const workspace = join(root, 'workspace');
  if (!workspaces.includes(workspace) || policy.workspaceRoot !== workspace) return;
  try {
    if (realpathSync(root) === root && realpathSync(workspace) === workspace) return root;
  } catch {
    // A missing or relocated directory gets no additional grant.
  }
}
