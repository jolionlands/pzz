// End-to-end fixture: only uses the public extension API. No harness imports.
export default async function (pi: any) {
  await Promise.resolve(); // Async factories are awaited by the REAL loader.
  pi.registerFlag("oracle-behavior", { type: "string", default: "observe" });
  const behavior = () => pi.getFlag("oracle-behavior");
  const schema = { type: "object", properties: { value: { type: "string" }, mode: { type: "string" } }, required: ["value"] };
  pi.registerTool({ name: "echo", label: "old", description: "replaced", parameters: schema, execute: async () => ({ content: [] }) });
  pi.registerTool({ name: "echo", label: "Echo", description: "Echo a value", promptSnippet: "Echo deterministically", promptGuidelines: ["Keep echoes exact"], parameters: schema,
    execute: async (_id: any, args: any, _signal: any, update: any, ctx: any) => {
      ctx.ui.notify(`execute:${args.value}`, "info");
      update({ content: [{ type: "text", text: "partial" }], details: { partial: true } });
      if (args.mode === "execute-throw") throw new Error("execute exploded");
      if (args.mode === "activate") pi.setActiveTools(["other", "echo", "missing", "echo"]);
      return { content: [{ type: "text", text: args.value }], details: { value: args.value }, isError: true };
    } });
  pi.registerTool({ name: "other", label: "Other", description: "Other tool", parameters: { type: "object", properties: {} },
    execute: async () => ({ content: [{ type: "text", text: "other" }] }) });
  let sent = false;
  for (const type of ["session_start", "session_shutdown", "session_before_switch", "resources_discover", "input", "before_agent_start", "agent_start", "turn_start", "message_start", "message_update", "message_end", "tool_execution_start", "tool_execution_update", "tool_execution_end", "turn_end", "agent_end", "agent_settled"]) {
    pi.on(type, (event: any, ctx: any) => {
      ctx.ui.setStatus("phase", JSON.stringify({ type, role: event.message?.role, idle: ctx.isIdle(), branch: ctx.sessionManager.getBranch().map((e: any) => e.type === "message" ? e.message.role : e.type) }));
      if (type === "session_before_switch" && behavior() === "cancel-switch") return { cancel: true };
      if (type === "message_start" && event.message.role === "assistant" && behavior() === "timing") pi.appendEntry("during_start", { point: type });
      if (type === "message_update" && !sent) {
        if (behavior() === "timing") pi.appendEntry("during_update", { point: type });
        if (behavior() === "custom-held") { sent = true; pi.sendMessage({ customType: "held", content: "held message", display: false }, { triggerTurn: false }); }
        if (behavior() === "user-followup") { sent = true; pi.sendUserMessage("follow-up", { deliverAs: "followUp" }); }
        if (behavior() === "user-stream-error") { sent = true; pi.sendUserMessage("unqueueable"); }
      }
      if (type === "message_end" && event.message.role === "assistant" && behavior() === "timing") pi.appendEntry("before_assistant_entry", { point: type });
      if (["turn_end", "agent_end", "agent_settled"].includes(type) && behavior() === "timing") pi.appendEntry(type, { idle: ctx.isIdle() });
      if (type === "agent_end" && behavior() === "user-end-error") pi.sendUserMessage("too early");
    });
  }
  pi.on("before_provider_headers", (event: any) => { event.headers["x-extension"] = "fixture"; event.headers["x-delete"] = null; return { ignored: true }; });
  pi.on("before_provider_request", (event: any) => {
    event.payload.extensionMutation = true;
    if (behavior() === "payload-rewrite") return { ...event.payload, rewritten: "replacement" };
    if (behavior() === "payload-throw") { event.payload.survivesThrow = true; throw new Error("payload exploded"); }
  });
  pi.on("after_provider_response", (_event: any, ctx: any) => ctx.ui.notify("response head", "info"));
  pi.on("tool_call", (event: any) => {
    if (event.input.mode === "veto") return { block: true, reason: "fixture veto" };
    if (event.input.mode === "throw") throw new Error("tool call exploded");
    if (event.input.mode === "throw-string") throw "string tool call";
    if (event.input.mode === "mutate") event.input.value = "mutated after validation";
  });
  pi.on("tool_result", (event: any) => {
    if (behavior() === "result-patch") return { content: [{ type: "text", text: "patched" }], details: { patched: true }, isError: true };
  });
  pi.registerCommand("probe", { description: "Record command args", getArgumentCompletions: (prefix: string) => [{ value: prefix + "!", label: "completion" }],
    handler: async (args: string, ctx: any) => { await Promise.resolve(); ctx.ui.notify(args, "info"); pi.appendEntry("command", { args, idle: ctx.isIdle() }); } });
  pi.registerCommand("boom", { handler: () => { throw new Error("command exploded"); } });
  pi.registerCommand("bad-custom", { handler: () => pi.sendMessage(null) });
  pi.registerCommand("custom", { handler: (args: string) => pi.sendMessage({ customType: "command-custom", content: args, display: false }, { triggerTurn: false }) });
  pi.registerCommand("next", { handler: (args: string) => pi.sendMessage({ customType: "next", content: args, display: false }, { deliverAs: "nextTurn" }) });
  pi.registerCommand("user", { handler: (args: string) => pi.sendUserMessage(args) });
  pi.registerCommand("tools", { handler: (args: string) => pi.setActiveTools(args.split(",")) });
  pi.registerCommand("register", { handler: (name: string) => pi.registerTool({ name, label: name, description: `Dynamic ${name}`, parameters: { type: "object", properties: {} }, execute: async () => ({ content: [{ type: "text", text: name }] }) }) });
  pi.registerCommand("trigger", { handler: (args: string) => pi.sendMessage({ customType: "trigger", content: args, display: false }, { triggerTurn: true }) });
  pi.registerCommand("replace", { handler: async (_args: string, ctx: any) => {
    await ctx.newSession({ withSession: (fresh: any) => { fresh.ui.notify("fresh context", "info"); pi.getActiveTools(); } });
    ctx.isIdle();
  } });
}
