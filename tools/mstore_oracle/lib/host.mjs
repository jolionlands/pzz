/**
 * Host-layer driver: the INSTALLED pi-agent-core agent loop.
 *
 * The H group drives Pi's real `agent-loop.js` (installed Pi 0.85.1) with a
 * stub stream function, so every stored `toolResult` message is produced by
 * Pi's own code and not by a re-implementation of it.
 *
 * Nothing here contacts a model, a provider or the network: the stub stream
 * returns canned assistant messages, the model is a synthetic descriptor and
 * the API key is the literal placeholder `oracle-not-a-secret`.
 */

import { pathToFileURL } from "node:url";
import { PI_AGENT_LOOP_ENTRY, PI_AI_ENTRY, PI_SYSTEM_PROMPT_ENTRY } from "./hooks.mjs";

/** The synthetic model descriptor (no provider is ever contacted). */
export const ORACLE_MODEL = {
	provider: "oracle",
	id: "oracle-model",
	name: "oracle-model",
	contextWindow: 1000,
	maxTokens: 100,
};

/** The synthetic API key placeholder (never sent anywhere). */
export const ORACLE_API_KEY = "oracle-not-a-secret";

/** Import the installed agent loop. */
export async function loadAgentLoop() {
	return import(pathToFileURL(PI_AGENT_LOOP_ENTRY).href);
}

/** Import the installed pi-ai (real `createAssistantMessageEventStream`). */
export async function loadPiAi() {
	return import(pathToFileURL(PI_AI_ENTRY).href);
}

/** Import the installed system-prompt builder. */
export async function loadSystemPrompt() {
	return import(pathToFileURL(PI_SYSTEM_PROMPT_ENTRY).href);
}

/** Build a synthetic assistant message. */
export function assistantMessage(content, stopReason) {
	return {
		role: "assistant",
		content,
		api: "oracle",
		provider: ORACLE_MODEL.provider,
		model: ORACLE_MODEL.id,
		usage: {
			input: 0,
			output: 0,
			cacheRead: 0,
			cacheWrite: 0,
			totalTokens: 0,
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
		},
		stopReason,
		timestamp: 0,
	};
}

/** Build the `content` blocks of an assistant message that calls tools. */
export function toolCallBlocks(calls) {
	return calls.map((call) => ({
		type: "toolCall",
		id: call.id,
		name: call.name,
		arguments: call.arguments,
	}));
}

/**
 * A stub stream function.
 *
 * The first message is the assistant turn under test; every later call returns
 * the last message (an assistant turn without tool calls), which ends the loop.
 */
export function stubStream(piAi, messages) {
	let index = 0;
	return async () => {
		const message = messages[Math.min(index, messages.length - 1)];
		index += 1;
		const stream = piAi.createAssistantMessageEventStream();
		queueMicrotask(() => {
			stream.push({ type: "start", partial: message });
			stream.push({
				type: "done",
				reason: message.stopReason === "toolUse" ? "toolUse" : "stop",
				message,
			});
		});
		return stream;
	};
}

/**
 * Run the installed agent loop once.
 *
 * `tools` are the plugin tool definitions (as registered by the plugin
 * factory). `turns` are the assistant messages the stub stream returns, in
 * order. The returned object contains the emitted events and the messages the
 * loop stored (prompts + assistant messages + tool results).
 */
export async function runHostLoop({ tools, turns, signal }) {
	const { runAgentLoop } = await loadAgentLoop();
	const piAi = await loadPiAi();
	const events = [];
	const config = {
		model: ORACLE_MODEL,
		apiKey: ORACLE_API_KEY,
		convertToLlm: (messages) => messages,
	};
	const context = {
		systemPrompt: "oracle system prompt",
		messages: [],
		tools,
	};
	const prompts = [
		{ role: "user", content: [{ type: "text", text: "oracle prompt" }], timestamp: 0 },
	];
	const messages = await runAgentLoop(
		prompts,
		context,
		config,
		(event) => {
			events.push(event);
		},
		signal,
		stubStream(piAi, turns),
	);
	return { events, messages, contextMessages: context.messages };
}

/** The tool-result messages the loop stored, in storage order. */
export function storedToolResults(messages) {
	return messages.filter((message) => message.role === "toolResult");
}

/** The events of one type, in emission order. */
export function eventsOfType(events, type) {
	return events.filter((event) => event.type === type);
}

/**
 * Describe a stored tool-result message without its volatile timestamp.
 *
 * The stored shape is Pi's own (`createToolResultMessage`), so the keys are
 * evidence; only `timestamp` is dropped because it is a wall-clock value.
 */
export function describeToolResult(message) {
	return {
		role: message.role,
		toolCallId: message.toolCallId,
		toolName: message.toolName,
		content: message.content,
		details: message.details,
		usage: message.usage ?? null,
		isError: message.isError,
		keys: Object.keys(message).sort(),
		hasDetailsKey: Object.prototype.hasOwnProperty.call(message, "details"),
		detailsIsEmptyObject:
			message.details !== null &&
			typeof message.details === "object" &&
			!Array.isArray(message.details) &&
			Object.keys(message.details).length === 0,
	};
}

/** The text of the first text part of a tool result, or null. */
export function resultText(result) {
	if (!result || !Array.isArray(result.content)) return null;
	const first = result.content[0];
	return first && first.type === "text" ? first.text : null;
}
