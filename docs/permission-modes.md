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
under an `ask` parent runs as `ask`. `PermissionMode.forChild` is the one place that
decides it.

## No person to ask

`ask` and `accept edits` ask through the run's approver (the same approval prompt the
native path uses). In a headless run — `--print`, JSON mode, RPC — there is no person,
so the question is a refusal: the call is not made and the model reads a tool error
that names the mode and the reason, and may continue without the call.

## Where it is

- `src/core/permission.zig` — the mode, the order, `forChild`, the resolved-path check
  and the refusal text.
- `src/core/loop.zig` — `Opts.permission` and the check in `noteApproval`. `full`
  returns before any of it, so the default path is unchanged.

## Status

The policy, the resolved-path rule, the child rule and the refusal text are implemented
and unit-tested (`PZZ-13 …` tests, `zig build test -Dtest-filter=PZZ-13`). The
`--permission-mode` flag, the settings key, the footer indicator and the mode-switch
key are **not wired yet**: a run today carries the default `full`.