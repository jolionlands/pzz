/**
 * sleep_time — pi extension that keeps `mstore daemon` alive across sessions.
 *
 * On load:
 *   - Checks ~/.pi/agent/memory/mstore/daemon.pid for a live daemon process.
 *   - If not running, spawns `mstore daemon --interval-s 3600` detached and writes the PID file.
 *
 * Provides a `sleep_time` tool with two actions:
 *   - status: returns daemon PID + PID file path + whether the process appears live.
 *   - kick:   runs a one-off `mstore consolidate` synchronously (returns stdout/stderr).
 */

import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import type { AgentToolResult } from "@mariozechner/pi-agent-core";
import { StringEnum } from "@mariozechner/pi-ai";
import { type ExtensionAPI } from "@mariozechner/pi-coding-agent";
import { Text } from "@mariozechner/pi-tui";
import { Type } from "typebox";

const MSTORE_BIN = process.env.MSTORE_BIN || "mstore";

// PID file lives next to the mstore memory store.
const PID_DIR = path.join(os.homedir(), ".pi", "agent", "memory", "mstore");
const PID_FILE = path.join(PID_DIR, "daemon.pid");

/** Read PID from file. Returns null if file missing or invalid. */
function readPid(): number | null {
	try {
		const raw = fs.readFileSync(PID_FILE, "utf8").trim();
		const n = parseInt(raw, 10);
		return Number.isFinite(n) && n > 0 ? n : null;
	} catch {
		return null;
	}
}

/** Check whether a process with the given PID is alive (Windows-compatible). */
function isProcessAlive(pid: number): boolean {
	try {
		// process.kill(pid, 0) throws if not alive; works on both Unix and Windows.
		process.kill(pid, 0);
		return true;
	} catch {
		return false;
	}
}

/** Write PID to file, creating parent directories as needed. */
function writePid(pid: number): void {
	try {
		fs.mkdirSync(PID_DIR, { recursive: true });
		fs.writeFileSync(PID_FILE, String(pid), "utf8");
	} catch (e) {
		// Non-fatal — daemon runs without PID file tracking.
	}
}

/** Spawn the mstore daemon detached (survives pi exit). */
function spawnDaemon(): number | null {
	try {
		const proc = spawn(MSTORE_BIN, ["daemon", "--interval-s", "3600"], {
			detached: true,
			stdio: "ignore",
			shell: false,
			windowsHide: true,
		});
		// Must register error listener before unref() to prevent unhandled-error crash
		// when the binary is not found (ENOENT) or otherwise fails to spawn.
		proc.on("error", () => { /* swallow spawn errors silently */ });
		proc.unref();
		return proc.pid ?? null;
	} catch {
		return null;
	}
}

/** Ensure the daemon is running. Called at extension load time. */
function ensureDaemon(): void {
	const existingPid = readPid();
	if (existingPid !== null && isProcessAlive(existingPid)) {
		// Already running — nothing to do.
		return;
	}
	// Stale or missing PID — spawn a fresh daemon.
	const pid = spawnDaemon();
	if (pid !== null) {
		writePid(pid);
	}
}

const SleepTimeParams = Type.Object({
	action: StringEnum(["status", "kick"] as const, {
		description: "status=show daemon PID + liveness; kick=run mstore consolidate immediately.",
	}),
});

export default function (pi: ExtensionAPI) {
	// Attempt to ensure the daemon is running when this extension loads.
	try {
		ensureDaemon();
	} catch {
		// Never crash pi on extension load failure.
	}

	pi.registerTool({
		name: "sleep_time",
		label: "Sleep-time",
		description: [
			"Manage the mstore background consolidation daemon.",
			"action=status: check if daemon is alive (PID from ~/.pi/agent/memory/mstore/daemon.pid).",
			"action=kick: run a one-off `mstore consolidate` right now (blocking, returns output).",
		].join(" "),
		parameters: SleepTimeParams,

		async execute(_id, params, signal): Promise<AgentToolResult<unknown>> {
			if (params.action === "status") {
				const pid = readPid();
				const alive = pid !== null && isProcessAlive(pid);
				const statusText = pid === null
					? "no PID file found — daemon may not be running"
					: alive
						? `daemon alive (PID ${pid})`
						: `daemon NOT running — stale PID ${pid} in ${PID_FILE}`;

				return {
					content: [{ type: "text", text: statusText }],
					details: { pid, alive, pidFile: PID_FILE },
				};
			}

			// action === "kick": run mstore consolidate as a one-off.
			const result = await new Promise<{ exitCode: number; stdout: string; stderr: string }>((resolve) => {
				const proc = spawn(MSTORE_BIN, ["consolidate"], { shell: false });
				let stdout = "";
				let stderr = "";
				proc.stdout.on("data", (d: Buffer) => { stdout += d.toString("utf8"); });
				proc.stderr.on("data", (d: Buffer) => { stderr += d.toString("utf8"); });
				proc.on("close", (code) => resolve({ exitCode: code ?? 1, stdout, stderr }));
				proc.on("error", (err) => resolve({ exitCode: 127, stdout, stderr: String(err) }));
				if (signal) {
					const onAbort = () => { try { proc.kill("SIGTERM"); } catch { /* ignore */ } };
					if (signal.aborted) onAbort();
					else signal.addEventListener("abort", onAbort, { once: true });
				}
			});

			const ok = result.exitCode === 0;
			const text = ok
				? `consolidate OK\n${result.stdout.trim() || "(no output)"}`
				: `consolidate failed (exit ${result.exitCode})\nstdout: ${result.stdout || "(empty)"}\nstderr: ${result.stderr || "(empty)"}`;

			return {
				content: [{ type: "text", text }],
				details: { exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr },
				isError: !ok,
			};
		},

		renderCall(args, theme) {
			const action = args.action ?? "?";
			return new Text(
				theme.fg("toolTitle", theme.bold("sleep_time ")) + theme.fg("accent", action),
				0, 0,
			);
		},

		renderResult(result, _opts, theme) {
			const icon = result.isError ? theme.fg("error", "✗ ") : theme.fg("success", "✓ ");
			const text = result.content[0];
			return new Text(icon + (text?.type === "text" ? text.text : "(no output)"), 0, 0);
		},
	});
}
