# pzz

[![CI](https://github.com/jolionlands/pzz/actions/workflows/ci.yml/badge.svg?branch=trunk)](https://github.com/jolionlands/pzz/actions/workflows/ci.yml)

`pz` is a coding agent for the terminal, written in Zig. It is a single binary with an interactive TUI, headless modes, built-in tools, an MCP client, and a security and audit layer.

This repository is called `pzz`. The program it builds is still called `pz`.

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

## What this fork changes

Upstream has 137 Zig source files outside the tests; pzz has 540 (December 2026). The main differences:

### Zig 0.17 and Windows

- Builds with **Zig 0.17.0**. Upstream targets Zig 0.15.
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
- A memory store, `ssh_run`, `apply_patch`, todo tools, plan mode, and subagents with profiles, steering and cost reports.

[docs/ext-ports.md](docs/ext-ports.md) is the contract each port follows.

### MCP

`pz` is an MCP client:

- It starts the servers you configure, lazily, and caches their tool lists.
- It asks for your approval before a tool runs.
- `/mcp` manages servers from the TUI.

See [docs/mcp.md](docs/mcp.md).

### Model hub

The `hub` provider sends every model request to an OpenAI-compatible hub:

- `/model` and `--list-models` show the hub's live catalog, including `<provider>/<id>` routes.
- `/hub-refresh` reloads the catalog.
- `/hub-activity-status` shows recent activity.
- If your hub, its MCP server, or a memory store goes by other names, set them in the `hub` block of the settings.

See [docs/hub.md](docs/hub.md).

### Sessions and memory

- `/resume` and `/sessions` read bounded slices of the session list, so large session directories open quickly.
- Resuming a session leaves large tool outputs on disk instead of loading them back into memory.
- The interactive run frees its allocator after every turn, so a long chat no longer grows memory with the number of turns. A PTY test ([src/test/pty_memory_test.zig](src/test/pty_memory_test.zig)) checks this.
- New commands include `/undo`, `/worktree` (with `-create`, `-list` and `-destroy`), `/startup`, `/import` and `/clone`.

### Tests and CI

- More than 11,000 tests pass on Linux and more than 7,000 on Windows. Many PTY and POSIX tests are Linux-only.
- GitHub Actions runs the suite on Linux, Windows x64 and Windows ARM64 for every push to `trunk` and every pull request, and builds an ARM64 Windows binary.
- Tagged releases build five targets: Linux x64 and ARM64, macOS ARM64, and Windows x64 and ARM64.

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

## Run

```sh
pz                                   # interactive TUI
pz --provider anthropic --model <id> # pick a provider and model
pz --list-models                     # list the models pz can reach
pz --print "explain this codebase"   # one answer to stdout
echo '{"prompt":"hello"}' | pz --json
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

Example: a hub whose services go by other names.

```json
{ "hub": { "name": "myhub", "mcp": "mytools", "memory": "mymem" } }
```

[docs/settings.md](docs/settings.md) covers every setting. [docs/index.md](docs/index.md) lists the rest of the documentation: providers, models, sessions, security, RPC and JSON modes, keybindings, and themes.

## Third-party code

| Directory | Project | License |
|---|---|---|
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
