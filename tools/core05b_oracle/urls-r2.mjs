// Node 25.9.0 URL decoder used by Pi dist/utils/paths.js:78-79.
// Pure vectors: no files, environment, Git install, or user home access.
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
const rows = [
  [true, 'file:///C:/synthetic/../a', 'C:\\a'],
  [true, 'file://server/share/a%20b', '\\\\server\\share\\a b'],
  [true, 'file://localhost/C:/a', 'C:\\a'],
  [true, 'file:///c:/a%23b%3Fc?query#fragment', 'c:\\a#b?c'],
  [true, 'file:///C:/x/%2e%2e/a', 'C:\\a'],
  [false, 'file:///synthetic/a%20b?query#fragment', '/synthetic/a b'],
  [false, 'file:///x/%2e%2e/a', '/a'],
  [false, 'file:///C:/../a', '/C:/a'],
  [false, 'file:///C|/a', '/C:/a'],
  [false, 'file://C|/../a', '/C:/a'],
  [true, 'file://[::1]/share/a', '\\\\[::1]\\share\\a'],
  [true, 'file://[0:0:0:0:0:0:0:1]/share/a', '\\\\[::1]\\share\\a'],
  [true, 'file://127.1/share/a', '\\\\127.0.0.1\\share\\a'],
  [true, 'file://0x7f000001/share/a', '\\\\127.0.0.1\\share\\a'],
  [true, 'file://xn--bcher-kva/share/a', '\\\\bücher\\share\\a'],
  [true, 'file:///C%3A/a', 'C:\\a'],
];
for (const [windows, input, expected] of rows) {
  assert.equal(fileURLToPath(input, { windows }), expected);
}
const bad = [
  [true, 'file:///relative'], [true, 'file:///C:/a%2fb'],
  [true, 'file:///C:/a%5Cb'], [true, 'file:///C:/bad%'],
  [true, 'file:///C:/%ff'], [true, 'file://user@server/share/a'],
  [true, 'file://server:80/share/a'], [false, 'file://server/share/a'],
  [true, 'file:///C%7C/a'],
];
for (const [windows, input] of bad) assert.throws(() => fileURLToPath(input, { windows }));
console.log(`c05b-r2 URL oracle: ${rows.length + bad.length} passed; 0 failed; Node ${process.version}`);
