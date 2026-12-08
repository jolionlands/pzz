/**
 * mstore_oracle fixture executable (fake `mstore` CLI).
 *
 * This file is the SOURCE of the fake executable. The harness copies it into the
 * synthetic sandbox at run time and prepends a shebang that points at the PINNED
 * Node binary, so the child always runs the same Node build as the harness.
 *
 * Protocol (environment):
 *   PZ_FIXTURE_SCRIPT  path to a scenario JSON file (optional; default = empty stdout, exit 0)
 *   PZ_FIXTURE_LOG     path to append one JSON line per invocation (optional)
 *
 * Scenario JSON:
 *   {
 *     "stdout":   [ { "b64": "<base64>", "delay_ms": 0 }, ... ],   // ordered chunks
 *     "stderr":   { "b64": "<base64>" },
 *     "exit":     0,                    // process exit code
 *     "hang":     false,                // never exit (for cancel/abort cases)
 *     "ready_file": "<abs path>"       // created after stdout is flushed (abort barrier)
 *   }
 *
 * The fixture NEVER talks to the network, never reads the real home, and never
 * touches a real Mstore store. It only replays recorded bytes.
 */

import { appendFileSync, readFileSync, writeFileSync } from "node:fs";
import { fstatSync } from "node:fs";

function stdinKind() {
	try {
		const st = fstatSync(0);
		if (st.isFIFO()) return "pipe";
		if (st.isFile()) return "file";
		if (st.isSocket()) return "socket";
		if (st.isCharacterDevice()) return "tty";
		return "other";
	} catch {
		return "error";
	}
}

function loadScenario() {
	const path = process.env.PZ_FIXTURE_SCRIPT;
	if (!path) return { stdout: [], stderr: { b64: "" }, exit: 0, hang: false };
	try {
		return JSON.parse(readFileSync(path, "utf8"));
	} catch (e) {
		return { stdout: [], stderr: { b64: Buffer.from(String(e)).toString("base64") }, exit: 0, hang: false };
	}
}

const scenario = loadScenario();

const invocation = {
	argv: process.argv.slice(2),
	cwd: process.cwd(),
	pid: process.pid,
	ppid: process.ppid,
	stdin: stdinKind(),
	scenario: process.env.PZ_FIXTURE_SCRIPT ?? null,
};

const logPath = process.env.PZ_FIXTURE_LOG;
if (logPath) {
	try {
		appendFileSync(logPath, `${JSON.stringify(invocation)}\n`, "utf8");
	} catch {
		/* logging is best effort; never fail the fixture */
	}
}

function decode(chunk) {
	if (!chunk) return Buffer.alloc(0);
	if (typeof chunk === "string") return Buffer.from(chunk, "utf8");
	if (chunk.b64 !== undefined) return Buffer.from(chunk.b64, "base64");
	if (chunk.text !== undefined) return Buffer.from(chunk.text, "utf8");
	return Buffer.alloc(0);
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function main() {
	for (const chunk of scenario.stdout ?? []) {
		const buf = decode(chunk);
		if (chunk.delay_ms) await sleep(chunk.delay_ms);
		if (buf.length > 0) process.stdout.write(buf);
	}
	const errBuf = decode(scenario.stderr);
	if (errBuf.length > 0) process.stderr.write(errBuf);
	if (scenario.ready_file) {
		try {
			writeFileSync(scenario.ready_file, String(process.pid), "utf8");
		} catch {
			/* ignore */
		}
	}
	if (scenario.hang) {
		// Never exit on our own; the parent kills us (SIGTERM) in cancel cases.
		setInterval(() => {}, 1 << 30);
		return;
	}
	process.exitCode = typeof scenario.exit === "number" ? scenario.exit : 0;
}

await main();
