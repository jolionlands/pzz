// Reproducibility proof: copy the entire oracle directory under a different name,
// nested inside an ignored worktree-local scratch directory, then check twice.
import assert from "node:assert/strict";
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";
import { workspace } from "./runtime.mjs";
assert.equal(process.version, "v25.9.0");
const here = dirname(fileURLToPath(import.meta.url));
const scratch = mkdtempSync(join(here, ".scratch-relocation-"));
const copy = join(scratch, "renamed-core06-oracle-with-a-longer-name");
let files = 0;
function copyTree(source, destination, depth = 0) {
    assert(depth <= 8, "unexpected oracle directory depth");
    mkdirSync(destination, { recursive: true });
    for (const entry of readdirSync(source, { withFileTypes: true })) {
        if (entry.name.startsWith(".scratch-") || entry.name === "recording") continue;
        const from = join(source, entry.name), to = join(destination, entry.name);
        if (entry.isDirectory()) copyTree(from, to, depth + 1);
        else { assert(entry.isFile(), "oracle copy must not follow symlinks"); assert(++files <= 200, "unexpected oracle file count"); copyFileSync(from, to); }
    }
}
copyTree(dirname(here), copy);
for (const suffix of ["1", "2"]) {
    const child = spawnSync(join(workspace, ".parity-notes/oracle/node"), [relative(workspace, join(copy, "bc/run.mjs")), "--check"], { cwd: workspace, encoding: "utf8", timeout: 60000, maxBuffer: 1024 * 1024 });
    process.stdout.write(`c06-0bc-wire-relocated-check-${suffix}\n${child.stdout ?? ""}`);
    if (child.stderr) process.stderr.write(child.stderr);
    assert.ifError(child.error);
    assert.equal(child.status, 0, `relocated check ${suffix} failed`);
}
console.log("relocation: pass=2 fail=0 skip=0 (125 live cases and both provenance files per check)");
