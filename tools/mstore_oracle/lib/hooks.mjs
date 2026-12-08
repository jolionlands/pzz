/**
 * Module resolution hooks for the mstore_oracle harness.
 *
 * The pinned plugin sources import `@mariozechner/pi-ai`, `@mariozechner/pi-tui`,
 * `@mariozechner/pi-agent-core` and `@mariozechner/pi-coding-agent`. The installed
 * Pi 0.85.1 dependency tree in this environment ships those packages under the
 * `@earendil-works/*` scope, so the harness maps the plugin's specifiers onto the
 * installed files. The plugin SOURCES are never modified: only the resolution of
 * their import specifiers is redirected, and every mapping is recorded in the
 * generated provenance file.
 *
 * `typebox` is mapped onto the SAME file the installed pi-ai resolves, so both
 * sides share one TypeBox 1.3.7 instance (Pi's own).
 */

import { registerHooks } from "node:module";
import { pathToFileURL } from "node:url";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
export const TOOL_ROOT = join(HERE, "..");
export const REPO_ROOT = join(TOOL_ROOT, "..", "..");
export const PARITY_DIR = join(REPO_ROOT, ".parity-notes");
export const ORACLE_NM = join(PARITY_DIR, "oracle", "node_modules");
export const PI_PKG_NM = join(ORACLE_NM, "@earendil-works", "pi-coding-agent", "node_modules");
export const PI_PKG_ROOT = join(PI_PKG_NM, "@earendil-works");

export const PI_AI_ENTRY = join(PI_PKG_ROOT, "pi-ai", "dist", "index.js");
export const PI_TUI_ENTRY = join(PI_PKG_ROOT, "pi-tui", "dist", "index.js");
export const PI_AGENT_CORE_ENTRY = join(PI_PKG_ROOT, "pi-agent-core", "dist", "index.js");
export const TYPEBOX_ENTRY = join(PI_PKG_NM, "typebox", "build", "index.mjs");

/** The installed pi-coding-agent package root and its `dist/` directory. */
export const PI_CODING_AGENT_ROOT = join(ORACLE_NM, "@earendil-works", "pi-coding-agent");
export const PI_CODING_AGENT_DIST = join(PI_CODING_AGENT_ROOT, "dist");

/**
 * The installed agent loop, imported directly (not through the package index)
 * so the host layer drives exactly the file the brief cites.
 */
export const PI_AGENT_LOOP_ENTRY = join(PI_PKG_ROOT, "pi-agent-core", "dist", "agent-loop.js");
/** The installed system-prompt builder (the "Available tools" section). */
export const PI_SYSTEM_PROMPT_ENTRY = join(PI_CODING_AGENT_DIST, "core", "system-prompt.js");

export const PLUGIN_SOURCES = {
	memory: join(TOOL_ROOT, "src", "memory.ts"),
	sleep_time: join(TOOL_ROOT, "src", "sleep_time.ts"),
};

/** Recording stub for `@mariozechner/pi-tui` (component tree only). */
export const STUB_TUI_ENTRY = join(HERE, "stub-pi-tui.mjs");
/** Recording stub for `@mariozechner/pi-coding-agent` (type-only import target). */
export const STUB_CODING_AGENT_ENTRY = join(HERE, "stub-pi-coding-agent.mjs");
/** Spy wrapper for `node:child_process` (records spawn options and call order). */
export const CHILD_PROCESS_SPY_ENTRY = join(HERE, "spy-child-process.mjs");

const url = (p) => pathToFileURL(p).href;

/** Runtime switch: which pi-tui the plugin resolves to. */
export const tuiMode = { value: "stub" };
/** Runtime switch: whether `node:child_process` is wrapped by the spy. */
export const spyMode = { value: false };

/** Recorded spawn observations (filled by spy-child-process.mjs). */
export const spawnSpy = { calls: [] };

function isPluginParent(parentURL) {
	if (!parentURL) return false;
	const clean = parentURL.split("?")[0];
	return clean.endsWith("/memory.ts") || clean.endsWith("/sleep_time.ts");
}

registerHooks({
	resolve(specifier, context, nextResolve) {
		if (specifier === "@mariozechner/pi-ai") {
			return { url: url(PI_AI_ENTRY), shortCircuit: true };
		}
		if (specifier === "@mariozechner/pi-tui") {
			return { url: url(tuiMode.value === "real" ? PI_TUI_ENTRY : STUB_TUI_ENTRY), shortCircuit: true };
		}
		if (specifier === "@mariozechner/pi-agent-core") {
			return { url: url(PI_AGENT_CORE_ENTRY), shortCircuit: true };
		}
		if (specifier === "@mariozechner/pi-coding-agent") {
			return { url: url(STUB_CODING_AGENT_ENTRY), shortCircuit: true };
		}
		if (specifier === "typebox") {
			return { url: url(TYPEBOX_ENTRY), shortCircuit: true };
		}
		if (specifier === "node:child_process" && isPluginParent(context.parentURL)) {
			return { url: url(CHILD_PROCESS_SPY_ENTRY), shortCircuit: true };
		}
		return nextResolve(specifier, context);
	},
});

/** The resolution map, recorded verbatim in provenance.json. */
export function aliasMap() {
	return {
		"@mariozechner/pi-ai": url(PI_AI_ENTRY),
		"@mariozechner/pi-tui": url(tuiMode.value === "real" ? PI_TUI_ENTRY : STUB_TUI_ENTRY),
		"@mariozechner/pi-agent-core": url(PI_AGENT_CORE_ENTRY),
		"@mariozechner/pi-coding-agent": url(STUB_CODING_AGENT_ENTRY),
		typebox: url(TYPEBOX_ENTRY),
	};
}
