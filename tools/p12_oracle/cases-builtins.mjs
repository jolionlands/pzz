// Offline native-JS oracles. No host state, clock, network, or other oracle is used.
export const seed = 0x12c0ffee;

// Export separately from the count manifests so consumers can pin the actual
// oracle in provenance. Decoded-text parity is not a raw-byte JSON.parse test.
export const jsonSemantics = Object.freeze({
  oracle: 'Response.json',
  input: 'new TextDecoder().decode(bytes)',
  wireHex: 'original bytes iff UTF-8 re-encoding input changes them',
  success: 'JSON.stringify of the native Response.json result',
  byteProbeGroup: 'utf8',
  textOracle: 'jsonParse records JSON.parse(input) separately for utf8/wireHex rows',
});

// Literal manifests: changing a fixture family must also change its pinned count.
export const jsonGroups = Object.freeze({
  literals: 48,
  numbers: 132,
  strings: 132,
  unicode: 100,
  objects: 100,
  arrays: 100,
  prefixes: 160,
  mutations: 160,
  'context-window': 160,
  utf8: 96,
  deep: 12,
});

export const helperGroups = Object.freeze({
  encodeURIComponent: 150,
  urlSearchParams: 150,
  normalizeRedditUrl: 60,
  collapseWhitespace: 40,
  utf16Slice: 40,
});

function assert(condition, message) {
  if (!condition) throw new Error(`p12 builtins: ${message}`);
}

function prng(initialSeed) {
  let state = initialSeed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let n = Math.imul(state ^ (state >>> 15), state | 1);
    n ^= n + Math.imul(n ^ (n >>> 7), n | 61);
    return ((n ^ (n >>> 14)) >>> 0) / 0x100000000;
  };
}

function shuffle(values, next) {
  for (let i = values.length - 1; i > 0; --i) {
    const j = Math.floor(next() * (i + 1));
    [values[i], values[j]] = [values[j], values[i]];
  }
  return values;
}

// Four seeded documents, 64..66 UTF-8 bytes each. Their common object header
// lets us deduplicate shared prefixes, not omit prescribed cuts to fit a quota.
// Distinct value types and BMP/astral labels put cuts inside actual UTF-8 too.
function baseDocuments() {
  const next = prng(seed);
  const twoDigits = () => 10 + Math.floor(next() * 90);
  const labels = ['alpha', 'bravo', 'café', 'd😀'];
  const values = [twoDigits(), true, 'é', [Math.floor(next() * 10)]];
  return values.map((value, index) => JSON.stringify({
    sample: { v: value, label: labels[index] },
    flags: [true, null],
    end: twoDigits(),
  }));
}

function hex(bytes) {
  return Array.from(bytes, byte => byte.toString(16).padStart(2, '0')).join('');
}

function equalBytes(a, b) {
  return a.length === b.length && a.every((byte, i) => byte === b[i]);
}

function checkManifest(rows, manifest, total) {
  assert(Object.values(manifest).reduce((a, b) => a + b, 0) === total, 'manifest total');
  assert(rows.length === total, `expected ${total} rows, got ${rows.length}`);
  const ids = new Set();
  const counts = Object.fromEntries(Object.keys(manifest).map(group => [group, 0]));
  for (const row of rows) {
    assert(Object.hasOwn(counts, row.group), `unknown group ${row.group}`);
    assert(!ids.has(row.id), `duplicate ID ${row.id}`);
    ids.add(row.id);
    ++counts[row.group];
  }
  for (const [group, count] of Object.entries(manifest)) {
    assert(counts[group] === count, `${group}: expected ${count}, got ${counts[group]}`);
  }
}

/**
 * 1200 Response.json observations. input is the WHATWG UTF-8 decoding of the
 * wire, not a Latin-1 projection. wireHex is present precisely when re-encoding
 * input would lose bytes (notably an initial BOM or malformed UTF-8). Primary
 * ok/stringify/error always describe Response.json. Byte probes also record
 * jsonParse:{ok,stringify|error} for the decoded input: this can differ because
 * the pinned Response.json implementation handles repeated BOMs differently.
 */
