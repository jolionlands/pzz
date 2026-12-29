# PZZ-30 — exact-byte OSC 9, OSC 777, bell and control-character tests (step 1 of 3)

Continues PR #56 / branch `fix_queued` on top of the existing `src/app/turn_notify.zig`
work (commit `95296f7`). Nothing there was discarded.

## Test command

```
zig build test -Dgit-hash=<short hash> -Dtest-filter=<filter> --summary all
```

`-Dgit-hash` is required on CI hosts because `build.zig` otherwise asks `jj`, which
those hosts do not have. `-Dtest-filter` keeps the named tests (repeatable; matched as a
substring of the test name).

## Tests added by this branch (all in `src/app/turn_notify.zig`)

| Test name (exact) | What it asserts | Result |
|---|---|---|
| `PZZ-30: OSC 9 working-to-done emits exactly one notification with exact bytes` | one `working`→`idle` change writes exactly one sequence, byte for byte `\x1b]9;4;0;Desk\x07`; the second `idle` writes nothing more (`writes == 1`) | pass |
| `PZZ-30: OSC 777 working-to-done emits exactly one notification with exact bytes` | one change writes exactly one sequence, byte for byte `\x1b]777;notify;Desk;done\x1b\\`; `writes == 1` | pass |
| `PZZ-30: bell fallback working-to-done emits exactly one notification with exact bytes` | fallback terminal writes exactly `\x07` once; `writes == 1` | pass |
| `PZZ-30: control characters in a session title cannot terminate a sequence early` | title `Build\x07\x1b]0;pwn\x1b\\ok\x1b[2J\n` yields exactly `\x1b]9;4;0;Buildpwnok\x07` and `\x1b]777;notify;Buildpwnok;done\x1b\\`: one BEL and one ESC in OSC 9 (the terminator and the opener only), no BEL and exactly two ESC (opener + ST) in OSC 777, bell unchanged | pass |

Each byte expectation is a literal byte sequence compared with
`std.testing.expectEqualStrings`, plus counts and positions of `\x1b` / `\x07` so a
title that carried an introducer or a terminator cannot slip through.

Pre-existing tests in the same file that the reviewers' criteria also name, all still in
place and passing: `PZZ-14: exactly one sequence per change, exact bytes per terminal
kind`, `PZZ-14: nothing for a short turn, nothing with the setting off`,
`PZZ-14: nothing while the terminal holds the focus and reports it`,
`PZZ-14: the optional command runs without a shell and with the two words`,
`PZZ-14: a command that never ends is killed, the session goes on`,
`PZZ-14: the terminal is read from the variables the terminals set`,
`PZZ-14: the text is the session's title and the word, never the chat`,
`PZZ-14: nothing in print, json or rpc mode`.

## Bug found and fixed by running the suite

`PZZ-14: a control character in a title cannot end a sequence early` failed on trunk
after the merge (`zig build test -Dtest-filter=PZZ-14`: `1 fail`,
`expected 1, found 2` at `src/app/turn_notify.zig:521`).

Cause, in the test's own count, not in the emitted bytes: the asserted sequences were
already correct (`\x1b]777;notify;Deskfakeneeds;done\x1b\\`,
`\x1b]9;4;0;Deskfakeneeds\x07`), but a kitty sequence legitimately contains **two** ESC
bytes — the `ESC ]` opener and the closing `ESC \` (ST) — and the test counted every ESC
and demanded one. The expectation was wrong, the sanitizer was right. The count is now
written so it pins the real, stronger property: exactly two ESC in OSC 777 with exactly
one `ESC \` terminator and no BEL anywhere; exactly one ESC and exactly one BEL in OSC 9,
the ESC at byte 0 and the BEL at the last byte, so a title cannot open or end a sequence.
The emitted bytes, the `label()` expectations and every other test expectation are
unchanged; nothing was weakened, skipped or deleted.

## Docs

No change to `docs/settings.md` in this step. The notification settings
(`notifyTurnComplete`, `notifyShortTurnThresholdMs`, `notifySuppressWhenFocused`,
`notifyCommand`) are fields of `Notifier` only: `src/app/config.zig` has no field for
them, so nothing is read from the settings file yet, and documenting them there would
describe behaviour pz does not have. Behaviour of the run did not change in this step
either: the module is still imported only by `src/tests.zig`. Wiring the settings, and
the matching `docs/settings.md` rows, belong to the later steps of this chain.

## Reproducing

```
zig build test -Dgit-hash=$(git rev-parse --short HEAD) -Dtest-filter=PZZ-30 --summary all
zig build test -Dgit-hash=$(git rev-parse --short HEAD) -Dtest-filter=PZZ-14 --summary all
```
