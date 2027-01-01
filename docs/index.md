# pz

`pz` is a security-first coding harness, written in Zig from the ground up for
Windows. It is one static binary with no runtime dependencies: no Node.js, no
Python, no embedded script engine.

The design goal is not "an extensible agent platform". It is peace of mind:
built-in security, an explicit policy, an auditable trail, and a single
executable you can copy onto a locked-down machine.

## Start here

- [Quickstart](quickstart.md) - install, authenticate, and run a first session.
- [Using pz](usage.md) - modes, options, slash commands, and context files.
- [Settings](settings.md) - the global and project settings files.
- [Providers](providers.md) - the built-in providers and how to authenticate.
- [Security](security.md) - project trust, policy, sandboxing, and the audit trail.
- [Permission modes](permission-modes.md) - what pz asks you about before it does it.

## Configuration

- [Settings](settings.md) - `settings.json`, precedence, and the `resources` block.
- [Models](models.md) - the built-in model table and `models.json`.
- [Providers](providers.md) - `anthropic`, `openai`, `google`, and OAuth.
- [Custom providers](custom-provider.md) - pointing pz at your own endpoint.
- [Hub](hub.md) - every model through a hub, and adding providers later.

## Working

- [The tools](tools.md) - the eleven built-in tools, their parameters and their limits.
- [Sessions](sessions.md) - start, resume, fork, and name a session.
- [Session format](session-format.md) - the JSONL file pz writes.
- [Compaction](compaction.md) - what pz does when the context fills up.

## Terminal

- [Keybindings](keybindings.md) - the default shortcuts on Windows and POSIX.
- [TUI](tui.md) - the panels, the pickers, and the editor.
- [Terminal setup](terminal-setup.md) - what terminal pz expects.
- [Windows](windows.md) - what is different on Windows.

## Resources

- [Skills](skills.md) - reusable capabilities under `.pz/skills`.
- [Prompt templates](prompt-templates.md) - `/name` commands from markdown.
- [Themes](themes.md) - the built-in and the file-loaded themes.
- [Packages](packages.md) - installing a directory of skills, prompts, and themes.
- [MCP](mcp.md) - the Model Context Protocol client.

## Reference

- [Environment variables](environment-variables.md) - the variables pz reads.
- [JSON mode](json.md) - the JSONL event stream.
- [RPC mode](rpc-mode.md) - the `--mode rpc` line protocol.
- [ACP mode](acp-mode.md) - pz as the agent of an editor, over the Agent Client Protocol.
- [RPC.md](RPC.md) - the agent parent/child protocol.

## Deliberate non-goals

pz is not pi and does not pretend to be. These pi features have no pz
counterpart, and the pages say so plainly rather than describing a command pz
does not have:

- [Extensions](extensions.md) - pz has no TypeScript extension host. MCP is
  the capability surface.
- [SDK](sdk.md) - pz ships no embeddable library.
- [Containerization](containerization.md) - pz sandboxes itself; it does not
  drive Docker or a VM sandbox.
- [llama.cpp](llama-cpp.md) - there is no `/llama` command. Point pz at a
  local server as a custom provider instead.
- [Shell aliases](shell-aliases.md) - pz has no `shellCommandPrefix`.

The POSIX-only advice is here too, marked as such: [tmux](tmux.md) and
[Termux](termux.md).

## Development

- [Development](development.md) - building pz and running its tests.
