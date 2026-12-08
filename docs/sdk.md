# SDK

**pz ships no SDK.** This page is the deliberate N/A.

## What pi has

pi is a Node.js package. You can `import` its modules and drive its agent
loop, its provider clients and its tool registry from your own TypeScript.

## What pz has

pz is a Zig program that builds to one executable. There is no library
artifact: `build.zig` produces the `pz` executable and the test binaries, and
nothing else. There is no `addLibrary`, no `addStaticLibrary`, no
`addSharedLibrary` and no `addModule`.

pz is also not written to be embedded. Its internals are behind a set of
internal module boundaries that are not a public API, and they change.

## The ways to drive pz instead

### The line protocols

Two of them, both over stdin and stdout.

- The `--mode rpc` line protocol, for driving a conversation: send a prompt,
  read the events. See [RPC mode](rpc-mode.md).
- The agent parent/child protocol, for the `agent` tool: a framed JSON-lines
  protocol with a version and a sequence number. See [RPC.md](RPC.md).

### The json mode

For one-shot, scriptable work: `pz --mode json` writes a JSONL event stream.
See [JSON mode](json.md).

### The print mode

For a single answer: `pz -p "summarize this"`. See [Usage](usage.md).

### MCP

For capabilities: an MCP server can be written in any language and pz will
call it. See [MCP](mcp.md).

### As a library

If you need the agent loop inside your own Zig program, that is a change to
pz itself, not a use of an SDK: raise it, and the loop can be given a public
entry point.

## The rule

A pz page never describes an API that pz does not export. This page is the
record of that rule being applied.
