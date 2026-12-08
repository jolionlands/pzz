/**
 * M4 — required-argument failures of the `memory` tool.
 *
 * `buildArgs` throws for a missing required argument; the plugin catches the
 * throw INSIDE `execute` and RETURNS the failure text (Pi then stores it as a
 * non-error result). These cases capture the exact text, the `isError`
 * property as returned, the absence of `details`, and the fact that no child
 * process was started.
 */

import { makeHome } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase, runCase } from "./_common.mjs";

export const group = "M4";

const CASES = [
	{ id: "recall-no-query", params: { action: "recall" } },
	{ id: "recall-query-null", params: { action: "recall", query: null } },
	{ id: "recall-query-empty-string", params: { action: "recall", query: "" } },
	{ id: "recall-query-zero", params: { action: "recall", query: 0 } },
	{ id: "recall-query-false", params: { action: "recall", query: false } },
	{ id: "store-no-topic", params: { action: "store", content: "body" } },
	{ id: "store-topic-empty-string", params: { action: "store", topic: "", content: "body" } },
	{ id: "store-topic-null", params: { action: "store", topic: null, content: "body" } },
	{ id: "store-no-content", params: { action: "store", topic: "t" } },
	{ id: "store-content-null", params: { action: "store", topic: "t", content: null } },
	{ id: "store-content-empty-string-is-allowed", params: { action: "store", topic: "t", content: "" } },
	{ id: "link-no-from", params: { action: "link", to: 2, edge_kind: "related" } },
	{ id: "link-from-null", params: { action: "link", from: null, to: 2, edge_kind: "related" } },
	{ id: "link-no-to", params: { action: "link", from: 1, edge_kind: "related" } },
	{ id: "link-to-null", params: { action: "link", from: 1, to: null, edge_kind: "related" } },
	{ id: "link-no-edge-kind", params: { action: "link", from: 1, to: 2 } },
	{ id: "link-edge-kind-empty-string", params: { action: "link", from: 1, to: 2, edge_kind: "" } },
	{ id: "walk-no-from", params: { action: "walk" } },
	{ id: "walk-from-null", params: { action: "walk", from: null } },
	{ id: "invalidate-no-from", params: { action: "invalidate", to: 2 } },
	{ id: "invalidate-no-to", params: { action: "invalidate", from: 1 } },
	{ id: "set_status-no-id", params: { action: "set_status", status: "open" } },
	{ id: "set_status-id-null", params: { action: "set_status", id: null, status: "open" } },
	{ id: "set_status-no-status", params: { action: "set_status", id: 1 } },
	{ id: "set_status-status-empty-string", params: { action: "set_status", id: 1, status: "" } },
	{ id: "alias_add-no-canonical", params: { action: "alias_add", alias: "a" } },
	{ id: "alias_add-no-alias", params: { action: "alias_add", canonical: "c" } },
	{ id: "alias_find-no-topic", params: { action: "alias_find" } },
	{ id: "alias_find-topic-empty-string", params: { action: "alias_find", topic: "" } },
	{ id: "link-from-zero-is-allowed", params: { action: "link", from: 0, to: 2, edge_kind: "related" } },
	{ id: "walk-from-zero-is-allowed", params: { action: "walk", from: 0 } },
	{ id: "invalidate-from-zero-is-allowed", params: { action: "invalidate", from: 0, to: 2 } },
	{ id: "invalidate-to-zero-is-allowed", params: { action: "invalidate", from: 1, to: 0 } },
	{ id: "set_status-id-zero-is-allowed", params: { action: "set_status", id: 0, status: "open" } },
	{ id: "unknown-action", params: { action: "not_an_action" } },
];

export async function run(ctx) {
	const cases = [];
	const home = makeHome("m4-home");
	const env = { HOME: home, USERPROFILE: home, MSTORE_BIN: ctx.sandbox.fixturePath };
	const inst = await loadPlugin("memory", env);

	for (const testCase of CASES) {
		const { outcome, invocations } = await runCase(inst, testCase.params, {
			scenario: { stdout: [], exit: 0 },
			name: `${group}-${testCase.id}`,
		});
		cases.push(
			makeCase(`${group}-${testCase.id}`, "required-args", {
				plugin: "memory",
				params: testCase.params,
			}, {
				threw: outcome.threw,
				errorMessage: outcome.errorMessage,
				resultKeys: outcome.result?.keys ?? null,
				hasIsError: outcome.result?.hasIsError ?? null,
				isError: outcome.result?.isError ?? null,
				hasDetails: outcome.result?.hasDetails ?? null,
				text: outcome.result?.content?.[0]?.text ?? null,
				invocationCount: invocations.length,
			}),
		);
	}

	return { group, cases };
}