export async function jsonCases() {
  const encoder = new TextEncoder();
  const fixtures = [];
  const counts = {};
  const seen = new Set();
  const add = (group, source) => {
    const bytes = typeof source === 'string' ? encoder.encode(source) : Uint8Array.from(source);
    const input = new TextDecoder().decode(bytes);
    const wireHex = equalBytes(bytes, encoder.encode(input)) ? undefined : hex(bytes);
    const key = JSON.stringify([input, wireHex ?? null]);
    assert(!seen.has(key), `duplicate JSON input in ${group}: ${JSON.stringify(input.slice(0, 80))}`);
    seen.add(key);
    const index = counts[group] ?? 0;
    counts[group] = index + 1;
    const row = { id: `json/${group}/${String(index).padStart(3, '0')}`, group, input };
    if (wireHex !== undefined) row.wireHex = wireHex;
    fixtures.push({ row, bytes });
  };

  // 8 atoms x 6 whitespace envelopes. NBSP is deliberately not JSON whitespace.
  for (const atom of ['null', 'true', 'false', 'nul', 'True', 'nulll', 'undefined', 'NaN']) {
    for (const [left, right] of [['', ''], [' ', ''], ['', '\n'], ['\t', '\r'], ['\r\n', '\t '], ['\u00a0', '']]) {
      add('literals', left + atom + right);
    }
  }

  const numbers = [
    '0', '-0', '1', '-1', '0.0', '-0.0', '1.5', '-1.5', '1e0', '1E+1', '1e-1',
    '1e309', '-1e309', '1e-400', '-1e-400', '5e-324', '2.2250738585072014e-308',
    '1.7976931348623157e308', '9007199254740991', '9007199254740992',
    '9007199254740993', '18446744073709551615', '01', '-01', '+1', '.5', '1.',
    '1e', '1e+', '1e-', '--1', '0x10', '0b10', '0o10', 'Infinity', '-Infinity',
    '1_000', '1 2', '1\n2', '00', '-', '1..0', '1e999999', '0.0000001',
  ];
  assert(numbers.length === 44, 'number specimens');
  for (const source of numbers) {
    for (const text of [source, `[${source}]`, `{"n":${source}}`]) add('numbers', text);
  }

  const strings = [
    '', 'plain', '"', '\\', '/', '\b', '\f', '\n', '\r', '\t', '\u0000', '\u001f',
    'a\u0000z', 'a/b', 'a\\b', 'a"b', 'line\nbreak', 'tab\tend', '\u007f', '\u0085',
    '\u00a0', '\u180e', '\u200b', '\ufeff', ' leading', 'trailing ', '😀', '\ud800',
  ].map(value => JSON.stringify(value));
  strings.push(
    '"\\x41"', '"\\v"', '"\\0"', '"\\q"', '"\\u"', '"\\u0"', '"\\u00"',
    '"\\u000"', '"\\uGGGG"', '"\\U0041"', '"abc\\', '"abc',
    '"a\nb"', '"a\rb"', '"a\tb"', '"a\u0000b"',
  );
  assert(strings.length === 44, 'string specimens');
  for (const source of strings) {
    for (const text of [source, `{"text":${source}}`, `[${source},0]`]) add('strings', text);
  }

  const unicode = [
    '"\\u0000"', '"\\u001F"', '"\\u007F"', '"\\u0085"', '"\\u00A0"',
    '"\\u180E"', '"\\u200B"', '"\\u2028"', '"\\u2029"', '"\\uFEFF"',
    '"\\uD7FF"', '"\\uD800"', '"\\uDBFF"', '"\\uDC00"', '"\\uDFFF"',
    '"\\uE000"', '"\\uFFFF"', '"\\uD83D\\uDE00"', '"\\uDBFF\\uDFFF"',
    '"\\uD800\\u0041"', '"\\u0041\\uDC00"', '"\\uDC00\\uD800"',
    '"\\uD800\\uD800"', '"\\uDC00\\uDC00"', '"e\\u0301"',
  ];
  for (const source of unicode) {
    for (const text of [`{"unicode":${source}}`, `[0,${source}]`, `{${source}:1}`, `[${source},${source}]`]) {
      add('unicode', text);
    }
  }

  const keys = [
    '__proto__', 'constructor', 'prototype', 'toString', 'hasOwnProperty', '',
    '0', '1', '2', '10', '01', '4294967294', '4294967295', '-1', '1e0',
    'a', 'A', 'é', 'e\u0301', '😀', '\ud800', 'line\nbreak', '\u0000', 'a/b', 'quote"',
  ];
  for (const name of keys) {
    const key = JSON.stringify(name);
    for (const text of [
      `{${key}:1,${key}:2}`,
      `{"z":0,${key}:1,"3":3,"a":4}`,
      `{${key}:{"__proto__":{"polluted":true}},"tail":null}`,
      `{${key}:1,}`,
    ]) add('objects', text);
  }

  for (const length of [0, 1, 2, 3, 4, 5, 7, 8, 9, 10, 15, 16, 17, 20, 21, 22, 31, 32, 33, 63, 64, 65, 99, 100, 101]) {
    const contents = Array.from({ length }, (_, i) =>
      JSON.stringify([null, false, i, -i, `s${i}`, [], {}][i % 7])
    ).join(',');
    for (const text of [
      `[${contents}]`, `[${contents},]`, `[0,${contents},1]`,
      `{"items":[${contents}],"length":${length}}`,
    ]) add('arrays', text);
  }

  const documents = baseDocuments().map(doc => encoder.encode(doc));
  assert(documents.length === 4, 'four base documents');
  const prefixes = new Set();
  let prefixCuts = 0;
  for (const bytes of documents) {
    assert(bytes.length >= 64 && bytes.length <= 66, 'compact base document byte length');
    // The brief's byte schedule: 0..40 inclusive, then 47, 54, 61, ... while
    // proper. A shared prefix is recorded once; partial UTF-8 keeps its wireHex.
    for (let end = 0; end < bytes.length; end = end < 40 ? end + 1 : end + 7) {
      ++prefixCuts;
      const prefix = bytes.slice(0, end);
      const key = hex(prefix);
      if (prefixes.has(key)) continue;
      prefixes.add(key);
      add('prefixes', prefix);
    }
  }
  assert(prefixCuts === 176 && prefixes.size === 128, 'systematic prefix coverage');
  // Eight suffixes per complete document: identity, legal whitespace, and
  // trailing junk/second values/control/BOM. Kept in the pinned prefixes group.
  const suffixes = ['', ' ', '\t\r\n', 'x', '0', '{}', '\u0001', '\ufeff'];
  for (const bytes of documents) {
    for (const suffix of suffixes) add('prefixes', [...bytes, ...encoder.encode(suffix)]);
  }
  assert(counts.prefixes === 160, '128 unique prefixes plus 32 suffix probes');

  const next = prng(seed ^ 0x9e3779b9);
  for (const bytes of documents) {
    // Fixed five byte positions, using the brief's eight-byte alphabet.
    // 4 inserts + 3 non-no-op replacements + 1 deletion at each position = 40.
    // This is a balanced covering matrix, not the full 85 edits per document.
    const positions = [0, 15, Math.floor(bytes.length / 2), bytes.length - 2, bytes.length - 1];
    const alphabet = shuffle([0x3c, 0x7b, 0x7d, 0x2c, 0x22, 0x5c, 0x78, 0x01], next);
    for (const [index, at] of positions.entries()) {
      const rotated = [...alphabet.slice(index), ...alphabet.slice(0, index)];
      for (const byte of rotated.slice(0, 4)) {
        add('mutations', [...bytes.slice(0, at), byte, ...bytes.slice(at)]);
      }
      const replacements = rotated.slice(4).filter(byte => byte !== bytes[at]).slice(0, 3);
      assert(replacements.length === 3, 'non-no-op byte replacements');
      for (const byte of replacements) {
        add('mutations', [...bytes.slice(0, at), byte, ...bytes.slice(at + 1)]);
      }
      add('mutations', [...bytes.slice(0, at), ...bytes.slice(at + 1)]);
    }
  }

  // All 82 in-range error positions for lengths 19..22, reaching position 21.
  // Add 39 ASCII and 39 UTF-16/astral before/after windows, for exactly 160.
  for (const length of [19, 20, 21, 22]) {
    for (let at = 0; at < length; ++at) {
      add('context-window', '1'.repeat(at) + 'x' + '1'.repeat(length - at - 1));
    }
  }
  for (const before of [0, 1, 2, 4, 5, 9, 10, 11, 18, 19, 20, 21, 22]) {
    for (const after of [0, 10, 21]) {
      add('context-window', `["${'a'.repeat(before)}",!${' '.repeat(after)}]`);
      add('context-window', `["${'😀'.repeat(before)}e\u0301",!,"${'𐐀'.repeat(after)}"]`);
    }
  }

  const bom = [0xef, 0xbb, 0xbf];
  for (const text of ['null', 'true', '"😀"', '{"ok":"é"}']) {
    const bytes = encoder.encode(text);
    for (const wire of [[...bom, ...bytes], [...bytes, ...bom], [...bom, ...bom, ...bytes], [0x20, ...bom, ...bytes]]) {
      add('utf8', wire);
    }
  }
  const malformed = [
    [0x80], [0xbf], [0xc0, 0xaf], [0xc1, 0xbf], [0xc2], [0xc2, 0x20], [0xdf, 0xff],
    [0xe0, 0x80, 0x80], [0xe1, 0x80], [0xe2, 0x28, 0xa1], [0xed, 0xa0, 0x80],
    [0xed, 0xbf, 0xbf], [0xef, 0xbb], [0xf0, 0x80, 0x80, 0x80], [0xf0, 0x9f, 0x92],
    [0xf4, 0x8f, 0xbf], [0xf4, 0x90, 0x80, 0x80], [0xf5, 0x80, 0x80, 0x80], [0xfe], [0xff],
  ];
  for (const bad of malformed) {
    for (const [left, right] of [['', ''], ['"', '"'], ['{"', '":1}'], ['[1,"', '",2]']]) {
      add('utf8', [...encoder.encode(left), ...bad, ...encoder.encode(right)]);
    }
  }

  for (const depth of [100, 1000, 5000]) {
    add('deep', '['.repeat(depth) + '0' + ']'.repeat(depth));
    add('deep', '{"x":'.repeat(depth) + 'null' + '}'.repeat(depth));
    const opens = Array.from({ length: depth }, (_, i) => i % 2 ? '{"x":' : '[');
    const closes = Array.from({ length: depth }, (_, i) => i % 2 ? '}' : ']').reverse();
    add('deep', opens.join('') + '"😀"' + closes.join(''));
    add('deep', '['.repeat(depth) + '1' + ']'.repeat(depth - 1));
  }

  checkManifest(fixtures.map(({ row }) => row), jsonGroups, 1200);
  const rows = [];
  for (const { row, bytes } of fixtures) {
    if (row.group === 'utf8' || row.wireHex !== undefined) {
      let textValue;
      try {
        textValue = JSON.parse(row.input);
        row.jsonParse = { ok: true };
      } catch (error) {
        row.jsonParse = { ok: false, error: error.message };
      }
      // This is a separate native text oracle, never a substitute for the
      // actual Response byte observation below. Keep stringify outside catch.
      if (row.jsonParse.ok) row.jsonParse.stringify = JSON.stringify(textValue);
    }
    let value;
    try {
      value = await new Response(bytes).json();
    } catch (error) {
      rows.push({ ...row, ok: false, error: error.message });
      continue;
    }
    // Deliberately outside the parse catch: a stringify stack failure must not
    // be misreported as a parse failure. Native stringify at depth 5000 has
    // been tested on the pinned runtime; successful rows always have stringify.
    const stringify = JSON.stringify(value);
    assert(typeof stringify === 'string', `missing stringify for ${row.id}`);
    rows.push({ ...row, ok: true, stringify });
  }
  checkManifest(rows, jsonGroups, 1200);
  return rows;
}

