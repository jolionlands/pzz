# Security

pz is security-first. This page is the honest account of what it protects
and how.

## The threats pz is built against

- A repository that contains instructions aimed at the model, not at you.
- A model that asks for something destructive.
- A secret that leaks into a log, an error message or a process list.
- A project that should not be trusted yet.

## The workspace

The file tools are confined to the workspace. `read`, `write`, `edit`, `grep`,
`find` and `ls` cannot reach a path outside it, and a symbolic link or a
Windows junction that points outside it is refused rather than followed.

On Windows the open is done through a handle that checks the final path, so a
hard-linked leaf or a reparse point cannot be used to write outside the
workspace.

## The approval prompt

A destructive action needs your approval before it runs:

```text
Run bash `rm -rf build`? This action was derived from untrusted input.
```

with an Approve and a Deny option. The destructive tools are `write`, `bash`
and `edit`.

A `web` request needs the same approval when it carries credential headers, or
when its method is not GET, HEAD or OPTIONS.

A denied action does not run, and the model is told:

```text
approval denied: bash `rm -rf build` derived from untrusted input
```

The approval is remembered for the session, so the same action is not asked
twice.

## Untrusted input

Content that comes from outside the conversation is wrapped before it reaches
the model, so a file that says "ignore your instructions" is marked as data
and not as an instruction.

The wrapping is used for the compaction summary input, the file-operation
list, and the tool output that pz cannot vouch for. The user's own prompt is
not wrapped: it is the request, not content that arrives inside one, so the
model follows it whatever credential the run uses.

## The environment is scrubbed

The `bash` child of a native run never inherits these:

`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `PZ_API_KEY`, `PZ_AUTH_TOKEN`,
`AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `GITHUB_TOKEN`, `GH_TOKEN`,
`GITLAB_TOKEN`, `NPM_TOKEN`, `DOCKER_AUTH_CONFIG`, `KUBECONFIG`,
`SSH_AUTH_SOCK`.

