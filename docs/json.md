# JSON mode

The json mode writes a JSONL event stream to the standard output: one JSON
object per line, UTF-8.

```powershell
pz --mode json "summarize this repo"
```

A prompt on the standard input is one message, however many lines it has:

```sh
pz --mode json -p < task.md
```

`-p` asks for one turn, so pz reads the pipe to its end (4 MiB at most), sends
it as one message and exits. A Pi profile run reads a pipe that way without
`-p` too, as Pi does. A prompt on the command line wins, and the pipe is then
left alone. An empty pipe prompts nothing: a Pi profile run writes the session
header and ends, a native run fails.

### One prompt per line

`pz --mode json` with no prompt and no `-p` takes one prompt per line, so a
script or a person can send the next one after reading the answer to the last.
That holds for a native run and, in a Pi profile, for a terminal, which Pi does
not read at all. Blank lines are skipped and a line is 64 KiB at most. A program
that drives a conversation is better served by [RPC mode](rpc-mode.md).

## Reading a Pi stream

Use `--pi-profile` to select a Pi profile. A session header, when present,
precedes the first run in JSON mode. RPC omits the header. Both modes use
Pi event names and fields for the run.

Read `message_update` records for live output. At `message_end` inspect the
assistant's `stopReason` and optional `errorMessage`. A request deadline
(`retry.provider.timeoutMs`) and a network stall (`httpIdleTimeoutMs`)
both produce `error` with a diagnostic naming the relevant setting. This
also works before the first text arrives. The terminal message retains any
partial output. The same message appears in `turn_end.message` and the
`agent_end.messages` list.

A failed attempt can be followed by `auto_retry_start`. Wait for
`agent_settled` before treating the run as finished. Its `aborted` flag
distinguishes cancellation, including cancellation during a retry delay.
A tool call in assistant content is a proposal. Use `tool_execution_start`
to track dispatch. A failed save or cancellation can prevent a proposed
call from running.

A separate record warns that an update could be missing from history.

```json
{"type":"session_write_err","event":"DiskFull"}
```

A run may report multiple failed writes. If a save failure ends an active
run, pz finishes the event stream while stdout remains writable. Check
the process exit code as well as the events.

## Native line format

Without a Pi profile, lines contain two fields.

```json
{"type": "provider", "event": {"text": "hello"}}
```

`type` is the kind of event. `event` is its payload.

## The types

### `replay`

A session event that is being replayed into the stream when a session is
resumed. The payload is a session event, the same shape as the lines of a
session file. See [Session format](session-format.md).

### `session`

A session event that this run writes: the prompt, the answer, the tool call,
the tool result, the usage, the stop and the error.

### `provider`

An event from the model provider. The payload has one of these shapes:

```json
{"text": "the answer"}
{"thinking": "the thinking block"}
{"tool_call": {"id": "c1", "name": "read", "args": "..."}}
{"tool_result": {"id": "c1", "output": "...", "is_err": false}}
{"usage": {"in_tok": 10, "out_tok": 20, "tot_tok": 30, "cache_read": 0, "cache_write": 0}}
{"stop": {"reason": "done"}}
{"err": "the message"}
```

The stop reason is one of `done`, `max_out`, `tool`, `canceled` or `err`.

### `tool`

An event from a tool. The payload has one of these shapes:

```json
{"start": {"call": {"id": "c1", "name": "read", "kind": "read", "args": "..."}, "at_ms": 1}}
{"output": {"call_id": "c1", "seq": 0, "at_ms": 2, "stream": "stdout", "chunk": "..."}}
{"finish": {"call_id": "c1", "started_at_ms": 1, "ended_at_ms": 2, "out": [], "final": {"ok": {"code": 0}}}}
```

The output stream is `stdout`, `stderr` or `meta`. The final is `ok`,
`failed`, `cancelled` or `timed_out`.

### `session_write_err`

A string. The session file could not be written.

### `agent_status`

The lifecycle of a child agent:

```json
{"agent_id": "researcher", "phase": "running"}
```

The phase is `running`, `done`, `canceled` or `err`.

## The order

The events come in the order they happen. A tool call is followed by the tool
output and then the tool finish, and the provider events for the answer come
after the tool events that produced them.

## The sessions

The json mode is a headless mode, so the session is not written by default.
To keep the session, name one:

```powershell
pz --mode json --continue "and now this"
pz --mode json --session-id my-run "and now this"
```

The same applies to the print mode.

## The metadata

`--print-metadata` is a print-mode flag. It makes the print mode show the
thinking blocks, the tool calls, the tool results, the usage and the stop
reason after the answer, one `key=value` line each.

The json mode is not affected by it: the json mode already emits every event
as its own line.

## The exit code

The json mode exits with 0 when the run finished, 1 when it failed, and 2
when the command line was wrong. See [Usage](usage.md).
