# Using pz

This page is the reference for the command line, the modes, the input syntax
and the slash commands. Every option below is one `pz --help` prints.

## Modes

pz has six modes. The first word of the command line picks one; `--mode` does
the same thing, and is the only way to `acp`.

| Mode | What it does |
|---|---|
| `tui` | The interactive terminal harness. The default. |
| `interactive` | An alias of `tui`. |
| `print` | Headless: process one prompt, write the answer, exit. |
| `json` | Headless: write a JSONL event stream. |
| `rpc` | Headless: the line protocol over stdin and stdout. |
| `acp` | Headless: the Agent Client Protocol, for editors. See [ACP mode](acp-mode.md). |

```powershell
pz                      # the TUI
pz print "explain this repo"
pz --mode json "explain this repo"
pz --mode rpc
pz --mode acp
```

`--mode` also accepts `text`, which is an alias of `print`. As a bare word on
the command line `pz text` is a prompt, not a mode: only the names above
except `acp` select a mode there.

`--print` (`-p`) is a shorthand for the print mode, and `--prompt <TEXT>` is
the prompt text. When the command line has no prompt, a piped stdin is the
prompt, all of it as one message: `pz -p < task.md` in a Pi profile, and
`pz --mode json -p < task.md` in any run. Without `-p` the json mode can also
read one prompt per line. See [JSON mode](json.md#one-prompt-per-line).

## Options

### Mode and prompt

```
-m, --mode <tui|interactive|print|text|json|rpc|acp>
-p, --print
    --prompt <TEXT>
    --system-prompt <TEXT>
    --append-system-prompt <TEXT|FILE>
```

`--append-system-prompt` may be given more than once; each occurrence appends.
A value that names a readable file is appended as the file's contents.

### Configuration

```
-C, --config <PATH>
    --no-config
-a, --approve
-na, --no-approve
```

`--config` names a settings file. `--no-config` turns the settings files off
entirely. `--approve` trusts the project's own files for this run;
`--no-approve` ignores them. The two may not both be given.

### Session

```
-c, --continue
-r, --resume
    --session <ID|PATH>
    --session-id <ID>
    --fork <PATH|ID>
    --no-session
-n, --name <NAME>
    --session-dir <PATH>
    --export <FILE> [OUT.HTML]
```

`--continue` and `--resume` both take the most recent session. `--session`
names a session id or a `.jsonl` path. `--session-id` uses that exact id and
creates it when it does not exist. `--fork` branches a session file or a
partial id into a new session. `--name` sets the display name; the value is
trimmed. `--session-dir` overrides where the session files are written.

`--export` renders a session file as HTML and exits. The second argument is the
output path; without it the HTML goes next to the session file, with the
`.jsonl` extension replaced by `.html`. A session file larger than 64 MiB is
refused.

`--fork` may not be combined with `--session`, `--continue`, `--resume` or
`--no-session`, and `--session-id` may not be combined with the first three.
The check runs after the whole command line is parsed, so the order of the
flags does not matter.

### Model and provider

```
    --model <MODEL>
    --model-id <ID>
    --models <PATTERNS>
    --provider <PROVIDER>
    --api-key <KEY>
    --provider-cmd <CMD>
    --list-models [SEARCH]
```

`--model` takes a model id, optionally as `provider/id`, optionally with a
thinking level as `provider/id:thinking`. `--models` takes a comma-separated
cycle list, for example `--models sonnet,haiku`.

`--provider-cmd <CMD>` replaces the HTTP provider with a child process that
speaks pz's line protocol on stdin and stdout. It is its own transport, not
an override of a `models.json` provider: when it is given, the `models.json`
registry is not consulted at all. See [Custom providers](custom-provider.md).

`--api-key` sets the key for this run only. pz never prints it and never logs
it, but it does reach the process argument list, so on a shared machine prefer
the environment variable.

`--list-models` prints the known models and exits. An optional `SEARCH`
argument narrows the list; it matches `provider/id` prefixes, glob patterns
and bare substrings.

### Tools

```
-t, --tools <LIST>
-xt, --exclude-tools <LIST>
-nt, --no-tools
-nbt, --no-builtin-tools
    --permission-mode <ask|accept-edits|full>
```

The names are `read`, `write`, `bash`, `edit`, `grep`, `find`, `ls`, `agent`,
`ask`, `skill` and `web`. A list is comma-separated. `--tools` enables only the
named ones, `--exclude-tools` disables them, `--no-tools` disables all of them,
and `--no-builtin-tools` disables the built-ins while leaving the tools that
are not built in (the MCP tools) alone.

`--permission-mode` says which calls pz asks you about first. The default is
`full`: none. In the terminal Alt+A switches it. See
[Permission modes](permission-modes.md).

The help text lists nine of the eleven names. The two it omits, `agent` and
`web`, are accepted.

### Resources

```
-e, --extension <PATH>
-ne, --no-extensions
    --skill <PATH>
-ns, --no-skills
    --private
    --prompt-template <PATH>
-np, --no-prompt-templates
    --theme <PATH>
    --use-theme <NAME>
    --no-themes
-nc, --no-context-files
```

Each of these may be given more than once, except the `--no-*` switches. See
[Skills](skills.md), [Prompt templates](prompt-templates.md),
[Themes](themes.md) and [MCP](mcp.md).

### Run control

```
    --tui-mode <regular|fullscreen>
    --thinking <LEVEL>
    --max-turns <N>
    --verbose
    --print-metadata
    --offline
    --changelog
    --upgrade, --self-upgrade
-h, --help
-v, -V, --version
```

`--thinking` takes `off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max` or
`adaptive`. `adaptive` is pz's own level: the provider picks the budget. The
others are fixed budgets, from 1 KiB (`minimal`) to 128 KiB (`max`).

`--max-turns 0` means unlimited. `--print-metadata` shows the metadata block in
the print mode. `--offline` allows no network except the model endpoint;
`PI_OFFLINE=1` and `PZ_OFFLINE=1` set the same state. The shell commands are
not restricted by offline mode.

`--tui-mode <regular|fullscreen>` selects the layout of a Pi-profile run, the
way Pi 1.4.0's `--tui-mode` does: the command line wins over Pi's `tuiMode`
setting of the profile's `settings.json`, and Pi's own default -
`fullscreen` - is what is left when neither names one. `regular` is Pi's
inline renderer: the conversation stays in the terminal's own scrollback. A
native pz run (`--native`) keeps pz's behaviour, where the flag alone picks
the layout.

`--` ends the option parsing: the words after it are messages, even when they
start with a dash.

## Input syntax

Three things in the editor are not plain text:

| Input | Meaning |
|---|---|
| `!command` | Run the shell command and send its output to the model. |
| `!!command` | Run the shell command and keep the output out of the model context. |
| `/name` | A slash command. |

Start a shell command in the first column. Enter and Alt+Enter run it
when the model is idle. During a response, both keys leave the command in
the editor. Ctrl+Q always leaves shell commands in the editor. If you
interrupt a response while editing a command, finish or clear it before
restoring queued messages. A restored template that starts with ! gets
a leading space so that Enter cannot accidentally run it.

`@` starts a file search. On the command line, `@path` names a file whose
contents go into the message.

## Slash commands

The TUI answers these itself. `/help` prints the same list.

| Command | What it does |
|---|---|
| `/help` | Show the command list. |
| `/session` | Show the session file, id and message counts. |
| `/goal [text]` | Keep working until a goal is reached. `/goal pause`, `resume`, `edit` and `clear` control it. See [Goals](tui.md#goals). |
| `/private [on\|off\|status]` | Keep the session and its agents on models with the tag `private`. See [Private sessions](tui.md#private-sessions). |
| `/settings [search]` | Open preferences. In a Pi profile, `/settings cursor` finds cursor settings. You can also paste a search or use a settings.json key such as `terminal.clearOnShrink`. Enter saves the selected value to your profile. Native mode offers session toggles. Esc returns to the prompt. |
| `/model [id]` | Open the model picker, or set the model. |
| `/provider <id>` | Set or show the provider. |
| `/tools [list\|all]` | Set or show the enabled tools. |
| `/bg <subcommand>` | Background jobs. |
| `/upgrade` | Self-update to the latest release. |
| `/clear` | Clear the transcript. |
| `/copy` | Copy the last response to the clipboard. |
| `/export [path]` | Export the session. HTML by default; a path ending in `.jsonl` writes the session log. |
| `/share` | Share the session as a gist. |
| `/name <name>` | Name the session. |
| `/new` | Start a new session. |
| `/resume [id]` | Resume a session. |
| `/tree` | Show the session tree. |
| `/session chart` | Chart recorded input, output and cache tokens in the current session. |
| `/sessions` | List the sessions. |
| `/fork [id]` | Fork a session. |
| `/compact` | Compact the session. |
| `/reload` | Reload the context files, skills and templates. |
| `/thinking [level]` | Set the thinking level. |
| `/login` | Log in (OAuth or API key). |
| `/logout` | Log out. |
| `/changelog` | Show what is new. |
| `/image <path>` | Preview a local PNG, JPEG, GIF, or WebP in the terminal. Press Esc to close. |
| `/keys` | Change the command-center and stop-turn shortcuts in the running TUI. |
| `/hotkeys` | Show the current keyboard shortcuts. |
| `/startup` | Show the full startup help and everything the start loaded: every key, context file, skill, extension and warning that the summary startup condensed. |
| `/quit` | Exit. |

In the MCP manager, **Esc** or **q** closes any screen and restores the composer. **Left** goes back one menu level.

With an empty composer, press **Left** to open the command center. Press **/** and
type part of a session title, project path, or last message. **Tab** cycles the
status filters. **Right** expands the selected session's details to the full
width. Use **Page Up** and **Page Down** to read a long preview, then **Left**
to return to the same session in the list. Press **?** for dashboard shortcuts.
**Esc** clears the search, then closes the center. Select a
session under **Needs you** and press **Enter** to answer a pending question.

A peer that is waiting for a provider or streaming a reply shows the time
left until its next request or idle timeout. **Right** shows which limit
applies and when the session was last active. Receiving more data can
extend the idle limit. **Due now** is an estimate while the peer reports
the outcome. A confirmed timeout appears as the last issue. On smaller
screens the countdown takes priority over the age or status column.
Older sessions without a published deadline keep their usual status.
Tool approvals open in the terminal that requested them.

**Esc** stops a running turn by default. Open **/keys**, or choose **Keys** in **Settings**, to
assign F5 through F8 to either action. Press **R** on an action to restore its
default. Changes apply immediately and persist for that profile.

Three more commands are accepted but are not in the `/help` list: `/exit` (the
same as `/quit`), `/cost` (the token cost of the session) and `/scoped-models`
(the models of the cycle list).

A prompt template may not shadow a built-in command: a template called `model`
is never reached by `/model`.

## Context files

pz loads three kinds of context file.

The **instruction files** are `AGENTS.md` and `CLAUDE.md`. pz walks up from
the working directory and takes one file per directory, trying
`AGENTS.override.md`, then `AGENTS.md`, then `AGENTS.MD`, then `CLAUDE.md`,
then `CLAUDE.MD`. The global one is `~/.pz/AGENTS.md`. The total is capped at
256 KiB.

The **system prompt files** are `SYSTEM.md`, which replaces the system
prompt, and `APPEND_SYSTEM.md`, which appends to it. They live in `.pz/` in
the project and in `~/.pz/` for the user; the project's file comes first.

A native run (`pz --native`, no Pi profile) has its own base system prompt:
it says that pz is a coding agent in the user's project, lists the tools the
run actually publishes, and tells the model to use them. That base text is
what `SYSTEM.md` and `--system-prompt` replace and what `APPEND_SYSTEM.md`
and `--append-system-prompt` append to; `--no-context-files` leaves it in
place, because it is not a context file. A Pi-profile run carries Pi's own
template instead.

The **flags** are `--system-prompt`, which replaces the system prompt, and
`--append-system-prompt`, which appends text or the contents of a file.

`--no-context-files` turns the instruction files off.

See [Quickstart](quickstart.md) for the discovery order and the size cap.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | The run finished. |
| 1 | A runtime failure, including most usage errors. |
| 2 | A usage error in the argument list: a bad `--models` pattern, an empty list, or a missing value. |

`pz auth check` uses the exit status as its answer: 0 is ready, 1 is not ready,
2 is an invalid provider state.
