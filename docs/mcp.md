# MCP

pz is an MCP client. It starts the servers you configure, exposes their tools
to the model, and asks for your approval before it lets a tool run.

MCP is pz's answer to the capability surface that pi gets from its
TypeScript extensions. pi v0.85.1 has no MCP client at all; pz has no
extension host at all. Between the two, the capability surface is the same.
See [Extensions](extensions.md).

## Manage servers from the TUI

Type `/mcp` and press Enter. Use Up and Down to select a server. Enter shows
its actions. Esc goes back one screen. A failed server can reconnect while PZ
stays open. Type `/mcp <server>` to see its connection status and tools.

In a Pi profile, choose **Add server** to start a configuration command, or
select a server to sign in or remove its configuration. The picker asks for
confirmation before removing a server.

```text
/mcp add docs --url https://example.org/mcp
/mcp retry docs
/mcp remove docs
```

Add and remove take effect at the next PZ start. After browser sign-in,
reconnect the failed server to use the new credentials. Type `/mcp help` for
command syntax. Commands submitted from the interactive composer stay out of
prompt history and model requests.

## When the servers start

By default a server that runs a process starts on first use: the first time
the model calls one of its tools, or when `tool_search` loads one of them. A
session that uses no MCP tool starts no server. The setting is `mcpStart` in
`~/.pz/settings.json` or the project's `.pz/settings.json`; `"eager"` starts
every server at launch instead. See [Settings](settings.md#mcpstart).

The model is told about a server's tools before the server runs. They come
from `~/.pz/mcp-tool-cache.json`, what the server listed the last time it ran.
When the server starts, its live listing replaces the cached one and the cache
is written again. A server the cache has no usable entry for starts at launch,
once, to fill it: after an install, after you add a server or change its
command, arguments, directory or environment, when a cached tool does not
match its pin, or when the entry is damaged.

A new version of the server is seen only when its command is an absolute
path: the size and modification time of that file, and of a shared host's
executable, are part of the entry's key. A command found on `PATH` (`npx`,
`node`, `uvx`, `python`) is keyed by its name alone, so an update of the
package it runs is not seen until the server starts and lists its tools
again. A server that is never used keeps the entry it has.

The cache is trusted like `settings.json` and `mcp-pins.json` beside it:
whoever can write `~/.pz` can already make pz run any command. What that
means:

- A pinned tool is checked against its pin. A cache entry with a tool that
  does not match its pin is not used; the server starts at launch, and the
  changed tool is withheld as before.
- Until the server starts, its unpinned tools, the tools of a server pz starts
  for a Pi extension (which need no approval), and the server's instructions
  are declared to the model as the cache has them.
- Each tool, and each entry as a whole (its instructions, its resources flag
  and its tools), carries a hash. An entry whose hashes do not match is not
  used. The hashes catch a damaged file, not a deliberate edit: whoever edits
  the file can write the hashes too.
- A tool is approved and pinned only from what the server itself listed in
  this session, never from the cache, and every call goes to the live server.
- A call that would be refused (a tool the cache does not list, a tool
  switched off for the session, or one you deny) is refused before the server
  starts.

`/mcp` shows a server that has not started as `not started`, apart from
`connected` and `failed`. `/mcp <server>` says whether it starts on first use,
or why it started at launch.

`list_mcp_resources` and `list_mcp_resource_templates` without a server start
nothing: they list what the running servers have and name the servers with
resources that have not started (`notStarted`). A listing that names a server
starts it.

A cache that cannot be written does not stop a server. pz logs the error once;
it logs again when a different error follows, or when an error comes back
after a write that succeeded. `/mcp` shows `Tool cache not written (<error>)`
until a write succeeds. pz tries again when a server the cache keeps lists its
tools again (one that starts on first use, or one that started at launch to
fill the cache), not on every call; a server reached over HTTP is not kept in
the cache, so its start tries nothing. A write that succeeds writes every entry
the failed ones kept and clears the error.

The first call of a tool waits for its server, at most 10 seconds. A server
that is still starting after that, or that cannot start, answers the call with
an error that names it, for example
`mcp: server "docs" could not start: FileNotFound`. A server still starting
goes on starting, and the next call waits for it again. A failed server stays
failed until `/mcp retry <server>`.

A server reached over HTTP is contacted at launch either way: that starts
nothing on your machine.

## Where the server definitions live

When you name no path, pz looks in these four places:

| Where | The path |
|---|---|
| The user | `~/.pi/agent/mcp.json` |
| The user | `~/.pi/agent/extensions/` |
| The project | `.pi/mcp.json` |
| The project | `.pi/extensions/` |

