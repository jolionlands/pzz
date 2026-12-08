// Pi builtin tool execution oracle for CORE B (evidence only): read, write, edit, bash.
//
// Derived from request-diff-r1/oracle/tools_exec_oracle.mjs (40 cases). Three changes:
//  1. The oracle's fake model had no `input` list, so every `read` that reached the image
//     note threw "Cannot read properties of undefined (reading 'includes')" (14 of the 16 read
//     cases recorded that TypeError, not what Pi returns). The context model now carries
//     input ["text","image"], as every real Pi model does.
//  2. Paths are normalized in the MSYS form too (`pwd` in Git Bash prints /c/...).
//  3. `extra` holds cases the 40 do not cover but pz implements: tool-argument preparation,
//     fuzzy matching, diff gaps, absolute and MSYS paths, wide output, stderr order, timeouts.
//
// It runs the installed tool definitions' execute() over small fixtures and records what the
// model receives: content (images as sha256+length), details, isError. A thrown error becomes
// {content:[{type:"text",text:message}], details:{}} as in pi-agent-core createErrorToolResult.
//
// usage: node exec_oracle.mjs <pi package root> <fresh fixture root> <out.json>
// Run with synthetic HOME, USERPROFILE, APPDATA, TEMP, TMP and PI_CODING_AGENT_DIR (no Pi profile is read).
import { writeFileSync, mkdirSync, readFileSync, existsSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
import { join, dirname } from "node:path";
import { tmpdir } from "node:os";

const [root, fixtureRoot, out] = process.argv.slice(2);
if (existsSync(fixtureRoot)) throw new Error(`fixture root exists: ${fixtureRoot}`);
const dist = join(root, "dist/core");
const toolsMod = await import(pathToFileURL(join(dist, "tools/index.js")).href);
const { validateToolArguments } = await import(pathToFileURL(join(root, "node_modules/@earendil-works/pi-ai/dist/index.js")).href);
const sha = (b) => createHash("sha256").update(b).digest("hex");
const cwd = join(fixtureRoot, "proj");
mkdirSync(cwd, { recursive: true });
const defs = toolsMod.createAllToolDefinitions(cwd);
const byName = new Map((Array.isArray(defs) ? defs : Object.values(defs)).map((d) => [d.name, d]));
let setupLog = null;
const put = (rel, data) => {
    const p = join(cwd, rel);
    mkdirSync(dirname(p), { recursive: true });
    writeFileSync(p, data);
    if (setupLog) setupLog.push({ path: rel, base64: Buffer.from(data).toString("base64") });
};
const png1x1 = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==", "base64");
const gif1x1 = Buffer.from("R0lGODlhAQABAIAAAP///wAAACH5BAEAAAAALAAAAAABAAEAAAICRAEAOw==", "base64");

const fwd = (s) => s.replace(/\\/g, "/");
const msys = (s) => "/" + s[0].toLowerCase() + fwd(s.slice(2));
const norm = (s) => typeof s === "string"
    ? s.split(cwd).join("$CWD").split(fwd(cwd)).join("$CWD").split(msys(cwd)).join("$CWD")
        .split(tmpdir()).join("$TMP").split(fwd(tmpdir())).join("$TMP")
    : s;
function normDeep(v) {
    if (typeof v === "string") return norm(v);
    if (Array.isArray(v)) return v.map(normDeep);
    if (v && typeof v === "object") return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, normDeep(x)]));
    return v;
}
// Placeholders in recorded arguments: $CWD is the Windows path of the fixture, $CWDMSYS its Git Bash form.
function sub(v) {
    if (typeof v === "string") return v.split("$CWDMSYS").join(msys(cwd)).split("$CWD").join(cwd);
    if (Array.isArray(v)) return v.map(sub);
    if (v && typeof v === "object") return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, sub(x)]));
    return v;
}
function content(blocks) {
    return (blocks ?? []).map((b) => b.type === "image" ? { type: "image", mimeType: b.mimeType, sha256: sha(Buffer.from(b.data, "base64")), bytes: Buffer.from(b.data, "base64").length } : normDeep(b));
}

