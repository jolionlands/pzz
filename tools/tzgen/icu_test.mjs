// Bounded malformed-input checks for the build-time ICU reader. No output files.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { resources, readResource } from './icu.mjs';
import { assertRuntime } from './runtime.mjs';
const config = JSON.parse(readFileSync('tools/tzgen/config.json'));
const raw = resources(readFileSync(config.runtimePath), config.resources);
const bytes = raw.get(config.resources[0]);
const header = bytes.readUInt16LE(0);

test('P01 D1 ICU namespace and rules come from the pinned resource', () => {
  for (const [key, value] of Object.entries(config.runtime)) assert.equal(process.versions[key], value);
  const data = readResource(bytes);
  assert.equal(data.TZVersion, '2026a');
  assert.equal(data.Names.length, 639);
  assert.equal(data.Zones.length, 639);
  for (const name of ['America/Coyhaique', 'US/Eastern', 'SystemV/EST5EDT', 'Etc/GMT+0']) assert(data.Names.includes(name));
  assert.deepEqual(data.Rules.LH, [9, 1, -1, 7200, 0, 3, 1, -1, 7200, 0, 1800]);
});

test('P01 D1 ICU refuses missing truncated and unsupported resource layouts', () => {
  assert.throws(() => resources(Buffer.alloc(64), config.resources), /all pinned resources/);
  assert.throws(() => readResource(bytes.subarray(0, bytes.length - 4)), /resource extent/);
  for (const [offset, value] of [[2, 0], [8, 1], [16, 3]]) {
    const bad = Buffer.from(bytes); bad[offset] = value;
    assert.throws(() => readResource(bad));
  }
  const pooled = Buffer.from(bytes); pooled.writeUInt32LE(4, header + 24);
  assert.throws(() => readResource(pooled), /pooled resources/);
  const unknown = Buffer.from(bytes); unknown.writeUInt32LE(0xf0000000, header);
  assert.throws(() => readResource(unknown), /unsupported resource type/);
});

test('P01 D1 ICU cyclic resources hit the depth bound', () => {
  const bad = Buffer.from(bytes);
  // Reuse aligned storage as a one-element array pointing back to itself.
  const off = 32, root = 0x80000000 + off;
  bad.writeUInt32LE(root, header);
  bad.writeUInt32LE(1, header + off * 4);
  bad.writeUInt32LE(root, header + off * 4 + 4);
  assert.throws(() => readResource(bad), /resource complexity bound/);
});

test('P01 D1 executing oracle identity is required even with identical versions', () => {
  assertRuntime(config.runtime, config.runtimePath);
  assertRuntime(config.runtime, './' + config.runtimePath, { execPath: process.execPath, versions: process.versions });
  assert.throws(() => assertRuntime(config.runtime, config.runtimePath, {
    execPath: 'tools/tzgen/config.json', versions: process.versions,
  }), /pinned oracle executable/);
});

test('P01 D1 ICU repeated vectors and strings charge cumulative decoded units', () => {
  for (const type of [14, 0]) {
    const bad = Buffer.from(bytes), array = 32, value = 40;
    bad.writeUInt32LE(0x80000000 + array, header);
    bad.writeUInt32LE(4, header + array * 4);
    for (let i = 0; i < 4; ++i) bad.writeUInt32LE(type * 0x10000000 + value, header + array * 4 + 4 + i * 4);
    bad.writeUInt32LE(4, header + value * 4);
    if (type === 14) for (let i = 0; i < 4; ++i) bad.writeInt32LE(i, header + value * 4 + 4 + i * 4);
    else bad.write('test', header + value * 4 + 4, 'utf16le');
    // Tiny admitted budgets exercise repeated-reference expansion without a load test.
    assert.throws(() => readResource(bad, 24), /resource decoded-unit bound/);
    assert.deepEqual(readResource(bad, 25), Array.from({ length: 4 }, () => type === 14 ? [0, 1, 2, 3] : 'test'));
  }
});
