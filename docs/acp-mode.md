# ACP mode

An editor that speaks the [Agent Client Protocol](https://agentclientprotocol.com)
can use pz as its agent. The editor starts pz and the two talk over stdin and
stdout.

```sh
pz --mode acp
```

There is nothing to see when you start it yourself: pz waits for the editor's
first message. `acp` works only as the value of `--mode`. `pz acp` is a prompt,
and a settings file cannot select the mode.

## Set up a client

A client needs the command and its arguments. In [Zed](https://zed.dev) that is
an entry in `settings.json`:

```json
{
  "agent_servers": {
    "pz": {
      "type": "custom",
      "command": "pz",
      "args": ["--mode", "acp"],
      "env": {}
    }
  }
}
```

Other clients take the same two things under their own names. Options of pz go
after `--mode acp`, for example `"--model", "anthropic/claude-sonnet-4-5"`. They hold for
every session. Three kinds are refused at the start, with the reason on stderr:

- a message or an `@file`: the client sends the prompts;
- `--session`, `--session-id`, `--continue`, `--resume`, `--fork` and
  `--worktree`: the client starts the sessions;
- a relative path, in an option, in `PZ_SESSION_DIR` or in `PI_PACKAGE_DIR`:
  a session works in another folder, where the path is another file.

Log in to a provider first, with `/login` in pz's own terminal or with a key in
the environment. Over ACP pz offers no way to log in.

## What works

pz speaks protocol version 1. It was written against version 1.39.1 of the
protocol's [schema](https://github.com/agentclientprotocol/agent-client-protocol/blob/main/schema/v1/schema.json),
of 2026-12-22. A client that asks for another version gets 1 as the answer.

| Message | What pz does |
|---|---|
| `initialize` | Answers the version, its name and its capabilities. |
| `session/new` | Starts a session in `cwd`. |
| `session/prompt` | Runs a turn and answers with its stop reason. One at a time in a session. |
| `session/set_mode` | Changes the permission mode, also while a turn runs. See [Permissions](#permissions). |
| `session/request_permission` | pz asks the client before a call runs. See [Permissions](#permissions). |
| `session/cancel` | Stops the model and the tools. The prompt ends with `cancelled`. |
| `session/update` | pz sends the turn as it goes, see below. |

The capabilities name only what works: pictures in a prompt when pz runs with a
Pi profile, and nothing else. pz does not use the client's file system or
terminals and cannot load an old session over ACP. It reads and writes files
itself.

### Sessions

Each session is a process of its own that works in the session's `cwd`. So the
session takes the project settings, `AGENTS.md`, skills and tools of that
folder, whatever folder the client was started in, and several sessions can work at the
same time. `cwd` must be an absolute path to a folder that exists.

Sessions are saved like any other session of pz, and `pz --resume` opens them in
the terminal later. `--no-session` keeps them off the disk.

### Prompts

A prompt is a list of content blocks.

- `text` is taken as it is. `/name` at its start runs a prompt template or a
  skill, as in the terminal. The commands of the terminal itself, such as
  `/login` and `/goal`, are refused.
- `resource_link` becomes a link with the file's path, which the model can read
  with its tools.
- `image` needs a Pi profile: PNG, JPEG, GIF or WebP.
- `audio` and `resource` are refused. pz does not offer them.

One message may be 8 MiB long.

### Updates

| `sessionUpdate` | When |
|---|---|
| `agent_message_chunk`, `agent_thought_chunk` | The model writes or thinks. A new `messageId` is a new message. |
| `tool_call` | The model asks for a tool: its name, kind and input, and the file it works on. |
| `tool_call_update` | The tool runs (`in_progress`) and ends (`completed` or `failed`), with its output. |
| `usage_update` | After each request: the tokens in the context, the size of the window, and the cost of the session in dollars when pz knows the prices. |
| `notice` | Only to a client that says it shows notices: see [MCP servers](#mcp-servers). |

The output of a tool comes when the tool ends, not while it runs. When the model
asks for several tools at once, their outputs come when the last one ends. The
protocol has no status for a tool that was stopped, so its last update says
`failed`.

### How a prompt ends

| Stop reason | Why |
|---|---|
| `end_turn` | The model is done. |
| `max_tokens` | Its last response hit the output limit. |
| `max_turn_requests` | `--max-turns` was reached. |
| `cancelled` | The client sent `session/cancel`. |

A turn that fails, for example because the provider refuses the request, is
answered with an error that says what the provider said.

### Errors

| Code | When |
|---|---|
| `-32700` | The line is not JSON. |
| `-32600` | It is JSON but not a request, it came before `initialize`, or a prompt is running in the session already. |
| `-32601` | pz does not have the method. |
| `-32602` | A parameter is missing, has the wrong type, or asks for something pz did not offer. |
| `-32603` | The session could not start, or the turn failed. |
| `-32002` | There is no such session. `data.sessionId` repeats the id. |

A notification pz does not know is ignored, as the protocol asks.

## Permissions

pz's own policy and settings, those of the session's folder among them, decide
what a tool may do at all. The client cannot allow what they forbid. Of what they
allow, pz asks the client about some calls before they run.

### The mode

A session has one of the three [permission modes](permission-modes.md): `ask`,
`accept-edits` or `full`. **Without a setting it is `full`, and then pz asks
nothing about the calls of its own tools.** To begin with another mode, put
`"--permission-mode", "ask"` in the client's arguments or `permissionMode` in
your settings.

The answer to `session/new` names the three modes and the one the session has.
`session/set_mode` changes it. That counts from the next tool call, also in a turn
that runs. A question that is open still waits for its answer.

The mode does not go above a limit: a [policy](security.md) that locks the command
line keeps it at what the settings say. `session/set_mode` is then refused with
`-32602` and the reason. It changes this session and not your settings. Nothing
else changes the mode of an ACP session, so pz never sends a
`current_mode_update`.

### What pz asks about

- What the mode asks about.
- An MCP tool from pz's own configuration that nobody has [approved](mcp.md), in
  every mode. Under `ask` and `accept-edits` such a call gets two questions, as in
  the terminal: one of the mode and one about the tool.
- A plugin tool that confirms before it does something, such as `ssh_run` before a
  command that deletes.
- Without a Pi profile (`--native`), a shell command or a change of a file, also in
  `full`.

The `ask` tool is refused. It asks a question of its own, and the protocol's
request is only for permission.

### The question

pz sends `session/request_permission` with the tool call it is about and the whole
command, path or arguments. A call that a `codemode` script makes is asked about at
the script's own tool call, which has the title of that call while it waits.

| Answer | `optionId` | What it does |
|---|---|---|
| Allow once | `allow-once` | This call runs. The same call asks again. |
| Allow for the session | `allow-session` | This call runs, and the same one does not ask again in this session. |
| Reject | `reject` | The call does not run. The model reads that it was rejected, and goes on. |

The same one means:

- for a shell command: the same text, letter for letter. `git status` says
  nothing about `git status --short`;
- for `edit` and `write`: the same file, by where it really is. Any change of it,
  by either tool;
- for everything else, MCP tools among them: the same tool with the same
  arguments.

It holds until the session ends, and is kept nowhere. In particular it does not
approve an MCP tool for later sessions; `pz mcp approve` does.

There is no such answer where pz asks every time: for an MCP server that the
project's own files name, for the confirmation of a plugin tool, and for a file
pz cannot place, such as a link that leads nowhere.

Several calls at once are asked about at once, each with an id of its own.

### When there is no answer

- **Cancel.** `session/cancel` ends the question with the turn. The client answers
  the question with `cancelled`, as the protocol asks, but pz does not wait for
  that. The outcome `cancelled` without a `session/cancel` stops the turn as well.
- **Time.** After ten minutes without an answer the call does not run, and the model
  reads that nobody answered in time. `rpcUiTimeoutMs` in the
  [settings](settings.md) is another time in milliseconds, `0` none. pz sends
  `$/cancel_request` with the id, so that the client can take the question away.
- **Anything else.** An error, or an answer that is none of the options, allows
  nothing. The model reads that there is no one to ask.

A second answer, a late one, and one with an id pz does not know change nothing.

## MCP servers

pz does not start the MCP servers a client names in `session/new` yet. The
session starts without them. A client that shows notices gets one with their
names, and pz's stderr has the same line. Servers in
[pz's own configuration](mcp.md) work. pz says in `initialize` that it takes no
HTTP or SSE servers, and refuses a session that names one.

## The end

When the client closes pz's stdin, stops reading its stdout or dies, every
session stops its turn and the processes its tools started, and pz ends. A
session that does not stop within ten seconds is killed.

Only protocol messages go to stdout, one in a line. Warnings and errors go to
stderr, where most clients keep them in a log.
