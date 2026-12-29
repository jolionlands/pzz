# Miskal CPU inference library

This is the Rust library from [freyavoiceai/miskal at commit
53554ab040fe304254cc8c13bad2ccddbdc6f5d8](https://github.com/freyavoiceai/miskal/tree/53554ab040fe304254cc8c13bad2ccddbdc6f5d8),
package `lct-engine` 0.2.1. The original [Apache 2.0 license](LICENSE) applies.

PZ keeps a local copy so each decoder can consume the exact bytes whose
SHA-256 it checked. Reopening a path after verification would let a replacement
file reach a parser unchecked.

## Changes for PZ

- `Cargo.toml` builds only the Rust library, records the license and disables
  publication. The enclosing application selects the release profile.
- `src/lib.rs` omits the C API. The CLI, bindings, examples, build tools and
  upstream target configuration are excluded.
- `src/lct2.rs` adds `parse_owned` to retain a verified container in its existing
  allocation. The slice parser delegates to it.
- `src/linear.rs` removes an unused flag on non-x86 targets.
- `src/model.rs` exposes `Model::from_lct` for a parsed container and uses
  saturating addition for the end of a stem chunk. It keeps the single-threaded
  attention loop within each encoder pass because adjacent heads borrow
  overlapping tails of the output buffer. The optional x86 stem paths use
  immutable flags on each architecture.
- `src/lmdec.rs` keeps the default offset scheduling, beam cache cleanup and
  lattice margins of 40 and 8 nats. PZ runs the English preset's three offsets
  in parallel. It ignores `LCT_OFFPAR`, `LCT_GC`, `LCT_PRUNE` and `LCT_PRUNE_B`,
  omits the `LCT_PRUNE_CHECK` and `LCT_MEMDBG` stderr diagnostics, and tests
  that each offset uses a single encoder worker even with `LCT_OFFPAR=0`.
  Local names in the three-value log-sum-exp calculation are shortened.
- `src/ops.rs` matches the scalar multiply-add rounding in the AVX-512
  exponential on portable x86 builds. Its bitwise test runs on processors
  with the required AVX-512F, AVX2 and FMA features, including those without VNNI.
  All platforms check scalar accuracy against a double-precision reference.
- `src/spm.rs` exposes `Spm::parse` for a vocabulary in memory.

The external language model already supports in-memory parsing. The English
preset and default scoring values remain unchanged.
