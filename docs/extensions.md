# Extensions

**pz has no extension mechanism.** This page is the deliberate N/A: it says
what pi has, what pz does instead, and why.

## What pi has

pi v0.85.1 loads TypeScript extensions. An extension is a module that
registers hooks, tools, commands and providers, and it runs inside a
Node.js process that pi spawns.

pi v0.85.1 has **no MCP client at all**. A grep of its `dist/core/` for
`mcp` returns nothing, and its `docs/` has no `mcpServers` and no
`mcp.json`. So for pi, the extension mechanism is the only way to add a
capability.

## What pz does instead

pz is pure Zig. It has no Node.js, no JavaScript runtime, and no embedded
script engine, so it cannot load a TypeScript extension and it does not
pretend to.

The capability surface that pi gets from its extensions is delivered by
**MCP**: the Model Context Protocol.

| What pi's extensions do | What pz uses instead |
|---|---|
| Register a tool | An MCP server, exposed as `mcp__<server>__<tool>` |
| Add a command | A prompt template, a skill, or an MCP tool |
| Hook into the loop | Not available. The loop is fixed. |
| Add a provider | A custom provider in `~/.pz/models.json` |
| Change the system prompt | `--system-prompt`, `--append-system-prompt`, or the `SYSTEM.md` and `APPEND_SYSTEM.md` context files |
| Change the settings | `~/.pz/settings.json` and `.pz/settings.json` |

See [MCP](mcp.md) for the whole page.

## The `--extension` flag

pz does have a `--extension` flag, and it is not a lie: it names MCP server
definitions.

```powershell
pz --extension "C:\path\to\mcp.json"
pz --extension "C:\path\to\servers"
```

The flag keeps pi's spelling so that a pi user's command line still reads
the same. What it loads is MCP, not TypeScript.

The extension packages that pi installs into `~/.pi/agent/extensions/` are
read by pz as MCP server directories: a subdirectory that holds an `mcp.json`
is one MCP server.

## The things pz does not have

There is no hook point, no custom tool registration from a script, no
per-extension settings merge, and no extension-specific event stream. If you
need a capability pz does not have, the two routes are:

1. Write an MCP server. It is a separate process that speaks the protocol
   over stdio or HTTP. It can be written in any language.
2. Ask for the capability to be built into pz. pz is a single binary; a
   built-in tool is faster and needs no extra process.

## The rule

A pz page never describes a command pz does not have. This page is the
record of that rule being applied: pi's `extensions.md` has no pz
counterpart, and the MCP page is what stands in its place.
