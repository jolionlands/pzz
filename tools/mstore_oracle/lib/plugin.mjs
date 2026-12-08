/**
 * Loading and calling the pinned plugin sources.
 *
 * The plugin factories are the UNMODIFIED installed sources (sha256-pinned in
 * `src/`); the harness only supplies the `pi` object the extension host would
 * supply (a `registerTool` that captures the definition) and the execution
 * context.
 */

import { pathToFileURL } from "node:url";
import { PLUGIN_SOURCES } from "./hooks.mjs";
import { applyEnv } from "./sandbox.mjs";
import { settleChildren } from "./procs.mjs";
import { events } from "./timeline.mjs";

let generation = 0;

/** A minimal session context; `auto_context` is out of scope for this lane. */
export function defaultCtx(branch = []) {
	return {
		sessionManager: {
			getBranch() {
				return branch;
			},
		},
	};
}

/**
 * Load a plugin instance.
 *
 * `envDelta` is applied BEFORE the import, because the plugin freezes its
 * module-level constants (`MSTORE_BIN`, `REMOTE_CONFIG`, `SHARED_MEMORY`,
 * `PID_FILE`) at module evaluation time. Every load uses a fresh module URL, so
 * every load is a fresh "cache generation" exactly like a fresh Pi process.
 */
export async function loadPlugin(kind, envDelta = {}) {
	generation += 1;
	const source = PLUGIN_SOURCES[kind];
	const url = `${pathToFileURL(source).href}?gen=${generation}`;
	return loadPluginUrl(kind, url, envDelta);
}

/**
 * Load a plugin instance from an explicit module URL.
 *
 * Importing the SAME URL twice returns the cached module (the factory is the
 * same function object); a different URL is a new "cache generation" and
 * re-evaluates the module-level constants.
 */
export async function loadPluginUrl(kind, url, envDelta = {}) {
	applyEnv(envDelta);
	const mod = await import(url);

	const registered = [];
	const registrations = [];
	const pi = new Proxy(
		{},
		{
			get(_target, prop) {
				if (typeof prop === "symbol") return undefined;
				return (...args) => {
					registrations.push({ method: String(prop), argCount: args.length });
					if (prop === "registerTool") {
						registered.push(args[0]);
						events.push({ kind: "registerTool", name: args[0]?.name ?? null });
					}
					return undefined;
				};
			},
		},
	);
	mod.default(pi);
	// Observe completed load-time fixture invocations, never an async log race.
	await settleChildren();

	return {
		kind,
		generation,
		module: mod,
		factory: mod.default,
		registrations,
		tools: registered,
		tool: registered[0] ?? null,
	};
}

/** Describe a returned tool result without losing the "property as returned" facts. */
export function describeResult(result) {
	if (result === undefined || result === null) {
		return { kind: "none" };
	}
	const out = {
		kind: "object",
		keys: Object.keys(result).sort(),
		content: result.content ?? null,
		hasDetails: Object.prototype.hasOwnProperty.call(result, "details"),
		details: result.hasOwnProperty?.("details") ? result.details : undefined,
		hasIsError: Object.prototype.hasOwnProperty.call(result, "isError"),
		isError: result.isError,
	};
	return out;
}

/**
 * Invoke a tool and capture the outcome.
 *
 * `threw` distinguishes the two failure channels that the parity work cares
 * about: a RETURNED failure (the plugin returns `{content, isError:true}`) and a
 * THROWN error (the plugin throws).
 */
export async function invoke(tool, params, options = {}) {
	const { signal, ctx, id = "call-1" } = options;
	let threw = false;
	let errorMessage = null;
	let result = null;
	try {
		result = await tool.execute(id, params, signal, () => {}, ctx ?? defaultCtx());
	} catch (e) {
		threw = true;
		errorMessage = e instanceof Error ? e.message : String(e);
	}
	return {
		threw,
		errorMessage,
		result: threw ? null : describeResult(result),
	};
}
