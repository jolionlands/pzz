# Permission modes (PZZ-13)

A Pi-profile run (`--native` off, a Pi profile selected) decides for itself which tool
calls it may make: pz reads Pi's own settings and asks nothing. That is convenient and it
is not the shape every operator wants, so a run carries a **permission mode**.

## The three modes

| mode | flag / setting value | what happens |
| --- | --- | --- |
| `full` | `--permission-mode full` (default) | every call runs. This is what pz always did; a run that names no mode is byte-for-byte the old behaviour. |
| `accept edits` | `--permission-mode accept-edits` | a pz `edit` or `write` runs when its **resolved** path stays inside the working folder. Every other call that can change something — `bash`, `web`, `apply_patch`, `agent`, … — is asked first. |
| `ask` | `--permission-mode ask` | every call that is not a read is asked first. |

Reads are never asked in any mode: `read`, `grep`, `find`, `ls`, `todo_read`,
`tool_search` and `ask` are free.

## The resolved path

"Inside the working folder" is judged on the path the tool would actually open, after
Pi's resolve (relative paths, `~`, `@file`, file URLs) — not on the model's spelling.
A path that leaves the folder through a link resolves out of the folder too, so a
symlink inside the working folder that points at `/elsewhere` is **outside** it and is
asked for, even in `accept edits`. A sibling directory whose name only shares the
folder's prefix (`/work` vs `/workx`) is outside as well.

## Children never gain rights

The mode is a capability. A child agent (`agent` tool, subagents, codemode children)
inherits the parent's mode and can only keep or lower it: a child asked for `full`
under an `ask` parent runs as `ask`. `permission.childMode` is the one place that
decides it.

## No person to ask

`ask` and `accept edits` ask through the run's approver (the same approval prompt the
native path uses). In a headless run — `--print`, JSON mode, RPC — there is no person,
so the question is a refusal: the call is not made and the model reads a tool error
that names the mode and the reason, and may continue without the call.

## Where it is

- `src/core/permission.zig` — the mode, the order, `childMode` and `Policy.forChild`, the resolved-path check
  and the refusal text.
- `src/core/loop.zig` — `Opts.permission` and the check in `noteApproval`. `full`
  returns before any of it, so the default path is unchanged.

## Status

The policy, the resolved-path rule, the child rule and the refusal text are implemented
and unit-tested (`PZZ-13 …` tests, `zig build test -Dtest-filter=PZZ-13`).

The `--permission-mode` flag and the `permissionMode` settings key are in place
(PZZ-21): the flag is parsed in `src/app/args.zig` (`args.parse`, tested by
`PZZ-21 --permission-mode takes ask, accept-edits and full, and refuses the rest`),
the setting is read and validated by `permission.parseSetting` in `src/app/config.zig`
(tested by `PZZ-21 permissionMode setting defaults to full, parses, and refuses bad
values`), and `core.permission.effective` picks the flag, then the setting, then the
`full` default.

What a run still carries is `full`: the runtime does not build `loop.Opts.permission`
from the flag and the setting yet (`loop.permissionPolicy` is the helper it calls), and
the footer indicator and the mode-switch key are not wired. Those are the next steps,
each on its own:

1. build `loop.Opts.permission` from the config's `permission_flag`/`permission_mode`
   and the run's location at the places the runtime starts a Pi turn;
2. judge an `edit`/`write` in the loop on the path after Pi's resolve
   (`permission.staysInside`), not on the model's spelling;
3. show the mode in the footer and switch it with the footer key
   (`permission.cycle`).