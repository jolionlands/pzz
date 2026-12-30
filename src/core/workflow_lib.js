// What a workflow script can use, on top of the codemode sandbox. The host half
// is `workflow.zig`; it answers `__wf_agent`, `__wf_phase`, `__wf_log` and
// `__wf_saved`. `__CFG__` is replaced by a JSON string literal. A strict function
// keeps the names in here apart from the script's own.
(() => {
	"use strict";
	const host = { agent: __wf_agent, phase: __wf_phase, log: __wf_log, saved: __wf_saved };
	const cfg = JSON.parse(__CFG__);
	let current = "";
	let started = 0;
	let spent = 0;

	// An error that no retry and no parallel() may swallow.
	const fatal = (message) => Object.assign(new Error(message), { fatal: true });
	const show = (value) => (typeof value === "string" ? value : JSON.stringify(value));
	const list = (value, who) => {
		if (!Array.isArray(value)) throw new TypeError(who + " takes an array, not " + (value === null ? "null" : typeof value));
		return value;
	};

	function log(message) {
		host.log(show(message));
	}

	function phase(title) {
		if (typeof title !== "string" || !title.trim()) throw new TypeError("phase(title) takes a name");
		current = title.trim();
		host.phase(current);
	}

	const typeOf = (value) => (value === null ? "null" : Array.isArray(value) ? "array" : typeof value === "number" && Number.isInteger(value) ? "integer" : typeof value);

	// The parts of JSON Schema that models write. Returns what is wrong, or "".
	function mismatch(schema, value, at = "answer") {
		if (schema === true || schema === undefined || schema === null || typeof schema !== "object") return "";
		for (const key of ["anyOf", "oneOf"]) {
			if (Array.isArray(schema[key]) && !schema[key].some((option) => mismatch(option, value, at) === "")) return at + " fits none of the allowed shapes";
		}
		const type = typeOf(value);
		if (schema.type !== undefined) {
			const wanted = [].concat(schema.type);
			if (!wanted.some((name) => name === type || (name === "number" && type === "integer"))) return at + " must be " + wanted.join(" or ") + ", not " + type;
		}
		if (Array.isArray(schema.enum) && !schema.enum.some((option) => JSON.stringify(option) === JSON.stringify(value))) return at + " must be one of " + JSON.stringify(schema.enum);
		if (schema.const !== undefined && JSON.stringify(schema.const) !== JSON.stringify(value)) return at + " must be " + JSON.stringify(schema.const);
		if (typeof value === "number") {
			if (value < schema.minimum) return at + " must be at least " + schema.minimum;
			if (value > schema.maximum) return at + " must be at most " + schema.maximum;
		}
		if (type === "object") {
			for (const key of schema.required || []) if (!Object.hasOwn(value, key)) return at + "." + key + " is missing";
			const known = schema.properties || {};
			for (const key of Object.keys(value)) {
				const wrong = Object.hasOwn(known, key) ? mismatch(known[key], value[key], at + "." + key) : schema.additionalProperties === false ? at + "." + key + " is not allowed" : "";
				if (wrong) return wrong;
			}
		}
		if (type === "array") {
			if (value.length < (schema.minItems || 0)) return at + " needs at least " + schema.minItems + " items";
			if (value.length > schema.maxItems) return at + " takes at most " + schema.maxItems + " items";
			for (let i = 0; i < value.length; i++) {
				const wrong = mismatch(schema.items, value[i], at + "[" + i + "]");
				if (wrong) return wrong;
			}
		}
		return "";
	}

	// The JSON value in an answer, with or without a fence or a sentence around it.
	function readJson(text) {
		const plain = text.trim();
		const tries = [plain, plain.replace(/^```[a-zA-Z]*\s*\n?/, "").replace(/\n?```\s*$/, "")];
		for (const [open, close] of [["{", "}"], ["[", "]"]]) {
			const from = plain.indexOf(open);
			const to = plain.lastIndexOf(close);
			if (from !== -1 && to > from) tries.push(plain.slice(from, to + 1));
		}
		for (const candidate of tries) {
			try {
				return { value: JSON.parse(candidate) };
			} catch {}
		}
		return { wrong: "the answer is not JSON" };
	}

	const optionNames = ["label", "phase", "schema", "model", "tier", "agentType", "timeoutMs", "thinking", "effort", "retries", "isolation", "thread", "cwd"];

	async function agent(prompt, options = {}) {
		if (typeof prompt !== "string" || !prompt.trim()) throw new TypeError("agent(prompt, options): the prompt is the agent's whole task and must not be empty");
		if (options === null || typeof options !== "object") throw new TypeError("agent(prompt, options): options must be an object");
		for (const key of ["isolation", "thread", "cwd"]) {
			if (options[key]) throw fatal("agent(): pz has no `" + key + "` option. Every agent works in the project folder and starts with only its prompt; put what it needs to know into the prompt.");
		}
		for (const key of Object.keys(options)) {
			if (!optionNames.includes(key) && options[key]) throw fatal("agent(): there is no `" + key + "` option. It takes " + optionNames.slice(0, 7).join(", ") + ". An `agentType` brings its own tools and instructions.");
		}
		const number = ++started;
		const label = String(options.label || "agent " + number);
		const call = {
			label,
			phase: String(options.phase || current),
			model: options.model,
			tier: options.tier,
			agentType: options.agentType,
			thinking: options.thinking || options.effort,
			timeoutMs: typeof options.timeoutMs === "number" ? options.timeoutMs : cfg.agentTimeoutMs,
		};
		const contract = options.schema ? "\n\nAnswer with one JSON value and nothing else: no sentence around it, no code fence. It must fit this JSON Schema:\n" + JSON.stringify(options.schema) : "";
		const failures = Number.isInteger(options.retries) ? options.retries : cfg.agentRetries;
		let failed = 0;
		let misfits = 0;
		let note = "";
		for (;;) {
			if (cfg.tokenBudget && spent >= cfg.tokenBudget) throw fatal("The token budget of " + cfg.tokenBudget + " is spent");
			const reply = await host.agent({ ...call, prompt: prompt + contract + note });
			spent += reply.tokens || 0;
			if (reply.fatal) throw fatal(reply.error);
			if (!reply.ok) {
				if (!reply.final && failed++ < failures) continue;
				log(label + " gave no answer: " + reply.error);
				return null;
			}
			if (!options.schema) return reply.text;
			const read = readJson(reply.text);
			const wrong = read.wrong || mismatch(options.schema, read.value);
			if (!wrong) return read.value;
			if (misfits++ === 2) throw new Error(label + ": the answer never fitted its schema (" + wrong + ")");
			note = "\n\nAn earlier answer was refused because " + wrong + ". Give the corrected JSON value only.";
		}
	}

	// One failed part is a gap in the result, not the end of the others.
	async function part(run, who) {
		try {
			return await run();
		} catch (error) {
			if (error && error.fatal) throw error;
			log(who + " failed: " + (error && error.message ? error.message : String(error)));
			return null;
		}
	}

	async function parallel(thunks) {
		return Promise.all(list(thunks, "parallel()").map((thunk, i) => part(typeof thunk === "function" ? thunk : async () => thunk, "parallel task " + (i + 1))));
	}

	async function pipeline(items, ...stages) {
		return Promise.all(
			list(items, "pipeline()").map((item, i) =>
				part(async () => {
					let value = item;
					for (const stage of stages) value = await stage(value, item, i);
					return value;
				}, "pipeline item " + (i + 1)),
			),
		);
	}

	// Again after an error or an empty answer. The last error is the caller's.
	async function retry(thunk, { attempts = 3, until = (value) => value !== null && value !== undefined } = {}) {
		let value = null;
		for (let i = 0; i < attempts; i++) {
			try {
				value = await thunk(i);
				if (until(value)) break;
			} catch (error) {
				if ((error && error.fatal) || i + 1 >= attempts) throw error;
			}
		}
		return value;
	}

	async function gate(thunk, validator, { attempts = 3 } = {}) {
		let feedback;
		let value = null;
		for (let i = 1; i <= attempts; i++) {
			value = await thunk(feedback, i);
			const verdict = await validator(value);
			if (verdict && verdict.ok) return { ok: true, value, attempts: i };
			feedback = verdict ? verdict.feedback : undefined;
		}
		return { ok: false, value, attempts };
	}

	async function loopUntilDry({ round, key = JSON.stringify, consecutiveEmpty = 2, maxRounds = 20 }) {
		const seen = new Set();
		const all = [];
		for (let i = 0, dry = 0; i < maxRounds && dry < consecutiveEmpty; i++) {
			const fresh = ((await round(i)) || []).filter((item) => item !== null && !seen.has(key(item)) && seen.add(key(item)));
			all.push(...fresh);
			dry = fresh.length === 0 ? dry + 1 : 0;
		}
		return all;
	}

	const verdictSchema = { type: "object", properties: { real: { type: "boolean" }, reason: { type: "string" } }, required: ["real"] };
	async function verify(item, { reviewers = 2, threshold = 0.5, lens } = {}) {
		const views = [].concat(lens || []);
		const count = Math.max(reviewers, views.length);
		const votes = (
			await parallel(
				Array.from({ length: count }, (_, i) => () =>
					agent("Try to refute this claim. Check it against the real files and facts, and call it real only if it survives." + (views[i] ? " Look at it for: " + views[i] + "." : "") + "\n\n" + show(item), { label: "check " + (i + 1), schema: verdictSchema }),
				),
			)
		).filter(Boolean);
		const realCount = votes.filter((vote) => vote.real).length;
		return { real: votes.length > 0 && realCount / votes.length >= threshold, realCount, total: votes.length, votes };
	}

	const scoreSchema = { type: "object", properties: { score: { type: "number" }, reason: { type: "string" } }, required: ["score"] };
	async function judgePanel(attempts, { judges = 3, rubric = "overall quality and correctness" } = {}) {
		const scored = await parallel(
			list(attempts, "judgePanel()").map((attempt, index) => async () => {
				const judgments = (await parallel(Array.from({ length: judges }, (_, i) => () => agent("Score this from 0 to 10 for " + rubric + ".\n\n" + show(attempt), { label: "judge " + (index + 1) + "." + (i + 1), schema: scoreSchema })))).filter(Boolean);
				return { index, attempt, judgments, score: judgments.length ? judgments.reduce((sum, one) => sum + one.score, 0) / judgments.length : -1 };
			}),
		);
		return scored.filter(Boolean).sort((a, b) => b.score - a.score)[0];
	}

	function completenessCheck(task, results) {
		return agent("Compare the results with the task. What was asked for and is missing?\n\nTask:\n" + show(task) + "\n\nResults:\n" + show(results), {
			label: "completeness",
			schema: { type: "object", properties: { complete: { type: "boolean" }, missing: { type: "array", items: { type: "string" } } }, required: ["complete"] },
		});
	}

	const third = () => {
		throw fatal("workflow(): a workflow that another one started cannot start a third");
	};
	async function workflow(name, childArgs) {
		if (typeof name !== "string") throw new TypeError("workflow(name, args) takes the name of a saved workflow");
		const found = await host.saved(name);
		if (!found.ok) throw fatal(found.error);
		const AsyncFunction = (async () => {}).constructor;
		const before = current;
		try {
			// Its own `meta` names nothing here, and it starts no further one.
			return await new AsyncFunction("args", "workflow", "__wf_meta", found.script)(childArgs, third, () => {});
		} finally {
			current = before;
		}
	}

	function checkpoint() {
		throw fatal("checkpoint(): a pz workflow cannot ask in the middle of a run. Ask the user in the chat first and pass the answer in `args`.");
	}

	const budget = Object.freeze({ total: cfg.tokenBudget || null, spent: () => spent, remaining: () => (cfg.tokenBudget ? Math.max(0, cfg.tokenBudget - spent) : Infinity) });
	const given = { agent, parallel, pipeline, phase, log, retry, gate, loopUntilDry, verify, judgePanel, completenessCheck, workflow, checkpoint, budget, args: cfg.args, cwd: cfg.cwd, process: Object.freeze({ cwd: () => cfg.cwd }) };
	for (const key of Object.keys(given)) Object.defineProperty(globalThis, key, { value: given[key], enumerable: true });
})();
