# Compaction

A long session fills the context window. Compaction is what pz does about
it.

## What compaction does today

pz's compaction **summarises**. The provider is asked to write a summary of the
older part of the conversation, that summary replaces those events, and the
newest events are kept verbatim. The model's context is really shortened.

- The session file is replayed and cut at a point that keeps the newest events
  verbatim. The tail is 80 KiB by default, capped at a quarter of the model's
  context window so that the compaction still buys room.
- The cut lands on the first prompt or text at or after the tail budget. A
  tool result is never a cut point, so a result is never separated from the
  call that produced it.
- The summary is written into the session as a prompt event, the way pi's
  session interop stores it.
- A checkpoint file next to the session records how many lines went in and how
  many came out.

The compaction **fails closed**: the provider is called before anything is
written, so a summary that cannot be written leaves the session file exactly
as it was.

There is also a mechanical file compaction, which only drops the `noop`
events. It runs when there is no provider to write the summary with.

## Running it

```text
/compact
```

The command prints the line counts:

```text
compacted in=120 out=118
```

The checkpoint file is written next to the session:

```json
{"version":1,"in_lines":120,"out_lines":118,"in_bytes":81920,"out_bytes":80512,"compacted_at_ms":1700000000000}
```

## Automatic compaction

The TUI compacts on its own when the context reaches 80 % of the model's
context window.

The threshold is on the tokens of the last turn against the model's context
limit. The compaction is skipped when the model reports no usage, and when
the context limit is unknown.

There is a switch for it in the settings screen, `/settings`. With it off,
pz never compacts on its own.

When the provider reports that the request overflowed the context, pz
compacts and retries once:

```text
[overflow detected: compacting and retrying]
```

## The write is atomic

The new file is written to a temporary name, flushed, and renamed over the
old one. A compaction that fails leaves the old file whole.

On Windows both handles are closed before the rename, because a rename over a
file that is still open fails there.

## The checkpoint file

| Field | Meaning |
|---|---|
| `version` | The checkpoint version. Currently `1`. |
| `in_lines` | The lines in the file before the compaction. |
| `out_lines` | The lines in the file after it. |
| `in_bytes` | The size before. |
| `out_bytes` | The size after. |
| `compacted_at_ms` | When the compaction happened. |

A checkpoint whose version is not current is refused. A checkpoint file that
does not end in a newline is treated as torn and refused.

## The summary

The events are wrapped as untrusted input, a list of the files that were read
and modified is extracted, and the provider is asked for a structured
checkpoint with the sections Goal, Constraints and Preferences, Progress, Key
Decisions, Next Steps and Critical Context.

The budget follows the size of the request: the summary carries the whole span
it replaces, so the budget is the provider's own context window, capped at
4 MiB.

A summary that does not cover the whole span it replaces would lose the events
it dropped, so the compaction **stops** instead of summarising halfway. The
provider is not called: there is nothing to ask it. The stop reports itself:

```text
[auto-compact stopped: summary input over budget bytes=90210/65536 tokens=8192/4096 kept=3 dropped=17]
```

A compaction that finds nothing old enough to summarise says so:

```text
[nothing to compact]
```

## See also

- [Sessions](sessions.md) - the session files and the commands on them.
- [Session format](session-format.md) - the format of the JSONL file.
- [Models](models.md) - the context windows that the 80 % threshold is
  measured against.
