# stb (vendored: stb_image.h, stb_image_write.h)

- Upstream: https://github.com/nothings/stb, commit `d14d46f6b44456eb88beac58cba833a4135d4c89` (master, 2026-11-01)
- Fetched: 2026-11-04 from `https://raw.githubusercontent.com/nothings/stb/d14d46f6b44456eb88beac58cba833a4135d4c89/<file>`
- Licence: MIT or public domain (Unlicense), the reader's choice (`LICENSE` is upstream's, unmodified; each header also carries the text at its end).
- Why: PI140-B6. Pi 1.4.0 resizes a picture with Photon (`image-resize-core.js`), which reads and writes
  JPEG. pz had no JPEG codec, so a JPEG that did not fit Pi's limits was passed through and then refused.
  The two headers decode (baseline and progressive, 8-bit) and encode (baseline) JPEG in a few thousand
  lines of C that need only the C library (`malloc`, `memcpy`, `assert`), and build unchanged for x86_64-linux,
  aarch64-windows and x86_64-windows. A hand-written codec was the alternative; it would be pz code to
  audit, and it would read baseline JPEGs only.
- Also used for GIF (B6-GIF): `STBI_ONLY_GIF` turns on stb_image's GIF reader, which decodes the first
  frame of the logical screen. Pi decodes GIF with Photon before it measures a picture, so a GIF over a
  limit has to be decoded, scaled and encoded again, and a corrupt one has to be refused.

| File | Version | Git blob sha | sha256 |
|---|---|---|---|
| `stb_image.h` | v2.30 (last changed upstream 2024-05-31, `013ac3b`) | `9eedabedc45b3e6fd88fae6f14a160b4d53272ec` | `594c2fe35d49488b4382dbfaec8f98366defca819d916ac95becf3e75f4200b3` |
| `stb_image_write.h` | v1.16 (last changed upstream 2021-07-12, `1ee679c`) | `e4b32ed1bc32ef9c962acbf47a9d10af01939e08` | `cbd5f0ad7a9cf4468affb36354a1d2338034f2c12473cf1a8e32053cb6914a05` |
| `LICENSE` | - | `a77ae91f3ec0abb0028c9d9bd8d34d880b454d38` | `bebfe904b14301657e4e5d655c811d51fd31b97c455b9cc2d8600d6bac6cff63` |

The git blob shas were checked against `GET /repos/nothings/stb/contents/<file>?ref=<commit>` of the GitHub API.

- Patches: none. The two headers are byte for byte upstream's.
- `pz_stb.c` is pz's own glue (not upstream's): the one translation unit that defines
  `STB_IMAGE_IMPLEMENTATION` and `STB_IMAGE_WRITE_IMPLEMENTATION`, with the defines that pick a
  JPEG-and-GIF, stdio-free, SIMD-free build (`STBI_ONLY_JPEG`, `STBI_ONLY_GIF`; the comment at its
  top says why the rest), and six `pz_stb_*` functions that are the whole surface the Zig side
  calls (`src/core/image_jpeg.zig` and `src/core/image_gif.zig` declare them by hand).

## Build integration (PI140-B6, 2026-11-04)

`zig build` compiles `pz_stb.c` with `stbLib` in `build.zig` into one static library per target
(`stb-image`), linked wherever the quickjs library is: the exe and every test binary that reaches
`src/core/tools/pi_image.zig`. Flags: `-std=gnu11 -O2 -fno-strict-aliasing`, no `-march`, so the same
source builds for aarch64 Windows; no host-specific define.

## Trust

stb_image is a small, fast loader, not a sandboxed decoder: its header talks about malicious sizes
(`STBI_MAX_DIMENSIONS`, `stb_image.h:207` and `:361-364`) and does not promise more. pz only decodes a
JPEG or a GIF that the `read` tool was asked to open, refuses a picture over `image_jpeg.max_pixels` or
`image_gif.max_pixels` before it decodes it (the dimensions come from `stbi_info_from_memory`, which
reads the header only), and decodes inside the `pz` process like the PNG reader
(`src/core/image_decode.zig`). Do not point this at bytes from the network without isolating it.

The GIF loader reads zero past the end of the buffer instead of failing (`stbi__get8`,
`stb_image.h:1053-1063`), so `src/core/image_gif.zig` walks the block structure of the file to its
trailer (`hasCompleteStream`) before it decodes it, and refuses a GIF that stops short.

`assert` stays on (`NDEBUG` is not defined): an internal inconsistency in the decoder aborts the process
instead of reading or writing out of bounds, which is the safer failure for a picture pz did not make.

## Updating

Fetch the new commit's files, update the table (blob sha with `git hash-object`, sha256 with
`sha256sum`), rerun `-Dtest-filter=B6`.
