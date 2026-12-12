# RPC mode

The rpc mode is pz's line protocol: pz reads a request per line from the
standard input and writes a response per line to the standard output. It is
meant for embedding pz in another program.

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

One JSON object per line:

```json
{"cmd": "prompt", "id": "1", "text": "summarize this repo"}
```

| Field | Meaning |
|---|---|
| `cmd` | The command word. `type` is accepted as an alias. |
| `id` | An optional identifier, echoed back in the response. |
| `text` | The prompt text, for `prompt`. |
| `arg` | An alternative to `text`, and the argument for `bg`, `fork` and `resume`. |
| `model`, `model_id` | The model, for `model`. |
| `provider` | The provider, for `model` and `provider`. |
| `tools` | The tool list, for `tools`. |
| `session`, `sid` | The session id, for `resume` and `fork`. |
| `session_path` | The session file path. |

An unknown field is ignored. A line that is not valid JSON gets an
`rpc_error` and the loop continues.

## The commands

| Command | Aliases | What it does |
|---|---|---|
| `prompt` | `follow_up`, `steer` | Run a prompt. With a Pi profile, a busy `prompt` needs `streamingBehavior` set to `steer` or `followUp`. The named commands choose their respective queues. Steering comes first. [Queue settings](settings.md#the-keys-of-pis-settings-that-pz-acts-on) control batching. |
| `model` | `set_model` | Set or show the model. |
| `provider` | - | Set or show the provider. |
| `tools` | - | Set or show the enabled tools. |
| `bg` | - | The background jobs. |
| `login` | - | Log in. |
| `logout` | - | Log out. |
| `upgrade` | - | Self-update. |
| `new` | `new_session` | Start a new session. |
| `resume` | `switch_session` | Resume a session. |
| `session` | `get_state` | The state of the session. |
| `tree` | - | The session tree. |
| `fork` | - | Fork a session. |
| `compact` | - | Compact the session. |
| `help` | - | The list of the commands. |
| `commands` | `get_commands` | The list of the commands, as an array. |
| `quit` | `exit` | Leave. |

`commands` answers with the array. `help` answers with the same list as one
comma-separated string.

## The responses

Every response is one JSON line with a `type` field.

### The events of a turn

The events of a running turn come out as the json mode's events: `provider`,
`tool`, `session`, `agent_status` and `session_write_err`. See
[JSON mode](json.md).

### The control responses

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
{"type":"rpc_commands","id":null,"commands":["prompt","model","provider","tools","bg","login","logout","upgrade","new","resume","session","tree","fork","compact","help","quit"]}
```

Then a prompt:

```powershell
'{"cmd":"prompt","id":"1","text":"hello"}' | pz --mode rpc
```

The answer arrives as a `provider` event, and the prompt is acknowledged with
an `rpc_ack`.

## The policy

The signed policy can forbid a command. A command the policy denies gets an
`rpc_error` with the policy's message.

## Offline mode

In offline mode, `login` and `upgrade` are refused with an `rpc_error`, and
the OAuth token is not refreshed.

## The exit code

The rpc mode exits with 0 when it left normally, 1 when it failed, and 2 when
the command line was wrong.
