// Marks an open problem resolved, so its next occurrence opens a new thread marked regressed.
//   node resolve.mjs <app> <fingerprint>
// State: ERROR_INTAKE_DATA_DIR, else $HUMANWARE_DATA_ROOT/working/projects/error-intake.
import {join} from 'node:path';
import {Store} from './intake.mjs';
import {isMainModule} from '../voice-intake/shortcut.mjs';

export function resolveIssue(stateDir, app, fingerprint, at = new Date()) {
  if (!/^[a-z0-9-]{1,40}$/.test(app ?? '') || !/^[0-9a-f]{16}$/.test(fingerprint ?? '')) throw new Error('usage: resolve.mjs <app> <16-hex fingerprint>');
  const store = new Store(join(stateDir, 'errors.sqlite3'));
  try { return store.resolve(app, fingerprint, at.toISOString()); } finally { store.close(); }
}

if (isMainModule(import.meta.url, process.argv[1])) {
  const stateDir = process.env.ERROR_INTAKE_DATA_DIR ?? (process.env.HUMANWARE_DATA_ROOT && join(process.env.HUMANWARE_DATA_ROOT, 'working/projects/error-intake'));
  if (!stateDir) throw new Error('ERROR_INTAKE_DATA_DIR or HUMANWARE_DATA_ROOT is required');
  const [app, fingerprint] = process.argv.slice(2);
  console.log(resolveIssue(stateDir, app, fingerprint) ? `resolved ${app}:${fingerprint}` : `no open problem ${app}:${fingerprint}`);
}
