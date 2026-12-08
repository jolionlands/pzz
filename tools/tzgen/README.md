# P01 D1: pinned Intl data, not a registered plugin

This lane implements the roadmap's **parallel generator** (the data work called D2
in §8 of `p06-p04-p01-brief.md`). Only `src/tests.zig` changes existing code. Native
pz and the plugin host are untouched.

## Scope and decisions

- Adopt D-10/D-11/A16 defaults: **tz 2026a, CLDR 48, UTC instants in
  [1970-01-01, 2200-01-01)**. Outside the window is `TimeOutOfRange`, never UTC.
- The installed plugin hardcodes **en-US**, Gregorian/latn, long weekday/month,
  numeric year/day, two-digit hour/minute/second and short zone name. Its h12 field
  is retained; its day period and Intl literals are discarded. No other locale or
  formatting option is reachable. `config.json` records the exact option set.
- Cover the entire named namespace, not a curated list: **637 accepted names** from
  ICU's 639-name inventory; `Etc/Unknown` and `Factory` are rejected by this V8.
  All 418 `supportedValuesOf` entries are checked against that inventory. Names are
  ASCII-case-insensitive. The 458 resolved IDs are informational, NOT a safe
  deduplication key.
- Numeric offsets: **5,808 accepted spellings** (`±HH`, `±HHMM`, `±HH:MM`), covering
  2,879 minute offsets from -23:59 through +23:59. Their zero name is `GMT`, not UTC.
- Named-zone offsets are stored in **seconds**, including Monrovia's -00:44:30.
  Shifted local dates can fall in 1969 or 2200 even though UTC admission is bounded.

## Regeneration

From the worktree root, using only the owner's supplied runtime:

```sh
.parity-notes/oracle/node tools/tzgen/icu_test.mjs
.parity-notes/oracle/node tools/tzgen/generate.mjs
.parity-notes/oracle/node tools/tzgen/generate.mjs --check
```

No download, OS timezone files, OS ICU, JS host at runtime, or additional npm
package is used. The guard resolves symlinks and requires the running executable
and configured oracle to be the same path before reading resources or writing
outputs; matching Node/V8/ICU/tz/CLDR version strings alone is insufficient.
The available binary is Darwin ARM64 with the owner's exact engine/data versions;
Windows execution of the emitted Zig tests remains a separate gate.

The generator reads ICU's **embedded** `zoneinfo64.res` and `metaZones.res` from
that same executable. `icu.mjs` accepts only their little-endian, unpooled ResB v2
layout. Unknown layouts, missing resources, excessive depth, malformed extents,
cycles or unexpected rule encodings fail explicitly. A future runtime upgrade
requires a deliberate new pin, regeneration and review, not a fallback decoder.

1. Enumerate ICU identifiers, then ask V8/Intl which ones it accepts.
2. Collect exact historical transitions (including 64-bit transitions), expand
   ICU final recurring rules through 2199, and add **every CLDR metazone boundary**.
   This is not a daily/monthly sampling algorithm: temporary A→B→A periods and
   name-only changes are not inferred from equal endpoints.
3. Query the plugin's exact `formatToParts` options for **each accepted spelling**.
   Derive numeric offset seconds from its Gregorian fields/day period. Both sides
   and an interior point of each candidate interval must agree before publication.
4. Emit a transition when either offset or short name changes. Deduplicate only
   entire observed timelines. Generate month/weekday/hour strings and every fixed
   offset short name from Intl, not abbreviation heuristics.
5. Independently ask Intl for fixed vectors, seeded instants and boundary records.
   Commit compact per-zone digests instead of hundreds of thousands of JSON rows.

Provenance is in `tables.zig`, the binary's 256-byte header, the vector JSON header,
 and `manifest.json`. The input SHA-256 hashes length-delimited ordered pairs of
input name and bytes: config, generator, reader, runtime guard, and the two ICU
resources in package-directory order. It therefore also pins the generator revision. The
manifest records each input/output hash and the executable hash. The plugin source
hash is the **declared contract pin from the brief**, not a claim that this lane
loaded or hashed an installed `datetime.ts` file. The oracle here is its exact Intl
call/projection, not the full Pi extension loader.

`--check` regenerates in memory and compares every emitted byte, including
provenance. The committed fixture SHA-256 in `datetime_data_test.zig` must be
explicitly reviewed/updated after intentional regeneration. Because the executable
hash is recorded, switching architectures also changes provenance even with equal
ICU resources. The checked-in data is tied to the supplied generation executable.

## Generated representation and bounds

All outputs live in `src/core/plugins/datetime_data/`:

| File | Bytes | Contents |
|---|---:|---|
| `tables.zig` | 94,345 | sorted name→timeline table, 318 ranges, 69 states, en-US strings, 2,879 fixed-offset names |
| `transitions.bin` | 328,204 | 256-byte provenance header, then 54,658 six-byte records |
| `vectors.json` | 366,842 | 1,140 snapshots, 637 random digests, 637 boundary digests, offset digest, 20 rejected inputs |
| `manifest.json` | ~3 KiB | engine versions, options, bounds, counts and SHA-256 pins |