Those are pi's directories. pz reads them so that a pi user's MCP setup
keeps working.

Extra definitions can be added for one run:

```powershell
pz --extension "C:\path\to\mcp.json"
pz --extension "C:\path\to\servers"
```

`--no-extensions` turns the discovery off.

## The layout of a definition

Two layouts are accepted.

### A file

One JSON object, whose keys are the server names:

```json
{
  "filesystem": {
    "command": "pz-mcp-fs",
    "args": ["--root", "."],
    "env": ["API_KEY"],
    "cwd": "C:\\work",
    "timeout_ms": 30000,
    "enabled": true
  }
}
```

### A directory

Each immediate subdirectory that holds an `mcp.json` is one server. The
directory names the server when the file does not. A file directly in the
directory named `mcp.json` or ending in `.mcp.json` is one server as well.

A subdirectory with no `mcp.json` is not a server and is skipped.

## The server fields

| Field | Meaning |
|---|---|
| `command` | The executable to run. The server is reached over stdio. |
| `args` | The arguments. An array of strings. |
| `env` | The environment: an array of names to resolve at spawn time, or a map of names to values the definition carries. |
| `cwd` | The working directory of the server. |
| `timeout_ms` | The tool-call timeout. Defaults to 30 000. Between 1 and 600 000. |
| `enabled` | Whether the server runs. Defaults to true. |
| `url` | The HTTP endpoint of the server. |
| `token_file` | A file that holds the bearer token of an HTTP server. |
| `token_env` | An environment variable that holds it. |

Exactly one of `command` and `url` must be given. `token_file` and
`token_env` are mutually exclusive, and only an HTTP server may name one.

The live per-server files may also carry `platforms`, `hosts`, `tags` and
`disabled`. A server that names platforms or hosts applies only there,
`disabled` takes a server out of the run, and `tags` are labels for you.

## Fail closed

An unknown key, a duplicate key, a duplicate server name, an empty command,
an argument that is not a string, and a timeout outside the accepted range
are all errors. A file that does not parse is an error, not an empty server.
A directory that does not exist is an error too, so a mistyped path is not
silently ignored.

## The approval

An MCP tool is not trusted because it is there. pz asks you before it runs
one, with the arguments the model sent:

```text
Allow this MCP tool?
Run mcp <server> <tool> with <arguments>?

Allow once
Allow always in this project
Refuse
```

"Allow once" holds for this call. "Allow always in this project" is stored in
`~/.pz/mcp-trust.json` under the project's root directory (the nearest one with
a `.git` or a `.jj`, else the working directory; a linked worktree is a project
of its own), and that tool is not asked about there again. Esc refuses. A
refused call does not start the server.

An approval belongs to the server's identity and the tool name. The identity is
the server's name plus the SHA-256 of its command (for a stdio server) or its
URL (for an HTTP server). A server whose command or URL changes loses every
approval it had.

A server that comes from the working directory is **never** taken on trust
from the store. It asks every time, without the "always" answer: the store
holds your own decisions, not the ones of a directory that happens to be
checked out here.

The question needs somebody to answer it. A run without a terminal (`-p`,
`--mode json`, a pipe) refuses a tool that is not approved yet.

One server needs no approval at all: one that stands in for a local Pi
extension. When the profile loads `datetime.ts`, `gh.ts`, `hn.ts`,
`reddit.ts` or `mmx.ts`, pz runs the matching `bmcp-*` server for it
(`src/app/bmcp_route.zig`), and that server's tools run as the extension's
own code runs in Pi — registered with `pi.registerTool` and executed
directly, with no question asked and nothing to record. The exemption
belongs to the server the route starts, never to `mcp.json`: a server a
document configures keeps the rule above, and the profile's own server of the
same name wins the row before the route creates one.

Approve a tool for every project, without running it:

```powershell
pz mcp approve <server> <tool>
```

The file is 1 MiB at most and its format version is 1.

## The commands

```powershell
pz mcp list
pz mcp list -e "C:\path\to\mcp.json"
pz mcp approve <server> <tool> [-e <path>]...
```

`pz mcp list` prints the servers pz would start, one per line, with the
command or the URL.

`pz mcp approve` records the approval for one tool of one server.

Both take `-e` paths, which may also be given before the subcommand word.

## The tools

An MCP tool is exposed to the model with the name `mcp__<server>__<tool>`,
so two servers cannot collide on a tool name. The `mcp__` prefix cannot
collide with a built-in tool name either, and a server name may not hold the
`__` separator, so the name can always be split back.

The MCP tools are not built in. `--no-builtin-tools` turns the eleven
built-in tools off and leaves the MCP tools alone; `--no-tools` turns
everything off.
