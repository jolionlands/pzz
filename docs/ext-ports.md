# Porting Pi extensions to pz

pz does not run Pi's TypeScript extensions. The ones the owner uses are ported to native Zig,
one extension per CI issue. This page is the contract every port follows.

## Before writing code: the gap check

pz already covers parts of several extensions (for example `src/core/tools/plugins/blackhole.zig`,
`advisor.zig`, `memory.zig`, `web_access*.zig`, and native subagents). Search `src/` for the
extension's commands, tools and settings first. Start the result report with the gap list:
what pz already does, what the port adds, and anything left out on purpose.

## Sources

The published sources are in `reference/pi-ext/<package>@<version>/` (MIT, reference only).
Reproduce the user-visible behaviour of that version: command names, arguments, messages,
and settings keys. Where pz already has its own convention for the same thing, keep pz's and
say so in the docs. Never read the owner's `~/.pi` or `~/.pz`.

## Where the code goes

| What | Where |
|---|---|
| The port | `src/ext/<name>.zig`, plus `src/ext/<name>_test.zig` for its tests |
| Test registration | import the test file from a test root; the guard test `P23-orphan-tests` fails otherwise |
| A new model tool | register it in the tool registry, `src/core/tools/builtin.zig` |
| A new slash command | one dispatch line in the slash-command handling of `src/app/runtime.zig`; all logic in the module |
| User docs | a row in `docs/usage.md` for each command, and a section in `docs/extensions.md` |

Keep `src/app/runtime.zig` changes to registration lines. Batch 6 is moving session state
out of that file (`docs/design/multi-session.md`), and large edits there will conflict.

## Tests

- Every test of a port is named `EXT-<NAME> ...`, with `<NAME>` the extension in upper case
  (`EXT-UNDO`, `EXT-APPLY-PATCH`). The verify gate finds the tags in the changed files and
  runs exactly those tests.
- A UX flow needs both layers from `AGENTS.md`: a mock-terminal test and a PTY test.
- Red first: the result report names each new test and shows it failing before the change.

## Footprint

The interactive run allocates from an arena that frees nothing until exit (`LESSONS.md`,
batch 5c). A port must not allocate per frame, per streamed token or per turn from it.
Work that scales with the user's data gets its own arena, freed when the work ends.

## The verify gate

A change is checked by the CI workflow (`.github/workflows/ci.yml`) and, for agent work, by a
verify step that runs in the checkout's root within 900 s, the wait for a build slot included:

- docs only: nothing runs;
- `tools/**/*.py`: compiled;
- `src/`, `build.zig`, `build.zig.zon`: `zig fmt --check` on new Zig files, then, in one build
  slot, `zig build check` (the executable and every test compile), the guard test
  `P23-orphan-tests`, and the `EXT-*` tags found in the changed files (at most 3). Each tag
  has to run at least one test: a tag whose tests never run means its file is not imported
  from `src/tests.zig` or `src/tests_pty.zig`.

A cold `zig build check` of pz takes about 6 minutes, so keep a port's
tests fast and Linux-runnable; a test that only runs on Windows does not count for the gate.

The full Linux and Windows suites run before any release.
