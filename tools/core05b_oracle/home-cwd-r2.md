# Round 2: production cwd and home call sites

## c05b-07

`src/app/runtime.zig`: `HubTurn.captureForProfile` uses `iog.cwdAlloc`
(`process.cwd()` spelling), with an owned nonsentinel copy, in Pi mode; native
`capture` remains realpath-based. Both `runPrint` and `TurnCtx.run` choose this
mode before calling the core loop. No approval/wrapping code changed.

Windows test `c05b-r2 runtime Pi turn preserves a junction cwd while native canonicalizes`
creates only a synthetic junction in its temp directory. In addition to snapshotting
the captured paths, it drives real `runPrint` and `TurnCtx` dispatch through a scripted
write and observes the `Call.context.cwd` arriving at the builtin boundary in both
Pi and native modes. No installed Git or real profile is used.

Pi source: `core/tools/bash.js:50-53,157`, relative to
`.parity-notes/pi/pi-coding-agent/dist/`.

## Lead ruling (a)

- `config.Env.raw_home` preserves the native HOME map separately from `home`.
  `cli.Run.raw_home` borrows it; `EnvValues` forwards it at startup and reload.
- `pi_mode.skillSources` uses nonempty HOME, otherwise homedir, exactly as
  `core/package-manager.js:78-79,1976,2017`.
- `PI_PACKAGE_DIR` tilde uses homedir: `config.js:311-315` -> `utils/paths.js:69-74`.
- Tool tilde uses homedir: `core/tools/path-utils.js:42-43` -> `utils/paths.js:69-74`.
- Three independently named Windows CLI tests create distinct synthetic HOME and
  USERPROFILE roots, one per call site. The former combined test incorrectly
  expected personal skills below USERPROFILE; its expectation is replaced.
- The portable in-memory personal-skills test also covers empty/missing HOME.
  The three-check Node oracle runs the installed Pi with the same split; it
  asserts isolated native `homedir()` before importing Pi or opening files.

## Evidence (pass/fail/skip)

- `c05b-r2-red-home-personal`: 0/1/0, expected HOME skills but got USERPROFILE skills.
- `c05b-r2-green-home-personal`: 1/1/0. New regression passed; existing CA1M
  synthetic-Windows skill-path test exposed host `isAbsolute` dispatch on macOS.
  The fix chooses the request's path flavor; no expectation changed.
- `c05b-r2-green-home-personal-final`: 2/0/0 (regression + existing CA1M counterpart).
- `.parity-notes/oracle/node tools/core05b_oracle/home-r2.mjs`: 3 passed, 0 failed.
- `c05b-r2-red-home-env-oom-valid`: 0/1/0, a later failed field capture leaked
  previously owned HOME. `c05b-r2-red-home-env-oom` was a fixture compile error.
  `Env.fromProcess` now installs ownership before each fallible field capture;
  `c05b-r2-green-home-env-oom`: 2/0/0 (all allocation failures + home selector).
- `c05b-r2-red-runtime-cwd-arm`, `c05b-r2-red-runtime-cwd-x64`: emitted pre-fix
  Windows test binaries, not executed. Runtime cannot compile natively here.
- `c05b-r2-green-runtime-cwd-arm/x64`: compiled initial helper witness;
  superseded by `c05b-r2-green-runtime-dispatch-arm/x64`, which compile the actual
  print/TurnCtx dispatch witness. All compile-only; NOT executed test passes.
- `c05b-r2-green-home-cli-arm/x64`: compile-only, all three CLI call-site fixtures.

## Exact Windows lead roots / filters (both ARM64 and x64)

- `src/app/runtime.zig`: `c05b-r2 runtime Pi turn`, extra filters
  `c05b runtime Pi print` and `MW03C owned snapshot copies`.
- `src/app/cli.zig`: `c05b-r2 home`.
- `src/app/pi_mode.zig`: `c05b-r2 home personal`, extra filter
  `CA1M skills: sources follow`.
- Retain `src/app/config.zig`: `c05b Pi home` for native/home-selector coverage.

The lead must execute emitted Windows binaries. These receipts do not establish
Windows runtime behavior or the product EQUAL captures.
