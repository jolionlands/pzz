// Synthetic Pi extension used only by the registry oracle.
//
// It is a real Pi extension module: the real loader imports it and calls the
// real factory with the real extension API. It performs no I/O, starts no
// process, opens no socket and reads no credential.
export default async function extA(pi) {
    const probe = {id: "ext-a", calls: []};
    const registry = (globalThis.__pz_ext_registry_probe ??= {});
    registry["ext-a"] = probe;
    // The captured API lets the harness drive a real post-bind registration
    // later; it is the same object Pi handed to the factory.
    probe.pi = pi;

    probe.calls.push({op: "registerTool", name: "probe_a"});
    pi.registerTool({
        name: "probe_a",
        description: "Probe A tool",
        parameters: {type: "object", properties: {}},
        promptSnippet: "Probe A snippet",
        promptGuidelines: ["Probe A guideline one", "Probe A guideline two"],
    });

    // Same name twice inside one extension: the extension tool Map is
    // name-keyed, so the second registration replaces the first.
    probe.calls.push({op: "registerTool", name: "probe_a", again: true});
    pi.registerTool({
        name: "probe_a",
        description: "Probe A tool, second registration",
        parameters: {type: "object", properties: {}},
        promptSnippet: "Probe A snippet, second registration",
        promptGuidelines: ["Probe A guideline one, second registration"],
    });

    // Registered by ext-b as well: the cross-extension duplicate case.
    probe.calls.push({op: "registerTool", name: "shared_dup"});
    pi.registerTool({
        name: "shared_dup",
        description: "Shared duplicate, registered by ext-a",
        parameters: {type: "object", properties: {}},
    });

    // The pre-bind contract: Pi's runtime actions are throwing stubs until
    // bindCore replaces them. The raw error is recorded, never asserted here.
    probe.prebind = {};
    const probes = [
        ["getActiveTools", () => pi.getActiveTools()],
        ["getAllTools", () => pi.getAllTools()],
        ["setActiveTools", () => pi.setActiveTools(["read"])],
    ];
    for (const [op, call] of probes) {
        try {
            call();
            probe.prebind[op] = {threw: false};
        } catch (error) {
            probe.prebind[op] = {
                threw: true,
                name: error?.name ?? null,
                message: error?.message ?? String(error),
            };
        }
    }
}
