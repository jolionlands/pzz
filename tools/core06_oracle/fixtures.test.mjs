// Audit the committed observations, not a replacement for running each generator --check.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { workspace, sha, manifestHashes } from "./common.mjs";

const load = (name) => JSON.parse(readFileSync(join(workspace, "src/core/providers", name), "utf8"));
const turns = load("core06_turn_reference.json");
const providers = load("core06_provider_reference.json");
const find = (fixture, id) => {
    const found = fixture.cases.find((c) => c.id === id);
    assert(found, `missing ${id}`);
    return found;
};
const wire = (c, n = c.requests.length - 1) => c.requests[n].body.messages;
const lastAssistant = (c, action = 0) => c.stateAfterActions[action].filter((m) => m.role === "assistant").at(-1);

test("all fixture counts, identities, SHA-256s and provenance are self-consistent", () => {
    for (const name of ["turn", "provider", "vectors"]) {
        const file = `core06_${name}_reference.json`;
        const bytes = readFileSync(join(workspace, "src/core/providers", file));
        const fixture = JSON.parse(bytes);
        const provenance = load(`${file}.provenance.json`);
        assert.equal(fixture.schema, "core06-oracle-fixture-v1");
        assert.equal(fixture.caseCount, fixture.cases.length);
        assert.equal(new Set(fixture.cases.map((c) => c.id)).size, fixture.caseCount);
        const counts = {};
        for (const c of fixture.cases) counts[c.group] = (counts[c.group] ?? 0) + 1;
        assert.deepEqual(counts, fixture.counts);
        assert.deepEqual(provenance.counts, fixture.counts);
        assert.equal(provenance.caseCount, fixture.caseCount);
        assert.equal(provenance.fixture, file);
        assert.equal(provenance.fixtureSha256, sha(bytes));
        assert.equal(provenance.node, "v25.9.0");
        assert.equal(provenance.icu, "78.2");
        assert.equal(provenance.openai, "6.40.0");
        assert.deepEqual(provenance.packages, { "pi-ai": "0.85.1", "pi-agent-core": "0.85.1", "pi-coding-agent": "0.85.1" });
        assert.deepEqual(provenance.ownerDistManifestSha256, manifestHashes);
        assert(Object.keys(provenance.sourceSha256).length >= 14);
        for (const [source, digest] of Object.entries(provenance.sourceSha256)) {
            assert.match(digest, /^[0-9a-f]{64}$/);
            assert(!source.includes("/bundle/") && !source.includes(".."));
            assert.equal(sha(readFileSync(join(workspace, ".parity-notes/pi", source))), digest, source);
        }
    }
});

test("R: failed content remains in Agent state but never in subsequent wire bodies", () => {
    for (const c of turns.cases.filter((c) => c.group === "R-EXCL")) {
        const failed = c.stateAfterActions.flat().filter((m) => ["error", "aborted"].includes(m.stopReason));
        assert(failed.length > 0, c.id);
        assert.equal(c.toolExecutions.length, 0, c.id);
        const body = JSON.stringify(c.requests.at(-1).body);
        for (const sentinel of ["FAILED_PARTIAL", "ABORTED_PARTIAL", "FAILED_ONE", "FAILED_TWO", "FAILED_THINKING", "FAILED_TEXT", "call1"]) {
            assert(!body.includes(sentinel), `${c.id}: replayed ${sentinel}`);
        }
    }
    const error = find(turns, "R-EXCL-01");
    assert.equal(lastAssistant(error).stopReason, "error");
    assert.equal(lastAssistant(error).content[0].text, "FAILED_PARTIAL");
    assert.deepEqual(wire(error).map((m) => m.role), ["system", "user", "user"]);
    const abort = find(turns, "R-EXCL-02");
    assert.equal(lastAssistant(abort).stopReason, "aborted");
    assert.equal(lastAssistant(abort).errorMessage, "Request was aborted");
});

test("R: kept length, orphan synthesis, failed-message estimate and continue boundary", () => {
    const kept = find(turns, "R-KEEP-02");
    assert.equal(kept.toolExecutions.length, 0);
    assert.equal(lastAssistant(kept).stopReason, "stop");
    assert.deepEqual(wire(kept, 1).map((m) => m.role), ["system", "user", "assistant", "tool", "tool"]);
    for (const id of ["R-ORPHAN-01", "R-ORPHAN-02"]) {
        assert(wire(find(turns, id)).some((m) => m.role === "tool" && m.content === "No result provided"), id);
    }
    const estimates = [1, 2, 3, 4].map((i) => find(turns, `R-EST-0${i}`));
    assert.deepEqual(estimates.map((c) => c.streamCalls[0].estimate.tokens), [5701, 5701, 5701, 1201]);
    assert.deepEqual(estimates.map((c) => c.streamCalls[0].estimate.usageTokens), [1200, 1200, 1200, 1200]);
    assert.deepEqual(estimates.map((c) => c.requests[0].body.max_tokens ?? c.requests[0].body.max_completion_tokens), [203, 203, 203, 4096]);
    for (const c of estimates.slice(0, 3)) assert.deepEqual(wire(c), wire(estimates[3]));
    assert.equal(find(turns, "R-CONT-01").thrown, "Cannot continue from message role: assistant");
});

