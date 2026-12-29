# ACP mode (`pz --mode acp`)

`pz --mode acp` runs pz as an Agent Client Protocol (ACP) agent over stdio:
JSON-RPC 2.0, one JSON object per line, protocol version 1. stdout carries
protocol lines only; diagnostics go to stderr.

Part 1 implements the core session protocol:

- `initialize`
- `session/new`
- `session/load` (replays the saved session through `session/update`)
- `session/prompt`
- `session/update` (agent text, thoughts, tool calls and updates)
- `session/cancel`

Permission requests, filesystem access and terminal access belong to part 2.
The agent advertises `loadSession: true` and no `clientCapabilities` for
filesystem or terminal, and it runs in the mode named by the settings/config.

## Example client setup

Start pz in ACP mode and send newline-delimited JSON-RPC messages:

```sh
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"/path/to/project","mcpServers":[]}}' \
  | pz --mode acp
```

A minimal prompt over one session:

```json
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}
{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"/workspace","mcpServers":[]}}
{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"<session id from session/new>","prompt":[{"type":"text","text":"hello"}]}}
{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"<session id from session/new>"}}
```

The response to `session/prompt` carries `{"stopReason":"end_turn"}` or
`{"stopReason":"cancelled"}`. During a turn, `session/update` notifications are
written with `agent_message_chunk`, `agent_thought_chunk`, `tool_call` and
`tool_call_update` payloads.

Reconnect after a restart with `session/load`:

```json
{"jsonrpc":"2.0","id":4,"method":"session/load","params":{"sessionId":"<saved session id>","cwd":"/workspace","mcpServers":[]}}
```

`session/load` replays the saved session as `session/update` notifications
before answering the request.

## Errors

Standard JSON-RPC codes are used: `-32700` parse error, `-32600` request before
`initialize` (or invalid request), `-32601` unknown method, `-32602` invalid
parameters, `-32603` internal error, and `-32002` unknown session.

## MCP servers

`session/new` accepts the protocol's `mcpServers` array. MCP servers reach pz
through the existing loader and approval rules; tool approvals are recorded in
the same trust/pin files as the other modes.
