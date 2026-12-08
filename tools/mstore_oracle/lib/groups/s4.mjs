/**
 * S4 — `sleep_time` status texts over ten home layouts.
 *
 * The PID path is frozen at module load: `path.join(os.homedir(), ".pi",
 * "agent", "memory", "mstore", "daemon.pid")`. Each case loads the plugin with a
 * different HOME so the resulting path text is captured, and each of the three
 * status texts is exercised (plus the empty PID file).
 *
 * The path text is produced by the POSIX `path.join` on this machine. The
 * Windows `join` normalization is a separate, unverified-offline question.
 */

import { join, relative, isAbsolute } from "node:path";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { makeHome } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase, runCase } from "./_common.mjs";
import { pidFilePath } from "./s2.mjs";
import { spawnAndWaitExit, spawnSleeper } from "../procs.mjs";

export const group = "S4";

/** The ten home layouts. */
export function homeForms(sandboxRoot) {
	return [
		{ id: "plain", home: join(sandboxRoot, "homes", "s4-plain"), create: true },
		{ id: "trailing-slash", home: `${join(sandboxRoot, "homes", "s4-trailing")}/`, create: true },
		{ id: "double-slash", home: `${join(sandboxRoot, "homes", "s4-double")}//`, create: true },
		{ id: "backslash", home: `${join(sandboxRoot, "homes", "s4-back")}\\sub`, create: true },
		{ id: "forward-slash", home: join(sandboxRoot, "homes", "s4-forward", "nested"), create: true },
		{ id: "dot-dot", home: join(sandboxRoot, "homes", "s4-dotdot", "..", "s4-dotdot"), create: true },
		{ id: "lowercase-drive", home: "c:\\users\\alice", create: true },
		{ id: "unc", home: "\\\\server\\share\\home", create: true },
		{ id: "relative", home: "s4-relative-home", create: true },
		{ id: "with-space", home: join(sandboxRoot, "homes", "s4 home"), create: true },
	];
}

export async function run(ctx) {
	const cases = [];
	const previousCwd = process.cwd();
	process.chdir(ctx.sandbox.work);
	try {
	const live = await spawnSleeper(30);
	const dead = await spawnAndWaitExit();
	const states = [
		{ id: "no-pid-file", write: null },
		{ id: "alive-pid", write: String(live.pid) },
		{ id: "stale-pid", write: String(dead) },
		{ id: "empty-pid-file", write: "" },
	];

	for (const form of homeForms(ctx.sandbox.root)) {
		if (form.create) {
			mkdirSync(form.home, { recursive: true });
		}
		const env = { HOME: form.home, USERPROFILE: form.home, MSTORE_BIN: ctx.sandbox.fixturePath };
		const inst = await loadPlugin("sleep_time", env);
		const pidFile = pidFilePath(form.home);

		for (const state of states) {
			rmSync(pidFile, { force: true });
			if (state.write !== null) {
				mkdirSync(join(form.home, ".pi", "agent", "memory", "mstore"), { recursive: true });
				writeFileSync(pidFile, state.write);
			}
			const { outcome } = await runCase(inst, { action: "status" }, {
				scenario: { stdout: [], exit: 0 },
				name: `${group}-${form.id}-${state.id}`,
			});
			cases.push(
				makeCase(`${group}-${form.id}-${state.id}`, "status", {
					plugin: "sleep_time",
					action: "status",
					homeForm: form.id,
					state: state.id,
				}, {
					pid: outcome.result?.details?.pid ?? null,
					alive: outcome.result?.details?.alive ?? null,
					pidFile: outcome.result?.details?.pidFile ?? null,
					text: outcome.result?.content?.[0]?.text ?? null,
					threw: outcome.threw,
				}),
			);
		}
	}

	await live.stop();
	return { group, cases };
	} finally { process.chdir(previousCwd); }
}
