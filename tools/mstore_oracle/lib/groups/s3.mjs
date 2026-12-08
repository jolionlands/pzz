/**
 * S3 — liveness check (`sleep_time`).
 *
 * `isProcessAlive(pid)` is `process.kill(pid, 0)` inside a try/catch: any throw
 * (ESRCH for a dead PID, EPERM for a PID owned by another user) is reported as
 * "not alive". These cases pin the outcome for a live PID, a dead PID, PIDs
 * owned by the system and out-of-range PIDs. EPERM-based outcomes are
 * permission dependent and are recorded as observed on this machine.
 */

import { writeFileSync } from "node:fs";
import { makeHome } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase, runCase } from "./_common.mjs";
import { spawnAndWaitExit, spawnSleeper } from "../procs.mjs";
import { markVolatilePid } from "../volatile.mjs";
import { pidFilePath } from "./s2.mjs";

export const group = "S3";

export async function run(ctx) {
	const cases = [];
	const home = makeHome("s3-home");
	const env = { HOME: home, USERPROFILE: home, MSTORE_BIN: ctx.sandbox.fixturePath };
	const inst = await loadPlugin("sleep_time", env);
	const pidFile = pidFilePath(home);

	const live = await spawnSleeper(30);
	const dead = await spawnAndWaitExit();
	// The harness PIDs are assigned by the OS: they are volatile and are
	// replaced with the `$PID` token in the reference files.
	markVolatilePid(process.pid);
	markVolatilePid(process.ppid);

	const probes = [
		{ id: "self", pid: process.pid },
		{ id: "parent", pid: process.ppid },
		{ id: "live-child", pid: live.pid },
		{ id: "exited-child", pid: dead },
		{ id: "never-used-pid", pid: 999999 },
		{ id: "system-pid-4", pid: 4 },
		{ id: "system-pid-1", pid: 1 },
		{ id: "system-pid-2", pid: 2 },
		{ id: "pid-zero", pid: 0 },
		{ id: "pid-negative", pid: -1 },
		{ id: "pid-above-int32", pid: 2147483648 },
		{ id: "pid-above-uint32", pid: 4294967296 },
	];

	for (const probe of probes) {
		writeFileSync(pidFile, String(probe.pid));
		const { outcome } = await runCase(inst, { action: "status" }, {
			scenario: { stdout: [], exit: 0 },
			name: `${group}-${probe.id}`,
		});
		cases.push(
			makeCase(`${group}-${probe.id}`, "liveness", {
				plugin: "sleep_time",
				action: "status",
				pidSource: probe.id,
			}, {
				pid: outcome.result?.details?.pid ?? null,
				alive: outcome.result?.details?.alive ?? null,
				text: outcome.result?.content?.[0]?.text ?? null,
				threw: outcome.threw,
			}),
		);
	}

	await live.stop();
	return { group, cases };
}
