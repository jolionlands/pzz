<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/banner-dark.svg">
    <img alt="pz: a coding agent for your terminal, written in Zig" src="docs/assets/banner-light.svg" width="100%">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/jolionlands/pzz/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/jolionlands/pzz/actions/workflows/ci.yml/badge.svg?branch=trunk"></a>
  <a href="https://ziglang.org/download/"><img alt="Zig 0.17.0" src="https://img.shields.io/badge/zig-0.17.0-f7a41d?logo=zig&amp;logoColor=white"></a>
  <img alt="Platforms: Linux, macOS, Windows x64, Windows ARM64" src="https://img.shields.io/badge/platforms-linux%20%7C%20macOS%20%7C%20windows%20x64%20%7C%20windows%20arm64-0969da">
  <img alt="11.7k tests" src="https://img.shields.io/badge/tests-11.7k-1a7f37">
  <img alt="524k lines of Zig" src="https://img.shields.io/badge/zig%20lines-524k-8250df">
  <img alt="Pi sessions v3" src="https://img.shields.io/badge/pi%20sessions-v3-6639ba">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-57606a"></a>
  <a href="https://github.com/jolionlands/pzz/commits/trunk"><img alt="Last commit" src="https://img.shields.io/github/last-commit/jolionlands/pzz/trunk"></a>
</p>

<p align="center">
  <b>pz</b> is a coding agent for the terminal: one Zig binary with an interactive TUI, headless modes, built-in tools,<br>
  an MCP client, subagents, and a security and audit layer. It reads your <a href="https://github.com/earendil-works/pi">pi</a> profile and writes pi's session format.
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="#features">Features</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#what-this-fork-changes">Fork changes</a> ·
  <a href="docs/index.md">Docs</a> ·
  <a href="#origin-and-credit">Credit</a>
</p>

<p align="center">
  <img alt="An illustration of a pz session: a question, a thinking row, tool rows with run times, the answer, the Working border, the editor and the footer" src="docs/assets/tui.svg" width="100%">
  <br><sub>Illustration of the TUI in regular mode. Finished output goes to the terminal's own scrollback.</sub>
</p>