const baseCtx = () => ({ cwd, sessionManager: { getSessionId: () => "oracle-session", getSessionFile: () => undefined }, model: { provider: "oracle-provider", id: "oracle-model", input: ["text", "image"] }, thinkingLevel: "high" });
const cases = [];
const extra = [];
async function runInto(into, name, tool, args, setup, ctxOver) {
    setupLog = [];
    if (setup) setup();
    const setupRec = setupLog;
    setupLog = null;
    const def = byName.get(tool);
    const real = sub(args);
    let input = real;
    let prepared = null;
    const ctx = { ...baseCtx(), ...(ctxOver ?? {}) };
    let result;
    try {
        // pi-agent-core prepareToolCall: prepareArguments, then validateToolArguments, then execute.
        if (def.prepareArguments) { input = def.prepareArguments(real); prepared = normDeep(input); }
        input = validateToolArguments(def, { type: "toolCall", id: `call-${name}`, name: tool, arguments: input });
        const r = await def.execute(`call-${name}`, input, undefined, () => {}, ctx);
        result = { content: content(r.content), details: normDeep(r.details ?? null), isError: false };
    } catch (e) {
        result = { content: [{ type: "text", text: norm(e instanceof Error ? e.message : String(e)) }], details: {}, isError: true };
    }
    const after = {};
    for (const rel of (args.__inspect ?? [])) {
        const p = join(cwd, rel);
        after[rel] = existsSync(p) ? readFileSync(p).toString("base64") : null;
    }
    const rec = { name, tool, args: normDeep(args), setup: setupRec, prepared, result, after };
    if (ctxOver) rec.ctx = { model: ctxOver.model ?? null, sessionFile: ctxOver.sessionManager ? ctxOver.sessionManager.getSessionFile() : null, thinkingLevel: ctxOver.thinkingLevel ?? null };
    into.push(rec);
}
const run = (...a) => runInto(cases, ...a);
const xrun = (...a) => runInto(extra, ...a);

const lines = (n, f = (i) => `line ${i + 1}`) => Array.from({ length: n }, (_, i) => f(i)).join("\n") + "\n";

