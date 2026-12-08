// Run from the worktree: .parity-notes/oracle/node tools/core05b_oracle/oracle.mjs
// Pi 0.85.1, synthetic fixtures only. No model calls, subprocesses or real profile reads.
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, readFileSync, symlinkSync, existsSync } from "node:fs";
import { resolve, join, delimiter } from "node:path";
import { pathToFileURL } from "node:url";
import { EventEmitter } from "node:events";
import { PassThrough } from "node:stream";
import { homedir } from "node:os";

const root = resolve("tools/core05b_oracle");
const fixture = mkdtempSync(join(root, ".fixture-"));
const home = join(fixture, "home");
const userprofile = join(fixture, "userprofile");
const expectedHome = process.platform === "win32" ? userprofile : home;
const profile = join(fixture, "selected");
const cwd = join(fixture, "workspace");
for (const dir of [home, userprofile, profile, cwd]) mkdirSync(dir);
// Mutate the native environment map: replacing process.env leaves os.homedir() reading the old HOME.
for (const key of Object.keys(process.env)) delete process.env[key];
Object.assign(process.env, {
    HOME: home, USERPROFILE: userprofile, APPDATA: join(fixture, "appdata"),
    LOCALAPPDATA: join(fixture, "localappdata"), TEMP: fixture, TMP: fixture,
    PI_CODING_AGENT_DIR: profile, PI_OFFLINE: "1", PATH: "old-one" + delimiter + "old-two",
    OPENAI_API_KEY: "synthetic-secret", AI_AGENT: "other",
});
const pi = resolve(".parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent");
const load = (rel) => import(pathToFileURL(join(pi, "dist", rel)).href);
let passed = 0;
const check = async (name, fn) => { await fn(); passed++; console.log(`OK ${name}`); };
try {
    assert.equal(homedir(), expectedHome); // Distinct HOME/USERPROFILE; fail before any Pi file operation if isolation failed.
    const { setupCli } = await load("cli/setup.js");
    setupCli();
    const { getShellEnv } = await load("utils/shell.js");
    await check("c05b env inherits secrets, managed bin and markers", () => {
        const env = getShellEnv();
        assert.equal(env.OPENAI_API_KEY, "synthetic-secret");
        assert.equal(env.AI_AGENT, "pi");
        assert.equal(env.PI_CODING_AGENT, "true");
        assert.equal(env.PATH, [join(profile, "bin"), "old-one", "old-two"].join(delimiter));
        process.env.PATH = ["old-one", join(profile, "bin"), "old-two"].join(delimiter);
        assert.equal(getShellEnv().PATH, process.env.PATH); // exact existing entry is not moved
    });
    const { createReadToolDefinition } = await load("core/tools/read.js");
    const { createWriteToolDefinition } = await load("core/tools/write.js");
    const { createEditToolDefinition } = await load("core/tools/edit.js");
    const { createBashToolDefinition } = await load("core/tools/bash.js");
    const ctx = { cwd, model: { provider: "fixture", id: "fixture", input: ["text"] },
        sessionManager: { getSessionId: () => "fixture", getSessionFile: () => undefined } };
    const defs = [createReadToolDefinition(cwd), createWriteToolDefinition(cwd), createEditToolDefinition(cwd)];
    await check("c05b write read edit outside cwd", async () => {
        const path = "../outside.txt";
        const wrote = await defs[1].execute("write", { path, content: "alpha\n" }, undefined, undefined, ctx);
        assert.equal(wrote.content[0].text, "Successfully wrote to ../outside.txt");
        const read = await defs[0].execute("read", { path: resolve(cwd, path) }, undefined, undefined, ctx);
        assert.equal(read.content[0].text, "alpha\n");
        await defs[2].execute("edit", { path, edits: [{ oldText: "alpha", newText: "beta" }] }, undefined, undefined, ctx);
        assert.equal(readFileSync(resolve(cwd, path), "utf8"), "beta\n");
    });
    await check("c05b dangling directory target is not created", async () => {
        const target = join(fixture, "must-not-appear");
        symlinkSync(target, join(cwd, "dangling"), process.platform === "win32" ? "junction" : "dir");
        await assert.rejects(defs[1].execute("dangling", { path: "dangling/new/file.txt", content: "x" }, undefined, undefined, ctx), (err) => err.code === "ENOTDIR" || err.code === "ENOENT");
        assert.equal(existsSync(target), false);
    });
    await check("c05b tilde uses synthetic home", async () => {
        await defs[1].execute("home", { path: "~/home.txt", content: "home" }, undefined, undefined, ctx);
        assert.equal(readFileSync(join(expectedHome, "home.txt"), "utf8"), "home");
    });
    await check("c05b file abort texts", async () => {
        const args = [{ path: "unused" }, { path: "unused", content: "x" }, { path: "unused", edits: [{ oldText: "x", newText: "y" }] }];
        for (let i = 0; i < defs.length; i++) {
            await assert.rejects(defs[i].execute("abort", args[i], AbortSignal.abort(), undefined, ctx), { message: "Operation aborted" });
        }
    });
    await check("c05b null child exit is success and cwd is verbatim", async () => {
        const given = join(cwd, "alias") + "/../verbatim";
        const tool = createBashToolDefinition(cwd, { operations: { exec: async (_cmd, childCwd, { env }) => {
            assert.equal(childCwd, given);
            assert.equal(env.OPENAI_API_KEY, "synthetic-secret");
            assert.equal(env.AI_AGENT, "pi");
            return { exitCode: null };
        } } });
        const result = await tool.execute("null", { command: "unused" }, undefined, undefined, { ...ctx, cwd: given });
        assert.equal(result.content[0].text, "(no output)");
    });
    await check("c05b bash abort text", async () => {
        const tool = createBashToolDefinition(cwd, { operations: { exec: async (_cmd, _cwd, { onData }) => {
            onData(Buffer.from("partial\n"));
            throw new Error("aborted");
        } } });
        await assert.rejects(tool.execute("abort", { command: "unused" }, undefined, undefined, ctx), { message: "partial\n\n\nCommand aborted" });
    });
    const { waitForChildProcess } = await load("utils/child-process.js");
    await check("c05b idle grace rearms per chunk, destroys quiet pipes", async () => {
        const set = globalThis.setTimeout, clear = globalThis.clearTimeout;
        const timers = [];
        globalThis.setTimeout = (fn, ms) => { const timer = { fn, ms, active: true }; timers.push(timer); return timer; };
        globalThis.clearTimeout = (timer) => { timer.active = false; };
        try {
            const child = new EventEmitter();
            child.stdout = new PassThrough(); child.stderr = new PassThrough();
            const pending = waitForChildProcess(child);
            child.emit("exit", 7);
            child.stdout.emit("data", Buffer.from("a"));
            child.stderr.emit("data", Buffer.from("b"));
            assert.deepEqual(timers.map(({ ms, active }) => ({ ms, active })), [
                { ms: 100, active: false }, { ms: 100, active: false }, { ms: 100, active: true },
            ]);
            timers[2].fn();
            assert.equal(await pending, 7);
            assert.equal(child.stdout.destroyed && child.stderr.destroyed, true);
        } finally { globalThis.setTimeout = set; globalThis.clearTimeout = clear; }
    });
    await check("c05b both EOFs finalize without idle wait", async () => {
        const child = new EventEmitter();
        child.stdout = new PassThrough(); child.stderr = new PassThrough();
        const pending = waitForChildProcess(child);
        child.emit("exit", null); child.stdout.emit("end"); child.stderr.emit("end");
        assert.equal(await pending, null);
    });
    const { runPrintMode } = await load("modes/print-mode.js");
    await check("c05b print error aborted 1 and length 0", async () => {
        const error = console.error;
        const errors = [];
        console.error = (message) => errors.push(message);
        try {
            for (const [reason, code] of [["error", 1], ["aborted", 1], ["length", 0]]) {
                const session = { state: { messages: [{ role: "assistant", stopReason: reason, content: [] }] },
                    bindExtensions: async () => {}, subscribe: () => () => {}, prompt: async () => {} };
                const host = { session, setRebindSession: () => {}, dispose: async () => {} };
                assert.equal(await runPrintMode(host, { mode: "text", messages: [] }), code);
            }
            assert.deepEqual(errors, ["Request error", "Request aborted"]);
        } finally { console.error = error; }
    });
    console.log(`c05b oracle: ${passed} passed; 0 failed; Windows Git/home execution not covered on ${process.platform}`);
} finally {
    // Only the fresh synthetic fixture created by this script is removed.
    rmSync(fixture, { recursive: true });
}
