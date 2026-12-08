// Offline SW1 evidence. Run from the worktree root with:
// .parity-notes/oracle/node tools/sw1_depth_oracle/oracle.mjs
// No network, real profile, or session files; four bounded argument fixtures.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

const root = process.cwd();
const home = resolve(root, "tools/sw1_depth_oracle/synthetic-home");
process.env.HOME = home;
process.env.USERPROFILE = home;
process.env.PI_CODING_AGENT_DIR = resolve(home, ".pi/agent");
const packageRoot = resolve(root, ".parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent");
const source = resolve(packageRoot, "dist/core/session-manager.js");
const { SessionManager } = await import(pathToFileURL(source).href);
const pkg = JSON.parse(readFileSync(resolve(packageRoot, "package.json"), "utf8"));
assert.equal(pkg.version, "0.85.1");
assert.equal(process.version, "v25.9.0");

const cases = [];
for (const depth of [60, 61, 300, 100000]) {
    const raw = '{"x":'.repeat(depth) + '0' + '}'.repeat(depth);
    const args = JSON.parse(raw);
    const session = SessionManager.inMemory(root);
    session.appendMessage({
        role: "assistant", content: [{ type: "toolCall", id: "call", name: "bash", arguments: args }],
        api: "synthetic", provider: "synthetic", model: "synthetic", stopReason: "toolUse", timestamp: 0,
    });
    const entry = session.getEntries()[0];
    const stored = entry.message.content[0].arguments;
    assert.equal(stored, args); // No clone, string fallback, or depth rejection.
    let cursor = stored;
    for (let i = 0; i < depth; ++i) cursor = cursor.x;
    assert.equal(cursor, 0);
    let serialized;
    try {
        const encoded = JSON.stringify(entry); // The operation used by _persist.
        const decoded = JSON.parse(encoded).message.content[0].arguments;
        let leaf = decoded;
        for (let i = 0; i < depth; ++i) leaf = leaf.x;
        assert.equal(leaf, 0);
        serialized = "object";
    } catch (error) {
        if (!(error instanceof RangeError)) throw error;
        serialized = `${error.name}: ${error.message}`;
    }
    cases.push({ depth, stored: typeof stored, serialized });
}
console.log(JSON.stringify({
    node: process.version, pi: pkg.version,
    sessionManagerSha256: createHash("sha256").update(readFileSync(source)).digest("hex"),
    cases,
}, null, 2));
