# Environment variables

This is the whole list of the environment variables pz reads. Anything pz
does not read is not listed here, and a variable that is not listed does
nothing.

## Credentials

| Variable | Provider |
|---|---|
| `ANTHROPIC_API_KEY` | anthropic |
| `ANTHROPIC_OAUTH_TOKEN` | anthropic |
| `OPENAI_API_KEY` | openai |
| `GOOGLE_API_KEY` | google |
| `GEMINI_API_KEY` | google, the older name |

The environment wins over `~/.pz/auth.json`. See
[Providers](providers.md).

A `models.json` provider may also name its own key reference, `$VAR` or
`!command`. Those are resolved against the provider's own `env` block first
and the process environment second. See
[Custom providers](custom-provider.md).

## The run

| Variable | What it does |
|---|---|
| `PI_OFFLINE` | Offline mode, the pi-compatible name. |
| `PZ_OFFLINE` | Offline mode, pz's own name. |
| `PZ_THEME` | The theme of the run. |
| `PI_THEME` | The theme of the run, the pi-compatible name. |
| `PZ_MODEL_CATALOG_URL` | Where the model catalogs are fetched from. |
| `PZ_SKIP_VERSION_CHECK` | Skip the background version check. |
| `PZ_MCP_STDIO_START_INTERVAL_MS` | Space local MCP process starts in the interactive Pi-profile TUI. Accepts a whole number from 0 to 10,000 milliseconds. Zero or unset preserves concurrent startup. HTTP connections and the first local process start immediately. Each subsequent local process starts at least one interval later, even while earlier handshakes are pending. Local servers exposing direct tools start first, with configuration order preserved within each group. |
| `PZ_SHARED_MCP_DIR` | Windows Pi profile. Set this to the absolute directory containing the configured native BMCP executables to enable shared processes for eligible servers. Unset or `0` disables sharing. Each PZ terminal opens its own MCP session. Matching working directories, profiles, executables, security contexts and child environments can reuse one process. The last terminal to release it stops it. |
| `PZ_SHARED_MCP_BIN_DIR` | Optional absolute directory of qualified HTTP-capable BMCP executables with the same filenames as the originals. Only matching files are used. Other servers keep their configured transport. Without this directory, eligible originals must themselves support authenticated Streamable HTTP. |
| `PZ_FORCE_VERSION_CHECK` | Do the version check even in a development build. |
| `PZ_DISABLE_BROWSER_OPEN` | Do not open a browser for the OAuth flow. |

`PI_OFFLINE` and `PZ_OFFLINE` are read together. `1` and `true` mean offline;
`0`, `false` and the empty value mean not offline. Any other value is refused
rather than guessed at, so a typo cannot leave you online while you believe
you are offline.

`PZ_THEME` takes the same values as `--use-theme`, including the
`light/dark` pair.

`PZ_MODEL_CATALOG_URL` overrides where `pz update --models` fetches the
catalogs from. An empty value means the default.

`PZ_DISABLE_BROWSER_OPEN` makes the OAuth flow print the URL instead of
opening a browser. Use it on a machine with no browser.

## The terminal

| Variable | What it does |
|---|---|
| `COLORTERM` | The colour depth. `truecolor` and `24bit` mean 24-bit colour. |
| `NO_COLOR` | Turn the colour off. Wins over everything else. It also turns the startup crest off. |
| `PZ_NO_ANIM` | No startup crest (see [The TUI](tui.md#the-startup-screen)). |
| `FORCE_COLOR` | The colour depth, whatever the terminal says: `0` off, `1` sixteen colours, `2` the 256-colour cube, `3` 24-bit. |
| `TERM` | The terminal kind. `dumb` turns the colour off; `xterm-kitty` selects the Kitty image protocol. |
| `TERM_PROGRAM` | The terminal kind. `WezTerm`, the iTerm names and `Windows_Terminal` are read. |
| `LC_TERMINAL` | The terminal kind, the iTerm name. |
| `KITTY_WINDOW_ID` | Set by Kitty. Selects the Kitty image protocol. |
| `WT_SESSION` | Set by Windows Terminal. Selects the Sixel image protocol. |
| `WT_PROFILE_ID` | Set by Windows Terminal. Selects the Sixel image protocol. |
| `COLORFGBG` | The foreground and background colours. A background of 8 or more means the terminal is light, and pz uses the light theme. |
| `EDITOR` | The external editor, Ctrl+G. |
| `VISUAL` | The external editor, used when `EDITOR` is not set. |

Without `EDITOR` and `VISUAL`, the external editor is `/usr/bin/vi`.

See [Terminal setup](terminal-setup.md) and [Themes](themes.md).

## The shell

On Windows, pz resolves the shell with these:

| Variable | What it does |
|---|---|
| `SystemRoot` | The Windows root. Defaults to `C:\Windows`. |
| `PATH` | Where `bash.exe` and `powershell.exe` are looked for. |
| `ProgramFiles` | Where the Git for Windows bash is looked for. |
| `ProgramFiles(x86)` | The same. |
| `LocalAppData` | The same. |

On POSIX, pz uses `/bin/bash -lc`.

## The variables pz removes

These are removed from the environment of a child process, so a subprocess
never sees them:

`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `PZ_API_KEY`, `PZ_AUTH_TOKEN`,
`AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `GITHUB_TOKEN`, `GH_TOKEN`,
`GITLAB_TOKEN`, `NPM_TOKEN`, `DOCKER_AUTH_CONFIG`, `KUBECONFIG`,
`SSH_AUTH_SOCK`.

See [Security](security.md).

## The variables pz writes

pz writes none of its own. Its state lives in files under `~/.pz`, not in
the environment.
