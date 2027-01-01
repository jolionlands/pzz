# RPC mode

Use RPC to embed pz in another program. Send one JSON request per line on
standard input. Read complete JSON records on standard output. A single
request can produce several events as well as its response.

```powershell
pz --mode rpc
```

This is the `--mode rpc` protocol. The parent/child protocol that the
`agent` tool speaks is a different one, and it has its own page:
[RPC.md](RPC.md).

## It is not JSON-RPC 2.0

The help text calls this "JSON-RPC over stdin/stdout". The protocol is
JSON lines with a `cmd` field, **not** JSON-RPC 2.0: there is no `jsonrpc`
field, no `method`, and no `result` envelope. A JSON-RPC 2.0 client will not
talk to it. This page describes the protocol pz actually speaks.

## The request

A Pi profile accepts request lines up to 8 MiB. Native mode accepts 128 KiB.
These limits include the LF or CRLF terminator. A final nonempty request
also works at EOF. For interactive control, flush each line and keep stdin
open. Pi mode discards an oversized line, emits one failed response without
a request ID and resumes at the next line. In native mode an oversized line
ends the input stream.

```json
{"cmd": "prompt", "id": "1", "text": "summarize this repo"}
```

| Field | Meaning |
|---|---|
| `cmd` | The command word. `type` is accepted as an alias. |
| `id` | An optional identifier, echoed back in the response. |
| `text`, `message` | Prompt content. `prompt` checks `text` first. Pi steering and follow-up commands check `message` first. |
| `images` | Optional array of inline image parts for Pi `prompt`, `steer` and `follow_up`. |
| `streamingBehavior` | Use `steer` or `followUp` on a Pi prompt sent during a turn. |
| `mode` | Use `one-at-a-time` or `all` when changing a queue mode. |
| `since` | Optional entry ID string for `get_entries`. Omit it for the complete session. |
| `name` | New session title for `set_session_name`. |
| `arg` | An alternative to `text`, and the argument for `bg`, `fork` and `resume`. |
| `model`, `model_id` | The model, for `model`. |
| `provider` | The provider, for `model` and `provider`. |
| `tools` | The tool list, for `tools`. |
| `session`, `sid` | The session id, for `resume` and `fork`. |
| `session_path` | The session file path. |

Unknown fields are ignored. Malformed JSON produces a native `rpc_error`
or a failed Pi `parse` response. The loop continues. Use the dedicated
`login` command for authentication. A prompt beginning with `/login`,
even with leading whitespace, is rejected before it can reach a provider
or appear in a queue response.

## The commands