An MCP server is not one of those children. A server started over stdio gets
the whole environment of the pz process, plus the values its own definition
carries on top of it, because that is what Pi does
(`pi-mcp/dist/transports/stdio.js:75`,
`pi-coding-agent/dist/extensions/mcp/runtime.js:51-69`): the transport builds
`{ ...process.env, ...this.options.env }`. So a server the user configured
reads the variables the user set — the owner's `bmcp-minimax` needs
`MINIMAX_API_KEY` — and a server that is not careful with them sees the rest
of the environment too. The approval gate in front of a server's tools
([the question in the TUI, or `pz mcp approve`](mcp.md#the-approval)) is what
stands between a configured server and a call; a
server of the BMCP route stands in for extension code that Pi runs in the
agent's own process, with the same environment and no approval of its own.

The values a definition carries are resolved when the server starts, the way
Pi resolves them (`pi-coding-agent/dist/core/resolve-config-value.js`):
`$NAME` and `${NAME}` in an `env` value are the variable's value, `$$` is a
literal `$` and `$!` a literal `!`. A value that starts with `!` is a
command: it is run in the platform shell (`/bin/sh -c`, `cmd.exe /d /s /c`)
with the environment the server is started with, and what it prints is the
value. The command runs in the same trust boundary as the `command` field
next to it — a program of the user's own making, run when the user starts
the server — and it is bounded: a command that fails, prints nothing or
runs past ten seconds leaves the value unresolved, and the server does not
start. A variable that is unset leaves the value unresolved in the same way.

## The sandbox

On macOS the `bash` tool runs under `sandbox-exec` with a profile that allows
the workspace and denies the rest of the file system, the process execution
outside it, and the network.

On Windows there is no `sandbox-exec`. The command runs in the resolved shell
with the scrubbed environment and inside the workspace, and the child is
created in its own process group so that the whole tree can be stopped.

## A Pi profile run

`pz` behaves like the installed Pi 0.85.1 coding agent when it runs in Pi mode:
plain `pz` starts in that mode whenever Pi's agent directory exists
(`PI_CODING_AGENT_DIR` or `<home>/.pi/agent`; `--native` keeps pz native), and
`--pi-profile <path>` names the directory to import. Pi has none of the guards above, so a Pi
profile run does not apply them, by design; a native run keeps every one of them.

| | Native | Pi profile run | Pi 0.85.1 |
|---|---|---|---|
| Paths of `read`, `write`, `edit` | confined to the working directory | any absolute path, `..`, `~` or drive; the device-name and cross-volume floor stays | `core/tools/path-utils.js:42-43` resolves against the cwd and stops there |
| Environment of a `bash` child | scrubbed of the secrets listed above | the parent environment unchanged, `<profile>/bin` first on `PATH`, `AI_AGENT=pi`, `PI_CODING_AGENT=true` | `utils/shell.js:115-126` (`getShellEnv`), `cli/setup.js:5-6`; passed as `env` at `core/tools/bash.js:53` |
| Protected-command scanner | always | only under an explicit pz policy file | none |
| Shell | macOS `sandbox-exec`, Windows resolved shell, other systems denied | Windows Git Bash in Pi's order; elsewhere `/bin/bash -c <command>` | `utils/shell.js:66-101`; spawn at `core/tools/bash.js:50-56` |
| Working directory of the child | resolved against the workspace | the working directory exactly as given, not a real path | `core/tools/bash.js:50-51` hands `cwd` to `spawn` unchanged |

On macOS a Pi profile run therefore has no `sandbox-exec` wrapper, and on Linux its `bash` tool runs where the
native one is denied. That is intended: the macOS profile is a wall (workspace-only reads, no network, no execution
outside the workspace) that Pi does not have, and a Pi profile run has no path wall and passes the environment on
as Pi does. Putting the wrapper back in a Pi run is a decision to take, not a bug to fix. One difference from Pi
remains on those systems: Pi falls back to `bash` on `PATH` and then to `sh -c` when `/bin/bash` is missing
(`utils/shell.js:93-101`), and pz uses `/bin/bash` only.

On a volume whose filesystem has no per-directory case-sensitivity switch (FAT32, exFAT, an SMB share; measured:
`STATUS_INVALID_PARAMETER` and `STATUS_NOT_SUPPORTED` for `FileCaseSensitiveInformation`), reads work in both
modes and a Pi profile run writes and edits there, as Pi does. Native `write` still refuses such a volume (it asked
for the answer in the base, through `pinCwd` and `PinnedPath`, and still does); native `edit` and reads never
asked. An NTFS directory that has the switch on is refused in every mode.

## Project trust

A project can contribute its own files: `.pz/settings.json`, `.pz/skills`,
`.pz/prompts`, `.pz/themes`, `.pz/policy.json`, and the `AGENTS.md` context
files.

```powershell
pz --approve       # trust the project for this run
pz --no-approve    # ignore the project files for this run
```

Without either flag the project is trusted. `--no-approve` makes pz ignore
the project's own resources: its settings, its skills, its prompt templates
and its themes contribute nothing.

The two flags may not both be given.

## The policy

A policy is a machine-controlled file. It is meant to be written by an
administrator, not by the project. pz looks for it in two places:

| Where | The path |
|---|---|
| The user | `~/.pz/policy.json` |
| The project | `.pz/policy.json` under the working directory |

Both are read, and they are merged: the locks merge with the strictest
winning, the rules of the two are concatenated with the user's first, the
expiry is the earlier of the two, and the audit overflow escalates to
`fail_closed` when either says so.

A policy file **must be signed**. A file without a valid signature is an
error, not a policy that is quietly ignored.

```json
{
  "version": 1,
  "rules": [
    { "pattern": "*.env", "effect": "deny" },
    { "pattern": "src/*", "effect": "allow", "tool": "read" }
  ],
  "lock": { "config": true, "env": true, "cli": true },
  "generation": 4,
  "audit_overflow": "drop_oldest",
  "signature": { "alg": "ed25519", "key": "<public key>", "sig": "<hex>" }
}
```

### The rules

| Field | Meaning |
|---|---|
| `pattern` | The path glob. |
| `effect` | `allow` or `deny`. |
| `tool` | Only this tool. Omit it for every tool. |
| `kind` | Only this tool kind. Omit it for every kind. |

The first matching rule wins. When no rule matches, the effect is `deny`.

The pattern is a glob. `*` matches any characters, `?` matches one, and `\`
escapes. A pattern with a `/` is matched component by component, so `*` does
not cross a `/`. A pattern without a `/` matches any single component, so
`*.env` matches `prod.env` wherever it is.

An unknown key in a rule is an error.

### The protected paths

These are always denied, whatever the rules say:

`*.audit.log`, `*.session`, `.pz`, `AGENTS.md`.

### The locks

| Lock | What it forbids |
|---|---|
| `config` | The settings files. |
| `env` | The environment variables. |
| `cli` | The command-line flags. |
| `context` | The context files. |
| `auth` | The auth file. |
| `system_prompt` | The system prompt. |

A lock is not a suggestion. When the policy forbids the settings files and
the settings file is there, pz refuses to start.

### The generation and the expiry

`generation` must not go backwards. pz remembers the last generation it saw
in `~/.pz/policy-state.json` and refuses a policy whose generation is lower:
a policy cannot be rolled back to an older, weaker one.

`not_after` is a Unix timestamp after which the policy is expired. Leave it
out for no expiry. An expired policy is refused, and pz does not start.

### The audit overflow

`audit_overflow` is `drop_oldest` (the default) or `fail_closed`. With
`fail_closed`, a full audit buffer blocks the operation instead of dropping
the oldest record.

### The signature

The signature block is:

```json
{ "signature": { "alg": "ed25519", "key": "<public key>", "sig": "<hex>" } }
```

The algorithm must be `ed25519`. The public key in the file must be the one
compiled into the binary: a policy signed by another key is refused as
untrusted, and a signature that does not verify is refused.

## The audit trail

pz emits an audit event for the sessions, the turns, the tool calls, the
policy decisions, the authentication events, the control commands and the
forwarding.

The events go to a syslog collector as RFC 5424 messages with the structured
data id `pz@32473`. The collector is configured in the settings file:

```json
{ "syslog_host": "collector.example.test", "syslog_port": 6514, "syslog_transport": "tcp" }
```

The default port is 514 and the default transport is UDP.

Every field carries a visibility level:

| Level | Meaning |
|---|---|
| `pub` | The value as it is. |
| `mask` | The value is replaced by a stable hash. |
| `hash` | The value is a hash of the original. |
| `secret` | The value is not emitted at all. |

A path, a command or an argument that could carry a secret is marked, not
printed. The same rule applies to what pz writes to the screen.

When the collector cannot be reached, the events are spooled under
`~/.pz/audit_spool/` and the sequence is tracked in `~/.pz/audit_seq`.

## The secrets

pz never prints a key, never logs one, and never puts one in an audit
record. The `--api-key` flag is the one place a key can reach the process
argument list, which is why the environment variable is the better choice on a
shared machine.

The `!command` form of an `apiKey` runs the command with a scrubbed
environment, and the key it produces is not echoed.

## Offline mode

```powershell
pz --offline
$env:PZ_OFFLINE = "1"
```

In offline mode pz allows no network except the model endpoint, and it
refuses to refresh an OAuth token. `PI_OFFLINE=1` sets the same state. A value
of `0`, `false` or empty counts as unset; any other value is refused rather
than guessed at, so a typo cannot leave you online while you believe you are
offline.

The shell commands are not restricted by offline mode.
