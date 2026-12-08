// Synthetic Pi extension used only by the registry oracle.
//
// It registers tools under names that are also JavaScript prototype members,
// so the oracle can show that the observation and the normalisation keep such
// names as ordinary data. It performs no I/O, starts no process and reads no
// credential.
export default async function extD(pi) {
    const probe = {id: "ext-d", calls: []};
    const registry = (globalThis.__pz_ext_registry_probe ??= {});
    registry["ext-d"] = probe;
    probe.pi = pi;

    for (const name of ["__proto__", "constructor", "ünïcødé_tool"]) {
        probe.calls.push({op: "registerTool", name});
        pi.registerTool({
            name,
            description: `Probe D tool ${name}`,
            parameters: {type: "object", properties: {}},
            promptSnippet: `Probe D snippet ${name}`,
        });
    }
}
