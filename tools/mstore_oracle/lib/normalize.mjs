/**
 * Normalization of volatile values.
 *
 * The oracle runs in a synthetic sandbox whose absolute path depends on the
 * checkout location, and it spawns real child processes whose PIDs are assigned
 * by the OS. Those values are replaced by stable tokens so that the reference
 * files are byte-identical across checkouts and runs.
 *
 * PID replacement is explicit at the case boundary, never a global text substitution.
 * Everything else (argv, texts, exit codes,
 * schema JSON, descriptions, error strings) is stored verbatim.
 */

export class Normalizer {
	constructor() {
		/** @type {[string, string][]} */
		this.paths = [];
		/** @type {Set<string>} */
		this.pids = new Set();
	}

	/** Register an absolute path and the token that replaces it. */
	addPath(token, path) {
		if (!path) return;
		this.paths.push([path, token]);
		// Longest path first, so nested paths are replaced before their parents.
		this.paths.sort((a, b) => b[0].length - a[0].length);
	}

	addPid(pid) {
		if (/^\d+$/.test(String(pid)) && Number.isFinite(Number(pid))) this.pids.add(String(pid));
	}

	/** Replace the registered volatile values inside a string. */
	text(value) {
		if (typeof value !== "string") return value;
		let out = value;
		for (const [path, token] of this.paths) {
			if (path && out.includes(path)) out = out.split(path).join(token);
		}

		return out;
	}

	/** Only call for a field already known to hold an OS-assigned PID. */
	pid(input) {
		return this.pids.has(String(input)) ? "$PID" : input;
	}

	/** PID-file fields may contain a registered PID followed by literal junk. */
	pidFileContent(input, expectedInput = input) {
		if (typeof input !== "string") return input;
		// Consume the ENTIRE decimal prefix: a different PID starting with a
		// registered PID's digits must not be mistaken for that process.
		const match = /^([1-9]\d*)([\s\S]*)$/.exec(input);
		if (!match || !this.pids.has(match[1])) return input;
		if (match[2] === "") return "$PID";
		// A suffix probe must still refer to the supplied process, not merely
		// some other registered child. Never synthesize content from a case ID.
		const expected = typeof expectedInput === "string" && /^([1-9]\d*)/.exec(expectedInput);
		return expected && expected[1] === match[1] ? `<live-child-pid>${match[2]}` : input;
	}

	/** Recursively normalize paths; ordinary numbers and strings remain data. */
	value(input) {
		if (input === null || input === undefined) return input;
		if (typeof input === "string") return this.text(input);
		if (typeof input === "number") {
			// A PID that the OS assigned is volatile; every other number is data.
			return input;
		}
		if (typeof input === "boolean") return input;
		if (Array.isArray(input)) return input.map((v) => this.value(v));
		if (typeof input === "object") {
			const out = {};
			for (const [key, v] of Object.entries(input)) {
				// Assignment would invoke Object.prototype.__proto__'s setter.
				// JSON keys are data, including __proto__, at every depth.
				Object.defineProperty(out, this.text(key), {
					value: this.value(v), enumerable: true, writable: true, configurable: true,
				});
			}
			return out;
		}
		return input;
	}
}
