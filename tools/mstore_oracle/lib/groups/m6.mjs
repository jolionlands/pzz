/**
 * M6 — result shaping of the `memory` tool.
 *
 * The plugin trims stdout, parses it as JSON and derives a summary text plus a
 * `details` object. These cases pin the exact summary text, the exact `details`
 * value, and the failure channel when the shaping code itself throws (a missing
 * `score`, a negative walk `depth`).
 *
 * Large payloads (the 1 MiB stdout cap) are recorded as length + sha256 + head
 * + tail instead of verbatim; the digest is exact, the reference stays small.
 */

import { makeHome } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase, runCase, payload, jsonPayload } from "./_common.mjs";

export const group = "M6";

const CAP = 1024 * 1024;

function stdoutCase(text) {
	return { stdout: [{ text }], exit: 0 };
}

function bytesCase(bytes) {
	return { stdout: [{ b64: Buffer.from(bytes).toString("base64") }], exit: 0 };
}

/**
 * The additional stdout payloads exercised by this group.
 *
 * They cover the shapes the brief lists for M6: result-set arities, ids of
 * every JSON type, score rounding edges, missing/odd fields, walk depths,
 * the other top-level shapes, whitespace/BOM padding, invalid UTF-8 and the
 * stdout cap boundary.
 */