A binary record is **unsigned 40-bit little-endian UTC seconds + unsigned 8-bit
state index**. Each range starts with a state at epoch zero; subsequent times are
strictly increasing. A state stores signed offset seconds and the exact short name.
There is no host endianness, ABI padding, runtime POSIX-rule evaluation or runtime
resource parsing. Source table plus binary totals 422,549 bytes; the oracle fixture
is test-only. Derived ICU/CLDR data retains its provenance; upstream data is Unicode
ICU/CLDR data (Unicode License: https://www.unicode.org/license.txt).

Build-time reader bounds: 256 MiB executable, 10,000 package entries, 4 MiB resource,
16 resource levels, 1,000,000 cumulative decoded units (visits, container slots,
string/key code units and binary bytes), 65,536 elements per string/array, 32 alias
links. Costs are charged **before allocation**, including repeated references to the
same vector; a lower budget is injectable only for tiny negative tests.
Generated-data bounds: 1,024 names/ranges, 1,024 transitions per range,
256 states, offsets ±26h, at most 1 MiB transition bytes. The Zig consumer validates
indices/order/offsets at comptime and in tests. Lookup copies at most 256 bytes,
uses binary search, allocates nothing and rejects unknown names. Date arithmetic
is range-admitted before indexing, with checked addition/multiplication at the
external clock and iteration seams. Too-small output buffers return `NoSpaceLeft`.

## Qualification and lessons

`src/core/plugins/datetime_data_test.zig`, filter **`P01 D1`**, has nine tests:

- fixed midnight/rollover snapshots;
- 1,140 byte-exact local/weekday/offset vectors (all names also tested uppercase);
- 81,536 seeded records covering every accepted name across the entire window;
- unknown IDs, overlong IDs, extreme clock values and half-open bounds;
- fixed-offset grammar, local 1969 and short-buffer failure;
- runtime table invariants (also checked at compile time);
- fixture/binary checksums and engine/scope provenance;
- all 5,808 fixed-offset spellings;
- 412,639 boundary/interior records: each retained boundary at -1 ms / 0 / +1 ms
  plus an interior point, for every accepted name.

Direct regressions include Cairo, Coyhaique, Lord Howe, Chatham, Dublin,
Casablanca, Monrovia, Boa Vista's brief 2000 DST interval, Anchorage's **name-only**
1983 change, 2038, leap-century 2100 and the end of 2199. The en-US oracle includes
a French negative control. No existing test expectation changed.

Two useful findings from actual RED runs:

- `Etc/GMT+0`, `Etc/GMT-0` and `Etc/GMT0` resolve to UTC **but print GMT**. The brief's
  blanket UTC-family statement is too broad. Keep the spelling until after sampling;
  do not special-case one alias or deduplicate by `resolvedOptions().timeZone`.
- Zig signed, zero-padded numeric fields can include a plus sign. Cast bounded
  minute/second fields to unsigned before formatting; don't alter oracle snapshots.

### Run receipts

Counts are **pass / fail / skip**. Scoped runner receipts are under `.pz-runs/`
(uncommitted). A failed first green attempt is not called GREEN.

| Label | Result/counts |
|---|---|
| `p01-d1-red` | 0 / 6 / 0 — explicit `DataNotGenerated` seams and empty fixtures |
| `p01-d1-red-boundaries` | 0 / 7 / 0 — generated fixtures against consumer seams |
| `p01-d1-green` | 2 / 5 / 0 — exposed signed zero-padding defect |
| `p01-d1-green-2` | 5 / 2 / 0 — exposed resolved-UTC/GMT alias distinction |
| `p01-d1-green-3` | 7 / 0 / 0 |
| `p01-d1-red-offsets` | 0 / 1 / 0 — exhaustive offset oracle field absent |
| `p01-d1-green-final` | 9 / 0 / 0 |
| `p01-d1-windows-arm64` | compile-only PASS; 0 executed, nine tests emitted (superseded) |
| `p01-d1-windows-x64` | compile-only PASS; 0 executed, nine tests emitted (superseded) |
| `p01-d1-red-generator-guards` | Node 3 / 2 / 0 — same-version wrong executable admitted; repeated vector expansion uncharged |
| `p01-d1-green-generator-guards` | Node **5 / 0 / 0** |
| `p01-d1-green-reviewed` | Zig **9 / 0 / 0** after hardened-generator regeneration |
| `p01-d1-windows-arm64-reviewed` | compile-only PASS; 0 executed, nine tests emitted |
| `p01-d1-windows-x64-reviewed` | compile-only PASS; 0 executed, nine tests emitted |

Node reader/runtime checks: **5 / 0 / 0** (`icu_test.mjs`), including same-version
wrong-executable refusal and repeated vector/string expansion with a tiny injected
budget (not a load test). Deterministic regeneration `generate.mjs --check`, label
`p01-d1-check-reviewed`: PASS (all four generated outputs byte-identical).
An initial runner tool refusal executed zero tests; the unchanged prescribed
command subsequently produced `p01-d1-red`. No scope/access widening was used.

### Windows handoff / remaining work

For **both aarch64-windows and x86_64-windows**, execute this exact selection:

- Root: `src/core/plugins/datetime_data_test.zig`
- Filter: `P01 D1`
- Expected: **9 pass, 0 fail, 0 skip**. These pure-data tests have no OS-only cases.
- Emitted executables: `.pz-runs/p01-d1-windows-arm64-reviewed.exe` and
  `.pz-runs/p01-d1-windows-x64-reviewed.exe`.
- ARM64 SHA-256: `19e7c400373e3ded6488d0b765c3b7aa001274ad17d203d42b73321077336e33`
- x64 SHA-256: `9ace98a7665ca6c4f3ef09791e7089c7ca1dde61f8f6280d0df6ca2c57c30160`

Done: generator, pinned data, bounded pure-Zig consumer, vectors/digests and test
registration. **Not done (deliberately)**: plugin `Spec`/registration, argument trim
and coercion, five-line tool text/ISO/unix/details/error envelopes, clock sampling,
Windows default-zone detection and region mapping, X1/X2 host wiring, renderers,
full installed-plugin oracle or product qualification. `format.zig` takes an
explicit already-trimmed identifier and an injected instant; it is not the tool.
This lane must not enable P01. No Windows behavior is claimed from compile-only
emission, and no general Intl implementation is claimed from this single locale
and fixed option set.