// ---- the original 40 (same names, same order) ----
// read
await run("read-small", "read", { path: "r1/a.txt" }, () => put("r1/a.txt", "a\nb\nc\n"));
await run("read-offset-limit", "read", { path: "r2/a.txt", offset: 2, limit: 1 }, () => put("r2/a.txt", "a\nb\nc\n"));
await run("read-offset-past-end", "read", { path: "r3/a.txt", offset: 10 }, () => put("r3/a.txt", "a\nb\nc\n"));
await run("read-many-lines", "read", { path: "r4/a.txt" }, () => put("r4/a.txt", lines(2500)));
await run("read-many-lines-offset", "read", { path: "r4/a.txt", offset: 2001 });
await run("read-many-bytes", "read", { path: "r5/a.txt" }, () => put("r5/a.txt", lines(1000, (i) => `${i}:` + "x".repeat(96))));
await run("read-huge-line", "read", { path: "r6/a.txt" }, () => put("r6/a.txt", "y".repeat(60000) + "\nnext\n"));
await run("read-missing", "read", { path: "r7/none.txt" });
await run("read-directory", "read", { path: "r8" }, () => put("r8/x.txt", "x"));
await run("read-crlf", "read", { path: "r9/a.txt" }, () => put("r9/a.txt", "a\r\nb\r\n"));
await run("read-bom", "read", { path: "r10/a.txt" }, () => put("r10/a.txt", "﻿bom text\n"));
await run("read-empty", "read", { path: "r11/a.txt" }, () => put("r11/a.txt", ""));
await run("read-png", "read", { path: "r12/p.png" }, () => put("r12/p.png", png1x1));
await run("read-invalid-utf8", "read", { path: "r13/a.bin" }, () => put("r13/a.bin", Buffer.from([0x61, 0xff, 0xfe, 0x62, 0x0a])));
await run("read-no-trailing-newline", "read", { path: "r14/a.txt" }, () => put("r14/a.txt", "a\nb"));
await run("read-limit-zero-lines", "read", { path: "r15/a.txt", limit: 2 }, () => put("r15/a.txt", lines(5)));
// write
await run("write-new-nested", "write", { path: "w1/deep/new.txt", content: "hello\n", __inspect: ["w1/deep/new.txt"] });
await run("write-overwrite", "write", { path: "w2/a.txt", content: "new", __inspect: ["w2/a.txt"] }, () => put("w2/a.txt", "old content\n"));
await run("write-crlf", "write", { path: "w3/a.txt", content: "a\r\nb\r\n", __inspect: ["w3/a.txt"] });
await run("write-empty", "write", { path: "w4/a.txt", content: "", __inspect: ["w4/a.txt"] });
// edit
const e = (rel, data) => () => put(rel, data);
await run("edit-single", "edit", { path: "e1/a.txt", edits: [{ oldText: "beta", newText: "BETA" }], __inspect: ["e1/a.txt"] }, e("e1/a.txt", "alpha\nbeta\ngamma\n"));
await run("edit-two", "edit", { path: "e2/a.txt", edits: [{ oldText: "alpha", newText: "A" }, { oldText: "gamma", newText: "G" }], __inspect: ["e2/a.txt"] }, e("e2/a.txt", "alpha\nbeta\ngamma\n"));
await run("edit-not-found", "edit", { path: "e3/a.txt", edits: [{ oldText: "delta", newText: "D" }], __inspect: ["e3/a.txt"] }, e("e3/a.txt", "alpha\nbeta\n"));
await run("edit-ambiguous", "edit", { path: "e4/a.txt", edits: [{ oldText: "x", newText: "y" }], __inspect: ["e4/a.txt"] }, e("e4/a.txt", "x\nx\n"));
await run("edit-overlap", "edit", { path: "e5/a.txt", edits: [{ oldText: "alpha\nbeta", newText: "1" }, { oldText: "beta\ngamma", newText: "2" }], __inspect: ["e5/a.txt"] }, e("e5/a.txt", "alpha\nbeta\ngamma\n"));
await run("edit-crlf-file", "edit", { path: "e6/a.txt", edits: [{ oldText: "alpha\nbeta", newText: "one\ntwo" }], __inspect: ["e6/a.txt"] }, e("e6/a.txt", "alpha\r\nbeta\r\ngamma\r\n"));
await run("edit-bom-file", "edit", { path: "e7/a.txt", edits: [{ oldText: "beta", newText: "B" }], __inspect: ["e7/a.txt"] }, e("e7/a.txt", "﻿alpha\nbeta\n"));
await run("edit-fuzzy-trailing-space", "edit", { path: "e8/a.txt", edits: [{ oldText: "alpha\nbeta", newText: "X" }], __inspect: ["e8/a.txt"] }, e("e8/a.txt", "alpha  \nbeta\ngamma\n"));
await run("edit-legacy-args", "edit", { path: "e9/a.txt", oldText: "beta", newText: "LEGACY", __inspect: ["e9/a.txt"] }, e("e9/a.txt", "alpha\nbeta\n"));
await run("edit-missing-file", "edit", { path: "e10/none.txt", edits: [{ oldText: "a", newText: "b" }] });
await run("edit-no-change", "edit", { path: "e11/a.txt", edits: [{ oldText: "beta", newText: "beta" }], __inspect: ["e11/a.txt"] }, e("e11/a.txt", "alpha\nbeta\n"));
await run("edit-empty-old", "edit", { path: "e12/a.txt", edits: [{ oldText: "", newText: "x" }], __inspect: ["e12/a.txt"] }, e("e12/a.txt", "alpha\n"));
// bash (tiny commands only)
await run("bash-echo", "bash", { command: "echo hello" });
await run("bash-exit-stderr", "bash", { command: "echo out; echo err 1>&2; exit 3" });
await run("bash-many-lines", "bash", { command: "seq 1 3000" });
await run("bash-timeout", "bash", { command: "sleep 3; echo late", timeout: 1 });
await run("bash-pwd", "bash", { command: "pwd" });
await run("bash-unknown-command", "bash", { command: "definitely-not-a-command-xyz" });
await run("bash-empty-output", "bash", { command: "true" });
await run("bash-pi-env", "bash", { command: "echo $PI_SESSION_ID $PI_PROVIDER $PI_MODEL $PI_REASONING_LEVEL ${PI_SESSION_FILE-unset}" });

