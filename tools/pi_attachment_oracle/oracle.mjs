// Bounded CORE-05 B1 oracle: the owner's installed Pi 0.85.1, never the bundle.
import { mkdir, writeFile } from 'node:fs/promises';
import { resolve, sep } from 'node:path';
import { deflateSync } from 'node:zlib';
import { createHash } from 'node:crypto';
import piPackage from '../../.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent/package.json' with { type: 'json' };
if (process.version !== 'v25.9.0' || piPackage.version !== '0.85.1') throw new Error('Use the pinned Node 25.9.0 / Pi 0.85.1 oracle');
import { processFileArguments } from '../../.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent/dist/cli/file-processor.js';
import { buildInitialMessage } from '../../.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent/dist/cli/initial-message.js';

const dir = resolve('tools/pi_attachment_oracle/fixtures');
await mkdir(dir, { recursive: true });
function chunk(type, data) {
  const body = Buffer.concat([Buffer.from(type), data]);
  let crc = 0xffffffff;
  for (const byte of body) {
    crc ^= byte;
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ ((crc & 1) ? 0xedb88320 : 0);
  }
  const length = Buffer.alloc(4), checksum = Buffer.alloc(4);
  length.writeUInt32BE(data.length);
  checksum.writeUInt32BE((crc ^ 0xffffffff) >>> 0);
  return Buffer.concat([length, body, checksum]);
}
const header = Buffer.from([0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0]);
const png = Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', header), chunk('IDAT', deflateSync(Buffer.from([0, 255, 0, 0, 255]))), chunk('IEND', Buffer.alloc(0))]).toString('base64');
const gif = 'R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==';
const malformedBmp = Buffer.alloc(30);
malformedBmp.write('BM');
malformedBmp.writeUInt32LE(0xffffffff, 14);
const text = (name, value) => ({ name, base64: Buffer.from(value).toString('base64') });
const cases = [
  { name: 'text-order', files: [text('a&.txt', 'alpha\r\n'), text('b.txt', '\ufeffbom')], text: 'ship', stdin: 'pipe' },
  { name: 'binary', files: [{ name: 'binary.dat', base64: Buffer.from([0, 255, 225, 128, 90]).toString('base64') }], text: 'ship' },
  { name: 'empty', files: [text('empty', '')], text: 'ship' },
  { name: 'bom-only', files: [text('bom', '\ufeff')], text: '' },
  { name: 'image', files: [{ name: 'not-a-png.txt', base64: png }], text: 'look' },
  { name: 'mixed', files: [{ name: 'one.png', base64: png }, text('middle', 'middle\n'), { name: 'two.gif', base64: gif }], text: 'look' },
  { name: 'image-extension-is-text', files: [text('fake.png', 'not an image')], text: 'ship' },
  { name: 'malformed-image', files: [text('bad.gif', 'GIF')], text: 'ship' },
  { name: 'literal-at', files: [], text: 'ship @literal.txt' },
  { name: 'malformed-bmp', files: [{ name: 'bad.bmp', base64: malformedBmp.toString('base64') }], text: 'ship' },
];
const oldCwd = process.cwd();
try {
  process.chdir(dir);
  for (const c of cases) {
    for (const f of c.files) await writeFile(f.name, Buffer.from(f.base64, 'base64'));
    const got = await processFileArguments(c.files.map(f => f.name));
    const joined = buildInitialMessage({ parsed: { messages: c.text ? [c.text] : [] }, fileText: got.text, fileImages: got.images, stdinContent: c.stdin });
    c.expected_text = (joined.initialMessage ?? '').split(dir + sep).join('<cwd>/');
    c.expected_images = got.images.map(img => ({ mime_type: img.mimeType, data: img.data }));
  }
} finally {
  process.chdir(oldCwd);
}
const output = JSON.stringify(cases, null, 2) + '\n';
await writeFile('src/test/pi_attachment_cases.json', output);
console.log(JSON.stringify({ node: process.version, pi: piPackage.version, cases: cases.length, images: cases.reduce((n, c) => n + c.expected_images.length, 0), sha256: createHash('sha256').update(output).digest('hex') }));