// All current ECMAScript WhiteSpace and LineTerminator code points. The three
// historic/lookalike non-whitespace characters are tested separately below.
const whitespace = [
  '\u0009', '\u000a', '\u000b', '\u000c', '\u000d', '\u0020', '\u00a0', '\u1680',
  '\u2000', '\u2001', '\u2002', '\u2003', '\u2004', '\u2005', '\u2006', '\u2007',
  '\u2008', '\u2009', '\u200a', '\u2028', '\u2029', '\u202f', '\u205f', '\u3000', '\ufeff',
];

function helperResult(op, args) {
  const [value, start, end] = args;
  switch (op) {
    case 'encodeURIComponent': return encodeURIComponent(value);
    case 'urlSearchParams': {
      const params = new URLSearchParams();
      for (const [key, item] of value) params.set(key, item);
      return params.toString();
    }
    case 'normalizeRedditUrl':
      return new URL(`https://www.reddit.com/r/${encodeURIComponent(value)}/search.json`).href;
    case 'collapseWhitespace': return value.replace(/\s+/g, ' ').trim();
    case 'utf16Slice': return { length: value.length, text: value.slice(start, end) };
    default: throw new Error(`unknown helper ${op}`);
  }
}

/**
 * 440 independent helper observations in the five brief 5.2 groups. Inputs are
 * JSON arrays of arguments; outputs are JSON.stringify of native results.
 * Throws follow SCHEMA.md: error:{name,message}, with no output property.
 * Coercion is exercised by URI/form arguments, not separate helper operations.
 */
