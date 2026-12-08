// Node-only specification tests; live regeneration is run separately with --check.
import assert from "node:assert/strict";
import { test } from "node:test";
import { definitionsB, definitionsC } from "./suite.mjs";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { init, finish, writeFixture, workspace, sha, Clock } from "./runtime.mjs";
import { scriptInput, transport } from "./scripts.mjs";

const counts = (defs) => {
    const result = {};
    for (const def of defs) result[def.group] = (result[def.group] ?? 0) + 1;
    return result;
};
test("0b complete P inventory plus real-Agent tool disposition controls", () => {
    const defs = definitionsB();
    assert.deepEqual(counts(defs), { "P-FIN": 12, "P-EOF": 10, "P-TOOL": 8, "P-ERR": 10, "P-HTTP": 15, "P-NET": 7, "P-ABT": 6, "P-RETRY": 8, "P-HTTP-EDGE": 8, "B-LOOP": 8 });
    assert.equal(new Set(defs.map((d) => d.id)).size, 92);
});
test("0c real AgentSession inventory includes row16b and scripted compaction", () => {
    const defs = definitionsC();
    assert.deepEqual(counts(defs), { "S-BASIC": 9, "S-CLASS": 12, "S-STATE": 8, "S-PERSIST": 4 });
    assert.equal(new Set(defs.map((d) => d.id)).size, 33);
    assert.equal(defs.find((d) => d.id === "S-STATE-08").abortInTool, true);
    assert.equal(defs.find((d) => d.id === "S-CLASS-10").compaction.enabled, true);
});
test("recorded wireBody equals the actual bytes emitted by every gated Response", async () => {
    const mismatches = [];
    for (const def of [...definitionsB(), ...definitionsC()]) for (const spec of def.scripts.filter((s) => s.gate)) {
        const controller = new AbortController();
        const t = transport(spec, controller.signal, () => controller.abort());
        const response = await t.fetch("https://core06.invalid/v1/chat/completions", { signal: controller.signal });
        const reader = response.body.getReader();
        try {
            const first = await reader.read();
            assert.equal(first.done, false);
            const actual = new TextDecoder().decode(first.value);
            if (scriptInput(spec).wireBody !== actual) mismatches.push({ id: def.id, actualBytes: first.value.byteLength, recordedBytes: Buffer.byteLength(scriptInput(spec).wireBody) });
        } finally { await reader.cancel(); }
    }
    assert.deepEqual(mismatches, []);
});
test("the bounded clock propagates even a falsy driver rejection", async () => {
    const clock = new Clock();
    try { await assert.rejects(clock.run(Promise.reject(undefined), "falsy rejection control"), (reason) => reason === undefined); }
    finally { clock.close(); }
});
test("--check rejects fixture and provenance drift without rewriting references", () => {
    const file = join(workspace, "src/core/providers/core06b_provider_reference.json");
    const before = sha(readFileSync(file));
    const sidecarBefore = sha(readFileSync(`${file}.provenance.json`));
    const fixture = JSON.parse(readFileSync(file));
    const provenance = init();
    process.argv.push("--check");
    try {
        assert.throws(() => writeFixture("core06b_provider_reference.json", [], "deliberate fixture drift control"), /byte drift/);
        provenance.node = "deliberate provenance drift control";
        assert.throws(() => writeFixture("core06b_provider_reference.json", fixture.cases, fixture.scope), /provenance\.json: byte drift/);
        assert.equal(sha(readFileSync(file)), before);
        assert.equal(sha(readFileSync(`${file}.provenance.json`)), sidecarBefore);
    } finally { process.argv.pop(); finish(); }
});
