// Synthetic Pi extension used only by the registry oracle.
//
// It is a real Pi extension module: the real loader imports it and calls the
// real factory with the real extension API. It performs no I/O, starts no
// process, opens no socket and reads no credential.
export default async function extB(pi) {
    const probe = {id: "ext-b", calls: []};
    const registry = (globalThis.__pz_ext_registry_probe ??= {});
    registry["ext-b"] = probe;
    // The captured API lets the harness drive a real post-bind registration
    // later; it is the same object Pi handed to the factory.
    probe.pi = pi;

    probe.calls.push({op: "registerTool", name: "probe_b"});
    pi.registerTool({
        name: "probe_b",
        description: "Probe B tool",
        parameters: {type: "object", properties: {value: {type: "string"}}},
        promptSnippet: "Probe B snippet",
        promptGuidelines: ["Probe B guideline one"],
    });

    // Same name as ext-a's registration: the cross-extension duplicate case.
    probe.calls.push({op: "registerTool", name: "shared_dup"});
    pi.registerTool({
        name: "shared_dup",
        description: "Shared duplicate, registered by ext-b",
        parameters: {type: "object", properties: {}},
    });
}
