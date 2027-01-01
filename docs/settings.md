# Settings

pz reads two settings files, both named `settings.json`:

| File | Scope |
|---|---|
| `~/.pz/settings.json` | The user, for every project. |
| `.pz/settings.json` | The project, relative to the working directory. |

On Windows the user file is `%USERPROFILE%\.pz\settings.json`.

`--config <PATH>` replaces the project file with one you name.
`--no-config` turns both files off.

## Precedence

The later source wins:

1. The built-in defaults: model `default` (which resolves to
   `claude-opus-4-6`), provider `default` (which resolves to `anthropic`),
   session directory `.pz/sessions`, mode `tui`.
2. The user file, `~/.pz/settings.json`.
3. The project file, `.pz/settings.json` (or `--config <PATH>`).
4. The environment variables.
5. The command-line flags.

A signed policy may forbid the settings files, the environment, the flags, the
context files, the auth file or the system prompt. When it does, pz refuses to
start rather than running with a half-applied configuration. See
[Security](security.md).

## A file written by pi is read

pz reads the keys of pi's `settings.json` as well as its own, so a file
written by pi is read key for key. A key pz has no meaning for is not an
error either: it is kept as it was written, and the commands that write the
file back - `pz config` and `pz install` - keep every key the file had. A
**value** pz cannot use is still an error: a `mode` that is not a mode stops
the run.

