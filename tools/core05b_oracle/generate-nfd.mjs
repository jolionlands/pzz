// Finite table generation, not a load test. Node's pinned Unicode 17 reference
// supplies canonical decompositions; the existing NFKC table supplies CCC only.
// Run: .parity-notes/oracle/node tools/core05b_oracle/generate-nfd.mjs
import assert from 'node:assert/strict';
import { writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
assert.equal(process.versions.unicode, '17.0');
const records = [], pool = [];
for (let cp = 0; cp <= 0x10ffff; cp++) {
  if ((cp >= 0xd800 && cp <= 0xdfff) || (cp >= 0xac00 && cp < 0xd7a4)) continue;
  const input = String.fromCodePoint(cp), output = input.normalize('NFD');
  if (input === output) continue;
  const bytes = Buffer.from(output);
  assert(pool.length <= 65535 && bytes.length <= 255);
  const record = Buffer.alloc(6);
  record.writeUIntLE(cp, 0, 3); record.writeUInt16LE(pool.length, 3); record[5] = bytes.length;
  records.push(record); pool.push(...bytes);
}
const header = Buffer.alloc(12); header.write('NFD170\0'); header.writeUInt32LE(records.length, 8);
const data = Buffer.concat([header, ...records, Buffer.from(pool)]);
writeFileSync('src/core/unicode_nfd_data.bin', data);
console.log(JSON.stringify({ node: process.version, unicode: process.versions.unicode, entries: records.length, bytes: data.length, sha256: createHash('sha256').update(data).digest('hex') }));
