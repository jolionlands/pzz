/**
 * Shared helpers for the mstore_oracle case groups.
 */

import { createHash } from "node:crypto";
import { applyEnv, logPath, readInvocations, writeScenario } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";

/** Maximum number of characters of a payload that is stored verbatim. */
export const VERBATIM_LIMIT = 4096;

/** Case identity and shape. */
export function makeCase(id, layer, input, observed) {
	return { id, layer, input, observed };
}

export function sha256(text) {
	return createHash("sha256").update(text, "utf8").digest("hex");
}

/**
 * Store a payload verbatim when it is small, otherwise store a digest.
 *
 * Large payloads (the 1 MiB stdout cap cases) would otherwise bloat the
 * reference files by megabytes. The digest keeps the evidence exact (length +
 * sha256 + head/tail) while keeping the reference reviewable.
 */
export function payload(text) {
	if (typeof text !== "string") return text;
	if (text.length <= VERBATIM_LIMIT) return { text };
	return {
		textLength: text.length,
		textSha256: sha256(text),
		textHead: text.slice(0, 256),
		textTail: text.slice(-64),
		truncated: true,
	};
}

/** Store a JSON value verbatim when it is small, otherwise store a digest. */
export function jsonPayload(value) {
	if (value === undefined) return { kind: "undefined" };
	const text = JSON.stringify(value);
	if (text === undefined) return { kind: "unserializable" };
	if (text.length <= VERBATIM_LIMIT) return { value };
	return { textLength: text.length, textSha256: sha256(text), truncated: true };
}

/**
 * Run one tool case against the fixture executable.
 *
 * `instance` may be reused across cases: the fixture selection variables are
 * read by the child process at spawn time, while the plugin's module-level
 * constants are frozen at import time (that freeze is itself evidence, covered
 * by the S7 group).
 */
export async function runCase(instance, params, options = {}) {
	const { scenario = { stdout: [], exit: 0 }, name = "case", signal, ctx, id } = options;
	const scenarioPath = writeScenario(scenario);
	const log = logPath(name);
	applyEnv({ PZ_FIXTURE_SCRIPT: scenarioPath, PZ_FIXTURE_LOG: log });

	const { invoke } = await import("../plugin.mjs");
	const outcome = await invoke(instance.tool, params, { signal, ctx, id });
	const invocations = readInvocations(log);
	return { outcome, invocations };
}

/** Load a plugin instance with the given environment. */
export async function instance(kind, env) {
	return loadPlugin(kind, env);
}

/** Extract the CLI arguments the fixture received, dropping the shared-mode prefix. */
export function cliArgs(invocation, mode) {
	if (!invocation) return null;
	const argv = invocation.argv ?? [];
	if (mode === "shared") {
		const cliIndex = argv.indexOf("--cli");
		return cliIndex >= 0 ? argv.slice(cliIndex + 1) : null;
	}
	return argv;
}
