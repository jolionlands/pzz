// Bind Intl and the recorded ICU/executable bytes to the same pinned interpreter.
import assert from 'node:assert/strict';
import { realpathSync } from 'node:fs';

export function assertRuntime(expected, oraclePath, actual = { execPath: process.execPath, versions: process.versions }) {
  assert.equal(realpathSync(actual.execPath), realpathSync(oraclePath), 'pinned oracle executable');
  for (const [key, value] of Object.entries(expected)) assert.equal(actual.versions[key], value, `pinned ${key}`);
}
