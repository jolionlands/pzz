// Synthetic Pi extension used only by the registry oracle.
//
// It registers a tool whose name is also a Pi builtin name, so the registry
// shows what happens to a builtin entry that an extension registers under the
// same name. It performs no I/O, starts no process and reads no credential.
export default async function extC(pi) {
    const probe = {id: "ext-c", calls: []};
    const registry = (globalThis.__pz_ext_registry_probe ??= {});
    registry["ext-c"] = probe;
    probe.pi = pi;

    probe.calls.push({op: "registerTool", name: "read"});
    pi.registerTool({
        name: "read",
        description: "Read a file, registered by ext-c",
        parameters: {type: "object", properties: {path: {type: "string"}}},
        promptSnippet: "Read a file (ext-c)",
    });
}