A key of pi's schema that pz has no meaning for is named on stderr when the
file has it set, so no setting is silently ignored. See
[The keys of pi's settings that pz does not act on](#the-keys-of-pis-settings-that-pz-does-not-act-on).

A settings file is read with a 1 MiB limit.

## The keys of pi's settings that pz acts on

pi's settings file has more keys than pz's own. pz acts on these of them:

| Key | What pz does with it |
|---|---|
| `defaultProvider` | The provider id of the run, the same one pz's own `defaultProvider` names. |
| `defaultModel` | The model id of the run. |
| `defaultThinkingLevel` | The thinking level of the run, when the command line names none. `--thinking` and the `--model provider/id:thinking` suffix win. |
| `defaultTools` | The built-in tools of the run, when the command line names none. `--tools` and `--no-tools` win. pi's `powershell` is pz's shell tool. |
| `steeringMode` | How many steering messages to send together. The default is `"one-at-a-time"`. Choose `"all"` to send the entire steering queue. |
| `followUpMode` | How many follow-ups to send together. The same choices apply independently, with `"one-at-a-time"` as the default. |
| `theme` | The theme of the run. |
| `externalEditor` | The editor Ctrl+G opens. It wins over `EDITOR` and `VISUAL`, and it may carry arguments (`"code --wait"`). |
| `quietStartup` | Hide the startup panel (`true`: nothing, not even the crest; `"header"`: the crest and the hints only). `--verbose` wins and prints the full lists; see [The startup screen](tui.md#the-startup-screen). |
| `httpProxy` | The proxy of the provider requests: one URL for the HTTP and the HTTPS requests, the way pi applies it as `HTTP_PROXY` and `HTTPS_PROXY`. The URL may carry credentials, so pz never prints it. |
| `enabledModels` | Model cycle patterns in order. An empty `--models` clears the profile list. |
| `modelThinkingLevels` | Pi RPC reasoning defaults by exact `provider/modelId` key. A level on a cycle pattern takes precedence. The settings panel counts profile entries. Edit this map in the profile settings.json file. |
| `sessionDir` | Where the session files are written. |
| `packages` | The resource packages. `pz install` reads them and writes them. |
| `skills` | The extra skill paths, the same ones the `resources.skills` block carries. |
| `prompts` | The extra prompt-template paths. |
| `themes` | The extra theme directories. |
| `enableSkillCommands` | Register each skill as a `/skill:<name>` command. Defaults to `true`. |
| `retry` | In Pi mode `enabled`, `maxRetries`, `baseDelayMs` and `maxAgentDelayMs` govern agent retries. `retry.provider.maxRetries` and `maxRetryDelayMs` govern HTTP status retries. `retry.provider.timeoutMs` bounds an entire conversational request, including backoff. |
| `httpIdleTimeoutMs` | In Pi mode this limits how long a conversational request or plugin waits for response data. The wait starts when the server has the whole request. While the request is on its way, every part that arrives restarts the limit. The default is 300000 ms. Set `0` or `"disabled"` to turn it off. Blackhole inherits this limit unless its own `providerIdleTimeoutMs` is set. |
| `compaction` | pi's compaction thresholds: `enabled`, `reserveTokens`, `keepRecentTokens`, and the per-model `compaction.modelOverrides["<provider>/<model>"]`, read in `--pi-profile` mode. The model override wins over the ordinary setting, as in pi. |
| `sessionShareDestination` | Where `/share` puts the transcript. `/share` makes a gist, so `"gist"` and `"auto"` are one run; a `"radius"` destination is named on stderr and still shares a gist. |
| `codemode.mode`, `codemode.inlineBudget` | pi v1.4.0's codemode block. The values are read and validated; pz has no codemode tool yet, so they change nothing. |
| `deviceId` | pi v1.4.0's installation id, read from the user file only (a project file must not give every clone of a repository one id). pz keeps the id it generates in `~/.pz/device-id`. |

pi puts its resource keys at the top level of the file; pz has them in a
`resources` block. The paths of the two places are one list.

### Summary requests and Blackhole

Pi's manual and automatic summaries use the profile's HTTP idle limit and
provider timeout. A cancelled or expired summary leaves the session unchanged.
A retry starts a fresh request budget.

Open `/blackhole settings`, choose Global, Project local or Session, and find
**Provider idle timeout**. Enter a whole number of milliseconds and save.
Zero shows **Disabled**. Clear the field to return to **Inherit**. A valid
session override takes priority over the environment variable
`PI_BLACKHOLE_PROVIDER_IDLE_TIMEOUT_MS`, then the project setting, global
setting and finally the Pi profile. A blank environment value or an
invalid timeout leaves the next valid setting in effect. The environment
variable also accepts zero to disable the limit. Saving another field
preserves inherited values.

When replaying append summaries, pz keeps the original messages if the selected
branch has a broken chain or the fallback summary is missing or ambiguous.
Persisted tool omissions are applied to matching results. A later edit that
changes the text keeps the replacement visible.

## The keys of pi's settings that pz does not act on

pz preserves unused settings when it writes the file. For known unsupported
keys such as `cacheWarming`, it explains which behavior is unavailable.

```
pz: the settings key "cacheWarming" is not used by pz: pz marks cache breakpoints; it never warms a cache with a request of its own
```

A key pz has never heard of - one of a newer pi, say - is not reported: pz
cannot say what the user meant by it. A settings file written by pi still
loads, key for key.

A few keys pz *reads* but cannot act on yet are marked `honoured` with a note
instead: `codemode.mode` and `codemode.inlineBudget` wait for the codemode
tool, and `deviceId` waits for the ChatGPT login that sends it. A value pz
cannot read in any of these keys is a named startup error, never a silent
default.

The whole list, with the reason for each key, is `pi_settings_keys` in
`src/app/config.zig`.

## The user file

```json
{
  "defaultModel": "claude-sonnet-4",
  "defaultProvider": "anthropic",
  "sessionDir": ".pz/sessions",
  "defaultMode": "tui",
  "theme": "dark",
  "providerCommand": "",
  "caFile": "",
  "enabledModels": ["claude-sonnet-4", "claude-haiku-3"],
  "syslog_host": "collector.example.test",
  "syslog_port": 6514,
  "syslog_transport": "tcp",
  "syslog_buf_cap": 64,
  "resources": {
    "packages": [],
    "skills": [],
    "prompts": [],
    "themes": [],
    "enableSkillCommands": true
  }
}
```

Every key of pz's own settings file, and what it means:

| Key | Meaning |
|---|---|
| `defaultModel`, `model` | The model id of the run. The two spellings are equivalent; `defaultModel` is the one pi uses. |
| `defaultProvider`, `provider` | The provider id of the run. |
| `sessionDir`, `session_dir` | Where the session files are written. |
| `defaultMode`, `mode` | The startup mode. |
| `theme` | The name of the theme of the run. A name that does not resolve is an error. |
| `providerCommand`, `provider_cmd` | The command a local provider is reached through. |
| `caFile`, `ca_file` | A CA bundle for the TLS connections. |
| `enabledModels` | The model cycle list, as an array of strings. |
| `models` | The same list, as one comma-separated string. |
| `syslog_host` | The host the audit events are forwarded to. |
| `syslog_port` | The port. Defaults to 514. |
| `syslog_transport` | `udp` or `tcp`. Defaults to `udp`. |
| `syslog_buf_cap` | The forwarding buffer capacity. Defaults to 64. |
| `mcpStart` | When the MCP servers start: `"lazy"` (the default) or `"eager"`. See below. |
| `permissionMode` | What pz asks you about: `"ask"`, `"accept-edits"` or `"full"` (the default). A project's file can lower your mode and not raise it. `--permission-mode` wins, and Alt+A changes it for the running pz. See [Permission modes](permission-modes.md). |
| `rpcUiTimeoutMs` | How long a question to the client of a `--mode rpc` or `--mode acp` run waits for its answer, in milliseconds. Defaults to 600000. `0` waits until the turn is aborted. See [RPC mode](rpc-mode.md#answering-the-questions-of-a-pi-session) and [ACP mode](acp-mode.md#when-there-is-no-answer). |
| `notify` | How pz tells you that a turn ended or that it needs an answer: `"auto"` (the default), `"bell"` or `"off"`. See below. |
| `notifyAfterMs` | How long pz has to work before the end is worth telling, in milliseconds. Defaults to 10000. `0` tells every end. |
| `notifyCommand` | A program to start as well, as an array: the program and its arguments. Read from the user file only. |

`enabledModels` wins over `models` when both are present.

### `mcpStart`

`"lazy"`, the default: an MCP server that runs a process starts the first time
one of its tools is called, or when `tool_search` loads one of its tools. Until
then its tools are declared to the model from the tool cache,
`~/.pz/mcp-tool-cache.json`: what the server listed the last time it ran. A
server the cache has no usable entry for starts at launch, once, and fills it:
the first run after an install, a server you just added, a server whose
command, arguments, directory or environment changed, a server whose command
is an absolute path to a file that changed (a command found on `PATH`, such
as `npx`, is keyed by its name alone), a server whose cache entry does not
match its pins, and a damaged entry. A run without a TUI says on stderr which
servers started for that and why; `/mcp <server>` says it for one server. What
the cache is trusted with is in [MCP](mcp.md#when-the-servers-start).

A server reached over HTTP is contacted at launch either way: that starts
nothing on your machine.

`"eager"`: every server starts at launch, as before lazy start existed. The
cache is neither read nor written.

Any other value stops the run with an error. The key is read from the user
file and from the project file; the project file wins.

```json
{ "mcpStart": "eager" }
```

### `notify`

For the time you spend in another window. pz tells you once when it ends work
that took 10 seconds or more (`notifyAfterMs`), and once when a question or an
approval starts to wait, however long it worked. The text is the name of the
session (`/name`) and `done` or `needs you`. Nothing of the conversation is in
it. A session without a name is `pz`.

| Value | What you get |
|---|---|
| `"auto"` | A notification of your desktop, in a terminal that can show one: Windows Terminal 1.26 or later, WezTerm, Ghostty, kitty, foot, urxvt and iTerm2. Nothing in any other terminal. |
| `"bell"` | The bell of the terminal, in every terminal. The terminal decides what that is: a sound, a flash of the taskbar or a mark on the tab. |
| `"off"` | Nothing, and `notifyCommand` does not run. |

pz says nothing while its terminal is in front, if the terminal reports that,
nor when you stopped the turn yourself. Messages that wait in the queue and the
turns of a goal are one piece of work with one end. Print, json and rpc runs
and the agents pz starts never notify.

Windows Terminal before 1.26 ignores the notification, and pz cannot ask it for
its version. Use `"bell"` there. With `"bellStyle": "taskbar"` in the profile
of Windows Terminal the bell flashes the taskbar and makes no sound. For tmux
see [tmux](tmux.md#notifications).

`notifyCommand` is started for the same events, with two more arguments: the
name of the session and `done` or `needs you`. It runs without a shell, in your
home directory. pz does not wait for it and ignores what it prints. A project's
settings cannot name a command: pz says so and does not use it. A signed policy
can forbid the command with a rule for `cmd/<program>`.

```json
{ "notify": "bell", "notifyAfterMs": 30000, "notifyCommand": ["notify-send"] }
```

### `hub`

The names of the systems pz talks to. The source says `hub` for the model hub,
`bmcp` for the bundled MCP servers and `mstore` for the memory store. When yours
are called something else, name them once in `~/.pz/settings.json`:

```json
{ "hub": { "name": "myhub", "mcp": "mytools", "memory": "mymem" } }
```

Each value is one lowercase word of 2 to 32 letters and digits. `name` is the
hub's provider id, MCP server name, tool-name prefix, header names
(`X-<Name>-Identity`, ...), environment names (`<NAME>_HOME`, `<NAME>_MCP_TOKEN`,
...) and extension file (`provider-<name>.ts`). `mcp` names the bundled servers
(`<mcp>-fs.exe`, `PZ_<MCP>_DIR`). `memory` names the memory store's program and
its environment variables (`<MEMORY>_BIN`).

A key is optional; one that is absent keeps its default. An unknown key, a value
that is not a string or not one lowercase word stops pz with a message. Only the
user file is read for this key, never the project file.

## The project file

The project file takes the same keys as the user file, the `default*` aliases
included. The one difference is the `syslog_*` block: those keys are read in
the project scope but do not act there. The forwarding of the audit events is
a machine-wide decision, so it lives in the user file.

```json
{
  "model": "claude-sonnet-4",
  "provider": "anthropic",
  "session_dir": ".pz/sessions",
  "mode": "tui",
  "theme": "dark",
  "provider_cmd": "",
  "caFile": "",
  "models": "claude-sonnet-4,claude-haiku-3",
  "resources": {
    "skills": ["./skills"],
    "prompts": ["./prompts"],
    "themes": ["./themes"]
  }
}
```

The `resources` block is the same in both files.

## The `resources` block

| Key | Meaning |
|---|---|
| `packages` | The installed resource packages. `pz install` writes here. |
| `skills` | Extra skill files or directories to load. |
| `prompts` | Extra prompt template files or directories to load. |
| `themes` | Extra theme files or directories to load. |
| `enableSkillCommands` | Register each skill as a `/skill:<name>` command. Defaults to `true`. |

A path in the `resources` block resolves against the directory the settings
file sits in, so `"skills": ["./skills"]` in a project file means
`<project>/.pz/skills`.

A project that is not trusted contributes no resource of its own. See
[Security](security.md).

## The `pz config` screen

`pz config` opens the resource configuration screen, where you enable or
disable the resources the installed packages contribute.

```powershell
pz config       # the user settings, ~/.pz/settings.json
pz config -l    # the project settings, .pz/settings.json
```

`pz config` is not the `--config` flag. `--config` names a settings file;
`pz config` is the screen. Giving both is a usage error.

## Other state under `~/.pz`

| Path | What it holds |
|---|---|
| `settings.json` | The user settings. |
| `device-id` | The installation id pi's `deviceId` names, created on first use. |
| `auth.json` | The stored credentials. |
| `models.json` | The custom provider and model registry. |
| `packages/packages.json` | The installed package record. |
| `mcp-trust.json` | The approved MCP tools. |
| `mcp-pins.json` | What each approved MCP tool looked like when it was approved. |
| `mcp-tool-cache.json` | The tools each MCP server listed the last time it ran, for `mcpStart: "lazy"`. Safe to delete: the next run starts every server once and writes it again. |
| `policy-state.json` | The last policy generation seen, for rollback detection. |
| `sessions/` | The session files, unless `sessionDir` says otherwise. |
| `audit_spool/` | The audit events that have not been delivered yet. |
| `AGENTS.md` | The global context file. |

The files are written atomically: a temporary file, a flush, then a rename. On
POSIX the directories are mode 0700 and the files mode 0600.
