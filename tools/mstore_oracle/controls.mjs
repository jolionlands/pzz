#!/usr/bin/env node
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { cpSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

const root = dirname(fileURLToPath(import.meta.url));
const repo = resolve(root, "../..");
const scratch = join(root, ".scratch", "negative-controls");
assert(resolve(scratch).startsWith(resolve(root, ".scratch") + sep));
const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
const run = (args) => spawnSync(process.execPath, [join(root, "run.mjs"), ...args], {
  cwd: repo, stdio: ["ignore", "pipe", "pipe"], encoding: "utf8", timeout: 60000,
});
const source = join(root, "src", "memory.ts");
const original = readFileSync(source);
const receipt = { originalSourceSha256: sha(original) };
try {
  mkdirSync(scratch, { recursive: true });
  cpSync(join(root, "references"), scratch, { recursive: true });
  const target = join(scratch, "memory_reference.json");
  const doc = JSON.parse(readFileSync(target, "utf8"));
  doc.cases[0].observed.negativeControlMutation = true;
  writeFileSync(target, `${JSON.stringify(doc, null, 2)}\n`);
  const changedReference = run(["--check", "--out", scratch]);
  assert.equal(changedReference.error, undefined);
  assert.equal(changedReference.status, 1, changedReference.stderr);
  assert(changedReference.stderr.includes("reference mismatch:") && changedReference.stderr.includes("memory_reference.json"));
  receipt.changedReference = { exit: changedReference.status, rejected: true };
  assert.equal(existsSync(join(root, ".sandbox")), false, "failed check cleaned sandbox");

  writeFileSync(source, Buffer.concat([original, Buffer.from("\n// negative pin control\n")]));
  const changedSource = run(["--check"]);
  assert.equal(changedSource.error, undefined);
  assert.equal(changedSource.status, 2, changedSource.stderr);
  assert(changedSource.stderr.includes("memory source hash mismatch"));
  receipt.changedSource = { exit: changedSource.status, rejected: true };
} finally {
  writeFileSync(source, original);
  assert.equal(sha(readFileSync(source)), sha(original), "source restored byte-exact");
  rmSync(scratch, { recursive: true, force: true });
}
receipt.restoredSourceSha256 = sha(readFileSync(source));
receipt.sandboxAbsent = !existsSync(join(root, ".sandbox"));
receipt.scratchRemoved = !existsSync(scratch);
console.log(JSON.stringify(receipt, null, 2));
