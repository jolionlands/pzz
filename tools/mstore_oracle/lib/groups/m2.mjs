/**
 * M2 — `memory` action to argv.
 *
 * Every case drives the real plugin against the fake `mstore` executable and
 * records the argv the child actually received. Each parameter set is executed
 * twice: once in LOCAL mode (no `~/.config/mstore/remote.json`) and once in
 * SHARED mode (the file exists), so the executable prefix and the `--cli`
 * marker are evidence, not assumptions.
 *
 * The parameter sets follow the plugin's own `buildArgs` switch: for every
 * action one minimal set, one set with all of that action's optional
 * parameters, one set with the optional string parameters emptied, and sets
 * that vary `silo` / `dir`. On top of that: JS number formatting, undeclared
 * `consolidate` keys, boolean flags and empty-string parameters.
 */

import { join } from "node:path";
import { makeHome, writeRemoteConfig } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase, runCase, cliArgs } from "./_common.mjs";

export const group = "M2";

const OPTIONAL = {
	index: { topic_prefix: "prefix", limit: 25 },
	recall: {
		fast: true,
		k: 7,
		topic: "topic-1",
		kind: "fact",
		lambda: 0.5,
		boost: 2,
		importance_weight: 0.25,
		include_deprecated: true,
		hybrid: true,
		hyde: true,
		rerank: true,
		ppr: true,
		rerank_k: 10,
		ppr_seeds: 5,
		ppr_damping: 0.5,
		edge_layers: "0,1",
	},
	store: {
		kind: "decision",
		importance: 3.5,
		link_to: "7:related",
		supersede: 42,
		ttl_seconds: 3600,
		singleton: true,
	},
	link: { weight: 0.5, decay: 0.1 },
	walk: { depth: 3, edge_kind: "caused", include_invalid: true },
	stats: {},
	dump: { id: 9 },
	invalidate: { edge_kind: "contradicts" },
	set_status: {},
	reflect: {},
	consolidate: {},
	alias_add: {},
	alias_find: {},
	alias_list: {},
};

const REQUIRED = {
	index: {},
	recall: { query: "q" },
	store: { topic: "topic-1", content: "body" },
	link: { from: 1, to: 2, edge_kind: "related" },
	walk: { from: 1 },
	stats: {},
	dump: {},
	invalidate: { from: 1, to: 2 },
	set_status: { id: 9, status: "resolved" },
	reflect: {},
	consolidate: {},
	alias_add: { canonical: "Canon", alias: "Al" },
	alias_find: { topic: "topic-1" },
	alias_list: {},
};

const STRING_PARAMS = {
	index: ["topic_prefix"],
	recall: ["topic", "edge_layers"],
	store: ["link_to"],
	link: [],
	walk: [],
	stats: [],
	dump: [],
	invalidate: [],
	set_status: [],
	reflect: [],
	consolidate: [],
	alias_add: [],
	alias_find: [],
	alias_list: [],
};

const ACTIONS = Object.keys(REQUIRED);

function base(action, extra) {
	return { action, ...REQUIRED[action], ...extra };
}

