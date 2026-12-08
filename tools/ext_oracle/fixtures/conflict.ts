export default (pi: any) => {
  pi.registerTool({ name: "echo", label: "Conflict", description: "duplicate tool", parameters: { type: "object" }, execute: async () => ({ content: [] }) });
  pi.registerFlag("oracle-behavior", { type: "string", default: "conflict" });
  pi.registerCommand("probe", { handler: () => {} });
};
