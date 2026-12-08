/**
 * H — host layer: the INSTALLED pi-agent-core agent loop.
 *
 * Everything here is Pi's own code: the installed `agent-loop.js` (Pi 0.85.1)
 * is driven with a stub stream function, so the stored `toolResult` messages
 * are produced by Pi and not by a re-implementation.
 *
 * The cases prove the host facts the port depends on:
 *
 *   1. A tool that RETURNS `isError: true` is stored with `isError: false`
 *      (`executePreparedToolCall` returns `{result, isError:false}`).
 *   2. A tool that THROWS is stored with `isError: true` and `details: {}`.
 *   3. A validation failure is stored as an error result with the host's
 *      `Validation failed for tool "<name>": ...` text.
 *   4. An unknown tool name is stored as an error result with the host's
 *      `Tool <name> not found` text.
 *   5. Two tool calls in one assistant message run in PARALLEL; the stored
 *      results keep the SOURCE order, not the completion order.
 *   6. An aborted signal short-circuits BEFORE the tool runs ("Operation
 *      aborted"); an abort DURING the run kills the child, the tool returns a
 *      failure and the host stores that failure with `isError: false`.
 *   7. A tool without a `promptSnippet` does not appear in the system prompt's
 *      "Available tools" section.
 */

import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { makeHome, writeScenarioNamed, applyEnv, logPath, readInvocations, ensureDir } from "../sandbox.mjs";
import { loadPlugin } from "../plugin.mjs";
import { makeCase } from "./_common.mjs";
import {
	assistantMessage,
	describeToolResult,
	eventsOfType,
	loadSystemPrompt,
	resultText,
	runHostLoop,
	storedToolResults,
	toolCallBlocks,
} from "../host.mjs";
import { PI_CODING_AGENT_DIST } from "../hooks.mjs";

export const group = "H";

/** A PID that cannot be alive on macOS/Linux (above every configured pid_max). */
const NEVER_ALIVE_PID = 2147483647;

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** Wait until a file exists (the fixture's abort barrier). */
async function waitForFile(path, timeoutMs = 10000) {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		if (existsSync(path)) return true;
		await sleep(10);
	}
	return false;
}

/** The "Available tools" section of a system prompt. */
function toolsSection(prompt) {
	const match = /Available tools:\n([\s\S]*?)\n\n/.exec(prompt);
	return match ? match[1] : null;
}

