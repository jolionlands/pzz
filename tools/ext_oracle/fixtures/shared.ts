// Synthetic extension behavior, not an implementation of Pi's dispatch/fold.
// All configuration is supplied through Pi's real per-extension flag API.
export const events = [
  "session_start", "session_shutdown", "session_before_switch", "session_before_fork",
  "session_before_compact", "session_compact", "session_compact_failed", "session_before_tree",
  "session_tree", "session_info_changed", "thinking_level_select", "ui_prompt_start", "ui_prompt_end",
  "project_trust", "resources_discover", "input", "before_agent_start", "agent_start", "agent_end", "agent_settled",
  "turn_start", "turn_end", "message_start", "message_update", "message_end", "tool_execution_start",
  "tool_execution_update", "tool_execution_end", "context", "before_provider_headers",
  "before_provider_request", "after_provider_response", "tool_call", "tool_result", "model_select", "user_bash",
];
function put(object: any, path: string, value: any) {
  const keys = path.split(".");
  for (const key of keys.slice(0, -1)) object = object[key];
  object[keys[keys.length - 1]] = value;
}
export function install(pi: any, id: string) {
  pi.registerFlag(`oracle-${id}`, { type: "string", default: "{}" });
  for (const event of events) {
    for (let index = 0; index < 2; index++) {
      pi.on(event, (ev: any, ctx: any) => {
        const plan = JSON.parse(pi.getFlag(`oracle-${id}`));
        const instruction = plan[event]?.[index] ?? {};
        const work = () => {
          for (const [path, value] of Object.entries(instruction.mutate ?? {})) put(ev, path, value);
          const actionResults = [];
          for (const action of instruction.actions ?? []) {
            const target = action.target === "ctx" ? ctx : action.target === "ui" ? ctx.ui : pi;
            const result = target[action.method](...(action.args ?? []));
            actionResults.push(result);
            if (action.notifyResult) ctx.ui.notify(JSON.stringify(result), "info");
          }
          const finish = () => {
            if (instruction.prompt) return { systemPrompt: ctx.getSystemPrompt() + instruction.prompt,
              message: { customType: id, content: id, display: false } };
            if (instruction.throw !== undefined) {
              if (instruction.nonError) throw instruction.throw;
              throw new Error(instruction.throw);
            }
            if (instruction.returnEvent) return ev[instruction.returnEvent];
            return instruction.result ?? (event === "project_trust" ? { trusted: "undecided" } : instruction.result);
          };
          return instruction.awaitActions ? Promise.all(actionResults).then(finish) : finish();
        };
        return instruction.async ? Promise.resolve().then(work) : work();
      });
    }
  }
}
