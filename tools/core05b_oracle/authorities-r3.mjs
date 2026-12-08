// Pi dist/utils/paths.js:77-79 calls Node fileURLToPath. Pure authority
// witnesses for pz's explicit UnsupportedFileUrlAuthority divergence.
// No filesystem, environment, user profile or Git installation access.
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
const accepted = [
  ['file://BÜCHER/share/a', '\\\\bücher\\share\\a'],
  ['file://%C3%BC/share/a', '\\\\ü\\share\\a'],
  ['file://K/share/a', '\\\\k\\share\\a'],
  ['file://xn--bcher-kva/share/a', '\\\\bücher\\share\\a'],
  ['file://XN--BCHER-KVA/share/a', '\\\\bücher\\share\\a'],
  ['file://host.%78n--bcher-kva/share/a', '\\\\host.bücher\\share\\a'],
];
for (const [input, expected] of accepted) assert.equal(fileURLToPath(input, { windows: true }), expected);
assert.throws(() => fileURLToPath('file://xn--/share/a', { windows: true }), { code: 'ERR_INVALID_URL' });
console.log(`c05b-r3 authority oracle: ${accepted.length + 1} passed; 0 failed; Node ${process.version}`);
