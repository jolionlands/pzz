# Quickstart

This page gets you from a downloaded binary to a useful first pz session.

## Install

pz is one static executable. There is no installer and no package manager step.

1. Download `pz.exe` for your platform.
2. Put it somewhere on `PATH`, or run it by its full path.

```powershell
cd C:\path\to\project
pz
```

To build it from source instead, see [Development](development.md).

## Authenticate

pz can use an OAuth subscription login or a plain API key.

### Option 1: OAuth login

Start pz and run:

```text
/login
```

Then pick a provider. pz opens a browser, waits for the callback, and stores the
token in `~/.pz/auth.json` (`%USERPROFILE%\.pz\auth.json` on Windows).

### Option 2: API key

Set the provider's key in the environment before you start pz:

```powershell
$env:ANTHROPIC_API_KEY = "sk-ant-..."
pz
```

The keys pz reads are `ANTHROPIC_API_KEY`, `ANTHROPIC_OAUTH_TOKEN`,
`OPENAI_API_KEY`, and `GOOGLE_API_KEY` (or `GEMINI_API_KEY`). A key stored in
`~/.pz/auth.json` is used when the environment has none.

See [Providers](providers.md) for the full list and for OAuth details.

## First session

Once pz starts, type a request and press Enter:

```text
Summarize this repository and tell me how to run its checks.
```

pz runs in the current working directory and can modify files there. Use git, or
another checkpointing workflow, if you want an easy rollback.

The model gets eleven built-in tools:

| Tool | What it does |
|---|---|
| `read` | Read a file, optionally a line range |
| `write` | Create or overwrite a file |
| `edit` | Replace a substring in a file |
| `bash` | Run a shell command |
| `grep` | Search file lines for a substring |
| `find` | Find paths by name |
| `ls` | List a directory |
| `ask` | Ask the user a question |
| `web` | Fetch an https URL |
| `skill` | Run a skill |
| `agent` | Spawn a subagent |

Narrow the set for one run with `--tools` or `--exclude-tools`, or turn the
built-ins off entirely with `--no-builtin-tools`. See [Usage](usage.md).

## Give pz project instructions

pz loads context files at startup. Add an `AGENTS.md` to say how to work in a
project:

```markdown
# Project Instructions

- Run `npm run check` after code changes.
- Do not run production migrations locally.
- Keep responses concise.
```

pz loads:

- `~/.pz/AGENTS.md` for global instructions,
- `AGENTS.override.md`, `AGENTS.md` or `CLAUDE.md` from the working directory
  and each of its parents, one file per directory.

The names are tried in that order, so `AGENTS.override.md` replaces the context
of its own directory. The total is capped at 256 KiB; the rest is truncated
with a marker.

Restart pz, or run `/reload`, after changing a context file. Use
`--no-context-files` to load none of them.

The system prompt has two files of its own. `SYSTEM.md` replaces it and
`APPEND_SYSTEM.md` appends to it; they live in `.pz/` in the project and in
`~/.pz/` for you, and the project's file comes first. `--system-prompt` and
`--append-system-prompt` do the same thing from the command line.

## Common things to try

### Reference files

Type `@` in the editor to fuzzy-search files, or name them on the command line:

```powershell
pz @README.md "Summarize this"
pz @src\app.ts @src\app.test.ts "Review these together"
```

The file's contents go into the message, not its path. A text file is inlined;
an image is attached as an image part.

### Run shell commands

In interactive mode:

```text
!npm run lint
```

The output is sent to the model. Use `!!command` to run a command without adding
its output to the model context.

### Switch models

Use `/model`, or Ctrl+L, to choose a model for the current session. Use
`/thinking` to choose a thinking level, or Shift+Tab to cycle it. Ctrl+P and
Alt+P cycle through the scoped models.

### Continue later

Sessions are saved automatically:

```powershell
pz -c                  # Continue the most recent session
pz -r                  # Choose a session to resume
pz --name "my task"    # Set the session display name at startup
pz --session <path|id> # Open a specific session
```

Inside pz, use `/resume`, `/new`, `/tree`, `/sessions` and `/fork` to manage
sessions. See [Sessions](sessions.md).

### Non-interactive mode

For one-shot prompts:

```powershell
pz -p "Summarize this codebase"
Get-Content README.md | pz -p "Summarize this text"
```

`--mode json` gives a JSONL event stream, `--mode rpc` gives the line
protocol for process integration. See [JSON mode](json.md) and
[RPC mode](rpc.md).

## Next steps

- [Usage](usage.md) - the full option and slash-command reference.
- [Providers](providers.md) - authentication and model setup.
- [Settings](settings.md) - global and project configuration.
- [Keybindings](keybindings.md) - the shortcuts.
- [Security](security.md) - what pz refuses to do, and why.
