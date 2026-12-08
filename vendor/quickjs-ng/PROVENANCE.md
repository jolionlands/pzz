# quickjs-ng (vendored engine)

- Upstream: https://github.com/quickjs-ng/quickjs, tag v0.18.0
- Fetched: 2026-11-03 from https://github.com/quickjs-ng/quickjs/archive/refs/tags/v0.18.0.tar.gz
- Tarball sha256: 28bcd89aa3683fd2a946537e5ce3f11cc46b5cbf3383c7561aaef3df5ff9f1dd
- Licence: MIT (LICENSE, unmodified)
- Engine only (owner decision D-5, plan docs/ux/2026-11-03-codemode-plan.md section 3.1).
  Not vendored: qjs.c, qjsc.c, quickjs-libc.c/.h, tests, gen, fuzz, examples.
- Translation units (upstream CMakeLists.txt qjs_sources): dtoa.c libregexp.c libunicode.c quickjs.c
- Upstream defines for a plain library build: QUICKJS_NG_BUILD, _GNU_SOURCE; on Windows also WIN32_LEAN_AND_MEAN _WIN32_WINNT=0x0601 (and _CRT_SECURE_NO_WARNINGS _CRT_NONSTDC_NO_DEPRECATE for MSVC).
- Patches: none (patches/ is empty).

## Build integration (CM-1, 2026-11-03)

`zig build` compiles this tree with `quickJsLib` in `build.zig` into one static
library, per target, and links it into `pz`, the test binaries and `qjs-smoke`.

**Source list, verified against upstream v0.18.0.** `CMakeLists.txt`'s `qjs_sources`
is `dtoa.c libregexp.c libunicode.c quickjs.c`. There is **no `libbf.c`** in v0.18.0
(BigInt lives in quickjs.c) and **no `cutils.c`** (cutils is header-only now).
`quickjs.c` includes the three vendored `builtin-*.h` headers.

**Flags.** `-std=gnu11 -fno-strict-aliasing -Wno-unused-parameter` on every target,
no `-march`, so the same sources build for aarch64. Defines: `QUICKJS_NG_BUILD=1`
and `_GNU_SOURCE=1`; instead of `_GNU_SOURCE`, Windows gets
`WIN32_LEAN_AND_MEAN=1 -D_WIN32_WINNT=0x0601`. **Not** defined: `CONFIG_ATOMICS`
(quickjs.c enables atomics itself when the compiler has C11 atomics), `CONFIG_MODULE_*`
and the module loaders (the sandbox has exactly one capability, plan rule 3),
`CONFIG_BIGNUM` (gone in quickjs-ng).

**Zig binding.** `src/core/codemode/qjs.zig` holds the hand-written externs
(Zig 0.17 removed `@cImport`; plan finding F2). `JSValue` is the 16-byte
`{ union u; int64_t tag; }` struct on all three targets — the header's NaN-boxed
`uint64_t` only applies when `INTPTR_MAX < INT64_MAX`, i.e. on 32-bit targets.

**ABI test.** `addTranslateC` on this `quickjs.h` works (no errors, ~20-80 ms), so
`src/test/codemode_smoke_test.zig` compares the hand-written declarations against the
real header — `@sizeOf(JSValue)`, the `u`/`tag` offsets, every tag this binding names,
`JS_EVAL_TYPE_GLOBAL` and `JSMemoryUsage` — instead of the `@compileError` fallback the
plan allowed. Suite tests only; nothing under `src/` imports a translated header.

## Size and build time (measured 2026-11-03, host x86_64-linux, ReleaseSafe)

| Measurement | Bytes |
|---|---|
| `libquickjs-ng.a`, native (4 objects) | 11 062 720 |
| `quickjs.o` / `libregexp.o` / `libunicode.o` / `dtoa.o` | 9 718 192 / 709 160 / 420 480 / 207 416 |
| engine symbols in a linked native exe (`qjs-smoke`) | 1 169 198 |
| `qjs-smoke` native, unstripped / stripped | 9 762 624 / 1 940 080 |
| `qjs-smoke.exe` x86_64-windows | 2 291 200 |
| `qjs-smoke.exe` aarch64-windows | 1 991 680 |
| one-time C compile per target (native / x86_64-win / aarch64-win) | 31 s / 33 s / 31 s |

`pz` itself does not change size yet: nothing in `src/` references an engine symbol
until CM-2/CM-7, so the linker extracts nothing from the archive (`nm` finds 0 `JS_*`
symbols in `pz`, 255 in `qjs-smoke`). The 1.12 MiB of engine symbols measured in a
linked ReleaseSafe exe is the figure plan §3.6 expects `pz` to grow by once the
executor lands. *(Superseded by the CM-10 record below: since CM-7 the executor
references the engine on every target, so the archive is extracted into `pz` and the
measured growth is 1 139 712 bytes on aarch64-windows and 1 333 760 on x86_64-windows.)*

Against the plan's §3.6 baseline on this host: `pz` native ReleaseSafe
37 528 216 -> 38 018 152 (+489 936), stripped 7 909 112 -> 8 005 752 (+96 640), and
`pz.exe` aarch64-windows 7 213 568 -> 7 369 728 (+156 160). That drift is the four
commits between `5e09f5e` and `f6183dd` (P-45, P-48, P-49, this vendor commit) and the
engine contributes none of it yet; the `qjs-smoke` rows above are the engine's own
weight.

## CM-10 size record: the engine's delta in the final link (measured 2026-11-04)