export async function run(ctx) {
	const cases = [];
	const home = makeHome("h-home");

	// A benign scenario for the load-time daemon spawn of `sleep_time`.
	const benign = writeScenarioNamed("h-benign", { stdout: [], stderr: { b64: "" }, exit: 0 });

	const loadEnv = {
		HOME: home,
		USERPROFILE: home,
		MSTORE_BIN: ctx.sandbox.fixturePath,
		PZ_FIXTURE_SCRIPT: benign,
		PZ_FIXTURE_LOG: "",
	};

	const memory = await loadPlugin("memory", loadEnv);
	const sleepTime = await loadPlugin("sleep_time", loadEnv);

	const memoryTool = memory.tool;
	const sleepTimeTool = sleepTime.tool;

	// The PID file is written by the load-time daemon spawn; replace it with a
	// PID that can never be alive so the `status` text is deterministic.
	const pidFile = join(home, ".pi", "agent", "memory", "mstore", "daemon.pid");
	ensureDir(join(home, ".pi", "agent", "memory", "mstore"));
	writeFileSync(pidFile, String(NEVER_ALIVE_PID), "utf8");

	/** Prepare a case: write the scenario and point the fixture log at it. */
	function prepare(name, scenario) {
		const scenarioPath = writeScenarioNamed(`h-${name}`, scenario);
		const log = logPath(`h-${name}`);
		applyEnv({ PZ_FIXTURE_SCRIPT: scenarioPath, PZ_FIXTURE_LOG: log });
		return { scenarioPath, log };
	}

	/** Run the host loop over one assistant turn with the given tool calls. */
	async function hostRun(name, tools, calls, options = {}) {
		const turns = [
			assistantMessage(toolCallBlocks(calls), "toolUse"),
			assistantMessage([], "stop"),
		];
		const outcome = await runHostLoop({ tools, turns, signal: options.signal });
		const stored = storedToolResults(outcome.messages);
		return {
			stored,
			starts: eventsOfType(outcome.events, "tool_execution_start"),
			ends: eventsOfType(outcome.events, "tool_execution_end"),
			outcome,
		};
	}

	// ---------------------------------------------------------------- case 1
	// A RETURNED failure: `memory` returns `{content, isError:true}`.
	{
		const { log } = prepare("returned-failure", { stdout: [], exit: 0 });
		const run1 = await hostRun("returned-failure", [memoryTool], [
			{ id: "call-1", name: "memory", arguments: { action: "recall" } },
		]);
		const end = run1.ends[0];
		const stored = describeToolResult(run1.stored[0]);
		cases.push(
			makeCase(
				"H-returned-failure-stored-is-error-false",
				"host",
				{
					plugin: "memory",
					toolCall: { id: "call-1", name: "memory", arguments: { action: "recall" } },
					note: "recall without query -> the plugin returns a failure result",
				},
				{
					returnedResultIsError: end.result.isError,
					returnedResultKeys: Object.keys(end.result).sort(),
					storedIsError: stored.isError,
					storedContent: stored.content,
					storedHasDetailsKey: stored.hasDetailsKey,
					storedDetails: stored.details,
					toolExecutionEndIsError: end.isError,
					fixtureInvocations: readInvocations(log).length,
				},
			),
		);
	}

	// ---------------------------------------------------------------- case 2
	// A RETURNED failure that carries `details`: `sleep_time kick` failing.
	{
		const { log } = prepare("returned-failure-details", {
			stdout: [{ text: "partial output" }],
			exit: 1,
		});
		const run2 = await hostRun("returned-failure-details", [sleepTimeTool], [
			{ id: "call-2", name: "sleep_time", arguments: { action: "kick" } },
		]);
		const end = run2.ends[0];
		const stored = describeToolResult(run2.stored[0]);
		cases.push(
			makeCase(
				"H-returned-failure-with-details-stored-is-error-false",
				"host",
				{
					plugin: "sleep_time",
					toolCall: { id: "call-2", name: "sleep_time", arguments: { action: "kick" } },
					fixtureExit: 1,
				},
				{
					returnedResultIsError: end.result.isError,
					returnedResultKeys: Object.keys(end.result).sort(),
					storedIsError: stored.isError,
					storedContent: stored.content,
					storedHasDetailsKey: stored.hasDetailsKey,
					storedDetails: stored.details,
					toolExecutionEndIsError: end.isError,
					fixtureInvocations: readInvocations(log).map((invocation) => invocation.argv),
				},
			),
		);
	}

	// -------------------------------------------------------------- cases 3+4
	// A THROWN error: `memory` spawns with a NUL byte in argv -> spawn throws.
	{
		prepare("thrown-error", { stdout: [], exit: 0 });
		const run3 = await hostRun("thrown-error", [memoryTool], [
			{ id: "call-3", name: "memory", arguments: { action: "stats", dir: "a\u0000b" } },
		]);
		const stored = describeToolResult(run3.stored[0]);
		cases.push(
			makeCase(
				"H-thrown-error-stored-is-error-true",
				"host",
				{
					plugin: "memory",
					toolCall: { id: "call-3", name: "memory", arguments: { action: "stats", dir: "a\u0000b" } },
					note: "a NUL byte in argv makes spawn() throw",
				},
				{
					storedIsError: stored.isError,
					storedContent: stored.content,
					storedKeys: stored.keys,
					toolExecutionEndIsError: run3.ends[0].isError,
					toolExecutionEndResultKeys: Object.keys(run3.ends[0].result).sort(),
				},
			),
		);
		cases.push(
			makeCase(
				"H-thrown-error-details-empty-object",
				"host",
				{
					plugin: "memory",
					toolCall: { id: "call-3", name: "memory", arguments: { action: "stats", dir: "a\u0000b" } },
				},
				{
					storedHasDetailsKey: stored.hasDetailsKey,
					storedDetails: stored.details,
					storedDetailsIsEmptyObject: stored.detailsIsEmptyObject,
					storedDetailsJson: JSON.stringify(stored.details),
					contentIsSingleTextPart:
						Array.isArray(stored.content) &&
						stored.content.length === 1 &&
						stored.content[0].type === "text",
					contentText: stored.content?.[0]?.text ?? null,
				},
			),
		);
	}

	// -------------------------------------------------------------- cases 5+6
	// A VALIDATION failure: `action` is not in the enum.
	{
		prepare("validation-failure", { stdout: [], exit: 0 });
		const run5 = await hostRun("validation-failure", [memoryTool], [
			{ id: "call-5", name: "memory", arguments: { action: "not-an-action" } },
		]);
		const stored = describeToolResult(run5.stored[0]);
		cases.push(
			makeCase(
				"H-validation-failure-stored-is-error-true",
				"host",
				{
					plugin: "memory",
					toolCall: { id: "call-5", name: "memory", arguments: { action: "not-an-action" } },
				},
				{
					storedIsError: stored.isError,
					storedHasDetailsKey: stored.hasDetailsKey,
					storedDetails: stored.details,
					storedDetailsIsEmptyObject: stored.detailsIsEmptyObject,
					toolExecutionEndIsError: run5.ends[0].isError,
					storedKeys: stored.keys,
				},
			),
		);
		cases.push(
			makeCase(
				"H-validation-failure-message-text",
				"host",
				{
					plugin: "memory",
					toolCall: { id: "call-5", name: "memory", arguments: { action: "not-an-action" } },
				},
				{
					contentText: stored.content?.[0]?.text ?? null,
					startsWithValidationPrefix:
						(stored.content?.[0]?.text ?? "").startsWith('Validation failed for tool "memory":'),
					includesReceivedArguments:
						(stored.content?.[0]?.text ?? "").includes("Received arguments:"),
				},
			),
		);
	}

	// -------------------------------------------------------------- cases 7+8
	// An UNKNOWN tool name.
	{
		prepare("tool-not-found", { stdout: [], exit: 0 });
		const run7 = await hostRun("tool-not-found", [memoryTool], [
			{ id: "call-7", name: "memory_typo", arguments: { action: "stats" } },
		]);
		const stored = describeToolResult(run7.stored[0]);
		cases.push(
			makeCase(
				"H-tool-not-found-stored-is-error-true",
				"host",
				{
					plugin: "memory",
					toolCall: { id: "call-7", name: "memory_typo", arguments: { action: "stats" } },
					note: "the tool list contains only `memory`",
				},
				{
					storedIsError: stored.isError,
					storedHasDetailsKey: stored.hasDetailsKey,
					storedDetails: stored.details,
					storedDetailsIsEmptyObject: stored.detailsIsEmptyObject,
					toolExecutionEndIsError: run7.ends[0].isError,
				},
			),
		);
		cases.push(
			makeCase(
				"H-tool-not-found-message-text",
				"host",
				{
					plugin: "memory",
					toolCall: { id: "call-7", name: "memory_typo", arguments: { action: "stats" } },
				},
				{
					contentText: stored.content?.[0]?.text ?? null,
					equalsHostText: (stored.content?.[0]?.text ?? null) === "Tool memory_typo not found",
				},
			),
		);
	}

	// ------------------------------------------------------------- cases 9+10
	// TWO tool calls in ONE assistant message (parallel execution).
	{
		const { log } = prepare("parallel", {
			stdout: [{ text: "slow stdout", delay_ms: 600 }],
			exit: 0,
		});
		const run9 = await hostRun(
			"parallel",
			[memoryTool, sleepTimeTool],
			[
				{ id: "call-9a", name: "memory", arguments: { action: "recall", query: "oracle" } },
				{ id: "call-9b", name: "sleep_time", arguments: { action: "status" } },
			],
		);
		const storedOrder = run9.stored.map((message) => message.toolName);
		const completionOrder = run9.ends.map((event) => event.toolName);
		cases.push(
			makeCase(
				"H-parallel-two-calls-both-executed",
				"host",
				{
					tools: ["memory", "sleep_time"],
					toolCalls: [
						{ id: "call-9a", name: "memory", arguments: { action: "recall", query: "oracle" } },
						{ id: "call-9b", name: "sleep_time", arguments: { action: "status" } },
					],
					note: "the memory call spawns a slow child; the status call does not spawn at all",
				},
				{
					startEventCount: run9.starts.length,
					startEventOrder: run9.starts.map((event) => event.toolName),
					endEventCount: run9.ends.length,
					completionOrder,
					storedCount: run9.stored.length,
					storedOrder,
					fixtureInvocations: readInvocations(log).map((invocation) => invocation.argv),
				},
			),
		);
		cases.push(
			makeCase(
				"H-parallel-two-calls-stored-in-source-order",
				"host",
				{
					tools: ["memory", "sleep_time"],
					toolCalls: [
						{ id: "call-9a", name: "memory", arguments: { action: "recall", query: "oracle" } },
						{ id: "call-9b", name: "sleep_time", arguments: { action: "status" } },
					],
				},
				{
					sourceOrder: ["memory", "sleep_time"],
					storedOrder,
					completionOrder,
					storedOrderEqualsSourceOrder:
						JSON.stringify(storedOrder) === JSON.stringify(["memory", "sleep_time"]),
					completionOrderDiffersFromSourceOrder:
						JSON.stringify(completionOrder) !== JSON.stringify(["memory", "sleep_time"]),
					storedToolCallIds: run9.stored.map((message) => message.toolCallId),
					storedIsError: run9.stored.map((message) => message.isError),
				},
			),
		);
	}

	// ------------------------------------------------------------ cases 11+12
	// The signal is ALREADY aborted when the tool call is prepared.
	{
		const { log } = prepare("abort-before", { stdout: [], exit: 0 });
		const controller = new AbortController();
		controller.abort();
		const run11 = await hostRun(
			"abort-before",
			[memoryTool],
			[{ id: "call-11", name: "memory", arguments: { action: "stats" } }],
			{ signal: controller.signal },
		);
		const stored = describeToolResult(run11.stored[0]);
		cases.push(
			makeCase(
				"H-abort-before-execution-operation-aborted",
				"host",
				{
					plugin: "memory",
					toolCall: { id: "call-11", name: "memory", arguments: { action: "stats" } },
					signal: "aborted before the call is prepared",
				},
				{
					storedIsError: stored.isError,
					contentText: stored.content?.[0]?.text ?? null,
					equalsHostText: (stored.content?.[0]?.text ?? null) === "Operation aborted",
					storedHasDetailsKey: stored.hasDetailsKey,
					storedDetails: stored.details,
					storedDetailsIsEmptyObject: stored.detailsIsEmptyObject,
				},
			),
		);
		cases.push(
			makeCase(
				"H-abort-before-execution-no-tool-invocation",
				"host",
				{
					plugin: "memory",
					toolCall: { id: "call-11", name: "memory", arguments: { action: "stats" } },
				},
				{
					fixtureInvocationCount: readInvocations(log).length,
					toolNeverRan: readInvocations(log).length === 0,
					note: "the abort is checked before the tool executes, so no child is spawned",
				},
			),
		);
	}

	// ---------------------------------------------------------------- case 13
	// The signal is aborted WHILE the tool runs.
	{
		const readyFile = join(ctx.sandbox.root, "h-abort-during-ready");
		const { log } = prepare("abort-during", { stdout: [], exit: 0, hang: true, ready_file: readyFile });
		const controller = new AbortController();
		// The abort must happen WHILE the tool runs: the child signals readiness
		// through the ready file, and only then is the signal fired.
		const runPromise = hostRun(
			"abort-during",
			[memoryTool],
			[{ id: "call-13", name: "memory", arguments: { action: "stats" } }],
			{ signal: controller.signal },
		);
		const ready = await waitForFile(readyFile);
		controller.abort();
		const run13 = await runPromise;
		const stored = describeToolResult(run13.stored[0]);
		cases.push(
			makeCase(
				"H-abort-during-execution-stored-is-error-false",
				"host",
				{
					plugin: "memory",
					toolCall: { id: "call-13", name: "memory", arguments: { action: "stats" } },
					note: "the child hangs; the abort kills it, so the tool returns a failure",
				},
				{
					childSignalledReady: ready,
					returnedResultIsError: run13.ends[0].result.isError,
					storedIsError: stored.isError,
					storedContent: stored.content,
					storedHasDetailsKey: stored.hasDetailsKey,
					toolExecutionEndIsError: run13.ends[0].isError,
					fixtureInvocationCount: readInvocations(log).length,
				},
			),
		);
	}

	// ---------------------------------------------------------------- case 14
	// The tool has no `promptSnippet`, so it is absent from "Available tools".
	{
		const { buildSystemPrompt } = await loadSystemPrompt();
		const options = {
			selectedTools: ["memory", "sleep_time"],
			promptGuidelines: [],
			cwd: "/synthetic/oracle/cwd",
			contextFiles: [],
			skills: [],
		};
		const withoutSnippets = buildSystemPrompt({ ...options, toolSnippets: {} });
		const withMemorySnippet = buildSystemPrompt({
			...options,
			toolSnippets: { memory: "search and store memories" },
		});
		const installedSource = readFileSync(join(PI_CODING_AGENT_DIST, "core", "system-prompt.js"), "utf8");
		const ruleLine = installedSource
			.split("\n")
			.find((line) => line.includes("visibleTools = tools.filter"));
		cases.push(
			makeCase(
				"H-prompt-snippet-absence-in-system-prompt",
				"host",
				{
					selectedTools: ["memory", "sleep_time"],
					toolSnippets: {},
					note: "the plugin registers no promptSnippet, so the host lists no snippet for it",
				},
				{
					memoryToolHasPromptSnippet: "promptSnippet" in memoryTool,
					sleepTimeToolHasPromptSnippet: "promptSnippet" in sleepTimeTool,
					memoryToolHasPromptGuidelines: "promptGuidelines" in memoryTool,
					memoryToolHasPrepareArguments: "prepareArguments" in memoryTool,
					memoryToolHasExecutionMode: "executionMode" in memoryTool,
					toolsSectionWithoutSnippets: toolsSection(withoutSnippets),
					toolsSectionWithMemorySnippet: toolsSection(withMemorySnippet),
					memoryListedWithoutSnippet: (toolsSection(withoutSnippets) ?? "").includes("memory"),
					sleepTimeListedWithoutSnippet: (toolsSection(withoutSnippets) ?? "").includes("sleep_time"),
					installedHostRule: ruleLine ? ruleLine.trim() : null,
				},
			),
		);
	}

	return { group, cases };
}
