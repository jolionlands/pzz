/**
 * Synthetic sandbox for the mstore_oracle harness.
 *
 * Everything the plugins touch lives under `tools/mstore_oracle/.sandbox/`:
 * a synthetic HOME (so `os.homedir()` and the P13 PID path are synthetic), a
 * synthetic `.config/mstore/remote.json` (dummy token only), the fake `mstore`
 * executable and the scenario/log files. The real home, the real `~/.pi` tree,
 * the real Mstore daemon and the network are never touched.
 */

import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { TOOL_ROOT } from "./hooks.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
export const SANDBOX_ROOT = join(TOOL_ROOT, ".sandbox");

/** The ORIGINAL environment, restored by `resetEnv()`. */
const ORIGINAL_ENV = { ...process.env };

let counter = 0;

export function resetEnv() {
	for (const key of Object.keys(process.env)) {
		if (!(key in ORIGINAL_ENV)) delete process.env[key];
	}
	for (const [key, value] of Object.entries(ORIGINAL_ENV)) {
		if (process.env[key] !== value) process.env[key] = value;
	}
}

/** Apply an env delta on top of the current environment. */
export function applyEnv(delta) {
	for (const [key, value] of Object.entries(delta)) {
		if (value === undefined || value === null) delete process.env[key];
		else process.env[key] = String(value);
	}
}

export function ensureDir(path) {
	mkdirSync(path, { recursive: true });
	return path;
}

/**
 * Create the sandbox tree and the fake `mstore` executable.
 *
 * The executable is the fixture source with a shebang that points at the PINNED
 * Node binary (process.execPath), so the child always runs the same Node build.
 */
export function createSandbox() {
	removeSandbox();
	const root = ensureDir(SANDBOX_ROOT);
	const bin = ensureDir(join(root, "bin"));
	const work = ensureDir(join(root, "work"));
	const scenarios = ensureDir(join(root, "scenarios"));
	const logs = ensureDir(join(root, "logs"));
	const homes = ensureDir(join(root, "homes"));

	const fixtureSource = readFileSync(join(HERE, "fixture.mjs"), "utf8");
	const fixturePath = join(bin, "mstore_fixture");
	writeFileSync(fixturePath, `#!${process.execPath}\n${fixtureSource}`, "utf8");
	chmodSync(fixturePath, 0o755);
	for (const name of ["mstore", "python"]) {
		const path = join(bin, name);
		writeFileSync(path, `#!${process.execPath}\n${fixtureSource}`, "utf8");
		chmodSync(path, 0o755);
	}
	for (const key of Object.keys(process.env)) delete process.env[key];
	applyEnv({ LANG: "C.UTF-8", TZ: "UTC", HOME: homes, USERPROFILE: homes, PATH: bin, MSTORE_BIN: fixturePath,
		MSTORE_REMOTE_PYTHON: fixturePath, MSTORE_REMOTE_CONFIG: null,
		PZ_FIXTURE_SCRIPT: null, PZ_FIXTURE_LOG: null });

	return { root, bin, work, scenarios, logs, homes, fixturePath };
}

/**
 * Create a synthetic home directory.
 *
 * `name` may be an absolute path or a relative one; relative names are created
 * under the sandbox. The returned path is used verbatim as HOME/USERPROFILE so
 * that the "home form" cases (S4) can exercise what the plugin actually joins.
 */
export function makeHome(name) {
	const path = name.startsWith("/") ? name : join(SANDBOX_ROOT, "homes", name);
	if (!resolve(path).startsWith(resolve(SANDBOX_ROOT) + sep)) throw new Error(`home escaped sandbox: ${path}`);
	ensureDir(path);
	return path;
}

/** Write a fixture scenario file and return its path. */
export function writeScenario(scenario) {
	counter += 1;
	const path = join(SANDBOX_ROOT, "scenarios", `scenario-${counter}.json`);
	writeFileSync(path, JSON.stringify(scenario), "utf8");
	return path;
}

/** Write a fixture scenario file with an explicit name (stable across runs). */
export function writeScenarioNamed(name, scenario) {
	const path = join(SANDBOX_ROOT, "scenarios", `${name}.json`);
	writeFileSync(path, JSON.stringify(scenario), "utf8");
	return path;
}

/** A fresh invocation-log path. */
export function logPath(name) {
	counter += 1;
	return join(SANDBOX_ROOT, "logs", `log-${counter}-${name}.jsonl`);
}

/** Read the fixture invocation log (JSON lines). */
export function readInvocations(path) {
	let raw;
	try {
		raw = readFileSync(path, "utf8");
	} catch {
		return [];
	}
	return raw
		.split("\n")
		.filter((line) => line.trim().length > 0)
		.map((line) => JSON.parse(line));
}

/** Write a file below the sandbox (used for PID files and remote configs). */
export function writeSandboxFile(path, content) {
	ensureDir(dirname(path));
	writeFileSync(path, content, "utf8");
	return path;
}

/** A dummy remote config. The token is synthetic and never leaves the sandbox. */
export const DUMMY_REMOTE_CONFIG = {
	url: "http://127.0.0.1:9/mstore",
	token: "oracle-not-a-secret",
	note: "synthetic fixture; no service is contacted",
};

export function writeRemoteConfig(home) {
	const path = join(home, ".config", "mstore", "remote.json");
	ensureDir(dirname(path));
	writeFileSync(path, JSON.stringify(DUMMY_REMOTE_CONFIG, null, 2), "utf8");
	return path;
}

/** Remove the sandbox (used by the check-mode run). */
export function removeSandbox() {
	if (resolve(SANDBOX_ROOT) !== join(resolve(TOOL_ROOT), ".sandbox")) throw new Error("invalid sandbox cleanup target");
	rmSync(SANDBOX_ROOT, { recursive: true, force: true });
}

/** A private temporary directory outside the home, for one-off fixtures. */
export function makeTempDir(prefix = "mstore-oracle-") {
	return mkdtempSync(join(SANDBOX_ROOT, prefix));
}
