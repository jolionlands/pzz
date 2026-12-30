## PZZ-36: red `voice` job on `cd9ae14` is a non-reproducing flake — no code change made

**What failed.** In run [52782187668](https://github.com/jolionlands/pzz/actions/runs/52782187668), every job except `voice (x86_64-unknown-linux-gnu)` succeeded (`test (linux)`, `build aarch64-windows (ReleaseSafe)`, `leak scan` all green). The voice job ([job 163373992253](https://github.com/jolionlands/pzz/actions/runs/52782187668/job/163373992253)) passed steps 1–5 (checkout, fixture download, ALSA/rustup, Rust `1.100.1` install) and failed in step 6 `test audio capture and decoding`:
`cargo test --release --locked --manifest-path src/voice/Cargo.toml -p pz-voice -p lct-engine --target x86_64-unknown-linux-gnu -- --show-output`
which ran for 52 s (15:36:26Z → 15:37:18Z). Steps 7–11 were skipped.

**Why it is not a defect in this tree's source or dependencies:**

1. **Byte-identical tree passed full CI before.** `cd9ae14` is a merge of `5ffdd84` and `208cf20` with identical trees (`git rev-parse` gives `1dac9f152479f6b6ebb19fd08b9f2326e7962def` for both `cd9ae14^{tree}` and `208cf20^{tree}`). Run [52686986337](https://github.com/jolionlands/pzz/actions/runs/52686986337) on `208cf20` passed full `ci` at 05:28Z: `test (linux)` green and `voice` green ([job 163054541546](https://github.com/jolionlands/pzz/actions/runs/52686986337/job/163054541546), step 6 05:29:18Z → 05:30:07Z).
2. **Descendants with unchanged voice code pass `voice` and full `ci`.**
   - `59e421f` (run 52789669418, 16:16Z — 40 min after the red run): `voice` **green** (job 163399615703, step 6 green). PR #72 touches no `src/voice` files.
   - `d86c382` (run 52793775372) and `e7536a8` (run 52796143733): `voice` **green**.
   - `13a3a79` (PR #72 head, run 52803464176 at 17:33Z and workflow_dispatch run 52803390906 at 17:32Z): **entire `ci` workflow green**, including `voice` (job 163447041623, step 6 17:34:29Z → 17:35:25Z). Between `cd9ae14` and `13a3a79`, PR #72's diff modifies only `src/app`, `src/core`, `src/modes`, `src/test`, and docs — zero changes to `src/voice/`, `Cargo.toml`, or `Cargo.lock`.
3. **`--locked` dependency set did not drift or get yanked.** `src/voice/Cargo.lock` is unchanged since `b304e4f` (2026-12-16). Checked all 152 entries against the crates.io sparse index (`https://index.crates.io`): all 150 registry crates exist and none are yanked (`lct-engine` and `pz-voice` are local path packages).

**Limits / next step.** Raw job logs return HTTP 403 ("Must have admin rights to Repository") without a repo token, so the specific error line from the 52-second step 6 run could not be read. This runner also has no Rust toolchain or Docker socket. Re-running the `voice` job on `cd9ae14` (or merging a branch with a green trunk head, per pcz's rule that a newer green head closes this issue) is the appropriate resolution rather than guessing at source edits on unchanged, repeatedly-green code.
