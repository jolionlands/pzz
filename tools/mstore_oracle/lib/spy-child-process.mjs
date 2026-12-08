/**
 * Spy wrapper for `node:child_process`.
 *
 * The plugin's process boundary is NOT mocked: the harness points `MSTORE_BIN` /
 * `MSTORE_REMOTE_PYTHON` at a REAL fixture executable so that spawn errors,
 * `close`/`error` ordering, exit codes, chunking and kill are real Node behavior.
 *
 * This wrapper exists only for the cases that must observe the SPAWN OPTIONS and
 * the ORDER of `on("error")` / `unref()` (P13 `spawnDaemon`), which a child
 * process cannot report about itself. It delegates to the real implementation and
 * records what it was asked to do. The recorded data is evidence about the call,
 * not a replacement of the call.
 */

import * as real from "node:child_process";
import { resolve, sep, delimiter } from "node:path";

import { trackChild } from "./procs.mjs";
import { TOOL_ROOT } from "./hooks.mjs";
import { spawnSpy } from "./hooks.mjs";
import { events } from "./timeline.mjs";

export function spawn(command, args, options) {
	const call = {
		kind: "spawn",
		command,
		args: Array.isArray(args) ? args.slice() : args,
		options: options ? { ...options } : null,
		order: [],
	};
	const root = resolve(TOOL_ROOT, ".sandbox");
	const executable = command.includes("/") ? resolve(command) : resolve(root, "bin", command);
	if (!executable.startsWith(root + sep)) throw new Error(`fixture spawn escaped sandbox: ${command}`);
	if (!command.includes("/") && process.env.PATH.split(delimiter).some((entry) => !resolve(entry).startsWith(root + sep))) {
		throw new Error("fixture PATH escaped sandbox");
	}
	const proc = trackChild(real.spawn(command, args, options));

	const originalOn = proc.on.bind(proc);
	proc.on = (event, listener) => {
		call.order.push(`on:${event}`);
		return originalOn(event, listener);
	};
	const originalUnref = proc.unref.bind(proc);
	proc.unref = () => {
		call.order.push("unref");
		return originalUnref();
	};

	call.pid = proc.pid ?? null;
	spawnSpy.calls.push(call);
	events.push({ kind: "spawn", command, args: call.args, options: call.options });
	return proc;
}

export function spawnSync(command, args, options) {
	const call = {
		kind: "spawnSync",
		command,
		args: Array.isArray(args) ? args.slice() : args,
		options: options ? { ...options } : null,
	};
	spawnSpy.calls.push(call);
	return real.spawnSync(command, args, options);
}

export const exec = real.exec;
export const execFile = real.execFile;
export const execSync = real.execSync;
export const execFileSync = real.execFileSync;
export const fork = real.fork;
export default real.default;
