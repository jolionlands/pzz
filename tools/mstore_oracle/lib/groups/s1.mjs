/**
 * S1 — `sleep_time` registration and load-time side effect.
 *
 * Covers: the parameter schema (JSON + sha256, cross-checked against the pz
 * argument corpus), the description and label, the load-side effect (the
 * factory starts the daemon before registering the tool) and the registration
 * surface (exactly one `registerTool`, no other registration).
 */

import { join } from "node:path";
import { readFileSync } from "node:fs";
import { REPO_ROOT } from "../hooks.mjs";
import { makeHome, writeScenario, logPath, readInvocations, applyEnv } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase, sha256 } from "./_common.mjs";

export const group = "S1";

function corpusSchema(id) {
	const corpus = JSON.parse(readFileSync(join(REPO_ROOT, "src/core/tools/pi_args_reference.json"), "utf8"));
	const entry = corpus.schemas.find((e) => e.id === id);
	return entry ? entry.parameters : null;
}

export async function run(ctx) {
	const cases = [];
	const home = makeHome("s1-home");
	const scenario = writeScenario({ stdout: [], exit: 0 });
	const log = logPath("s1-load");
	applyEnv({ PZ_FIXTURE_SCRIPT: scenario, PZ_FIXTURE_LOG: log });

	const env = { HOME: home, USERPROFILE: home, MSTORE_BIN: ctx.sandbox.fixturePath };
	const inst = await loadPlugin("sleep_time", env);
	const invocations = readInvocations(log);
	const tool = inst.tool;
	const schemaJson = JSON.stringify(tool.parameters);
	const corpus = corpusSchema("plugin-sleep_time");

	cases.push(
		makeCase("S1-schema-vs-pz-argument-corpus", "registration", {
			plugin: "sleep_time",
			corpusEntry: "plugin-sleep_time",
		}, {
			schemaJson,
			schemaSha256: sha256(schemaJson),
			corpusSchemaSha256: corpus === null ? null : sha256(corpus),
			schemaEqualsCorpus: schemaJson === corpus,
		}),
	);

	cases.push(
		makeCase("S1-description-and-label", "registration", { plugin: "sleep_time" }, {
			name: tool.name,
			label: tool.label,
			description: tool.description,
			descriptionSha256: sha256(tool.description),
			definitionKeys: Object.keys(tool).sort(),
		}),
	);

	cases.push(
		makeCase("S1-load-side-effect", "load", {
			plugin: "sleep_time",
			note: "the factory starts the daemon before it registers the tool",
		}, {
			invocationCountAtLoad: invocations.length,
			invocationArgv: invocations[0]?.argv ?? null,
			registrationMethods: inst.registrations.map((r) => r.method),
			registeredToolCount: inst.tools.length,
		}),
	);

	cases.push(
		makeCase("S1-registration-surface", "load", { plugin: "sleep_time" }, {
			registrations: inst.registrations,
			registeredToolCount: inst.tools.length,
			toolNames: inst.tools.map((t) => t.name),
		}),
	);

	return { group, cases };
}