test("L: error/abort and length do not execute calls; thrown setup failures use Agent normalization", () => {
    for (const id of ["L-ERR-03", "L-ERR-06", "L-STOP-07", "L-STOP-08"]) assert.equal(find(turns, id).toolExecutions.length, 0, id);
    assert.equal(find(turns, "L-STOP-03").toolExecutions.length, 1);
    const calls = find(turns, "L-STOP-07").messages.filter((m) => m.role === "toolResult");
    assert.equal(calls.length, 2);
    for (const result of calls) {
        assert.equal(result.isError, true);
        assert.deepEqual(result.details, {});
        assert.equal(result.content[0].text, `Tool call "${result.toolName}" was not executed: the response hit the output token limit, so its arguments may be truncated. Re-issue the tool call with complete arguments.`);
    }
    const failure = find(turns, "L-ERR-09").messages.at(-1);
    assert.equal(failure.stopReason, "error");
    assert.deepEqual(failure.content, [{ type: "text", text: "" }]);
    assert.equal(find(turns, "L-ERR-10").messages.at(-1).stopReason, "aborted");
    for (const c of turns.cases.filter((c) => c.group.startsWith("L-"))) assert.equal(c.thrown, null, c.id);
});

test("L: sequential abort leaves an orphan; parallel prepared call gets Operation aborted", () => {
    const sequential = find(turns, "L-ABORT-TOOL-01");
    const parallel = find(turns, "L-ABORT-TOOL-02");
    assert.equal(sequential.toolExecutions.length, 1);
    assert.equal(parallel.toolExecutions.length, 1);
    assert.equal(sequential.messages.filter((m) => m.role === "toolResult").length, 1);
    const results = parallel.messages.filter((m) => m.role === "toolResult");
    assert.equal(results.length, 2);
    assert.equal(results[1].content[0].text, "Operation aborted");
    assert.equal(results[1].isError, true);
    for (const c of [sequential, parallel]) assert.equal(c.streamCalls[1].signalAborted, true);
});

test("F: installed classifier outputs cover regex misses, exclusions and JS edge semantics", () => {
    const vectors = load("core06_vectors_reference.json");
    const retry = vectors.cases.filter((c) => c.group === "F-RETRY");
    assert.equal(retry.filter((c) => c.output.isRetryableAssistantError).length, 45);
    for (const c of retry.filter((c) => ["match", "near-miss", "exclusion"].includes(c.variant))) assert.equal(c.output.isRetryableAssistantError, c.variant === "match", c.id);
    assert.deepEqual(retry.filter((c) => c.variant === "edge").map((c) => c.output.isRetryableAssistantError), [false, false, true, false, false, false, true, true, false, true]);
    assert.equal(find(vectors, "F-RETRY-097").input.message.errorMessage.length, 100000);
    const overflow = vectors.cases.filter((c) => c.group === "F-OVERFLOW");
    assert.equal(overflow.filter((c) => c.output.isContextOverflow).length, 30);
    assert.equal(overflow.filter((c) => c.output.isRecoverableLength).length, 1);
    for (const c of overflow.filter((c) => ["match", "near-miss", "exclusion"].includes(c.variant))) assert.equal(c.output.isContextOverflow, c.variant === "match", c.id);
    assert.equal(find(vectors, "F-OVERFLOW-055").output.isContextOverflow, false); // strict >
    assert.equal(find(vectors, "F-OVERFLOW-061").output.isContextOverflow, true); // >= 0.99
    assert.equal(find(vectors, "F-OVERFLOW-064").output.isContextOverflow, false); // nonzero output
});

test("P: truthy finish mapping and stopless classification are recorded, not inferred from DONE", () => {
    assert.deepEqual(providers.cases.filter((c) => c.group === "P-FIN").map((c) => c.output.message.stopReason), ["stop", "stop", "length", "toolUse", "toolUse", "error", "error", "error", "error", "length", "stop", "stop"]);
    for (const c of providers.cases.filter((c) => c.group === "P-EOF" && !c.input.model.compat)) {
        assert.equal(c.output.message.errorMessage, "Stream ended without finish_reason", c.id);
        assert.equal(c.output.retryable, true, c.id);
        assert.equal(c.output.message.stopReason, "error", c.id);
    }
    assert.deepEqual([8, 9, 10].map((i) => find(providers, `P-EOF-${String(i).padStart(2, "0")}`).output.message.stopReason), ["stop", "toolUse", "stop"]);
    assert.equal(find(providers, "P-FIN-06").output.retryable, false);
    assert.equal(find(providers, "P-FIN-07").output.retryable, true);
    assert.equal(find(providers, "P-FIN-08").output.retryable, false);
    const usage = find(providers, "P-FIN-12").output.message.usage;
    assert.equal(usage.input, 17);
    assert.equal(usage.output, 3);
    for (const c of providers.cases) assert.equal(c.output.fetchCalls, 1, c.id);
});
