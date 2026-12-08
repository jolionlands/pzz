// .parity-notes/oracle/node tools/core06_oracle/bc/run.mjs [--b|--c] [--check]
import assert from "node:assert/strict";
import { init, finish, writeFixture } from "./runtime.mjs";
import { buildB, buildC } from "./suite.mjs";
assert(!(process.argv.includes("--b") && process.argv.includes("--c")), "choose --b, --c, or neither for both");
init();
try {
    if (!process.argv.includes("--c")) writeFixture("core06b_provider_reference.json", await buildB(), "P=76 (22 inherited increment-0 cases plus remaining 54); P-HTTP-EDGE=8; B-LOOP=8 real Agent/provider/transform cases. Scripted transport texts are not undici measurements.");
    if (!process.argv.includes("--b")) writeFixture("core06c_session_reference.json", await buildC(), "S=33 real createAgentSession/ModelRuntime/Agent/provider cases; mock setTimeout observes actual sleeps; in-memory SessionManager entries, not TUI or filesystem durability.");
} finally { finish(); }
