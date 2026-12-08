# Unicode 17.0 NFKC

`src/core/unicode_nfkc.zig` implements NFKC on valid UTF-8 using the Unicode
17.0.0 Character Database. `normalize(alloc, utf8)` returns allocator-owned UTF-8
and returns `error.InvalidUtf8` for malformed input. There is no runtime
dependency on Python, Node, ICU, an OS normalization API, or an external service.

The algorithm follows [UAX #15 revision 57, Unicode 17.0.0](https://www.unicode.org/reports/tr15/tr15-57.html):
recursive compatibility and canonical decomposition, stable canonical combining
class ordering, then canonical composition. Hangul decomposition and composition
are algorithmic. Composition pairs come only from untagged two-scalar canonical
decompositions outside `Full_Composition_Exclusion`. Noncharacters, unassigned
scalars, variation selectors and U+FFFD pass through when normalization does not
otherwise change them. Surrogate UTF-8 is rejected.

## Sources and regeneration

The generator parses only the official Unicode 17.0 UCD sources. It does not
import Python's `unicodedata` and does not derive tables from a platform's Unicode
version. `sources.json` pins SHA-256 for these exact source bytes:

- [UnicodeData.txt](https://www.unicode.org/Public/17.0.0/ucd/UnicodeData.txt): decomposition mappings and combining classes.
- [DerivedNormalizationProps.txt](https://www.unicode.org/Public/17.0.0/ucd/DerivedNormalizationProps.txt): full composition exclusions.
- [NormalizationTest.txt](https://www.unicode.org/Public/17.0.0/ucd/NormalizationTest.txt): normative conformance fixtures.

Unicode's [license](https://www.unicode.org/license.txt) is retained verbatim in
`LICENSE.txt` (SHA-256
`e7a93b009565cfce55919a381437ac4db883e9da2126fa28b91d12732bc53d96`).
The source files identify the Unicode data copyright as 2025 Unicode, Inc.; the
retained current license notice covers 1991–2026 Unicode, Inc.

Run from the checkout root:

```powershell
python tools/unicode_nfkc/generate.py
python tools/unicode_nfkc/generate.py --node 'C:/Program Files/nodejs/node.exe'
```

Files download into ignored `.superpowers/sdd/unicode17` on first use. Every run
verifies their pinned hashes before generating. The optional Node fixture check
requires Unicode 17.0 and invokes only built-in `String.prototype.normalize`;
it does not load Pi, plugins, profiles or providers. Initial fixture verification
used installed Node 25.9.0, ICU 78.2, Unicode 17.0. The check saves Node versions,
inputs and exact normalized UTF-8 hex in the ignored cache directory.

## Table format

`unicode_nfkc_data.bin` is 75,608 bytes. All integers are little-endian and all
records are unaligned. Code points use three bytes; the runtime widens before
shifting and never casts the blob to a host-layout struct.

| Section | Format | Count |
|---|---|---:|
| Header | ASCII `NFKC170` + NUL; four u32 counts below | 24 bytes |
| Combining class | u24 scalar, u8 nonzero class; sorted by scalar | 968 |
| Decomposition | u24 scalar, u16 scalar-pool offset, u8 length; sorted | 5,914 |
| Scalar pool | u24 fully recursively decomposed scalar | 9,193 |
| Composition | u24 first, u24 second, u24 composite; sorted by pair | 961 |

The generator verifies scalar validity, decomposition acyclicity, field bounds,
composition-pair uniqueness and starter class. The runtime uses binary searches
and a stable counting sort only for unordered combining-mark runs. Already ordered
text needs no sorting scratch allocation. All allocation failures propagate with
temporary buffers freed.

## Verification

The module includes a multi-value `ohsnap` hex snapshot, malformed UTF-8 cases,
an ownership check and exhaustive allocator-failure cleanup. Fixtures cover
compatibility letters and ligatures, recursive decomposition, composition
exclusions, stable equal-class order and blocked composition, leading combining
marks, supplementary scalars, Unicode 17 Tai Yo combining marks, zero-class
composition, algorithmic Hangul and the TBase boundary.

The focused normative harness can be generated without committing the multi-MB
upstream test text:

```powershell
python tools/unicode_nfkc/generate.py --conformance-root src/core/_unicode_nfkc_conformance_check.zig
```

This writes an exclusive temporary test root and a `.bin` companion at the same
basename. Compile that root with the project's `ohsnap` module dependency and
filter `unicode nfkc normative`, bounded to 60 seconds. Remove both temporary
files after preserving the command, output and printed fixture hash in the
verification report. Do not include these temporary files in a change.

The harness checks all five columns of all 20,034 normative rows against column
4: **100,170 NFKC checks**, including every Hangul syllable. It also checks the
normative Part 1 unlisted-scalar invariant over every non-surrogate scalar,
including unassigned scalars and noncharacters. A small fixed-buffer allocator
avoids a million heap allocations in this additional pass. The temporary fixture
is embedded as bytes so compiling the harness does not evaluate a large Zig
literal table.
