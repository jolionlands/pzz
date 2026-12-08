/**
 * S6 — `sleep_time` kick (`mstore consolidate`).
 *
 * The kick runs the binary once and returns the output. The text is trimmed for
 * the success case, raw for the failure case; `details` keeps the raw streams
 * and the exit code; `isError` is always present (`!ok`).
 *
 * The abort case uses the fixture's hang mode: the fixture writes a ready file
 * and then blocks, the harness aborts the call, and the plugin's SIGTERM path
 * resolves the call with the partial output and exit code 1.
 */

import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { makeHome, writeScenario, logPath, readInvocations, applyEnv } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase, runCase } from "./_common.mjs";

export const group = "S6";

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitForFile(path, timeoutMs = 5000) {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		if (existsSync(path)) return true;
		await sleep(5);
	}
	return false;
}

export async function run(ctx) {
	const cases = [];
	const home = makeHome("s6-home");
	const env = { HOME: home, USERPROFILE: home, MSTORE_BIN: ctx.sandbox.fixturePath };
	const inst = await loadPlugin("sleep_time", env);

	const simple = [
		{ id: "exit-1-empty-streams", scenario: { stdout: [], exit: 1 } },
		{ id: "exit-1-whitespace-raw", scenario: { stdout: [{ text: " \r\n\t " }], stderr: { text: " \n " }, exit: 1 } },
		{ id: "exit-1-stdout-only", scenario: { stdout: [{ text: "partial\n" }], exit: 1 } },
		{ id: "exit-1-stderr-only", scenario: { stdout: [], stderr: { text: "failure\n" }, exit: 1 } },
		{ id: "exit-0-bom-trim", scenario: { stdout: [{ text: "\ufeff hello \u00a0" }], exit: 0 } },
		{ id: "exit-0-nul-preserved", scenario: { stdout: [{ text: "a\0b" }], exit: 0 } },
		{ id: "exit-0-invalid-utf8", scenario: { stdout: [{ b64: Buffer.from([0xff, 0x61]).toString("base64") }], exit: 0 } },
		{ id: "exit-1-invalid-stderr", scenario: { stdout: [], stderr: { b64: Buffer.from([0xff]).toString("base64") }, exit: 1 } },
		{ id: "exit-0-json-is-text", scenario: { stdout: [{ text: '{"ok":true}' }], exit: 0 } },
		{ id: "exit-0-chunked-ascii", scenario: { stdout: [{ text: "first", delay_ms: 5 }, { text: " second", delay_ms: 5 }], exit: 0 } },
		{ id: "exit-1-utf8-both", scenario: { stdout: [{ text: "🌍" }], stderr: { text: "é" }, exit: 1 } },
		{ id: "exit-0-crlf-trim", scenario: { stdout: [{ text: "\r\n hello\r\n" }], exit: 0 } },
		{ id: "exit-0-stdout", scenario: { stdout: [{ text: "consolidated 3 nodes" }], exit: 0 } },
		{ id: "exit-0-empty-stdout", scenario: { stdout: [], exit: 0 } },
		{ id: "exit-0-whitespace-stdout", scenario: { stdout: [{ text: "   \n\t " }], exit: 0 } },
		{ id: "exit-0-trailing-newline", scenario: { stdout: [{ text: "line1\nline2\n" }], exit: 0 } },
		{ id: "exit-0-stderr-only", scenario: { stdout: [], stderr: { b64: Buffer.from("warning\n").toString("base64") }, exit: 0 } },
		{ id: "exit-0-stdout-and-stderr", scenario: { stdout: [{ text: "out" }], stderr: { b64: Buffer.from("err").toString("base64") }, exit: 0 } },
		{ id: "exit-1", scenario: { stdout: [{ text: "partial" }], stderr: { b64: Buffer.from("boom").toString("base64") }, exit: 1 } },
		{ id: "exit-2", scenario: { stdout: [], stderr: { b64: Buffer.from("boom").toString("base64") }, exit: 2 } },
		{ id: "exit-127", scenario: { stdout: [], exit: 127 } },
		{ id: "exit-255", scenario: { stdout: [], exit: 255 } },
		{ id: "exit-0-multiline", scenario: { stdout: [{ text: "a\nb\nc\n" }], exit: 0 } },
		{ id: "exit-0-utf8", scenario: { stdout: [{ text: "grüß dich 🌍\n" }], exit: 0 } },
	];

	for (const testCase of simple) {
		const { outcome, invocations } = await runCase(inst, { action: "kick" }, {
			scenario: testCase.scenario,
			name: `${group}-${testCase.id}`,
		});
		cases.push(
			makeCase(`${group}-${testCase.id}`, "kick", {
				plugin: "sleep_time",
				action: "kick",
				scenario: testCase.id,
			}, {
				threw: outcome.threw,
				errorMessage: outcome.errorMessage,
				resultKeys: outcome.result?.keys ?? null,
				hasIsError: outcome.result?.hasIsError ?? null,
				isError: outcome.result?.isError ?? null,
				hasDetails: outcome.result?.hasDetails ?? null,
				text: outcome.result?.content?.[0]?.text ?? null,
				details: outcome.result?.details ?? null,
				invocationArgv: invocations[0]?.argv ?? null,
			}),
		);
	}

	// Spawn error: the binary does not exist.
	{
		const missingHome = makeHome("s6-missing-home");
		const missingEnv = { HOME: missingHome, USERPROFILE: missingHome, MSTORE_BIN: join(ctx.sandbox.root, "bin", "does-not-exist") };
		const missingInst = await loadPlugin("sleep_time", missingEnv);
		const { outcome } = await runCase(missingInst, { action: "kick" }, {
			scenario: { stdout: [], exit: 0 },
			name: `${group}-spawn-error`,
		});
		cases.push(
			makeCase(`${group}-spawn-error`, "kick", {
				plugin: "sleep_time",
				action: "kick",
				scenario: "MSTORE_BIN points at a missing file",
			}, {
				threw: outcome.threw,
				errorMessage: outcome.errorMessage,
				resultKeys: outcome.result?.keys ?? null,
				hasIsError: outcome.result?.hasIsError ?? null,
				isError: outcome.result?.isError ?? null,
				text: outcome.result?.content?.[0]?.text ?? null,
				details: outcome.result?.details ?? null,
			}),
		);
	}

	// Abort: the fixture blocks after writing a ready file.
	{
		const readyFile = join(ctx.sandbox.root, "s6-ready");
		const scenario = writeScenario({
			stdout: [{ text: "partial output" }],
			exit: 0,
			hang: true,
			ready_file: readyFile,
		});
		const log = logPath("s6-abort");
		applyEnv({ PZ_FIXTURE_SCRIPT: scenario, PZ_FIXTURE_LOG: log });
		const controller = new AbortController();
		const { invoke } = await import("../plugin.mjs");
		const pending = invoke(inst.tool, { action: "kick" }, { signal: controller.signal });
		const ready = await waitForFile(readyFile);
		controller.abort();
		const outcome = await pending;
		cases.push(
			makeCase(`${group}-abort-mid-run`, "kick", {
				plugin: "sleep_time",
				action: "kick",
				scenario: "fixture hangs; the call is aborted after the ready file appears",
			}, {
				fixtureSignalledReady: ready,
				threw: outcome.threw,
				errorMessage: outcome.errorMessage,
				hasIsError: outcome.result?.hasIsError ?? null,
				isError: outcome.result?.isError ?? null,
				text: outcome.result?.content?.[0]?.text ?? null,
				details: outcome.result?.details ?? null,
				invocationArgv: readInvocations(log)[0]?.argv ?? null,
			}),
		);
	}

	return { group, cases };
}