// ---- extra cases ----
// read
await xrun("x-read-offset-zero", "read", { path: "xr1/a.txt", offset: 0 }, () => put("xr1/a.txt", "a\nb\nc\n"));
await xrun("x-read-offset-negative", "read", { path: "xr1/a.txt", offset: -3 });
await xrun("x-read-limit-zero", "read", { path: "xr1/a.txt", limit: 0 });
await xrun("x-read-fractional", "read", { path: "xr1/a.txt", offset: 2.5, limit: 1 });
await xrun("x-read-limit-over-end", "read", { path: "xr1/a.txt", offset: 2, limit: 99 });
await xrun("x-read-at-prefix", "read", { path: "@xr1/a.txt" });
await xrun("x-read-abs", "read", { path: "$CWD/xr1/a.txt" });
await xrun("x-read-msys-abs", "read", { path: "$CWDMSYS/xr1/a.txt" });
await xrun("x-read-dotdot", "read", { path: "xr1/../xr1//a.txt" });
await xrun("x-read-missing-dotdot", "read", { path: "xr2/../xr2/sub//none.txt" });
await xrun("x-read-missing-parent-is-file", "read", { path: "xr1/a.txt/none.txt" });
await xrun("x-read-png-nonvision", "read", { path: "xr3/p.png" }, () => put("xr3/p.png", png1x1), { model: { provider: "oracle-provider", id: "oracle-model", input: ["text"] } });
await xrun("x-read-gif", "read", { path: "xr3/g.gif" }, () => put("xr3/g.gif", gif1x1));
await xrun("x-read-fake-png", "read", { path: "xr3/fake.png" }, () => put("xr3/fake.png", "not an image\n"));
await xrun("x-read-image-by-content", "read", { path: "xr3/p.txt" }, () => put("xr3/p.txt", png1x1));
await xrun("x-read-bytes-offset", "read", { path: "xr4/a.txt", offset: 11 }, () => put("xr4/a.txt", lines(1000, (i) => `${i}:` + "x".repeat(96))));
await xrun("x-read-limit-truncated", "read", { path: "xr5/a.txt", limit: 2200 }, () => put("xr5/a.txt", lines(2500)));
await xrun("x-read-huge-line-offset", "read", { path: "xr6/a.txt", offset: 2 }, () => put("xr6/a.txt", "a\n" + "y".repeat(60000) + "\nnext\n"));
await xrun("x-read-utf8", "read", { path: "xr7/a.txt" }, () => put("xr7/a.txt", "h\u00e9llo w\u00f6rld\n\u65e5\u672c\u8a9e\n\ud83d\ude00 end\n"));
await xrun("x-read-lone-cr", "read", { path: "xr8/a.txt" }, () => put("xr8/a.txt", "a\rb\n"));
await xrun("x-read-nul", "read", { path: "xr8/n.txt" }, () => put("xr8/n.txt", Buffer.from([0x61, 0x00, 0x62, 0x0a])));
await xrun("x-read-truncated-utf8-tail", "read", { path: "xr9/a.bin" }, () => put("xr9/a.bin", Buffer.from([0x61, 0xe6, 0x97, 0x0a])));
await xrun("x-read-only-newline", "read", { path: "xr9/nl.txt" }, () => put("xr9/nl.txt", "\n"));
// write
await xrun("x-write-abs", "write", { path: "$CWD/xw1/a.txt", content: "abs\n", __inspect: ["xw1/a.txt"] });
await xrun("x-write-unicode", "write", { path: "xw2/a.txt", content: "h\u00e9llo\n\u65e5\u672c\n\ud83d\ude00", __inspect: ["xw2/a.txt"] });
await xrun("x-write-onto-directory", "write", { path: "xw3", content: "x", __inspect: [] }, () => put("xw3/keep.txt", "k"));
await xrun("x-write-parent-is-file", "write", { path: "xw4/f.txt/x.txt", content: "x", __inspect: [] }, () => put("xw4/f.txt", "f"));
await xrun("x-write-dotdot", "write", { path: "xw5/sub/../a.txt", content: "dd\n", __inspect: ["xw5/a.txt"] });
await xrun("x-write-msys", "write", { path: "$CWDMSYS/xw6/a.txt", content: "m\n", __inspect: ["xw6/a.txt"] });
// edit
const ed = (rel, data) => () => put(rel, data);
await xrun("x-edit-string-edits", "edit", { path: "xe1/a.txt", edits: JSON.stringify([{ oldText: "beta", newText: "B" }, { oldText: "gamma", newText: "G" }]), __inspect: ["xe1/a.txt"] }, ed("xe1/a.txt", "alpha\nbeta\ngamma\n"));
await xrun("x-edit-single-object", "edit", { path: "xe2/a.txt", edits: { oldText: "beta", newText: "B" }, __inspect: ["xe2/a.txt"] }, ed("xe2/a.txt", "alpha\nbeta\ngamma\n"));
await xrun("x-edit-string-single-object", "edit", { path: "xe3/a.txt", edits: JSON.stringify({ oldText: "beta", newText: "B" }), __inspect: ["xe3/a.txt"] }, ed("xe3/a.txt", "alpha\nbeta\ngamma\n"));
await xrun("x-edit-legacy-plus-edits", "edit", { path: "xe4/a.txt", edits: [{ oldText: "alpha", newText: "A" }], oldText: "gamma", newText: "G", __inspect: ["xe4/a.txt"] }, ed("xe4/a.txt", "alpha\nbeta\ngamma\n"));
await xrun("x-edit-empty-edits", "edit", { path: "xe5/a.txt", edits: [], __inspect: ["xe5/a.txt"] }, ed("xe5/a.txt", "alpha\n"));
await xrun("x-edit-multi-not-found", "edit", { path: "xe6/a.txt", edits: [{ oldText: "alpha", newText: "A" }, { oldText: "delta", newText: "D" }], __inspect: ["xe6/a.txt"] }, ed("xe6/a.txt", "alpha\nbeta\n"));
await xrun("x-edit-multi-ambiguous", "edit", { path: "xe7/a.txt", edits: [{ oldText: "beta", newText: "B" }, { oldText: "x", newText: "y" }], __inspect: ["xe7/a.txt"] }, ed("xe7/a.txt", "x\nbeta\nx\n"));
await xrun("x-edit-multi-empty-old", "edit", { path: "xe8/a.txt", edits: [{ oldText: "alpha", newText: "A" }, { oldText: "", newText: "z" }], __inspect: ["xe8/a.txt"] }, ed("xe8/a.txt", "alpha\nbeta\n"));
await xrun("x-edit-multi-no-change", "edit", { path: "xe9/a.txt", edits: [{ oldText: "alpha", newText: "alpha" }, { oldText: "beta", newText: "beta" }], __inspect: ["xe9/a.txt"] }, ed("xe9/a.txt", "alpha\nbeta\n"));
await xrun("x-edit-fuzzy-quotes", "edit", { path: "xe10/a.txt", edits: [{ oldText: "say \"hi\" it's", newText: "SAID" }], __inspect: ["xe10/a.txt"] }, ed("xe10/a.txt", "keep  \nsay \u201chi\u201d it\u2019s\t\nkeep  \n"));
await xrun("x-edit-fuzzy-dash-nbsp", "edit", { path: "xe11/a.txt", edits: [{ oldText: "a - b c", newText: "X" }], __inspect: ["xe11/a.txt"] }, ed("xe11/a.txt", "a \u2013 b\u00a0c\nz\n"));
await xrun("x-edit-fuzzy-two-edits", "edit", { path: "xe12/a.txt", edits: [{ oldText: "one", newText: "1" }, { oldText: "three", newText: "3" }], __inspect: ["xe12/a.txt"] }, ed("xe12/a.txt", "one  \ntwo\nthree\t\nfour  \n"));
await xrun("x-edit-fuzzy-nfkc", "edit", { path: "xe13/a.txt", edits: [{ oldText: "ABC", newText: "x" }], __inspect: ["xe13/a.txt"] }, ed("xe13/a.txt", "\uff21\uff22\uff23\nrest\n"));
await xrun("x-edit-crlf-mixed", "edit", { path: "xe14/a.txt", edits: [{ oldText: "two", newText: "2" }], __inspect: ["xe14/a.txt"] }, ed("xe14/a.txt", "one\r\ntwo\nthree\r\n"));
await xrun("x-edit-lf-then-crlf", "edit", { path: "xe15/a.txt", edits: [{ oldText: "two", newText: "2" }], __inspect: ["xe15/a.txt"] }, ed("xe15/a.txt", "one\ntwo\r\nthree\r\n"));
await xrun("x-edit-lone-cr", "edit", { path: "xe16/a.txt", edits: [{ oldText: "b", newText: "B" }], __inspect: ["xe16/a.txt"] }, ed("xe16/a.txt", "a\rb\rc\n"));
await xrun("x-edit-no-trailing-newline", "edit", { path: "xe17/a.txt", edits: [{ oldText: "beta", newText: "BETA" }], __inspect: ["xe17/a.txt"] }, ed("xe17/a.txt", "alpha\nbeta"));
await xrun("x-edit-add-trailing-newline", "edit", { path: "xe18/a.txt", edits: [{ oldText: "beta", newText: "beta\n" }], __inspect: ["xe18/a.txt"] }, ed("xe18/a.txt", "alpha\nbeta"));
await xrun("x-edit-gap", "edit", { path: "xe19/a.txt", edits: [{ oldText: "line 3\n", newText: "THREE\n" }, { oldText: "line 30\n", newText: "THIRTY\n" }], __inspect: ["xe19/a.txt"] }, ed("xe19/a.txt", lines(40)));
await xrun("x-edit-gap-8", "edit", { path: "xe20/a.txt", edits: [{ oldText: "line 3\n", newText: "THREE\n" }, { oldText: "line 12\n", newText: "TWELVE\n" }], __inspect: ["xe20/a.txt"] }, ed("xe20/a.txt", lines(20)));
await xrun("x-edit-gap-9", "edit", { path: "xe21/a.txt", edits: [{ oldText: "line 3\n", newText: "THREE\n" }, { oldText: "line 13\n", newText: "THIRTEEN\n" }], __inspect: ["xe21/a.txt"] }, ed("xe21/a.txt", lines(20)));
await xrun("x-edit-gap-10", "edit", { path: "xe22/a.txt", edits: [{ oldText: "line 3\n", newText: "THREE\n" }, { oldText: "line 14\n", newText: "FOURTEEN\n" }], __inspect: ["xe22/a.txt"] }, ed("xe22/a.txt", lines(20)));
await xrun("x-edit-first-line", "edit", { path: "xe23/a.txt", edits: [{ oldText: "line 1\n", newText: "ONE\n" }], __inspect: ["xe23/a.txt"] }, ed("xe23/a.txt", lines(30)));
await xrun("x-edit-last-line", "edit", { path: "xe24/a.txt", edits: [{ oldText: "line 30\n", newText: "LAST\n" }], __inspect: ["xe24/a.txt"] }, ed("xe24/a.txt", lines(30)));
await xrun("x-edit-delete-lines", "edit", { path: "xe25/a.txt", edits: [{ oldText: "line 5\nline 6\nline 7\n", newText: "" }], __inspect: ["xe25/a.txt"] }, ed("xe25/a.txt", lines(12)));
await xrun("x-edit-insert-lines", "edit", { path: "xe26/a.txt", edits: [{ oldText: "line 2\n", newText: "line 2\nnew a\nnew b\nnew c\n" }], __inspect: ["xe26/a.txt"] }, ed("xe26/a.txt", lines(6)));
await xrun("x-edit-width-3", "edit", { path: "xe27/a.txt", edits: [{ oldText: "line 60\n", newText: "SIXTY\n" }], __inspect: ["xe27/a.txt"] }, ed("xe27/a.txt", lines(120)));
await xrun("x-edit-whole-file", "edit", { path: "xe28/a.txt", edits: [{ oldText: "alpha\nbeta\n", newText: "x\ny\nz\n" }], __inspect: ["xe28/a.txt"] }, ed("xe28/a.txt", "alpha\nbeta\n"));
await xrun("x-edit-repeated-lines", "edit", { path: "xe29/a.txt", edits: [{ oldText: "b\nb\nc", newText: "b\nX\nc" }], __inspect: ["xe29/a.txt"] }, ed("xe29/a.txt", "a\nb\nb\nb\nc\nb\nb\n"));
await xrun("x-edit-directory", "edit", { path: "xe30", edits: [{ oldText: "a", newText: "b" }] }, ed("xe30/keep.txt", "k"));
await xrun("x-edit-empty-file", "edit", { path: "xe31/a.txt", edits: [{ oldText: "x", newText: "y" }], __inspect: ["xe31/a.txt"] }, ed("xe31/a.txt", ""));
await xrun("x-edit-emoji", "edit", { path: "xe32/a.txt", edits: [{ oldText: "\ud83d\ude00 end", newText: "\ud83d\ude00 END" }], __inspect: ["xe32/a.txt"] }, ed("xe32/a.txt", "start\n\ud83d\ude00 end\nfin\n"));
await xrun("x-edit-bom-crlf", "edit", { path: "xe33/a.txt", edits: [{ oldText: "beta", newText: "B" }], __inspect: ["xe33/a.txt"] }, ed("xe33/a.txt", "\ufeffalpha\r\nbeta\r\n"));
await xrun("x-edit-abs-path", "edit", { path: "$CWD/xe34/a.txt", edits: [{ oldText: "beta", newText: "B" }], __inspect: ["xe34/a.txt"] }, ed("xe34/a.txt", "alpha\nbeta\n"));
await xrun("x-edit-missing-abs", "edit", { path: "$CWD/xe35/none.txt", edits: [{ oldText: "a", newText: "b" }] });
await xrun("x-edit-crlf-oldtext", "edit", { path: "xe36/a.txt", edits: [{ oldText: "alpha\r\nbeta", newText: "one\r\ntwo" }], __inspect: ["xe36/a.txt"] }, ed("xe36/a.txt", "alpha\nbeta\n"));
await xrun("x-edit-invalid-utf8", "edit", { path: "xe37/a.bin", edits: [{ oldText: "b", newText: "B" }], __inspect: ["xe37/a.bin"] }, () => put("xe37/a.bin", Buffer.from([0x61, 0xff, 0x0a, 0x62, 0x0a])));
await xrun("x-edit-unicode-spaces-old", "edit", { path: "xe38/a.txt", edits: [{ oldText: "a\u00a0b", newText: "X" }], __inspect: ["xe38/a.txt"] }, ed("xe38/a.txt", "a\u2002b\n"));
// bash (tiny commands only)
await xrun("x-bash-order", "bash", { command: "echo a; echo b 1>&2; echo c" });
await xrun("x-bash-stderr-first", "bash", { command: "echo e 1>&2; echo o" });
await xrun("x-bash-no-newline", "bash", { command: "printf abc" });
await xrun("x-bash-crlf", "bash", { command: "printf 'a\\r\\nb\\r\\n'" });
await xrun("x-bash-invalid-utf8", "bash", { command: "printf '\\377x\\n'" });
await xrun("x-bash-exit-no-output", "bash", { command: "exit 5" });
await xrun("x-bash-fail-large", "bash", { command: "seq 1 3000; exit 2" });
await xrun("x-bash-long-line", "bash", { command: "seq -s '' 1 13000; echo" });
await xrun("x-bash-long-line-no-newline", "bash", { command: "seq -s '' 1 13000" });
await xrun("x-bash-wide", "bash", { command: "seq -f 'line %05g xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx' 1 1000" });
await xrun("x-bash-exact-2000", "bash", { command: "seq 1 2000" });
await xrun("x-bash-2001", "bash", { command: "seq 1 2001" });
await xrun("x-bash-timeout-zero", "bash", { command: "echo no", timeout: 0 });
await xrun("x-bash-timeout-negative", "bash", { command: "echo no", timeout: -2 });
await xrun("x-bash-timeout-huge", "bash", { command: "echo no", timeout: 3000000 });
await xrun("x-bash-timeout-fraction", "bash", { command: "sleep 3; echo late", timeout: 0.5 });
await xrun("x-bash-timeout-generous", "bash", { command: "echo hi", timeout: 30 });
await xrun("x-bash-timeout-after-output", "bash", { command: "echo first; sleep 3", timeout: 1 });
await xrun("x-bash-stdin-closed", "bash", { command: "cat; echo done" });
await xrun("x-bash-exit-after-output", "bash", { command: "echo partial; exit 1" });
await xrun("x-bash-env-session-file", "bash", { command: "echo ${PI_SESSION_FILE-unset} $PI_REASONING_LEVEL" }, null, { sessionManager: { getSessionId: () => "oracle-session", getSessionFile: () => "S:\\sessions\\oracle.jsonl" }, thinkingLevel: "off" });
await xrun("x-bash-env-no-thinking", "bash", { command: "echo ${PI_REASONING_LEVEL-unset}" }, null, { thinkingLevel: undefined });
await xrun("x-bash-multiple-lines-cr", "bash", { command: "printf 'x\\ry\\n'" });

