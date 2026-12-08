# Round 2: c05b-06 URL, tilde and read filename variants

## Changes / contract

- `src/core/tools/pi_exec.zig:93-148`: Node join semantics for tilde (`~//x`
  retains home), relative-home/trailing-separator spelling, case-sensitive
  `file://` dispatch. Contract: installed Pi `dist/utils/paths.js:58-82`.
- `file_url.zig`: bounded file-URL decoding, drive/UNC/localhost, dot segments,
  query/fragment stripping, percent decoding and invalid-input rejection. Invalid
  URLs never fall back to opening a literal `file:` filename. Decoder failures
  propagate; `target` retains its existing public NoCwd/Io error envelope.
- `read.zig:17-67,104-115`: original, screenshot AM/PM, NFD, curly apostrophe,
  NFD+curly in that exact order. Only `read` retries; no screenshot+NFD/curly
  composition. The production existence probe goes through the same guarded open
  as the eventual read and propagates policy/OOM errors. Contract:
  `dist/core/tools/path-utils.js:45-97`.
- `unicode_nfd.zig` / `unicode_nfd_data.bin`: canonical-only Unicode 17 NFD,
  recursive decompositions pre-expanded by the pinned Node 25.9.0 generator,
  algorithmic Hangul, stable linear canonical combining-class order. Does not
  reuse NFKC decompositions or touch existing Unicode data. New binary: 20,539
  bytes, 2,081 records, SHA256
  `f98236618a790689ca0f8fc3b4c61122a272dbc4d9b2bce1b45f336383f52b7c`.
- `src/tests.zig` registers the dedicated path regression root.

Bounds retained/added as hardening divergence: path/normalization input <=1 MiB;
Pi file read memory <=128 MiB (same cap as Pi edit). Native read retains its prior
bound. Guard refusals never turn into a filename retry. No native tool path
resolution change.

## Executed evidence (pass/fail/skip)

| Label | Counts | Meaning |
|---|---:|---|
| `c05b-r2-red-paths-mac` | 0/2/1 | tilde discarded home; URL left literal |
| `c05b-r2-red-fallback-behavior` | 1/5/0 | original-only implementation missed ordered retries |
| `c05b-r2-green-paths-1` | 5/3/1 | behavior passed, three new ohsnap formatting errors |
| `c05b-r2-green-paths-final` | 8/0/1 | initial nine-test group |
| `c05b-r2-check-relative-home` | 1/0/0 | relative join/trailing separator witness |
| `c05b-r2-green-paths-final-2` | 10/0/1 | initial eleven-test group, URL vectors + allocation failures |
| `c05b-r2-red-url-drive-root-isolated` | 0/1/0 | WHATWG drive root was incorrectly popped on POSIX |
| `c05b-r2-green-url-drive-root-isolated` | 1/0/0 | drive roots protected and C\| normalized on either host |

`c05b-r2-red-url-drive-root` could not compile while the independent floor lane's
shared walker was incomplete; it is not a behavioral RED. The isolated file_url
root above established the actual RED before this final decoder correction.

`c05b-r2-red-fallback-mac` was a fixture compile failure, not behavioral RED.

Oracles (exact `.parity-notes/oracle/node`, Node 25.9.0):
- `paths-r2.mjs --oracle`: PASS; installed Pi resolver over five synthetic
  fallback cases, plus tilde and URL assertions. macOS normalizes filename NFD
  on disk, so NFD-only cases are not distinct byte-spelling witnesses here.
- `urls-r2.mjs`: 18 passed / 0 failed; Node's decoder with explicit Windows and
  POSIX flavor, no filesystem. Zig executes the same vectors on macOS.
- `generate-nfd.mjs` regenerates only the new NFD binary from pinned Node.

## Windows handoff (both architectures)

`src/core/tools/core05b_paths_test.zig`, filter `c05b-r2-` (11 tests).
Final compile-only labels: `c05b-r2-green-paths-final-arm` and
`c05b-r2-green-paths-final-x64`. They are NOT runtime passes. The lead must
execute them and the production guarded read/write/edit roots in `ROUND2.md`.
No existing regression expectations changed here; snapshots corrected only the
new tests' renderer syntax. Native and existing CB3 expectations remain intact.