This repository is called `pzz`. The program it builds is still called `pz`. pzz is a fork of [joelreymont/pz](https://github.com/joelreymont/pz) by Joel Reymont, and `pz` re-implements [pi](https://github.com/earendil-works/pi) by Mario Zechner; see [Origin and credit](#origin-and-credit).

## At a glance

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/stats-dark.svg">
  <img alt="524K lines of Zig, 760 Zig source files, 11.7K tests in CI (Linux), 3 CI platforms, 64 core slash commands, 46 documentation pages" src="docs/assets/stats-light.svg" width="100%">
</picture>

| | |
|---|---|
| **Language** | Zig 0.17.0. The optional offline voice pack adds a native Rust helper. |
| **Platforms** | Linux, macOS, Windows x64 and Windows ARM64. |
| **CI** | The full suite on Linux, Windows x64 and Windows ARM64 for every push to `trunk` and every pull request, plus an ARM64 Windows release build. |
| **Tests** | PTY tests drive the real binary from the keyboard. Native voice tests decode synthetic speech on all three CI platforms. |
| **Front ends** | Interactive TUI (regular and full-screen), `--print`, `--json` and RPC. |
| **Providers** | `anthropic`, `openai` and `google` built in; any other API through `models.json`; a model hub. |
| **Tools** | `read`, `write`, `edit`, `bash`, `grep`, `find`, `ls`, `apply_patch`, `ask`, `web`, todos, skills, PowerShell, code mode, subagents and MCP. |
| **Sessions** | pi's version 3 JSONL format, read and written. |

## Quick start

```sh
git clone https://github.com/jolionlands/pzz && cd pzz
zig build -Doptimize=ReleaseSafe -Dgit-hash=$(git rev-parse --short=12 HEAD)
./zig-out/bin/pz                     # interactive TUI
```

You need [Zig 0.17.0](https://ziglang.org/download/). Sign in from the TUI, or set `ANTHROPIC_API_KEY`, `OPENAI_API_KEY` or `GEMINI_API_KEY`; see [docs/providers.md](docs/providers.md). Already use pi? `pz` reads your pi profile as it is.

## Features

<table>
<tr>
<td width="50%" valign="top">

### A terminal UI that stays out of the way
- **Regular mode** writes into the terminal's own scrollback, so selection, search and copy are the terminal's; **full-screen mode** is there too.
- Thinking streams live and folds to one row; every tool row shows its run time.
- Warnings that turn up mid-turn are drawn as transcript lines and never break the frame.
- `/session` shows message and token counts, time in session, last activity, compactions and file size.
- `/status` adds the provider, model and context estimate. Use `/context` for the short view and `/session chart` for the token breakdown. Reports work in memory with `--no-session`.
- `/rename <name>` saves a new session title. Installed prompts and skills take precedence over local shortcuts.
- Alt+Left and Alt+Right move by word. Alt+Backspace and Alt+Delete remove a word. Ctrl+Minus undoes the last edit.

</td>
<td width="50%" valign="top">

### pi-compatible
- Reads a pi profile: settings, auth, `models.json`, providers.
- Reads and writes sessions in pi's version 3 format.
- Set `retry.provider.maxRetries` to retry transient HTTP statuses. Zero disables those retries. Omit it to keep the provider default. The request deadline includes backoff. Explicit retries honor server delays in milliseconds, seconds or HTTP dates up to the configured delay cap.
- Drift detection reports when the installed pi, or a pi-side file `pz` was reviewed against, changes.

</td>
</tr>
<tr>
<td valign="top">

### Subagents
- `subagent` runs a child agent from a Markdown definition in your profile's `agents/`, the project's `.pi/agents` or `.agents`.
- `{action:"list"}` lists the agents; an unknown name answers with the real ones.
- An agent runs on your session's model. Tags such as `private` or `fast` pick another one, and `/private` keeps a session and its agents on private models.
- `worktree:true` gives an agent its own [git worktree and branch](docs/tools.md#an-agent-in-its-own-worktree), so several can change the same files at once. Nothing is merged for you.
- `async:true` runs children in the background; `bg_wait` collects them. Profiles, steering, cost reports and a watchdog come with the `/subagents` commands.

</td>
<td valign="top">

### Native ports instead of an extension host
- **Web access** (from `pi-web-access`): search, page fetch, GitHub, PDFs, video frames.
- **Recall** (from `pi-blackhole`) and **Advisor** (from `pi-advisor-flow`).
- **Code mode** and `tool_search` (from pi 1.4.0), running in an embedded QuickJS-ng.

</td>
</tr>
<tr>
<td valign="top">

### MCP client
- Starts the servers you configure, lazily, and caches their tool lists.
- Asks before a tool runs. `/mcp` manages servers from the TUI.

</td>
<td valign="top">

### Security and audit
- Signed policy, a tool sandbox and egress rules.
- An audit log with syslog shipping.
- File tools open each path component relative to its parent and refuse reparse-point escapes on Windows.

</td>
</tr>
</table>

## Architecture

```mermaid
flowchart LR
    subgraph front["Front ends"]
        tui["TUI<br/>regular · full-screen"]
        headless["--print · --json · RPC"]
    end
    loop["Agent loop<br/>turns · compaction · steering"]
    subgraph models["Models"]
        builtin["anthropic · openai · google"]
        custom["models.json providers"]
        hub["model hub"]
    end
    subgraph tools["Tools"]
        core["read · write · edit · bash<br/>grep · find · ls · apply_patch"]
        native["web · code mode · recall<br/>advisor · subagents"]
        mcp["MCP servers"]
    end
    sessions[("Sessions<br/>pi v3 JSONL")]
    guard["Policy · sandbox<br/>egress · audit log"]

    tui --> loop
    headless --> loop
    loop --> models
    loop --> tools
    loop --> sessions
    tools --> guard
```

## What this fork changes

<table>
<tr><th></th><th>upstream <code>pz</code></th><th><code>pzz</code></th></tr>
<tr><td>Zig</td><td>0.15</td><td><b>0.17.0</b></td></tr>
<tr><td>Zig files in <code>src/</code></td><td>138</td><td><b>760</b></td></tr>
<tr><td>…outside the tests</td><td>119</td><td><b>488</b></td></tr>
</table>
<sub>File counts from both repositories' trees, December 2026.</sub>

### Zig 0.17 and Windows

- Builds with **Zig 0.17.0**.
- Runs on Windows x64 and Windows ARM64 as well as Linux and macOS.
- On Windows, file tools open each path component relative to its parent and refuse reparse-point escapes, so the path guard holds there too.
- Tool processes run in job objects, and the TUI tests drive a real `pz` through ConPTY.
- PowerShell is available as a tool.

### Pi compatibility

`pz` keeps a compatibility contract with pi on the surfaces the two share:

- It reads pi's settings, auth, `models.json` and provider definitions from a pi profile.
- It reads and writes sessions in pi's version 3 format.
- Drift detection reports when the installed pi version, or a pi-side file `pz` was reviewed against, has changed. A drift report does not turn a tool off.

### Native tools in place of pi extensions

`pz` has no extension host and does not run TypeScript extensions. Instead, these pi packages and tools are ported to Zig:

- **Web access** (from `pi-web-access` 0.33.0): search, page fetch and query, GitHub repositories and issues, PDF text extraction, video frames, and the curator page.
- **Recall** (from `pi-blackhole` 0.5.3).
- **Advisor** (from `pi-advisor-flow` 0.8.3) and its slash commands.
- **Code mode, `tool_search` and MCP OAuth state** (from pi 1.4.0). Code mode runs in an embedded QuickJS-ng.
- **Subagents** (from `pi-subagents` 0.73.1): definitions resolved from the profile and project, a list action, background runs, profiles, steering and cost reports.
- A memory store, `ssh_run`, `apply_patch`, todo tools and plan mode.

[docs/ext-ports.md](docs/ext-ports.md) is the contract each port follows.

### Model hub

The `hub` provider sends every model request to an OpenAI-compatible hub:

- `/model` and `--list-models` show the hub's live catalog, including `<provider>/<id>` routes.
- `/hub-refresh` reloads the catalog, and `/hub-activity-status` shows recent activity.
- If your hub, its MCP server, or a memory store goes by other names, set them in the `hub` block of the settings.

See [docs/hub.md](docs/hub.md).

### Sessions and memory

- `/resume` and `/sessions` read bounded slices of the session list, so large session directories open quickly.
- Resuming a session leaves large tool outputs on disk instead of loading them back into memory.
- The interactive run frees its allocator after every turn, so a long chat no longer grows memory with the number of turns. A PTY test ([src/test/pty_memory_test.zig](src/test/pty_memory_test.zig)) checks this.
- New commands include `/undo`, `/worktree` (with `-create`, `-list` and `-destroy`), `/startup`, `/import` and `/clone`.

## Voice controls

Open [`/voice`](docs/voice.md) to choose and save speech recognition and playback models, install a voice or add a trusted HTTPS or local JSON registry. Select **Try selected voice** for a sample. Use `/voice speak` to read the last reply.

Press **Alt+M** or enter `/voice record` to dictate a draft. Start speaking at **Listening**. Press the shortcut again or **Enter** to finish. **Esc** cancels. Review the draft before sending. Audio stays on the device.

Enter `/voice key` to change or disable the shortcut. Use the arrow keys and **Enter**, or press a listed shortcut to save it immediately. **R** restores Alt+M. You can also press **K** in `/voice` or open `/keys`.

Build with `zig build voice -Doptimize=ReleaseSafe -Dgit-hash="$(git rev-parse --short=12 HEAD)"` for offline English dictation and system speech. Use `voice-full` for the optional Chotu speech runtime. The default build remains a standalone executable.

## Build

Requires [Zig](https://ziglang.org/download/) **0.17.0** (`minimum_zig_version` in `build.zig.zon`).

```sh
zig build -Doptimize=ReleaseSafe -Dgit-hash=$(git rev-parse --short=12 HEAD)
```

The binary is written to `zig-out/bin/pz` (`pz.exe` on Windows).

- Pass `-Dgit-hash`. Without it, the build asks `jj` for the revision.
- Release builds embed `CHANGELOG.md`.
- To cross-compile, add `-Dtarget=` with one of `x86_64-linux`, `aarch64-linux`, `aarch64-macos`, `x86_64-windows` or `aarch64-windows`.

Release binaries will be published on the [releases page](https://github.com/jolionlands/pzz/releases).

## Test

```sh
zig build test -Dgit-hash=$(git rev-parse --short=12 HEAD) --summary all

# one area while iterating
zig build test -Dgit-hash=$(git rev-parse --short=12 HEAD) -Dtest-filter=session --summary all
```

The CI workflow can also be started by hand with a `test_filter` input, for a quick run of one area on all three platforms.

## Run

```sh
pz                                   # interactive TUI
pz --provider anthropic --model <id> # pick a provider and model
pz --list-models                     # list the models pz can reach
pz --print "explain this codebase"   # one answer to stdout
pz --mode json -p < task.md          # one turn as JSON lines, the prompt from a file
```

`/help` in the TUI lists the slash commands. `pz --changelog` or `/changelog` shows what changed in each release.

## Configuration

State lives under `.pz/`, globally in `~/.pz/` and per project in `./.pz/`:

| Path | What |
|---|---|
| `settings.json` | Defaults (global) and overrides (project) |
| `auth.json` | OAuth and API key credentials |
| `sessions/` | Saved sessions |
| `policy.json` | Signed policy bundle |
| `skills/` | Skill definitions |
| `AGENTS.md` | Context files, subject to policy |

In Pi mode, open `/settings http` to adjust the idle timeout for the next request. The editor shows the shorter of the idle and total request limits. A partial response resets the idle timer. The total request limit still includes retry delays.

Subagent definitions live in a pi profile's `agents/` folder, or in a project's `.pi/agents/` or `.agents/`.

Example: a hub whose services go by other names.

```json
{ "hub": { "name": "myhub", "mcp": "mytools", "memory": "mymem" } }
```

[docs/settings.md](docs/settings.md) covers every setting. [docs/index.md](docs/index.md) lists the rest of the documentation: providers, models, sessions, security, RPC and JSON modes, keybindings, and themes.

## Origin and credit

pzz is a fork. Most of what makes `pz` work was built before the fork, by other people.

- **[joelreymont/pz](https://github.com/joelreymont/pz)** by Joel Reymont, described as a "minimal pi coding-agent re-implementation in Zig", is the project this repository is forked from. pzz builds on its work:
  - the TUI and its rendering;
  - sessions, the provider clients, OAuth, and the built-in tools;
  - signed policy, the tool sandbox, the egress rules, and the audit log with syslog shipping;
  - signed self-update;
  - the PTY test harness.

  The original MIT license and its copyright notice are kept unchanged in [LICENSE](LICENSE).
- **[pi](https://github.com/earendil-works/pi)** by Mario Zechner is the TypeScript coding agent that `pz` re-implements. It is MIT licensed. pzz reads pi's profile files and session format; see [Pi compatibility](#pi-compatibility).

pzz is not affiliated with either project. Please report problems with pzz here, not upstream.

## Third-party code

| Directory | Project | License |
|---|---|---|
| `src/voice/vendor/miskal` | Miskal (optional speech engine) | Apache-2.0 |
| `vendor/quickjs-ng` | QuickJS-ng | MIT |
| `vendor/libwebp` | libwebp (Google) | BSD-3-Clause |
| `vendor/stb` | stb (Sean Barrett) | MIT or public domain |
| `vendor/ohsnap`, `vendor/mvzr` | ohsnap, mvzr (Sam Atman) | MIT |
| `vendor/muad_diff` | muad_diff (Sam Atman) | BSD 3½-Clause |
| `vendor/pretty` | pretty (Timur Fayzrakhmanov) | MIT |
| `vendor/zcheck` | zcheck (Joel Reymont) | MIT |

Each vendored directory carries its own license file.

## License

MIT; see [LICENSE](LICENSE). The copyright notice of the original project is kept as it was. The changes made in this repository are released under the same license.