// paths and sizes
await xrun("x-read-unicode-space-path", "read", { path: "xr10/a\u00a0b.txt" }, () => put("xr10/a b.txt", "spaced\n"));
await xrun("x-write-at-prefix", "write", { path: "@xw7/a.txt", content: "at\n", __inspect: ["xw7/a.txt"] });
await xrun("x-edit-at-prefix", "edit", { path: "@xe40/a.txt", edits: [{ oldText: "beta", newText: "B" }], __inspect: ["xe40/a.txt"] }, ed("xe40/a.txt", "alpha\nbeta\n"));
await xrun("x-edit-big-file", "edit", { path: "xe41/a.txt", edits: [{ oldText: "line 7000\n", newText: "SEVEN THOUSAND\n" }], __inspect: ["xe41/a.txt"] }, ed("xe41/a.txt", lines(9000)));
await xrun("x-bash-huge", "bash", { command: "seq 1 300000" });
await xrun("x-bash-huge-line", "bash", { command: "seq -s ' ' 1 100000" });
await xrun("x-bash-huge-wide", "bash", { command: "seq -f 'row %.0f ................................................................................' 1 20000" });

// the working directory itself, and paths that name it
await xrun("x-read-empty-path", "read", { path: "" });
await xrun("x-read-dot", "read", { path: "." });
await xrun("x-read-trailing-slash", "read", { path: "xr1/" });
await xrun("x-read-file-trailing-slash", "read", { path: "xr1/a.txt/" });
await xrun("x-write-empty-path", "write", { path: "", content: "x" });
await xrun("x-edit-empty-path", "edit", { path: "", edits: [{ oldText: "a", newText: "b" }] });
await xrun("x-edit-dot", "edit", { path: ".", edits: [{ oldText: "a", newText: "b" }] });