| Command | Aliases | What it does |
|---|---|---|
| `prompt` | `follow_up`, `steer` | Run a prompt. With a Pi profile, a busy `prompt` needs `streamingBehavior` set to `steer` or `followUp`. The named commands choose their respective queues. Steering comes first. [Queue settings](settings.md#the-keys-of-pis-settings-that-pz-acts-on) control batching. |
| `model` | `set_model` | Select the model by ID or name. |
| `provider` | - | Select the provider by name and keep the model ID. A switch that would reinterpret the ID as another model reference fails without changing either setting. |
| `tools` | - | Set or show the enabled tools. |
| `bg` | - | The background jobs. |
| `login` | - | Log in. |
| `logout` | - | Log out. |
| `upgrade` | - | Self-update. |
| `new` | `new_session` | Start a new session. |
| `resume` | `switch_session` | Resume a session. |
| `session` | `get_state` | Get the native session record. With a Pi profile, `get_state` returns a Pi state response. |
| `bash` | - | With a Pi profile, run `command` and stream output. |
| `abort_bash` | - | Request cancellation of the active Pi shell command. |
| `abort` | - | With a Pi profile, interrupt the active prompt and acknowledge once its worker has stopped. |
| `abort_retry` | - | With a Pi profile, cancel the current agent retry delay. Acknowledge without changing anything if no retry is waiting. |
| `clear_queue` | - | With a Pi profile, return and remove the pending `steering` and `followUp` arrays. |
| `set_steering_mode` | - | Save the Pi steering queue mode and apply it to this session. |
| `set_follow_up_mode` | - | Save the Pi follow-up queue mode independently. |
| `get_entries` | - | Pi entries in file order, optionally after `since`, with `leafId`. |
| `get_tree` | - | Pi branch nodes with labels and children, plus `leafId`. |
| `get_messages` | - | The current Pi conversation after compaction and context edits. |
| `get_fork_messages` | - | User prompts with text and entry IDs across all branches. |
| `get_last_assistant_text` | - | Text from the last assistant reply, skipping empty aborted replies. |
| `get_session_stats` | - | Whole-session usage and the active context estimate when available. |
| `set_session_name` | - | Rename this Pi session and emit `session_info_changed` before the response. |
| `tree` | - | The session tree. |
| `fork` | - | Fork a session. |
| `clone` | - | With Pi, copy the selected branch through its current leaf. |
| `compact` | - | Compact the session. |
| `help` | - | The list of the commands. |
| `commands` | - | RPC controls available under the command policy. |
| `get_commands` | - | With Pi, list callable prompt templates and skills. |
| `export_html` | - | With Pi, export the active file-backed transcript to HTML. |
| `extension_ui_response` | - | With Pi, answer [a question](#answering-the-questions-of-a-pi-session) of the running turn. |
| `quit` | `exit` | Leave. |

`commands` answers with the array. `help` answers with the same list as one
comma-separated string. Both lists respect the command policy.

## Discovering Pi prompts and skills

Use `get_commands` to populate the slash menu in a Pi client. Each item
in `data.commands` contains a name without the leading slash, a description,
a source (`prompt` or `skill`) and `sourceInfo`. The source information
identifies the resource's path, scope and origin. Only invocable resources
are included. Extension commands are unavailable in this RPC mode.
Prompts without explicit descriptions have an empty description in RPC.
The native protocol retains `get_commands` as an alias for `commands`.

Pi RPC rejects `/clone`, `/import`, `/trust` and `/llama` in `prompt`,
`steer` and `follow_up`, including prompt templates that expand to these
actions. Keep these commands out of the message queue. Use the `clone`
RPC request to copy the active branch. Import requires confirmation in
the interactive composer.

```json
{"type":"get_commands","id":"list"}
{"type":"prompt","id":"ask","message":"/review src/app"}
{"type":"steer","id":"focus","message":"/skill:check-inputs focus on empty strings"}
```

These examples require an installed `review` prompt and `check-inputs` skill.
Pi expands templates and skills in prompts, steering and follow-ups.
The command policy must allow the operation, `prompt` and the resource name.
Discovery requires permission for both `commands` and `get_commands`.
Pi skill metadata follows the Pi loader. The native user-invocable field
only applies to native skills. Queued messages returned by `clear_queue`
contain expanded text. The RPC template expansion limit is 8 MiB.
A skill read failure or a template that expands to a login command returns a
failed response before any text is sent to the provider.

## Exporting HTML

With a Pi profile, send `{"type":"export_html","outputPath":"report.html"}`.
On success `data.path` contains the path. The default is
`pi-session-<session file stem>.html` in the working directory. The transcript
uses escaped, standalone HTML. The session must already have a saved file.
In-memory sessions and JSONL destinations are rejected. Both `export_html` and `export` must be permitted by policy.

## Attaching images in a Pi session

Send standard base64 in each part. Use a matching `image/png`, `image/jpeg`,
`image/gif` or `image/webp` MIME type. An image can accompany an empty
message. The RPC server never opens a path or fetches a URL from this field.

```json
{"type":"prompt","id":"p","message":"Inspect this image","images":[{"type":"image","mimeType":"image/png","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="}]}
```

Invalid field shapes, base64, mismatched types or undecodable data fail
before the turn starts or the message enters the queue. The normal Pi
image preparation step runs once at submission. If preparation fails,
the entire RPC message is rejected. Turning off `images.autoResize`
preserves valid bytes and keeps validation enabled.
Each retained base64 image must be smaller than 4,718,592 bytes.
The whole encoded line still has to fit within 8 MiB.

Each queued message keeps its own attachments, including in `all` mode.
`clear_queue` returns the withdrawn text only and releases the attachments.
Keep a copy if you want to resubmit them. The `images.blockImages` setting
filters images out of model requests. Local events and session history
still include the submitted image content after preparation.

## Controlling a Pi session

Use a Pi profile and give each request a distinct string ID. The prompt
response precedes the first turn event. `started` confirms that the worker
launched. A failed launch leaves the next prompt eligible to run.
`queued` confirms that the message is pending. The client may send several
commands while the provider is still working.

In a Pi session, a completed tool batch is a chance to steer the current
turn. The next model request includes the tool results, then the oldest
waiting steering message (or all waiting steering messages in `all` mode).
Each steering message is saved before that request. Follow-ups wait for
the end of the turn. If the turn ends without another tool batch, remaining
steering takes priority over follow-ups. `clear_queue` and
`pendingMessageCount` exclude a message while it is being saved. If that
save fails, pz reports the error and ends the RPC run before the next
model request. Clients should retain their own copy of queued messages.

Pi clients receive a `queue_update` event after each accepted enqueue
or clear and when a waiting batch starts. The event has no request ID.
Both arrays contain the full remaining draft text in delivery order,
without attachment data. Replace the previous lists with the new ones.
A tool batch can claim a steering message before the current turn ends.
The message leaves the waiting list at that point and reappears if the
save fails before it commits.

```jsonl
{"type":"prompt","id":"1","message":"Review the changes"}
{"type":"prompt","id":"2","message":"Focus on tests","streamingBehavior":"steer"}
{"type":"follow_up","id":"3","message":"Summarize the findings"}
{"type":"get_state","id":"4"}
{"type":"clear_queue","id":"5"}
{"type":"abort","id":"6"}
```

If the first prompt is still running and both messages are pending,
the stream includes these records in order. Other turn events and
responses are omitted here.

```jsonl
{"id":"1","type":"response","command":"prompt","success":true,"data":{"disposition":"started"}}
{"type":"queue_update","steering":["Focus on tests"],"followUp":[]}
{"type":"queue_update","steering":["Focus on tests"],"followUp":["Summarize the findings"]}
{"type":"queue_update","steering":[],"followUp":[]}
{"id":"5","type":"response","command":"clear_queue","success":true,"data":{"steering":["Focus on tests"],"followUp":["Summarize the findings"]}}
{"id":"6","type":"response","command":"abort","success":true}
```

`get_state` reports `isStreaming`, `isCompacting`, `pendingMessageCount`,
both queue modes, the selected model and thinking level, and session
metadata. A saved session's `messageCount` reflects the selected context in
the last published file. It may lag a prompt still buffered in memory.
Private sessions read in-memory history and omit `sessionFile`.

Queue controls, `get_state`, `abort_retry` and `abort` can run while a prompt is active.
The Pi state field `isRetrying` is true during an agent retry delay.
`abort_retry` interrupts this delay and emits one failed `auto_retry_end`
with `finalError` set to `Retry cancelled`. It leaves the provider's HTTP
retries, the queue and later prompts alone.
Other commands wait for the worker. Switching sessions requires an empty
queue. Abort leaves queued messages available for delivery. Send
`clear_queue` before `abort` to discard them. A request to quit also waits
for the worker, so abort first to interrupt an outstanding request.

## Answering the questions of a Pi session

What a terminal would ask the person, a Pi run asks the client, with Pi's
extension UI records. A question is one line on stdout:

```json
{"type":"extension_ui_request","id":"01a2c0c2-bf10-7616-820b-c565fdac720d","method":"select","title":"Which color?","options":["red","blue"],"timeout":600000}
```

Answer it with one line on stdin that carries the same `id`:

```json
{"type":"extension_ui_response","id":"01a2c0c2-bf10-7616-820b-c565fdac720d","value":"blue"}
```

| `method` | Fields | The answer | When pz sends it |
|---|---|---|---|
| `select` | `title`, `options`, `timeout` | `value`: one of the options, unchanged | The model calls the `ask` tool with options, or the [permission mode](permission-modes.md) asks before a call: the options are then `Approve` and `Deny`. |
| `input` | `title`, `placeholder`, `timeout` | `value`: a line of text | The person picked "Type something else" in that list. |
| `editor` | `title` | `value`: text of any length | The model asks without options. |
| `confirm` | `title`, `message`, `timeout` | `confirmed`: `true` or `false` | A tool asks before an effect. |
| `notify` | `message`, `notifyType` | None | pz has something to show. |

`"cancelled": true` in place of the answer dismisses any question. The model is
told that the person cancelled, and a `confirm` counts as no.

The turn waits for the answer, and other requests are served meanwhile. Several
tools can ask at the same time: go by the `id`. A question also ends, as
cancelled, after `timeout` milliseconds and when stdin closes. `abort` ends it
together with the turn. The limit is ten minutes; `rpcUiTimeoutMs` in
[the settings](settings.md) changes it, and an `editor` question has the same
limit although Pi's record has no field for it.

A response that fits gets no record of its own. One that does not is refused, and
the question stays open:

```json
{"id":"01a2c0c2-bf10-7616-820b-c565fdac720d","type":"response","command":"extension_ui_response","success":false,"error":"Expected value to be one of the options."}
```

An `id` that no question waits for, because it is unknown, already answered or
timed out, is refused the same way.

The native protocol has no questions: the `ask` tool fails there, and a call that
the permission mode would ask about is refused.

`--permission-mode` and the `permissionMode` setting decide the mode of the whole
run. No command changes it.

## Running a shell command with a Pi profile

Only accept RPC input from trusted clients. A `bash` request runs a command
with the user's permissions in the current working directory. It requires
Bash to be enabled by the active tool selection and policy. Plan mode blocks
execution. This path uses the built-in Pi shell launcher and does not apply
custom `shellPath` or `shellCommandPrefix` settings.

```json
{"type":"bash","id":"s","command":"printf hello","excludeFromContext":true}
```

Each `bash_execution_update` carries a cleaned text `delta` and the request
ID when provided. The final response returns `output`, `exitCode` when known,
`cancelled` and `truncated`. Nonzero exit codes are command results. A long
result keeps up to 2,000 lines and 50 KiB of the tail, with the full cleaned
output available at `fullOutputPath`. A truncated tail omits the last
newline. Treat the local file as sensitive. The shell removes its temporary
log if it cannot save the entry.
A save failure returns an error even if the command already ran. Check the
effects before retrying.

The local history entry has role `bashExecution`. Set the optional boolean
`excludeFromContext` to keep the command and result out of model requests.
This still allows local history, RPC clients and exports to show the entry.

Run one command at a time. An active model turn or shell rejects another
`bash`. A prompt sent during a shell waits for its result and history save.
`get_state.isStreaming` describes the model, so it stays false during a shell.
`abort` targets the model. Send `{"type":"abort_bash"}` to request shell
cancellation, then wait for the original `bash` response. An idle
`abort_bash` succeeds without changing the next command.

## Selecting a Pi model and changing settings

Wait for the current turn to finish before relying on a new selection.
A model or thinking change applies to this session. It leaves the profile
defaults intact. An active model can also change when a session reopens.
An explicit CLI selection takes precedence.

| Command | Request and result |
|---|---|
| `get_available_models` | Returns `data.models` from the available profile catalog. Transport headers, endpoints and credentials are omitted. |
| `set_model` | Pass `provider` and `modelId` exactly as listed. Returns the chosen model directly in `data`. An unknown pair leaves the selection unchanged. |
| `cycle_model` | Returns `model`, `thinkingLevel` and `isScoped` in `data`. Uses the configured model patterns in order. |
| `get_available_thinking_levels` | Returns `data.levels` for the current model. A model without reasoning offers only `off`. |
| `set_thinking_level` | Pass a `level` string. A recognized level is adjusted to one supported by the model. |
| `cycle_thinking_level` | Returns the next level in `data.level`. |
| `set_auto_compaction` | Pass a boolean `enabled` to save `compaction.enabled` in the profile and update this run. |
| `set_auto_retry` | Pass a boolean `enabled` to save `retry.enabled` and update automatic turn retries. Provider transport retries have separate settings. |

A cycle with no alternative model, or a thinking cycle on a model
without reasoning, returns `data: null`. The event
`thinking_level_changed` contains the effective level when it changes.
A command provider has no native model catalog. The native `model`
command remains available subject to policy.

```jsonl
{"id":"models","type":"get_available_models"}
{"id":"choose","type":"set_model","provider":"example","modelId":"group/model"}
{"id":"think","type":"set_thinking_level","level":"high"}
{"id":"verify","type":"get_state"}
```

## Reading a Pi session

These commands wait for the active turn to finish. Use `get_state` to
check progress during a turn. Read `get_messages` for the current model
context and `get_entries` for the complete record, including other branches,
custom entries and messages removed from context. Treat these responses as
private session data. A saved conversation can contain tool output and
`pz.events` records. A memory-only session exposes no session file.

```jsonl
{"id":"a","type":"get_entries"}
{"id":"b","type":"get_entries","since":"entry-id-from-a"}
{"id":"c","type":"get_messages"}
{"id":"d","type":"set_session_name","name":"Release checks"}
```

The cursor is exclusive. Use the last returned entry ID for the next
incremental read. An unknown or null cursor fails the request. The latest
entry may be absent in a new session, in which case `leafId` is null.
If there is no final assistant text, the response data omits `text`.

`get_session_stats` counts all branches, including usage from earlier
compactions. Its `contextUsage` concerns only the active context. After a
compaction, tokens and percent stay null until fresh usage is available.
A later context edit invalidates an old measurement, so pz estimates the
edited messages and current system prompt. An unknown model window omits
`contextUsage`.

## Switching, forking and cloning Pi sessions

| Command | Pi behavior |
| --- | --- |
| `switch_session` | Use `sessionPath` with the exact JSONL file in this run's session directory. A missing file or a different directory fails without changing the selection. |
| `new_session` | Optionally pass `parentSession` to link a new empty session to its parent. |
| `fork` | Pass a user message's `entryId`. The new branch ends immediately before that prompt. The reply includes its editable `text`. |
| `clone` | Copy the path through the selected leaf and its current labels. An empty session has no leaf to clone. |
| `compact` | Optionally pass `customInstructions`. The reply includes the saved summary, `firstKeptEntryId`, `tokensBefore`, file details and usage when available. |

Successful Pi session changes return `cancelled: false`. Query `get_state`
for the resulting session ID and file. Finish or clear pending messages
before switching sessions. In-memory forks and clones keep their messages
in memory. File switching and persisted compaction require a session directory.
Use `type` for Pi requests. Legacy `cmd` requests can still use `sid` or `arg`.
The native `fork` command retains the complete document, including siblings.

## The responses

Every response is one JSON line with a `type` field.

### The events of a turn

Native runs emit events such as `provider`, `tool`, `session`,
`agent_status` and `session_write_err`. Pi runs use the Pi event stream,
including `message_end`, `turn_end` and `agent_settled`, without an initial
session header. See [JSON mode](json.md).

### Native control responses

| Type | When |
|---|---|
| `rpc_ack` | The command was carried out. It carries the `cmd` back. |
| `rpc_error` | The command was refused. It carries the `cmd` and a `msg`. |
| `rpc_session` | The answer to `session`. |
| `rpc_tree` | The answer to `tree`. It carries the `sessions` array. |
| `rpc_bg` | The answer to `bg`. It carries the `msg`. |
| `rpc_bg_done` | A background job finished. |
| `rpc_auth` | The answer to `login` and `logout`. |
| `rpc_upgrade` | The answer to `upgrade`. |
| `rpc_compact` | The answer to `compact`. It carries the line counts. |
| `rpc_help` | The answer to `help`. |
| `rpc_commands` | The answer to `commands`. |

The `rpc_session` payload:

```json
{
  "type": "rpc_session",
  "id": "1",
  "sid": "s1",
  "model": "claude-opus-4-6",
  "provider": "anthropic",
  "tools": "read,write,bash,edit,grep,find,ls,agent,ask,skill,web",
  "session_dir": ".pz/sessions",
  "session_file": ".pz/sessions/s1.jsonl",
  "session_bytes": 4096,
  "session_lines": 24,
  "no_session": false
}
```

## A worked example

```powershell
'{"cmd":"commands"}' | pz --mode rpc
```

```json
{"type":"rpc_commands","id":null,"commands":["prompt","model","provider","tools","bg","login","logout","upgrade","new","resume","session","tree","fork","compact","undo","navigate_tree","plan","plan_status","help","commands","quit"]}
```

Then a prompt:

```powershell
'{"cmd":"prompt","id":"1","text":"hello"}' | pz --mode rpc
```

The answer arrives as a `provider` event, and the prompt is acknowledged with
an `rpc_ack`.

## The policy

The signed policy can forbid a command. A denied command returns the
policy message in a native `rpc_error` or a failed Pi response.

## Offline mode

Offline mode disables OAuth refresh. Requests for `login` or `upgrade`
return a native `rpc_error` or a failed Pi response.

## The exit code

The rpc mode exits with 0 when it left normally, 1 when it failed, and 2 when
the command line was wrong.