export function extraStdoutCases() {
	const cases = [];
	const add = (id, scenario, note) => cases.push({ id: `extra-${id}`, scenario, note });
	const results = (items) => stdoutCase(JSON.stringify({ results: items }));
	const item = (extra) => ({ id: 1, score: 0.5, topic: "t", content: "c", ...extra });

	// --- the result set itself ------------------------------------------------
	add("results-two", results([item({ id: 1 }), item({ id: 2 })]), "two results");
	add("results-five", results([item({ id: 1 }), item({ id: 2 }), item({ id: 3 }), item({ id: 4 }), item({ id: 5 })]), "five results");
	add("results-ten", results(Array.from({ length: 10 }, (_, i) => item({ id: i + 1 }))), "ten results");
	add("results-not-array-object", stdoutCase(JSON.stringify({ results: { a: 1 } })), "results is an object");
	add("results-not-array-string", stdoutCase(JSON.stringify({ results: "x" })), "results is a string");
	add("results-not-array-number", stdoutCase(JSON.stringify({ results: 3 })), "results is a number");
	add("results-null", stdoutCase(JSON.stringify({ results: null })), "results is null");
	add("results-empty-with-extra-keys", stdoutCase(JSON.stringify({ results: [], total: 0 })), "empty results with extra keys");
	add("results-item-not-object", results(["x"]), "a result item that is a string");
	add("results-item-null", results([null]), "a result item that is null");
	add("results-duplicate-ids", results([item({ id: 7 }), item({ id: 7, topic: "u" })]), "two results with the same id");

	// --- ids of every JSON type ----------------------------------------------
	add("results-missing-id", results([{ score: 0.5, topic: "t", content: "c" }]), "id missing");
	add("results-id-zero", results([item({ id: 0 })]), "id 0");
	add("results-id-negative", results([item({ id: -1 })]), "id -1");
	add("results-id-float", results([item({ id: 1.5 })]), "id 1.5");
	add("results-id-big", results([item({ id: 9007199254740993 })]), "id above 2^53");
	add("results-id-empty-string", results([item({ id: "" })]), "id is an empty string");
	add("results-id-boolean-false", results([item({ id: false })]), "id is false");
	add("results-id-nested-object", results([item({ id: { a: 1 } })]), "id is an object");
	add("results-id-array", results([item({ id: [1, 2] })]), "id is an array");
	add("results-id-unicode", results([item({ id: "id-\u00e9\u4e2d" })]), "id is a non-ascii string");

	// --- score rounding ------------------------------------------------------
	for (const [id, score] of [
		["negative-zero", -0],
		["0-0005", 0.0005],
		["0-9995", 0.9995],
		["0-3333333333", 0.3333333333],
		["1e-7", 1e-7],
		["1e308", 1e308],
		["123456789-987654", 123456789.987654],
		["9007199254740993", 9007199254740993],
		["2", 2],
		["3-14159", 3.14159],
		["1-0000000000000002", 1.0000000000000002],
		["0-1", 0.1],
	]) {
		add(`results-score-${id}`, results([item({ score })]), `score.toFixed(3) of ${score}`);
	}

	// --- score types that are not numbers ------------------------------------
	add("results-score-null", results([item({ score: null })]), "score is null -> shaping throws");
	add("results-score-boolean", results([item({ score: true })]), "score is a boolean -> shaping throws");
	add("results-score-array", results([item({ score: [1] })]), "score is an array -> shaping throws");
	add("results-score-object", results([item({ score: { a: 1 } })]), "score is an object -> shaping throws");
	add("results-score-nan-literal", stdoutCase('{"results":[{"id":1,"score":NaN,"topic":"t","content":"c"}]}'), "NaN is not valid JSON -> raw stdout");
	add("results-score-infinity-literal", stdoutCase('{"results":[{"id":1,"score":Infinity,"topic":"t","content":"c"}]}'), "Infinity is not valid JSON -> raw stdout");

	// --- topic and content types ---------------------------------------------
	add("results-topic-null", results([item({ topic: null })]), "topic is null");
	add("results-topic-number", results([item({ topic: 42 })]), "topic is a number");
	add("results-topic-boolean", results([item({ topic: true })]), "topic is a boolean");
	add("results-topic-empty-string", results([item({ topic: "" })]), "topic is an empty string");
	add("results-topic-object", results([item({ topic: { a: 1 } })]), "topic is an object");
	add("results-topic-array", results([item({ topic: [1] })]), "topic is an array");
	add("results-content-null", results([item({ content: null })]), "content is null");
	add("results-content-number", results([item({ content: 42 })]), "content is a number");
	add("results-content-boolean", results([item({ content: true })]), "content is a boolean");
	add("results-content-empty-string", results([item({ content: "" })]), "content is an empty string");
	add("results-content-array", results([item({ content: [1] })]), "content is an array");
	add("results-content-object", results([item({ content: { a: 1 } })]), "content is an object");
	add("results-empty-topic-and-content", results([item({ topic: "", content: "" })]), "empty topic and content");
	add("results-content-with-newline", results([item({ content: "line1\nline2" })]), "content with a newline");
	add("results-content-with-tabs", results([item({ content: "a\tb" })]), "content with a tab");

	// --- unicode and special content -----------------------------------------
	add("results-unicode-topic", results([item({ topic: "caf\u00e9 \u4e2d\u6587" })]), "non-ascii topic");
	add("results-emoji-content", results([item({ content: "\u{1F600} ok" })]), "emoji content");
	add("results-lone-surrogate-content", stdoutCase('{"results":[{"id":1,"score":0.5,"topic":"t","content":"\\ud800"}]}'), "lone surrogate escape");
	add("results-html-content", results([item({ content: "<b>x</b>" })]), "html content");
	add("results-bracket-content", results([item({ topic: "[1]" })]), "brackets in the topic");
	add("results-format-content", results([item({ content: "%s ${x} \\n" })]), "format-like content");

	// --- extra result fields --------------------------------------------------
	add("results-kind-field", results([item({ kind: "fact" })]), "extra kind field");
	add("results-importance-field", results([item({ importance: 3 })]), "extra importance field");
	add("results-status-field", results([item({ status: "open" })]), "extra status field");
	add("results-extra-unknown-fields", results([item({ extra: 1, another: "x" })]), "unknown extra fields");

	// --- walk -----------------------------------------------------------------
	const walkItem = (extra) => ({ depth: 0, id: 1, via_kind: "related", topic: "t", ...extra });
	add("walk-two", stdoutCase(JSON.stringify({ walk: [walkItem({}), walkItem({ depth: 1, id: 2 })] })), "two walk entries");
	add("walk-five", stdoutCase(JSON.stringify({ walk: Array.from({ length: 5 }, (_, i) => walkItem({ depth: i, id: i + 1 })) })), "five walk entries");
	add("walk-depth-string", stdoutCase(JSON.stringify({ walk: [walkItem({ depth: "1" })] })), "depth is a string");
	add("walk-depth-null", stdoutCase(JSON.stringify({ walk: [walkItem({ depth: null })] })), "depth is null");
	add("walk-depth-float", stdoutCase(JSON.stringify({ walk: [walkItem({ depth: 1.5 })] })), "depth is a float");
	add("walk-depth-negative-two", stdoutCase(JSON.stringify({ walk: [walkItem({ depth: -2 })] })), "depth -2 -> shaping throws");
	add("walk-depth-large", stdoutCase(JSON.stringify({ walk: [walkItem({ depth: 40 })] })), "a deep indent");
	add("walk-missing-id", stdoutCase(JSON.stringify({ walk: [{ depth: 0, via_kind: "related", topic: "t" }] })), "id missing");
	add("walk-missing-topic", stdoutCase(JSON.stringify({ walk: [{ depth: 0, id: 1, via_kind: "related" }] })), "topic missing");
	add("walk-via-kind-null", stdoutCase(JSON.stringify({ walk: [walkItem({ via_kind: null })] })), "via_kind is null");
	add("walk-via-kind-unknown", stdoutCase(JSON.stringify({ walk: [walkItem({ via_kind: "invented" })] })), "via_kind is not a known kind");
	add("walk-via-kind-empty", stdoutCase(JSON.stringify({ walk: [walkItem({ via_kind: "" })] })), "via_kind is empty");
	add("walk-item-extra-fields", stdoutCase(JSON.stringify({ walk: [walkItem({ score: 0.5, kind: "fact" })] })), "extra walk fields");
	add("walk-item-not-object", stdoutCase(JSON.stringify({ walk: ["x"] })), "a walk entry that is a string");
	add("walk-item-null", stdoutCase(JSON.stringify({ walk: [null] })), "a walk entry that is null");
	add("walk-not-array-object", stdoutCase(JSON.stringify({ walk: { a: 1 } })), "walk is an object");
	add("walk-not-array-string", stdoutCase(JSON.stringify({ walk: "x" })), "walk is a string");
	add("walk-null", stdoutCase(JSON.stringify({ walk: null })), "walk is null");
	add("walk-empty-object-item", stdoutCase(JSON.stringify({ walk: [{}] })), "an empty walk entry");

	// --- other top level shapes -----------------------------------------------
	add("top-level-empty-object", stdoutCase("{}"), "an empty object");
	add("top-level-string", stdoutCase('"hello"'), "a top level string");
	add("top-level-whitespace-only", stdoutCase("   \n\t "), "whitespace only");
	add("top-level-newline-only", stdoutCase("\n"), "a single newline");
	add("top-level-crlf-only", stdoutCase("\r\n"), "a single CRLF");
	add("top-level-bom-only", stdoutCase("\uFEFF"), "a BOM only");
	add("top-level-duplicate-keys", stdoutCase('{"id":1,"id":2}'), "duplicate JSON keys");
	add("top-level-number-1e400", stdoutCase("1e400"), "a number that overflows to Infinity");
	add("top-level-number-negative-zero", stdoutCase("-0"), "negative zero");
	add("top-level-array-empty", stdoutCase("[]"), "an empty array");
	add("top-level-array-of-objects", stdoutCase('[{"id":1},{"id":2}]'), "an array of objects");
	add("top-level-proto-key", stdoutCase('{"__proto__":{"polluted":true},"id":1}'), "a __proto__ key");
	add("top-level-unicode-escape-key", stdoutCase('{"\\u0069d":1}'), "an escaped key");
	add("top-level-escaped-quotes", stdoutCase('{"id":"a\\"b"}'), "escaped quotes in a value");
	add("top-level-nested-object", stdoutCase('{"a":{"b":{"c":1}}}'), "a nested object");

	// --- padding --------------------------------------------------------------
	add("padding-crlf", stdoutCase("\r\n\r\n{}\r\n\r\n"), "CRLF padding");
	add("padding-tab", stdoutCase("\t\t{}\t\t"), "tab padding");
	add("padding-nbsp", stdoutCase("\u00A0{}\u00A0"), "non-breaking space padding");
	add("padding-zero-width", stdoutCallZeroWidth(), "zero width space padding");
	add("padding-trailing-newline", stdoutCase("{}\n"), "a trailing newline");
	add("padding-bom-and-whitespace", stdoutCase("\uFEFF  \n{}\n  "), "BOM plus whitespace");
	add("padding-form-feed", stdoutCase("\f{}\f"), "form feed padding");
	add("padding-vertical-tab", stdoutCase("\v{}\v"), "vertical tab padding");

	// --- invalid UTF-8 --------------------------------------------------------
	add("invalid-utf8-mid-string", bytesCase([0x7b, 0x22, 0x69, 0x64, 0x22, 0x3a, 0x22, 0x61, 0xff, 0x22, 0x7d]), "an invalid byte inside a string");
	add("invalid-utf8-lone-surrogate-bytes", bytesCase([0xed, 0xa0, 0x80]), "a CESU-8 encoded lone surrogate");
	add("invalid-utf8-overlong", bytesCase([0xc0, 0xaf]), "an overlong encoding of '/'");
	add("invalid-utf8-truncated-multibyte", bytesCase([0xe2, 0x82]), "a truncated 3 byte sequence");
	add("invalid-utf8-utf16-bom", bytesCase([0xff, 0xfe, 0x7b, 0x00]), "a UTF-16 BOM");

	// --- the stdout cap -------------------------------------------------------
	add("cap-multibyte", stdoutCase("\u20ac".repeat(Math.floor(CAP / 3))), "the cap measured in bytes, not characters");
	add("cap-plus-one-multibyte", stdoutCase("\u20ac".repeat(Math.floor(CAP / 3) + 1)), "one euro over the byte cap");
	add("cap-chunked-boundary", { stdout: [{ text: "a".repeat(CAP - 1) }, { text: "b".repeat(10) }], exit: 0 }, "the cap is applied across chunks");
	add("cap-exact-with-trailing-newline", stdoutCase("a".repeat(CAP - 1) + "\n"), "the cap counts the trailing newline");

	// --- the other shapes -----------------------------------------------------
	add("nodes-object", stdoutCase(JSON.stringify({ nodes: { a: 1 } })), "nodes is an object");
	add("id-string", stdoutCase(JSON.stringify({ id: "node-7" })), "id is a string");
	add("affected-array", stdoutCase(JSON.stringify({ affected: [1, 2] })), "affected is an array");
	add("dir-only", stdoutCase(JSON.stringify({ dir: "/store" })), "only dir");
	add("edges-number", stdoutCase(JSON.stringify({ edges: 7 })), "only edges");

	return cases;
}