// validation (the agent loop runs validateToolArguments before execute)
await xrun("x-val-read-missing-path", "read", {});
await xrun("x-val-read-offset-string", "read", { path: "xr1/a.txt", offset: "2", limit: "1" });
await xrun("x-val-read-limit-text", "read", { path: "xr1/a.txt", limit: "abc" });
await xrun("x-val-read-path-number", "read", { path: 5 });
await xrun("x-val-read-null-offset", "read", { path: "xr1/a.txt", offset: null });
await xrun("x-val-read-extra-prop", "read", { path: "xr1/a.txt", from_line: 2, extra: true });
await xrun("x-val-read-path-null", "read", { path: null });
await xrun("x-val-write-missing-content", "write", { path: "xv1/a.txt" });
await xrun("x-val-write-number-content", "write", { path: "xv2/a.txt", content: 12, __inspect: ["xv2/a.txt"] });
await xrun("x-val-edit-no-edits", "edit", { path: "xr1/a.txt" });
await xrun("x-val-edit-bad-item", "edit", { path: "xr1/a.txt", edits: [{ oldText: "a" }] });
await xrun("x-val-edit-edits-null", "edit", { path: "xr1/a.txt", edits: null });
await xrun("x-val-edit-legacy-old-only", "edit", { path: "xr1/a.txt", oldText: "a" });
await xrun("x-val-edit-edits-string-bad", "edit", { path: "xr1/a.txt", edits: "not json" });
await xrun("x-val-bash-missing-command", "bash", {});
await xrun("x-val-bash-cmd", "bash", { cmd: "echo hi" });
await xrun("x-val-bash-timeout-string", "bash", { command: "echo hi", timeout: "5" });
await xrun("x-val-bash-timeout-text", "bash", { command: "echo hi", timeout: "soon" });
await xrun("x-val-bash-timeout-null", "bash", { command: "echo hi", timeout: null });
await xrun("x-val-bash-empty-command", "bash", { command: "" });

const sourceFiles = ["read.js", "write.js", "edit.js", "edit-diff.js", "bash.js", "truncate.js", "path-utils.js", "output-accumulator.js", "file-mutation-queue.js"];
const sources = Object.fromEntries(sourceFiles.map((f) => [f, sha(readFileSync(join(dist, "tools", f)))]));
for (const f of ["paths.js", "text.js", "mime.js", "shell.js", "image-process.js", "image-resize-core.js"]) sources["utils/" + f] = sha(readFileSync(join(root, "dist/utils", f)));
writeFileSync(out, JSON.stringify({
    node: process.version, fixtureRoot: "$FIXTURE", cwd: "$CWD", total: cases.length, extraTotal: extra.length,
    note: "cases = the 40 of request-diff-r1/oracle/tools_exec_reference.json re-run with a model that has input [text,image]; extra = CORE B additions",
    sources, cases, extra,
}, null, 1));
console.log("cases", cases.length, "extra", extra.length, "errors", cases.concat(extra).filter((c) => c.result.isError).length);
