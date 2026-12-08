/**
 * S8 — renderers.
 *
 * `renderCall` and `renderResult` of both plugins are captured with the
 * recording theme, once with the recording pi-tui stub (component tree) and
 * once with the REAL installed pi-tui (width-rendered lines at 80 and 120).
 *
 * The `isError` icon is part of the capture: the plugin asks for the error
 * icon when `result.isError` is set, but the TUI never passes `isError` to
 * `renderResult` (see the H group), so the success icon is what Pi draws.
 */

import { makeHome } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase } from "./_common.mjs";
import { makeTheme } from "../theme.mjs";
import { renderTree, serializeTree } from "../render.mjs";
import { tuiMode } from "../hooks.mjs";

export const group = "S8";

const RESULTS_PAYLOAD = {
	results: [
		{ id: 1, score: 0.5, topic: "topic-a", content: "body-a", kind: "fact", importance: 2 },
		{ id: 2, score: 0.25, topic: "topic-b", content: "body-b", kind: "decision" },
	],
};

const WALK_PAYLOAD = {
	walk: [
		{ depth: 0, id: 1, via_kind: "related", topic: "root", kind: "fact", score: 0.5 },
		{ depth: 1, id: 2, via_kind: "caused", topic: "child", kind: "fact", score: 0.25 },
	],
};

export async function run(ctx) {
	const cases = [];
	const home = makeHome("s8-home");
	const env = { HOME: home, USERPROFILE: home, MSTORE_BIN: ctx.sandbox.fixturePath };

	/** Capture one renderer call in both passes. */
	async function capture(id, plugin, method, args, result, options) {
		tuiMode.value = "stub";
		const stubInst = await loadPlugin(plugin, env);
		const stubTheme = makeTheme();
		let stubTree = null;
		let stubError = null;
		try {
			const component =
				method === "renderCall"
					? stubInst.tool.renderCall(args, stubTheme)
					: stubInst.tool.renderResult(result, options ?? { expanded: false }, stubTheme);
			stubTree = serializeTree(component);
		} catch (e) {
			stubError = e instanceof Error ? e.message : String(e);
		}

		tuiMode.value = "real";
		const realInst = await loadPlugin(plugin, env);
		const realTheme = makeTheme();
		let realTree = null;
		let realError = null;
		try {
			const component =
				method === "renderCall"
					? realInst.tool.renderCall(args, realTheme)
					: realInst.tool.renderResult(result, options ?? { expanded: false }, realTheme);
			realTree = { width80: renderTree(component, 80), width120: renderTree(component, 120) };
		} catch (e) {
			realError = e instanceof Error ? e.message : String(e);
		}

		cases.push(
			makeCase(id, "render", { plugin, method, args, result: result ?? null, options: options ?? null }, {
				recordingPass: { error: stubError, tree: stubTree },
				realPass: { error: realError, tree: realTree },
			}),
		);
	}

	await capture("S8-memory-render-call-recall", "memory", "renderCall", { action: "recall", query: "hello world", k: 5, hybrid: true });
	await capture("S8-memory-render-call-store", "memory", "renderCall", { action: "store", kind: "fact", topic: "topic" });
	await capture("S8-memory-render-call-link", "memory", "renderCall", { action: "link", from: 1, edge_kind: "related", to: 2 });
	await capture("S8-memory-render-call-walk", "memory", "renderCall", { action: "walk", from: 3 });
	await capture("S8-memory-render-call-set-status", "memory", "renderCall", { action: "set_status", id: 7, status: "open" });
	await capture(
		"S8-memory-render-result-results",
		"memory",
		"renderResult",
		{},
		{ content: [{ type: "text", text: "[1] (0.500) topic-a\nbody-a" }], details: RESULTS_PAYLOAD },
	);
	await capture(
		"S8-memory-render-result-walk",
		"memory",
		"renderResult",
		{},
		{ content: [{ type: "text", text: "walk" }], details: WALK_PAYLOAD },
	);
	await capture("S8-sleep-time-render-call-status", "sleep_time", "renderCall", { action: "status" });
	await capture(
		"S8-sleep-time-render-result-ok",
		"sleep_time",
		"renderResult",
		{},
		{ content: [{ type: "text", text: "daemon alive (PID 42)" }], details: { pid: 42, alive: true } },
	);

	await capture("S8-sleep-time-render-call-kick", "sleep_time", "renderCall", { action: "kick" });
	await capture("S8-sleep-time-render-call-missing", "sleep_time", "renderCall", {});
	await capture("S8-sleep-time-render-result-error", "sleep_time", "renderResult", {},
		{ content: [{ type: "text", text: "consolidate failed (exit 1)" }], isError: true });
	await capture("S8-sleep-time-render-result-empty", "sleep_time", "renderResult", {}, { content: [] });
	await capture("S8-sleep-time-render-result-nontext", "sleep_time", "renderResult", {},
		{ content: [{ type: "image", data: "", mimeType: "image/png" }] });
	await capture("S8-sleep-time-render-result-expanded-long", "sleep_time", "renderResult", {},
		{ content: [{ type: "text", text: "consolidate OK\n" + "word ".repeat(40) }] }, { expanded: true });

	tuiMode.value = "stub";
	return { group, cases };
}
