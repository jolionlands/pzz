/**
 * S5 — daemon lifecycle at extension load (`sleep_time`).
 *
 * `ensureDaemon()` reads the PID file, checks liveness and, when the daemon is
 * missing or stale, spawns `mstore daemon --interval-s 3600` DETACHED and writes
 * the new PID. Spawn failures and write failures are swallowed.
 *
 * The spawn OPTIONS and the order of `on("error")` / `unref()` are captured
 * through a recording seam that wraps (and delegates to) the real
 * `node:child_process`; the child itself is the real fixture executable.
 */

import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { makeHome, writeScenario, logPath, readInvocations, applyEnv } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase } from "./_common.mjs";
import { pidFilePath } from "./s2.mjs";
import { markVolatilePid } from "../volatile.mjs";
import { spawnAndWaitExit, spawnSleeper } from "../procs.mjs";
import { spawnSpy, spyMode } from "../hooks.mjs";

export const group = "S5";

export async function run(ctx) {
	const cases = [];
	spyMode.value = true;

	const live = await spawnSleeper(30);
	const dead = await spawnAndWaitExit();

	// A file that exists but is not executable (spawn must fail with EACCES).
	const notExecutable = join(ctx.sandbox.root, "bin", "not-executable");
	writeFileSync(notExecutable, "not executable\n", "utf8");
	chmodSync(notExecutable, 0o644);

	/** Load the plugin with a fresh home and report the daemon side effects. */
	async function loadAndObserve(id, { home, mstoreBin, pidContent, blockPidDir }) {
		const scenario = writeScenario({ stdout: [], exit: 0 });
		const log = logPath(`s5-${id}`);
		applyEnv({ PZ_FIXTURE_SCRIPT: scenario, PZ_FIXTURE_LOG: log });

		if (blockPidDir) {
			const pidDir = join(home, ".pi", "agent", "memory", "mstore");
			mkdirSync(join(home, ".pi", "agent", "memory"), { recursive: true });
			writeFileSync(pidDir, "blocked", "utf8");
		} else if (pidContent !== null && pidContent !== undefined) {
			const pidFile = pidFilePath(home);
			mkdirSync(join(home, ".pi", "agent", "memory", "mstore"), { recursive: true });
			writeFileSync(pidFile, pidContent, "utf8");
		}

		spawnSpy.calls.length = 0;
		const env = { HOME: home, USERPROFILE: home };
		// applyEnv needs an explicit undefined entry to delete an inherited key.
		if (mstoreBin === null) env.MSTORE_BIN = undefined;
		else env.MSTORE_BIN = mstoreBin === undefined ? ctx.sandbox.fixturePath : mstoreBin;

		let loadError = null;
		let inst = null;
		try {
			inst = await loadPlugin("sleep_time", env);
		} catch (e) {
			loadError = e instanceof Error ? e.message : String(e);
		}

		const invocations = readInvocations(log);
		const pidFile = pidFilePath(home);
		const pidFileExists = existsSync(pidFile);
		const pidFileContent = pidFileExists ? readFileSync(pidFile, "utf8") : null;
		const calls = spawnSpy.calls.map((c) => ({
			kind: c.kind,
			command: c.command,
			args: c.args,
			options: c.options,
			order: c.order,
			pid: c.pid ?? null,
		}));
		// The daemon PID is assigned by the OS: it is volatile.
		for (const call of spawnSpy.calls) markVolatilePid(call.pid);

		return {
			mstoreBinEnv: process.env.MSTORE_BIN ?? null,
			loadError,
			invocationCount: invocations.length,
			invocationArgv: invocations[0]?.argv ?? null,
			spawnCalls: calls,
			pidFileExists,
			pidFileContent,
			registeredToolCount: inst ? inst.tools.length : 0,
		};
	}

	const scenarios = [
		...[
			["empty-pid-spawns", ""], ["whitespace-pid-spawns", " \r\n"],
			["nonnumeric-pid-spawns", "abc"], ["zero-pid-spawns", "0"],
			["negative-pid-spawns", "-5"], ["overflow-pid-spawns", "99999999999999999999"],
			["alive-pid-with-suffix-no-spawn", `${live.pid}junk`],
		].map(([id, pidContent]) => ({ id, home: makeHome(`s5-${id}`), mstoreBin: undefined, pidContent })),
		{ id: "alive-pid-no-spawn", home: makeHome("s5-alive"), mstoreBin: undefined, pidContent: String(live.pid) },
		{ id: "stale-pid-spawns", home: makeHome("s5-stale"), mstoreBin: undefined, pidContent: String(dead) },
		{ id: "missing-pid-file-spawns", home: makeHome("s5-missing"), mstoreBin: undefined, pidContent: null },
		{ id: "spawn-failure-no-pid-file", home: makeHome("s5-spawnfail"), mstoreBin: join(ctx.sandbox.root, "bin", "does-not-exist"), pidContent: null },
		{ id: "write-failure-is-swallowed", home: makeHome("s5-writefail"), mstoreBin: undefined, pidContent: null, blockPidDir: true },
		{ id: "mstore-bin-unset", home: makeHome("s5-unset"), mstoreBin: null, pidContent: null },
		{ id: "mstore-bin-empty-string", home: makeHome("s5-empty"), mstoreBin: "", pidContent: null },
		{ id: "mstore-bin-absolute", home: makeHome("s5-abs"), mstoreBin: ctx.sandbox.fixturePath, pidContent: null },
		{ id: "mstore-bin-with-extension", home: makeHome("s5-ext"), mstoreBin: `${ctx.sandbox.fixturePath}.exe`, pidContent: null },
		{ id: "mstore-bin-is-a-directory", home: makeHome("s5-dir"), mstoreBin: ctx.sandbox.bin, pidContent: null },
		{ id: "mstore-bin-not-executable", home: makeHome("s5-noexec"), mstoreBin: join(ctx.sandbox.root, "bin", "not-executable"), pidContent: null },
	];

	for (const scenario of scenarios) {
		const observed = await loadAndObserve(scenario.id, scenario);		cases.push(
			makeCase(`${group}-${scenario.id}`, "daemon-lifecycle", {
				plugin: "sleep_time",
				scenario: scenario.id,
				mstoreBin: scenario.mstoreBin === "" ? "<empty string>" : scenario.mstoreBin === undefined ? "<fixture>" : scenario.mstoreBin,
				pidFileContent: scenario.pidContent ?? null,
			}, observed),
		);
	}

	// A bare name resolved through PATH (the fixture is exposed as `mstore`).
	const pathDir = join(ctx.sandbox.root, "pathbin");
	mkdirSync(pathDir, { recursive: true });
	const bareName = join(pathDir, "mstore");
	writeFileSync(bareName, readFileSync(ctx.sandbox.fixturePath, "utf8"), "utf8");
	{ const st = await import("node:fs"); st.chmodSync(bareName, 0o755); }
	{
		const previousPath = process.env.PATH;
		process.env.PATH = `${pathDir}:${previousPath ?? ""}`;
		const observed = await loadAndObserve("mstore-bin-bare-name-on-path", {
			home: makeHome("s5-bare"),
			mstoreBin: "mstore",
			pidContent: null,
		});
		process.env.PATH = previousPath;
		cases.push(
			makeCase(`${group}-mstore-bin-bare-name-on-path`, "daemon-lifecycle", {
				plugin: "sleep_time",
				scenario: "bare name resolved through PATH",
			}, observed),
		);
	}

	// The PID file is rewritten with the daemon PID.
	{
		const observed = await loadAndObserve("pid-file-rewritten", {
			home: makeHome("s5-rewrite"),
			mstoreBin: ctx.sandbox.fixturePath,
			pidContent: String(dead),
		});
		cases.push(
			makeCase(`${group}-pid-file-rewritten`, "daemon-lifecycle", {
				plugin: "sleep_time",
				scenario: "stale PID file is replaced with the daemon PID",
			}, {
				...observed,
				pidFileRewritten: observed.pidFileContent !== String(dead),
			}),
		);
	}

	await live.stop();
	spyMode.value = false;
	return { group, cases };
}