/** The parameter sets exercised by this group. */
export function parameterSets() {
	const sets = [];
	for (const action of ACTIONS) {
		const optional = OPTIONAL[action];
		sets.push({ id: `${action}-minimal`, params: base(action) });
		sets.push({ id: `${action}-all-optional`, params: base(action, { ...optional }) });
		const emptied = {};
		for (const key of STRING_PARAMS[action]) emptied[key] = "";
		sets.push({ id: `${action}-empty-strings`, params: base(action, emptied) });
		sets.push({ id: `${action}-silo`, params: base(action, { silo: "proj" }) });
		sets.push({ id: `${action}-dir`, params: base(action, { dir: "/tmp/store" }) });
		sets.push({ id: `${action}-silo-empty`, params: base(action, { silo: "" }) });
		sets.push({ id: `${action}-dir-empty`, params: base(action, { dir: "" }) });
		sets.push({ id: `${action}-silo-and-dir`, params: base(action, { silo: "proj", dir: "/tmp/store" }) });
	}

	// JS number formatting (String(value) in pushOpt).
	for (const [index, value] of [0, -0, 1e21, 1e-7, 0.1, 9007199254740992, 1.5, 9007199254740993].entries()) {
		sets.push({ id: `number-k-${index}-${value}`, params: base("recall", { k: value }) });
		sets.push({ id: `number-from-${index}-${value}`, params: base("link", { from: value }) });
		sets.push({ id: `number-id-${index}-${value}`, params: base("dump", { id: value }) });
		sets.push({ id: `number-depth-${index}-${value}`, params: base("walk", { depth: value }) });
	}

	// Undeclared keys (no additionalProperties:false) read by `consolidate`.
	for (const key of ["min_cluster", "threshold", "target_cluster", "min_importance"]) {
		sets.push({ id: `undeclared-${key}-object`, params: base("consolidate", { [key]: { a: 1 } }) });
		sets.push({ id: `undeclared-${key}-array`, params: base("consolidate", { [key]: [1, 2] }) });
		sets.push({ id: `undeclared-${key}-bool`, params: base("consolidate", { [key]: true }) });
		sets.push({ id: `undeclared-${key}-string`, params: base("consolidate", { [key]: "12" }) });
	}
	sets.push({ id: "undeclared-unknown-key", params: base("consolidate", { totally_unknown: "x" }) });
	sets.push({ id: "undeclared-null-value", params: base("consolidate", { min_cluster: null }) });

	// Boolean flags are only pushed when truthy.
	sets.push({ id: "recall-boolean-flags-false", params: base("recall", { fast: false, hybrid: false, hyde: false, rerank: false, ppr: false, include_deprecated: false }) });
	sets.push({ id: "recall-boolean-flags-true", params: base("recall", { fast: true, hybrid: true, hyde: true, rerank: true, ppr: true, include_deprecated: true }) });
	sets.push({ id: "store-singleton-false", params: base("store", { singleton: false }) });
	sets.push({ id: "walk-include-invalid-false", params: base("walk", { include_invalid: false }) });

	// Identifier 0 is accepted where only null is rejected.
	sets.push({ id: "link-zero-ids", params: base("link", { from: 0, to: 0 }) });
	sets.push({ id: "invalidate-zero-ids", params: base("invalidate", { from: 0, to: 0 }) });

	// `context` is prepended to the query.
	sets.push({ id: "recall-with-context", params: base("recall", { context: "ctx" }) });
	// An empty context is falsy: the query is used alone (no "\n\n" separator).
	sets.push({ id: "recall-with-empty-context", params: base("recall", { context: "" }) });

	return sets;
}

export async function run(ctx) {
	const cases = [];
	const sets = parameterSets();

	const localHome = makeHome("m2-local-home");
	const sharedHome = makeHome("m2-shared-home");
	writeRemoteConfig(sharedHome);

	const envs = {
		local: { HOME: localHome, USERPROFILE: localHome, MSTORE_BIN: ctx.sandbox.fixturePath },
		shared: { HOME: sharedHome, USERPROFILE: sharedHome, MSTORE_BIN: ctx.sandbox.fixturePath },
	};

	// One plugin instance per mode: the module-level constants are frozen at
	// import time, which is exactly what Pi does per process.
	const instances = {
		local: await loadPlugin("memory", envs.local),
		shared: await loadPlugin("memory", envs.shared),
	};

	for (const set of sets) {
		for (const mode of ["local", "shared"]) {
			const { outcome, invocations } = await runCase(instances[mode], set.params, {
				scenario: { stdout: [], exit: 0 },
				name: `${group}-${mode}`,
			});
			const invocation = invocations[0] ?? null;
			const argv = invocation ? invocation.argv : null;
			const usedSharedPrefix = Array.isArray(argv) && argv[0]?.endsWith("mstore_remote.py") && argv[1] === "--config";
			cases.push(
				makeCase(`${group}-${set.id}-${mode}`, "argv", {
					plugin: "memory",
					mode,
					params: set.params,
				}, {
					invocationCount: invocations.length,
					argv,
					cliArgs: cliArgs(invocation, usedSharedPrefix ? "shared" : "local"),
					usedSharedPrefix,
					argvContainsDirFlag: Array.isArray(argv) ? argv.includes("--dir") : null,
					resultText: outcome.threw ? null : outcome.result?.content?.[0]?.text ?? null,
					threw: outcome.threw,
				}),
			);
		}
	}

	return { group, cases };
}
