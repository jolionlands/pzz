// X3 probe fixture: a synthetic driver, not a host implementation.
//
// It decides only *what to call* at each event point, from Pi's real per-extension flag API.
// What each call means — queuing, deferral, persistence, retry, ordering — is decided by Pi's
// real runner/agent-session/agent-loop, which is exactly what the trace records. Nothing here
// reimplements dispatch, folding, persistence or auto-retry.
//
// Flag `oracle-probe` (JSON):
//   { "points": { "<event or point name>": <spec> },
//     "commands": { "<args>": <action> } }
//
// A spec fires for the first `times` matching dispatches of its point (default 1; use `times`
// to keep it firing). Fields:
//   appendEntry:     { type, data }             pi.appendEntry at the point
//   sendMessage:     message                     pi.sendMessage at the point
//   sendOptions:     options                     options for sendMessage/sendUserMessage
//   sendUserMessage: string|content              pi.sendUserMessage at the point
//   mutate:          { "path.in.event": value }  in-place event mutation (put() over the event)
//   throw:           string                      throw an Error after the above calls
//   message:         custom message              before_agent_start: returned as { message }
//   promptSuffix:    string                      before_agent_start: systemPrompt + suffix
//   input:           { action: ... }             input: returned as the handler result
//   returnMessages:  true                        context: returned as { messages }
//   whenRole:        "assistant"                 message_* points: only this message role
import { pathToFileURL } from "node:url";
function put(object: any, path: string, value: any) {
  const keys = path.split(".");
  for (const key of keys.slice(0, -1)) object = object[key];
  object[keys[keys.length - 1]] = value;
}
export default async function (pi: any) {
  pi.registerFlag("oracle-probe", { type: "string", default: "{}" });
  const config = () => JSON.parse(pi.getFlag("oracle-probe"));
  const seen: any = {};
  pi.registerTool({ name: "probe-echo", label: "ProbeEcho", description: "Echo the given value",
    parameters: { type: "object", properties: { value: { type: "string" } }, required: ["value"] },
    execute: async (_id: any, args: any) => ({ content: [{ type: "text", text: String(args.value) }], details: { value: args.value } }) });
  // `runtime: true` (appendEntry) or `runtime: "details"` (sendMessage) builds a payload from real
  // runtime values, so a case can put a live session id and the live cwd next to literal "$id1" and
  // "$CWD/x" strings and prove the recorder keeps them distinguishable.
  const runtimePayload = (ctx: any) => ({
    id: ctx.sessionManager.getSessionId(), literalId: "$id1", literalToken: "${id1}", path: ctx.cwd + "/x", literalPath: "$CWD/x",
    // Token-boundary and sentinel probes: a tracked id immediately followed by a literal digit, every
    // tracked entry id, an absent value and two literal look-alikes of the absent-value sentinel.
    colliding: ctx.sessionManager.getSessionId() + "1",
    ids: ctx.sessionManager.getEntries().map((entry: any) => entry.id),
    undef: undefined, literalSentinel: "$undefined", literalObject: JSON.parse('{"$undefined":true}'),
    // The complete file URL (percent-encoded) and "file://" + the raw path are two different live
    // strings whenever the cwd needs encoding; the encoder must not collapse them.
    urlHref: pathToFileURL(ctx.cwd).href, urlRaw: "file://" + ctx.cwd,
  });
  const apply = (spec: any, ctx: any) => {
    if (spec.appendEntry) pi.appendEntry(spec.appendEntry.type, spec.appendEntry.runtime ? runtimePayload(ctx) : spec.appendEntry.data);
    if (spec.sendMessage) {
      const message = spec.sendMessage.runtime ? { ...spec.sendMessage, details: runtimePayload(ctx) } : spec.sendMessage;
      pi.sendMessage(message, spec.sendOptions);
    }
    if (spec.sendUserMessage !== undefined) pi.sendUserMessage(spec.sendUserMessage, spec.sendOptions);
  };
  const result = (name: string, spec: any, event: any, ctx: any) => {
    if (name === "input") return spec.input;
    if (name === "context") return spec.returnMessages ? { messages: event.messages } : undefined;
    if (name === "before_agent_start") {
      const out: any = {};
      if (spec.message) out.message = spec.message;
      if (spec.promptSuffix !== undefined) out.systemPrompt = ctx.getSystemPrompt() + spec.promptSuffix;
      return Object.keys(out).length > 0 ? out : undefined;
    }
    return undefined;
  };
  const dispatch = (name: string, event: any, ctx: any) => {
    const spec = config().points?.[name];
    if (!spec) return undefined;
    if (spec.whenRole && event.message?.role !== spec.whenRole) return undefined;
    const index = seen[name] ?? 0;
    seen[name] = index + 1;
    if (index >= (spec.times ?? 1)) return undefined;
    apply(spec, ctx);
    for (const [path, value] of Object.entries(spec.mutate ?? {})) put(event, path, value);
    if (spec.throw !== undefined) throw new Error(spec.throw);
    return result(name, spec, event, ctx);
  };
  for (const type of ["input", "before_agent_start", "context", "agent_start", "turn_start", "message_start",
    "message_update", "message_end", "turn_end", "agent_end", "agent_settled", "before_provider_headers",
    "before_provider_request", "after_provider_response"]) {
    pi.on(type, (event: any, ctx: any) => dispatch(type, event, ctx));
  }
  pi.registerCommand("probe", { description: "Run the configured command action",
    handler: async (args: string, ctx: any) => {
      const action = config().commands?.[args];
      if (action) apply(action, ctx);
      pi.appendEntry("probe-command", { args, idle: ctx.isIdle() });
    } });
}
