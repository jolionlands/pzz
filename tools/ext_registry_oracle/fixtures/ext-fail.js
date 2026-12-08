// Synthetic Pi extension used only by the registry oracle.
//
// Its factory throws, so the real loader's failure path is exercised and the
// raw error text is recorded. It performs no I/O, starts no process and reads
// no credential.
export default async function extFail(pi) {
    const registry = (globalThis.__pz_ext_registry_probe ??= {});
    registry["ext-fail"] = {id: "ext-fail", calls: [], pi};
    throw new Error("synthetic extension failure");
}
