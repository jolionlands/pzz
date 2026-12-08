/**
 * S2 — PID file parsing (`sleep_time`).
 *
 * `readPid()` reads the PID file, trims it and runs `parseInt(raw, 10)`; the
 * result is used only when it is finite and greater than zero. These cases pin
 * the parse for every interesting file content, including the failure mode
 * (missing file, directory, unreadable bytes).
 */

import { join } from "node:path";
import { createHash } from "node:crypto";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { makeHome } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase, runCase } from "./_common.mjs";

export const group = "S2";

export function pidFilePath(home) {
	return join(home, ".pi", "agent", "memory", "mstore", "daemon.pid");
}

/** The PID file contents exercised by this group. */
export function pidFileCases() {
	const MiB = 1024 * 1024;
	return [
		{ id: "missing-file", kind: "missing" },
		{ id: "empty-file", kind: "bytes", bytes: Buffer.alloc(0) },
		{ id: "whitespace-only", kind: "bytes", bytes: Buffer.from("   \n\t  ") },
		{ id: "newline-only", kind: "bytes", bytes: Buffer.from("\n") },
		{ id: "crlf-only", kind: "bytes", bytes: Buffer.from("\r\n") },
		{ id: "pid-123", kind: "bytes", bytes: Buffer.from("123") },
		{ id: "pid-with-newline", kind: "bytes", bytes: Buffer.from("123\n") },
		{ id: "pid-with-crlf", kind: "bytes", bytes: Buffer.from("123\r\n") },
		{ id: "pid-spaces", kind: "bytes", bytes: Buffer.from("  42  ") },
		{ id: "pid-plus-sign", kind: "bytes", bytes: Buffer.from("+7") },
		{ id: "pid-negative", kind: "bytes", bytes: Buffer.from("-5") },
		{ id: "pid-zero", kind: "bytes", bytes: Buffer.from("0") },
		{ id: "pid-plus-zero", kind: "bytes", bytes: Buffer.from("+0") },
		{ id: "pid-negative-zero", kind: "bytes", bytes: Buffer.from("-0") },
		{ id: "pid-leading-zeros", kind: "bytes", bytes: Buffer.from("007") },
		{ id: "pid-not-a-number", kind: "bytes", bytes: Buffer.from("abc") },
		{ id: "pid-digits-then-letters", kind: "bytes", bytes: Buffer.from("12abc") },
		{ id: "pid-hex-literal", kind: "bytes", bytes: Buffer.from("0x10") },
		{ id: "pid-exponent", kind: "bytes", bytes: Buffer.from("1e3") },
		{ id: "pid-float", kind: "bytes", bytes: Buffer.from("12.5") },
		{ id: "pid-float-exponent", kind: "bytes", bytes: Buffer.from("1.5e3") },
		{ id: "pid-underscore", kind: "bytes", bytes: Buffer.from("1_000") },
		{ id: "pid-20-digits", kind: "bytes", bytes: Buffer.from("12345678901234567890") },
		{ id: "pid-int32-max", kind: "bytes", bytes: Buffer.from("2147483647") },
		{ id: "pid-int32-max-plus-one", kind: "bytes", bytes: Buffer.from("2147483648") },
		{ id: "pid-uint32-max", kind: "bytes", bytes: Buffer.from("4294967295") },
		{ id: "pid-uint32-max-plus-one", kind: "bytes", bytes: Buffer.from("4294967296") },
		{ id: "pid-above-2-53", kind: "bytes", bytes: Buffer.from("9007199254740993") },
		{ id: "pid-bom-prefix", kind: "bytes", bytes: Buffer.from("\uFEFF123", "utf8") },
		{ id: "pid-nul-prefix", kind: "bytes", bytes: Buffer.from("\u0000123", "utf8") },
		{ id: "pid-nul-suffix", kind: "bytes", bytes: Buffer.from("123\u0000", "utf8") },
		{ id: "pid-replacement-char", kind: "bytes", bytes: Buffer.from("\uFFFD123", "utf8") },
		{ id: "pid-invalid-utf8", kind: "bytes", bytes: Buffer.from([0xff, 0xfe, 0x31, 0x32, 0x33]) },
		{ id: "pid-arabic-indic-digit", kind: "bytes", bytes: Buffer.from("\u0663", "utf8") },
		{ id: "pid-vulgar-fraction", kind: "bytes", bytes: Buffer.from("\u00BD", "utf8") },
		{ id: "pid-one-mib-digits", kind: "bytes", bytes: Buffer.alloc(MiB, 0x39) },
		{ id: "pid-one-mib-zeros", kind: "bytes", bytes: Buffer.alloc(MiB, 0x30) },
		{ id: "pid-one-mib-spaces", kind: "bytes", bytes: Buffer.alloc(MiB, 0x20) },
		{ id: "pid-infinity", kind: "bytes", bytes: Buffer.from("Infinity") },
		{ id: "pid-directory-instead-of-file", kind: "directory" },
	];
}

export async function run(ctx) {
	const cases = [];
	const home = makeHome("s2-home");
	const env = { HOME: home, USERPROFILE: home, MSTORE_BIN: ctx.sandbox.fixturePath };
	const inst = await loadPlugin("sleep_time", env);
	const pidFile = pidFilePath(home);

	for (const testCase of pidFileCases()) {
		// `recursive` so the "directory instead of file" case can be cleaned up.
		rmSync(pidFile, { force: true, recursive: true });
		if (testCase.kind === "bytes") {
			writeFileSync(pidFile, testCase.bytes);
		} else if (testCase.kind === "directory") {
			mkdirSync(pidFile, { recursive: true });
		}
		const { outcome } = await runCase(inst, { action: "status" }, {
			scenario: { stdout: [], exit: 0 },
			name: `${group}-${testCase.id}`,
		});
		cases.push(
			makeCase(`${group}-${testCase.id}`, "pid-parse", {
				plugin: "sleep_time",
				action: "status",
				pidFileKind: testCase.kind,
				pidFileBytes:
					testCase.kind === "bytes"
						? testCase.bytes.length > 64
							? { length: testCase.bytes.length, sha256: createHash("sha256").update(testCase.bytes).digest("hex") }
							: testCase.bytes.toString("utf8")
						: null,
			}, {
				pid: outcome.result?.details?.pid ?? null,
				alive: outcome.result?.details?.alive ?? null,
				text: outcome.result?.content?.[0]?.text ?? null,
				threw: outcome.threw,
			}),
		);
	}
	rmSync(pidFile, { force: true, recursive: true });

	return { group, cases };
}
