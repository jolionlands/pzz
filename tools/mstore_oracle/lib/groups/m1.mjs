/**
 * M1 — `memory` registration.
 *
 * Covers: tool name, label, both description variants (shared / local), the
 * parameter schema (JSON + sha256, cross-checked against the pz argument
 * corpus), the absence of any other registration, and the environment
 * permutations of `MSTORE_REMOTE_CONFIG` (file, directory, missing, empty
 * string) that decide the description at registration time.
 */

import { join } from "node:path";
import { readFileSync } from "node:fs";
import { REPO_ROOT } from "../hooks.mjs";
import { makeHome, writeRemoteConfig, ensureDir } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase, sha256 } from "./_common.mjs";

export const group = "M1";

function corpusSchema(id) {
	const corpus = JSON.parse(readFileSync(join(REPO_ROOT, "src/core/tools/pi_args_reference.json"), "utf8"));
	const entry = corpus.schemas.find((e) => e.id === id);
	return entry ? entry.parameters : null;
}

function describeRegistration(inst) {
	const tool = inst.tool;
	const schemaJson = JSON.stringify(tool.parameters);
	return {
		name: tool.name,
		label: tool.label,
		description: tool.description,
		descriptionSha256: sha256(tool.description),
		schemaJson,
		schemaSha256: sha256(schemaJson),
		definitionKeys: Object.keys(tool).sort(),
		registrations: inst.registrations,
		registeredToolCount: inst.tools.length,
	};
}

export async function run(ctx) {
	const cases = [];
	const home = makeHome("m1-home");
	const homeNoRemote = makeHome("m1-home-no-remote");
	const remoteFile = join(home, ".config", "mstore", "remote.json");
	writeRemoteConfig(home);
	const remoteDir = ensureDir(join(home, ".config", "mstore", "remote-dir"));

	const baseEnv = { HOME: home, USERPROFILE: home, MSTORE_BIN: ctx.sandbox.fixturePath };

	const permutations = [
		{
			id: "M1-remote-config-file",
			env: { ...baseEnv, MSTORE_REMOTE_CONFIG: remoteFile },
			expect: "shared",
		},
		{
			id: "M1-remote-config-missing",
			env: { ...baseEnv, MSTORE_REMOTE_CONFIG: join(home, ".config", "mstore", "absent.json") },
			expect: "local",
		},
		{
			id: "M1-remote-config-is-directory",
			env: { ...baseEnv, MSTORE_REMOTE_CONFIG: remoteDir },
			expect: "shared",
		},
		{
			id: "M1-remote-config-empty-string",
			env: { ...baseEnv, MSTORE_REMOTE_CONFIG: "" },
			expect: "shared",
		},
		{
			id: "M1-remote-config-empty-string-no-default",
			env: {
				HOME: homeNoRemote,
				USERPROFILE: homeNoRemote,
				MSTORE_BIN: ctx.sandbox.fixturePath,
				MSTORE_REMOTE_CONFIG: "",
			},
			expect: "local",
		},
		{
			id: "M1-remote-config-default-present",
			env: { ...baseEnv },
			expect: "shared",
		},
		{
			id: "M1-remote-config-default-absent",
			env: {
				HOME: homeNoRemote,
				USERPROFILE: homeNoRemote,
				MSTORE_BIN: ctx.sandbox.fixturePath,
			},
			expect: "local",
		},
	];

	for (const permutation of permutations) {
		const inst = await loadPlugin("memory", permutation.env);
		const observed = describeRegistration(inst);
		const shared = observed.description.includes("Uses the AI Stack shared Mstore service across computers.");
		const local = observed.description.includes("Uses the local Mstore binary.");
		cases.push(
			makeCase(permutation.id, "registration", {
				plugin: "memory",
				env: {
					MSTORE_REMOTE_CONFIG:
						permutation.env.MSTORE_REMOTE_CONFIG === undefined
							? "<unset>"
							: permutation.env.MSTORE_REMOTE_CONFIG === ""
								? "<empty string>"
								: "<path>",
				},
				expectedVariant: permutation.expect,
			}, {
				...observed,
				descriptionVariant: shared ? "shared" : local ? "local" : "unknown",
			}),
		);
	}

	// The schema the plugin registers, cross-checked against the pz argument corpus.
	const inst = await loadPlugin("memory", baseEnv);
	const schemaJson = JSON.stringify(inst.tool.parameters);
	const corpus = corpusSchema("plugin-memory");
	cases.push(
		makeCase("M1-schema-vs-pz-argument-corpus", "registration", {
			plugin: "memory",
			corpusEntry: "plugin-memory",
		}, {
			schemaSha256: sha256(schemaJson),
			corpusSchemaSha256: corpus === null ? null : sha256(corpus),
			schemaEqualsCorpus: schemaJson === corpus,
			schemaJson,
			registrationMethods: inst.registrations.map((r) => r.method),
			registeredToolCount: inst.tools.length,
		}),
	);

	return { group, cases };
}
