import assert from 'node:assert/strict';
import { posix } from 'node:path';

// Normalize Windows separators, case, repeated separators and dot components BEFORE reading.
// Never read bundle sources: this pure admission check is tested without opening any file.
export function assertSourcePath(path) {
  const logical = posix.normalize(path.replaceAll('\\', '/')).toLowerCase();
  assert.ok(!/(^|\/)dist\/bundle(\/|$)/.test(logical), 'bundle is out of scope');
}
