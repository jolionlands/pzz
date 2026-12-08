import assert from 'node:assert/strict';
import test from 'node:test';
import { assertSourcePath } from './source_path.mjs';

const cases = [
  ['posix bundle file', 'context/pi/dist/bundle/main.js', false],
  ['windows bundle file', 'context\\pi\\dist\\bundle\\main.js', false],
  ['windows case-insensitive bundle', 'context\\pi\\DIST\\BuNdLe\\main.js', false],
  ['normalized bundle', 'context/pi/dist/core/../bundle/main.js', false],
  ['bundle directory itself', 'context/pi/dist/bundle', false],
  ['repeated separators', 'context/pi/dist//bundle/main.js', false],
  ['normal core', 'context/pi/dist/core/loader.js', true],
  ['windows core', 'context\\pi\\dist\\core\\loader.js', true],
  ['bundle substring', 'context/pi/dist/bundle-extra/main.js', true],
];
for (const [name, path, allowed] of cases) test(`p22-source ${name}`, () => {
  if (allowed) assert.doesNotThrow(() => assertSourcePath(path));
  else assert.throws(() => assertSourcePath(path), /bundle is out of scope/);
});