/** Zero width space padding (kept out of the table for readability). */
function stdoutCallZeroWidth() {
	return stdoutCase("\u200B{}\u200B");
}

/** The stdout payloads exercised by this group. */
export function stdoutCases() {
	const cases = [];
	const add = (id, scenario, note) => cases.push({ id, scenario, note });

	add("results-empty", stdoutCase(JSON.stringify({ results: [] })), "empty result set");
	add("results-one", stdoutCase(JSON.stringify({ results: [{ id: 1, score: 0.5, topic: "t1", content: "c1" }] })), "one result");
	add(
		"results-three",
		stdoutCase(
			JSON.stringify({
				results: [
					{ id: 1, score: 0.5, topic: "t1", content: "c1" },
					{ id: 2, score: 0.25, topic: "t2", content: "c2" },
					{ id: 3, score: 0.125, topic: "t3", content: "c3" },
				],
			}),
		),
		"three results joined by a blank line",
	);

	for (const score of [0, 0.0625, 0.1, 1 / 3, 1.5, -1.5, 1e21, 9007199254740992]) {
		add(
			`results-score-${score}`,
			stdoutCase(JSON.stringify({ results: [{ id: 1, score, topic: "t", content: "c" }] })),
			`score.toFixed(3) of ${score}`,
		);
	}

	for (const [name, id] of [
		["number", 7],
		["string", "7"],
		["null", null],
		["boolean", true],
		["float", 1.5],
		["array", [1, 2]],
		["object", { a: 1 }],
	]) {
		add(
			`results-id-${name}`,
			stdoutCase(JSON.stringify({ results: [{ id, score: 0.5, topic: "t", content: "c" }] })),
			`id of type ${name}`,
		);
	}

	add("results-missing-score", stdoutCase(JSON.stringify({ results: [{ id: 1, topic: "t", content: "c" }] })), "score missing -> shaping throws");
	add("results-missing-topic", stdoutCase(JSON.stringify({ results: [{ id: 1, score: 0.5, content: "c" }] })), "topic missing");
	add("results-missing-content", stdoutCase(JSON.stringify({ results: [{ id: 1, score: 0.5, topic: "t" }] })), "content missing");
	add("results-score-string", stdoutCase(JSON.stringify({ results: [{ id: 1, score: "0.5", topic: "t", content: "c" }] })), "score is a string");

	add("walk-one", stdoutCase(JSON.stringify({ walk: [{ depth: 0, id: 1, via_kind: "related", topic: "t" }] })), "walk with depth 0");
	add("walk-three", stdoutCase(JSON.stringify({ walk: [{ depth: 0, id: 1, via_kind: "related", topic: "t" }, { depth: 1, id: 2, via_kind: "caused", topic: "u" }, { depth: 3, id: 3, via_kind: "supports", topic: "v" }] })), "walk with depths 0/1/3");
	add("walk-missing-depth", stdoutCase(JSON.stringify({ walk: [{ id: 1, via_kind: "related", topic: "t" }] })), "depth missing");
	add("walk-negative-depth", stdoutCase(JSON.stringify({ walk: [{ depth: -1, id: 1, via_kind: "related", topic: "t" }] })), "negative depth -> shaping throws");
	add("walk-missing-via-kind", stdoutCase(JSON.stringify({ walk: [{ depth: 1, id: 1, topic: "t" }] })), "via_kind missing");
	add("walk-empty", stdoutCase(JSON.stringify({ walk: [] })), "empty walk array");

	add("nodes-array", stdoutCase(JSON.stringify({ nodes: [{ id: 1, topic: "t", kind: "fact", importance: 1, status: "open" }] })), "dump shape is not summarized");
	add("id-number", stdoutCase(JSON.stringify({ id: 5 })), "single node shape");
	add("affected-number", stdoutCase(JSON.stringify({ affected: 3 })), "invalidate shape");
	add("store-shape", stdoutCase(JSON.stringify({ dir: "/x", nodes: 2, edges: 1 })), "store shape");
	add("nodes-number", stdoutCase(JSON.stringify({ nodes: 4 })), "nodes as a number");

	add("top-level-array", stdoutCase(JSON.stringify([1, 2, 3])), "array payload");
	add("top-level-zero", stdoutCase("0"), "scalar 0");
	add("top-level-false", stdoutCase("false"), "scalar false");
	add("top-level-empty-string", stdoutCase('""'), "scalar empty string");
	add("top-level-null", stdoutCase("null"), "scalar null");
	add("top-level-true", stdoutCase("true"), "scalar true");
	add("top-level-number", stdoutCase("42"), "scalar number");

	add("whitespace-padded", stdoutCase("  \n\t {\"results\":[{\"id\":1,\"score\":0.5,\"topic\":\"t\",\"content\":\"c\"}]}  \n "), "whitespace around the JSON");
	add("bom-padded", stdoutCase("\uFEFF{\"id\":5}"), "BOM before the JSON");
	add("not-json", stdoutCase("mstore: unknown command"), "non JSON output");
	add("empty-output", stdoutCase(""), "empty stdout");
	add("invalid-utf8", bytesCase([0x7b, 0x22, 0x69, 0x64, 0x22, 0x3a, 0xff, 0xfe, 0x7d]), "invalid UTF-8 bytes");

	let deep = { leaf: 1 };
	for (let i = 0; i < 600; i++) deep = { nested: deep };
	add("json-depth-600", stdoutCase(JSON.stringify(deep)), "deeply nested JSON");

	const capTexts = {
		"stdout-cap-minus-one": "a".repeat(CAP - 1),
		"stdout-cap-exact": "a".repeat(CAP),
		"stdout-cap-plus-one": "a".repeat(CAP + 1),
		"stdout-cap-twice": "a".repeat(CAP * 2),
	};
	for (const [id, text] of Object.entries(capTexts)) {
		add(id, stdoutCase(text), "stdout cap boundary");
	}

	return [...cases, ...extraStdoutCases()];
}

export async function run(ctx) {
	const cases = [];
	const home = makeHome("m6-home");
	const env = { HOME: home, USERPROFILE: home, MSTORE_BIN: ctx.sandbox.fixturePath };
	const inst = await loadPlugin("memory", env);

	for (const testCase of stdoutCases()) {
		const { outcome, invocations } = await runCase(inst, { action: "stats" }, {
			scenario: testCase.scenario,
			name: `${group}-${testCase.id}`,
		});
		const text = outcome.result?.content?.[0]?.text ?? null;
		cases.push(
			makeCase(`${group}-${testCase.id}`, "result-shaping", {
				plugin: "memory",
				action: "stats",
				stdoutCase: testCase.id,
				note: testCase.note,
			}, {
				threw: outcome.threw,
				errorMessage: outcome.errorMessage,
				resultKeys: outcome.result?.keys ?? null,
				hasIsError: outcome.result?.hasIsError ?? null,
				isError: outcome.result?.isError ?? null,
				hasDetails: outcome.result?.hasDetails ?? null,
				summary: payload(text),
				details: jsonPayload(outcome.result?.details),
				invocationCount: invocations.length,
			}),
		);
	}

	return { group, cases };
}
