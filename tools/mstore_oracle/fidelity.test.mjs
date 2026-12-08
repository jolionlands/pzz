import assert from "node:assert/strict";
import { test } from "node:test";
import { Normalizer } from "./lib/normalize.mjs";
import { normalizeCase } from "./lib/normalize-case.mjs";

test("own __proto__ survives normalization without becoming the prototype", () => {
	const n = new Normalizer();
	n.addPath("<ROOT>", "/synthetic");
	const input = JSON.parse('{"id":1,"__proto__":{"polluted":"/synthetic"}}');
	const out = n.value(input);
	assert.equal(Object.hasOwn(out, "__proto__"), true);
	assert.equal(Object.getPrototypeOf(out), Object.prototype);
	assert.equal(out.polluted, undefined);
	assert.deepEqual(JSON.parse(JSON.stringify(out)), JSON.parse('{"id":1,"__proto__":{"polluted":"<ROOT>"}}'));
	assert.equal(input.__proto__.polluted, "/synthetic");
});

test("ordinary and nested objects do not acquire a proto key or inherited data", () => {
	const n = new Normalizer();
	assert.deepEqual(n.value({ id: 1 }), { id: 1 });
	const input = Object.create({ inherited: true });
	input.nested = [JSON.parse('{"__proto__":null,"constructor":"data"}')];
	const out = n.value(input);
	assert.equal(Object.hasOwn(out, "__proto__"), false);
	assert.equal(Object.hasOwn(out, "inherited"), false);
	assert.equal(Object.hasOwn(out.nested[0], "__proto__"), true);
	assert.equal(Object.getPrototypeOf(out.nested[0]), Object.prototype);
	assert.equal(out.nested[0].__proto__, null);
	assert.equal(out.nested[0].constructor, "data");
});

function pidCase(content, id = "S5-alive-pid-with-suffix-no-spawn") {
	const n = new Normalizer();
	n.addPid(43210);
	n.addPid(54321); // Even another registered child is the wrong suffix-probe PID.
	return normalizeCase(n, {
		id, layer: "daemon-lifecycle",
		input: { pidFileContent: "43210junk" },
		observed: { pidFileContent: content, spawnCalls: [] },
	}, "S5");
}

test("PID suffix normalization follows observed registered identity, not case ID", () => {
	for (const id of ["S5-alive-pid-with-suffix-no-spawn", "S5-unrelated-label"]) {
		const out = pidCase("43210junk", id);
		assert.equal(out.input.pidFileContent, "<live-child-pid>junk");
		assert.equal(out.observed.pidFileContent, "<live-child-pid>junk");
		assert.equal(pidCase("43210DIFFERENT\n", id).observed.pidFileContent, "<live-child-pid>DIFFERENT\n");
		assert.equal(pidCase("43210", id).observed.pidFileContent, "$PID");
	}
});

for (const raw of [null, undefined, "", "99999junk", "54321junk", "432100junk", "043210junk", "wrong", "junk43210"]) {
	test(`missing/wrong PID observation remains raw: ${JSON.stringify(raw)}`, () => {
		assert.equal(pidCase(raw).observed.pidFileContent, raw);
	});
}

test("S5 unset deletes inherited MSTORE_BIN and actually spawns bare mstore", async () => {
	assert.equal(process.version, "v25.9.0", "use the pinned oracle Node");
	const { createSandbox, removeSandbox, resetEnv } = await import("./lib/sandbox.mjs");
	const { cleanupChildren, settleChildren } = await import("./lib/procs.mjs");
	const { spyMode } = await import("./lib/hooks.mjs");
	const { run } = await import("./lib/groups/s5.mjs");
	const cwd = process.cwd();
	try {
		const sandbox = createSandbox();
		assert.equal(process.env.MSTORE_BIN, sandbox.fixturePath, "start with inherited override");
		const result = await run({ sandbox });
		await settleChildren();
		assert.equal(result.cases.length, 20, "retain all S5 scenarios");
		const observed = result.cases.find(c => c.id === "S5-mstore-bin-unset").observed;
		assert.equal(observed.mstoreBinEnv, null, "actual load environment must omit MSTORE_BIN");
		assert.equal(observed.spawnCalls.length, 1);
		assert.equal(observed.spawnCalls[0].command, "mstore");
		assert.deepEqual(observed.spawnCalls[0].args, ["daemon", "--interval-s", "3600"]);
		const absolute = result.cases.find(c => c.id === "S5-mstore-bin-absolute").observed;
		assert.equal(absolute.mstoreBinEnv, sandbox.fixturePath);
		assert.equal(absolute.spawnCalls[0].command, sandbox.fixturePath);

		// Genuine on-disk negative controls: read the actual suffix probe's
		// file, remove it, then replace it with wrong content. Feed each real
		// observation through the same normalization boundary as the runner.
		const { readFileSync, unlinkSync, writeFileSync } = await import("node:fs");
		const { join } = await import("node:path");
		const { pidFilePath } = await import("./lib/groups/s2.mjs");
		const probe = result.cases.find(c => c.id === "S5-alive-pid-with-suffix-no-spawn");
		const file = pidFilePath(join(sandbox.homes, "s5-alive-pid-with-suffix-no-spawn"));
		const n = new Normalizer();
		n.addPid(probe.input.pidFileContent.match(/^\d+/)[0]);
		const observe = () => {
			let content;
			try { content = readFileSync(file, "utf8"); }
			catch (e) { if (e.code !== "ENOENT") throw e; content = null; }
			return normalizeCase(n, { ...probe, observed: { ...probe.observed, pidFileContent: content } }, "S5").observed.pidFileContent;
		};
		assert.equal(observe(), "<live-child-pid>junk");
		unlinkSync(file);
		assert.equal(observe(), null, "normalization must not invent a missing PID file");
		writeFileSync(file, "wrong-pid-content", "utf8");
		assert.equal(observe(), "wrong-pid-content", "normalization must not repair a wrong PID file");
	} finally {
		process.chdir(cwd);
		await cleanupChildren();
		spyMode.value = false;
		resetEnv();
		removeSandbox();
	}
});
