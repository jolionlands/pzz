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
| `session/cancel` | Stops the model and the tools. The prompt ends with `cancelled`. |
| `session/update` | pz sends the turn as it goes, see below. |

The capabilities name only what works: pictures in a prompt when pz runs with a
Pi profile, and nothing else. pz does not use the client's file system or
terminals, does not ask it for permission, and cannot load an old session over
ACP. It reads and writes files itself.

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

The output of a tool comes when the tool ends, not while it runs. The protocol
has no status for a tool that was stopped, so its last update says `failed`.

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

pz does not ask the client before it runs a tool. What a tool may do is what the
same command line would allow in `--mode rpc`: pz's policy and its settings, those of the session's
folder among them. An MCP tool from pz's own configuration that nobody has
[approved](mcp.md) is refused, because there is nobody to ask, and so is the
`ask` tool.

Without a Pi profile (`--native`) pz asks the person at the terminal before it
runs a shell command. Over ACP that question has no one to answer it yet, so the command
is refused and the model reads why.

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