**There is no "without QuickJS" build option.** `build.zig` exposes exactly three options
(`-Dpolicy-pk-hex`, `-Dgit-hash`, `-Dtest-filter`); the engine is compiled and linked on every
target (`quickJsLib`, `build.zig:101,449`). The delta was therefore measured at the only place
that matters — the final link — by linking the same `pz` objects twice: once against this
library, once against a stub archive whose members define every one of the 322 symbols the four
engine objects export as `void NAME(void) { }`. The stub executables are measurement artefacts
and were never run (and could not be: an empty `JS_NewRuntime2` returns nothing).

| Measurement (ReleaseSafe, `-Dgit-hash=01791bc`, Zig 0.17.0, x86_64-linux host) | aarch64-windows | x86_64-windows |
|---|---|---|
| `pz.exe` with the engine | **10 096 128** | **11 674 624** |
| `pz.exe` with the stub archive | 8 956 416 | 10 340 864 |
| **engine delta in the final link** | **1 139 712** (1.087 MiB) | **1 333 760** (1.272 MiB) |
| cross-check: allocated sections of the four objects (`.text` + `.data` + `.bss` + `.xdata` + `.rdata` + `.pdata` + COMDAT refptrs) | 1 138 114 | 1 338 470 |
| `qjs-smoke.exe` with the engine / with the stub (Δ) | 2 085 376 / 945 152 (Δ 1 140 224) | 2 390 528 / 1 057 280 (Δ 1 333 248) |
| `quickjs-ng.lib` (static archive, four members) | 4 831 370 | 5 051 302 |
| engine CodeView debug that moves into `pz.pdb` instead of the exe | 2 703 360 | — |

The two methods agree to 0.14 % (aarch64) and 0.35 % (x86_64); the difference is the stub's own
surviving code plus section-padding differences.

**How each number was taken, exactly.**

1. `sh tools/x.sh aarch64-windows out/arm64`
   (= `zig build -Dtarget=aarch64-windows -Doptimize=ReleaseSafe -Dgit-hash=01791bc --prefix
   out/arm64 -j4`), then `ls -l out/arm64/bin/pz.exe` → 10 096 128 bytes. The same for
   `x86_64-windows` → 11 674 624. A ReleaseSafe `pz.exe` carries **no COFF symbol table and no
   debug sections** (`zig objdump --symbols` prints "No symbol table found"; the sections are
   `.text .rdata .buildid .data .pdata .tls .reloc`): the PE's file size *is* its stripped size,
   and the CodeView debug lives in the sibling `pz.pdb`, which is not part of the exe.
2. `zig objdump --symbols` on the cached engine objects (`.zig-cache/o/<hash>/quickjs.obj`,
   `libregexp.obj`, `libunicode.obj`, `dtoa.obj`) gives 322 EXTERNAL definitions. Those names,
   written as `void NAME(void) { }`, are `tools/engine-stub.c` (generated by
   `tools/gen_stub.py`; both untracked helpers, never committed).
3. `quickJsLib`'s four `addCSourceFile` calls were swapped for that one file in `build.zig` for
   the measurement only, and the edit was reverted before the CM-10 commit (`git diff` clean,
   re-checked). Rebuilding the same objects against the stub gives 8 956 416 (aarch64) and
   10 340 864 (x86_64); the difference from the real build is the table's delta.
4. The cross-check rows are `zig objdump --section-headers` on the same four objects, summing the
   allocated sections (text/data/bss/xdata/rdata/pdata and the `.rdata$.refptr.*` COMDATs).
5. `quickjs-ng.lib` is copied from the same cache directory with `ls -l`. Its four members
   (4 400 201 + 178 698 + 166 274 + 72 150 = 4 817 323 bytes for aarch64) carry 2 589 944 bytes
   of `.debug$S`/`.debug$T`; the linker sends that debug to `pz.pdb`, whose aarch64 build shrinks
   by 2 703 360 bytes in the stub build (32 595 968 → 29 892 608) — the engine's debug plus PDB
   bookkeeping.

**Against the shipped build.** The owner's `aarch64-windows` ReleaseSafe `pz.exe` of `01791bc`,
built on another host with the same command, is 10 089 984 bytes; this host's build of the same
commit is 10 096 128 (+6 144, +0.061 %) — a host/toolchain difference, not a source difference.
The CM-1 record above (2026-11-03) measured `pz.exe` at 7 369 728 while nothing in `src/`
referenced an engine symbol; that number is **not** a usable baseline for today's delta, because
six packages of Zig code (P-45, P-48, P-49, CM-2…CM-9) landed in between.

## Files (sha256)

- LICENSE 96f73f9d2a16c21a
- quickjs.c 51b1d3919ffe812d
- quickjs.h 6d3879c856551653
- quickjs-atom.h 8045b870825a43ec
- quickjs-opcode.h 0054b0c45fd091af
- quickjs-c-atomics.h 29883c742a5c5122
- cutils.h dffec8bea17f0810
- dtoa.c a8d2cf2d04db406e
- dtoa.h 1c4a4540c0038632
- libregexp.c af13e996abb1767f
- libregexp.h 53ff95a038f7001b
- libregexp-opcode.h 2a98d646089f3a72
- libunicode.c c4724e77ec5f1223
- libunicode.h ad13f66aaea3fab1
- libunicode-table.h 5840a921ac11664b
- list.h cb6e24e8ee54bccd
- builtin-array-fromasync.h d313ac1e47eaa08f
- builtin-iterator-zip.h 54834b615ddc5954
- builtin-iterator-zip-keyed.h 5b015a8063088987