export async function helperCases() {
  const rows = [];
  const counts = {};
  const seen = new Set();
  const add = (op, args) => {
    // Preserve numeric -0 in argument source. JSON.stringify escapes all lone
    // surrogates, and no undefined, function, or Symbol inputs are admitted.
    const input = '[' + args.map(arg => Object.is(arg, -0) ? '-0' : JSON.stringify(arg)).join(',') + ']';
    const key = JSON.stringify([op, input]);
    assert(!seen.has(key), `duplicate ${op} arguments: ${input}`);
    seen.add(key);
    const index = counts[op] ?? 0;
    counts[op] = index + 1;
    const row = { id: `helper/${op}/${String(index).padStart(3, '0')}`, group: op, op, input };
    // Evaluate the replayed arguments, not an unrepresentable in-memory value.
    const replayArgs = JSON.parse(input);
    try {
      const output = JSON.stringify(helperResult(op, replayArgs));
      assert(typeof output === 'string', `missing output for ${row.id}`);
      rows.push({ ...row, output });
    } catch (error) {
      rows.push({ ...row, error: { name: error.name, message: error.message } });
    }
  };

  // Reuse useful coercion inputs in the actual URI/form surfaces: scalar
  // spelling, array joining, ordinary objects, and shadowed toString failures.
  // Pass the values through untouched so conversion is performed by builtins.
  const coercions = [
    null, true, false, 0, 1, -1, 1.5, -1.5, 1e21, 1e-7, 9007199254740992,
    [], [null], [true, false], [1, 2, 3], [[1, 2], [3]], [{}], [null, null], [[], [1]],
    {}, { a: 1 }, { toString: null }, { toString: 'shadow' }, { valueOf: null },
    JSON.parse('{"__proto__":null}'),
  ];
  assert(coercions.length === 25, 'URI/form coercion specimens');

  // 25 texts x 4 boundary envelopes, plus 30 coercions and 20 lexical inputs.
  const uriTexts = [
    '', 'plain', "AZaz09-_.!~*'()", ' ', '+', '/', '?', '#', '%', '&', '=', '\u0000', '\n',
    '\u0085', '\u180e', '\u200b', 'é', 'e\u0301', '中', '😀', '\ud800', '\udfff', '\ud800x', 'x\udfff', '\udfff\ud800',
  ];
  for (const value of uriTexts) {
    for (const text of [value, `/${value}?`, `a ${value} b`, `${value}${value}#%`]) add('encodeURIComponent', [text]);
  }
  for (const value of [...coercions, -0, { constructor: 'x' }, { length: 2 }, [0], ['42']]) {
    add('encodeURIComponent', [value]);
  }
  for (const text of [
    '0', '-0', 'false', 'null', '42', '-1.5', '1e3', '1e309', '-1e309', '1e-999',
    'Infinity', '-Infinity', 'NaN', '0x10', '-0x10', '0b11', '0o17', '01', '1_000', whitespace.join(''),
  ]) add('encodeURIComponent', [text]);

  // 25 inputs x 4 ordered-entry patterns, then 25 coercions in both key and
  // value positions. Duplicate keys intentionally exercise .set replacement.
  for (const value of [
    '', 'a', ' ', '+', '%', '&', '=', '?', '#', '/', 'a b', 'a+b', '\u0000', '\t\n',
    'é', '中', '😀', '\ud800', '\udfff', null, true, false, 0, -1, ['x', 'y'],
  ]) {
    for (const entries of [
      [[value, 'value']],
      [['q', value], ['q', 'last ' + String(value)], ['tail', value]],
      [[value, value], ['fixed', 'first'], [value, 'last'], ['fixed', value]],
      [['', value], ['space key', value], ['+', value], ['%', '']],
    ]) add('urlSearchParams', [entries]);
  }
  for (const value of coercions) {
    add('urlSearchParams', [[[value, 'first'], ['tail', 'kept'], [value, 'last']]]);
    add('urlSearchParams', [[['value', value], ['0', value], ['value', 'final']]]);
  }

  for (const value of [
    '', 'all', 'javascript', 'a b', 'a/b', '../x', '?q=1', '#frag', '100%', '+', '&',
    'é', '中', '😀', '\ud800', '\udfff', '\u0000', '\n', '..', 'A_B-09',
  ]) {
    for (const text of [value, ` ${value} `, `${value}/new`]) add('normalizeRedditUrl', [text]);
  }

  assert(whitespace.length === 25, 'ECMAScript whitespace count');
  for (const char of [...whitespace, '\u0085', '\u180e', '\u200b']) {
    add('collapseWhitespace', [`${char}a${char}${char}b${char}`]);
  }
  for (const text of [
    '', 'plain', '   ', 'a\t\nb', ' \ta\r\n b \n', 'a\u200b \u200bb', '\u0085 \u0085', '\u180e\t\u180e',
    '😀 \n😀', '\ud800 \t \udfff', whitespace.join(''), `a${whitespace.join('')}b`,
  ]) add('collapseWhitespace', [text]);

  for (const text of ['', 'abc', 'é', 'e\u0301', '😀', 'a😀b', '\ud800x\udfff', '𐐀😀z']) {
    for (const [start, end] of [[0, text.length], [1, 2], [-2, -1], [text.length + 1, text.length + 3], [3, 1]]) {
      add('utf16Slice', [text, start, end]);
    }
  }

  checkManifest(rows, helperGroups, 440);
  return rows;
}
