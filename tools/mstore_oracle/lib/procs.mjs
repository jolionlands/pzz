/**
 * Local helper processes for the liveness cases.
 *
 * These are ordinary local child processes inside the sandbox (a `sleep`), used
 * to observe `process.kill(pid, 0)` semantics on a live PID, on an exited PID
 * and on a PID that was never used. No daemon, service or network endpoint is
 * involved.
 */

import { spawn } from "node:child_process";
import { once } from "node:events";
import { markVolatilePid } from "./volatile.mjs";

const children = new Map();
const helpers = new Map();

/** Track only children created by this harness; never kill unrelated PIDs. */
export function trackChild(proc) {
	markVolatilePid(proc.pid);
	const done = new Promise((resolve) => proc.once("close", resolve));
	children.set(proc, done);
	return proc;
}

export async function settleChildren() {
	const pending = [...children];
	let timer;
	try {
		await Promise.race([
			Promise.all(pending.map(([, done]) => done)),
			new Promise((_, reject) => { timer = setTimeout(() => reject(new Error("fixture child exceeded 5s")), 5000); }),
		]);
		for (const [proc] of pending) children.delete(proc);
	} finally { clearTimeout(timer); }
}

export async function cleanupChildren() {
	for (const [proc] of helpers) {
		if (proc.exitCode === null && proc.signalCode === null) proc.kill("SIGKILL");
	}
	await Promise.all(helpers.values());
	for (const [proc] of children) {
		if (proc.exitCode === null && proc.signalCode === null) proc.kill("SIGKILL");
	}
	await settleChildren();
}

/** A long-lived local child (alive PID). */
export async function spawnSleeper(seconds = 30) {
	const proc = spawn("/bin/sleep", [String(seconds)], { stdio: "ignore" });
	const stopped = new Promise((resolve) => proc.once("close", resolve));
	helpers.set(proc, stopped);
	stopped.then(() => helpers.delete(proc));
	await once(proc, "spawn");
	markVolatilePid(proc.pid);
	return {
		pid: proc.pid,
		async stop() {
			try {
				proc.kill("SIGKILL");
			} catch {
				/* ignore */
			}
			await stopped;
		},
	};
}

/** A child that exits immediately (dead PID). */
export async function spawnAndWaitExit() {
	const proc = spawn("/bin/sleep", ["0"], { stdio: "ignore" });
	await once(proc, "exit");
	markVolatilePid(proc.pid);
	return proc.pid;
}
