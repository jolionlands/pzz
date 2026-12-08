// Reader for the unpooled ICU ResB v2 resources embedded in the pinned Node binary.
// No OS database, shared ICU library or third-party package is consulted.
import assert from 'node:assert/strict';

export function resources(binary, names) {
  const found = new Map();
  for (let p = binary.indexOf('CmnD'); p !== -1; p = binary.indexOf('CmnD', p + 1)) {
    const h = p - 12;
    if (h < 0 || binary[h + 2] !== 0xda || binary[h + 3] !== 0x27) continue;
    assert.equal(binary[h + 8], 0, 'little-endian ICU required');
    const base = h + binary.readUInt16LE(h);
    const count = binary.readUInt32LE(base);
    assert(count > 0 && count <= 10000);
    for (let i = 0; i < count; ++i) {
      const nameAt = base + binary.readUInt32LE(base + 4 + i * 8);
      const end = binary.indexOf(0, nameAt);
      assert(end >= nameAt && end - nameAt < 256);
      const name = binary.toString('ascii', nameAt, end);
      if (!names.includes(name)) continue;
      assert(!found.has(name), `duplicate resource ${name}`);
      const start = base + binary.readUInt32LE(base + 8 + i * 8);
      assert.equal(binary.toString('ascii', start + 12, start + 16), 'ResB');
      assert.equal(binary[start + 16], 2, 'ResB v2 required');
      const body = start + binary.readUInt16LE(start);
      const size = binary.readUInt32LE(body + 16) * 4;
      assert(size > 0 && size <= 4 * 1024 * 1024 && body + size <= binary.length);
      found.set(name, binary.subarray(start, body + size));
    }
  }
  assert.equal(found.size, names.length, 'all pinned resources must be present');
  return found;
}

// A lower unit budget is injectable for small malformed-input tests, never a higher one.
export function readResource(bytes, limit = 1000000) {
  assert(Number.isSafeInteger(limit) && limit >= 0 && limit <= 1000000, 'resource budget');
  assert(bytes.length >= 32 && bytes.length <= 4 * 1024 * 1024, 'resource size');
  assert.equal(bytes[2], 0xda);
  assert.equal(bytes[3], 0x27);
  assert.equal(bytes[8], 0, 'little-endian resource required');
  assert.equal(bytes.toString('ascii', 12, 16), 'ResB');
  assert.equal(bytes[16], 2, 'ResB v2 required');
  const headerSize = bytes.readUInt16LE(0);
  assert(headerSize >= 24 && headerSize % 4 === 0 && headerSize + 32 <= bytes.length);
  const b = bytes.subarray(headerSize);
  const u16 = p => b.readUInt16LE(p);
  const u32 = p => b.readUInt32LE(p);
  assert.equal(u32(16) * 4, b.length, 'resource extent');
  assert.equal(u32(4) & 255, 7, 'resource index layout');
  assert.equal(u32(24) & 6, 0, 'pooled resources are not supported');
  const strings = u32(8) * 4;
  assert(strings >= 32 && strings <= u32(28) * 4 && u32(28) * 4 <= b.length, 'resource sections');
  let budget = limit;
  // Charge visits, container slots and decoded payload BEFORE allocating them.
  // Charging only visits permits tiny repeated references to expand quadratically.
  function charge(n) {
    assert(n <= budget, 'resource decoded-unit bound');
    budget -= n;
  }
  function key(p) {
    const end = b.indexOf(0, p);
    assert(p >= 32 && end >= p && end < strings);
    charge(end - p);
    return b.toString('ascii', p, end);
  }
  function text(p, n) {
    assert(n >= 0 && n <= 65536 && p + 2 * n <= b.length);
    charge(n);
    return b.toString('utf16le', p, p + 2 * n);
  }
  function read(r, depth = 0) {
    assert(depth <= 16, 'resource complexity bound');
    charge(1);
    const type = r >>> 28, off = r & 0x0fffffff, p = off * 4;
    switch (type) {
      case 0: return off === 0 ? '' : text(p + 4, u32(p));
      case 1: {
        const n = u32(p);
        assert(n <= b.length - p - 4);
        charge(n);
        return b.subarray(p + 4, p + 4 + n);
      }
      case 2:
      case 5: {
        const at = type === 5 ? strings + off * 2 : p;
        const n = u16(at);
        const values = type === 5 ? at + 2 + 2 * n : Math.ceil((at + 2 + 2 * n) / 4) * 4;
        assert(values + n * (type === 5 ? 2 : 4) <= b.length, 'table extent');
        charge(n);
        const result = Object.create(null);
        for (let i = 0; i < n; ++i) {
          const k = key(u16(at + 2 + i * 2));
          assert(!Object.hasOwn(result, k));
          result[k] = read(type === 5 ? 0x60000000 + u16(values + i * 2) : u32(values + i * 4), depth + 1);
        }
        return result;
      }
      case 6: {
        let at = strings + off * 2, n = u16(at);
        if (n < 0xdc00 || n > 0xdfff) {
          n = 0;
          while (u16(at + 2 * n) !== 0) { assert(++n <= 65536); }
        } else if (n < 0xdfef) { n -= 0xdc00; at += 2; }
        else if (n < 0xdfff) { n = (n - 0xdfef) * 65536 + u16(at + 2); at += 4; }
        else { n = u16(at + 2) * 65536 + u16(at + 4); at += 6; }
        return text(at, n);
      }
      case 7: return (off << 4) >> 4;
      case 8:
      case 9:
      case 14: {
        const at = type === 9 ? strings + off * 2 : p;
        const n = type === 9 ? u16(at) : u32(at);
        assert(n <= 65536);
        assert(at + (n + 1) * (type === 9 ? 2 : 4) <= b.length, 'array extent');
        charge(n);
        return Array.from({ length: n }, (_, i) => type === 14 ? b.readInt32LE(at + 4 + i * 4)
          : read(type === 9 ? 0x60000000 + u16(at + 2 + i * 2) : u32(at + 4 + i * 4), depth + 1));
      }
      default: throw new Error(`unsupported resource type ${type}`);
    }
  }
  return read(u32(0));
}
