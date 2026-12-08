#!/usr/bin/env node
import assert from "node:assert/strict";
import { Normalizer } from "./lib/normalize.mjs";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const normalizer = new Normalizer();
normalizer.addPid("500");
assert.equal(normalizer.pid(500), "$PID");
assert.deepEqual(normalizer.value({ id: "depth-500", score: 500, text: "0.500", sha: "a500b" }),
  { id: "depth-500", score: 500, text: "0.500", sha: "a500b" }, "PID normalization preserves ordinary data");

const root = dirname(fileURLToPath(import.meta.url));
const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
const read = (name) => readFileSync(join(root, "references", name));
const json = (name) => JSON.parse(read(name));
const names = ["memory_reference.json", "sleep_time_reference.json", "host_reference.json", "index.json", "provenance.json"];
for (const name of names) {
  assert.equal(read(`${name}.sha256`).toString(), `${sha(read(name))}  ${name}\n`, `sidecar ${name}`);
}
const index = json("index.json");
const provenance = json("provenance.json");
for (const entry of [...index.files, ...provenance.references]) {
  assert.equal(sha(read(entry.name)), entry.sha256, `manifest hash ${entry.name}`);
  assert.equal(read(entry.name).length, entry.bytes, `manifest size ${entry.name}`);
}
for (const [name, hash] of Object.entries(provenance.harnessSourceSha256)) {
  assert.equal(sha(readFileSync(join(root, name))), hash, `harness hash ${name}`);
}
for (const [name, pin] of Object.entries(provenance.pluginSources)) {
  assert.equal(sha(readFileSync(join(root, "src", `${name}.ts`))), pin.pinSha256, `source pin ${name}`);
  assert.equal(pin.sha256, pin.pinSha256);
}
const references = names.slice(0, 3).map(json);
const cases = references.flatMap((doc) => doc.cases);
assert.equal(new Set(cases.map((c) => c.id)).size, cases.length, "unique IDs");
assert.equal(index.totals.cases, cases.length);
for (const group of index.groups) {
  assert.equal(cases.filter((c) => c.group === group.id).length, group.cases, `group ${group.id}`);
  assert(group.cases >= group.briefTarget, `planned count ${group.id}`);
}
for (const doc of references) {
  assert.equal(doc.caseCount, doc.cases.length);
  for (const [group, count] of Object.entries(doc.groupCounts)) assert.equal(doc.cases.filter((c) => c.group === group).length, count);
}
const observed = (id) => {
  const c = cases.find((c) => c.id === id);
  assert(c, `required observation ${id}`);
  return c.observed;
};
for (const id of ["link-from", "walk-from", "invalidate-from", "invalidate-to", "set_status-id"]) {
  const c = observed(`M4-${id}-zero-is-allowed`);
  assert.equal(c.threw, false);
  assert.equal(c.invocationCount, 1);
  assert.notEqual(c.isError, true);
}
assert.equal(observed("S1-schema-vs-pz-argument-corpus").schemaEqualsCorpus, true);
assert.equal(observed("M1-schema-vs-pz-argument-corpus").schemaEqualsCorpus, true);
assert.equal(observed("S5-alive-pid-no-spawn").spawnCalls.length, 0);
assert.equal(observed("S5-alive-pid-with-suffix-no-spawn").spawnCalls.length, 0);
for (const c of cases.filter((c) => c.group === "S5")) {
  assert.equal(c.observed.loadError, null, c.id);
  for (const call of c.observed.spawnCalls) {
    assert.deepEqual(call.args, ["daemon", "--interval-s", "3600"]);
    assert.deepEqual(call.options, { detached: true, stdio: "ignore", shell: false, windowsHide: true });
    assert.deepEqual(call.order, ["on:error", "unref"]);
  }
}
assert.equal(observed("S5-pid-file-rewritten").pidFileRewritten, true);
assert.equal(observed("S6-exit-1-whitespace-raw").details.stdout, " \r\n\t ");
assert.equal(observed("S6-exit-0-whitespace-stdout").text, "consolidate OK\n(no output)");
assert.equal(observed("S6-abort-mid-run").fixtureSignalledReady, true);
assert.equal(observed("H-returned-failure-stored-is-error-false").storedIsError, false);
assert.equal(observed("H-thrown-error-stored-is-error-true").storedIsError, true);
function verifyTree(tree) {
  assert(tree && typeof tree.type === "string");
  if (tree.type === "Container") {
    assert(tree.children.length > 0);
    for (const child of tree.children) verifyTree(child);
  } else {
    assert(Array.isArray(tree.lines));
    assert(tree.lines.every((line) => typeof line === "string"));
  }
}
for (const c of cases.filter((c) => c.group === "S8")) {
  assert.equal(c.observed.recordingPass.error, null, c.id);
  assert.equal(c.observed.realPass.error, null, c.id);
  verifyTree(c.observed.realPass.tree.width80);
  verifyTree(c.observed.realPass.tree.width120);
}
console.log(`Verified ${cases.length} observations, 5 documents and sidecars, source/harness hashes and behavioral invariants.`);
