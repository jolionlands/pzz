/**
 * memory — pi extension wrapping the `mstore` CLI binary.
 *
 * Provides a single `memory` tool with a discriminated `action` parameter:
 * recall, store, link, walk, stats, dump, invalidate, set_status.
 *
 * Mstore is a graph + temporal vector memory store backed by harrier-embedding.
 * Source: ~/Development/zig-projects/mstore
 * Binary expected at $MSTORE_BIN or `mstore` on PATH.
 */

import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { delimiter as pathDelimiter, extname, join } from "node:path";
import { homedir } from "node:os";
import type { AgentToolResult } from "@mariozechner/pi-agent-core";
import { StringEnum } from "@mariozechner/pi-ai";
import { type ExtensionAPI } from "@mariozechner/pi-coding-agent";
import { Container, Spacer, Text } from "@mariozechner/pi-tui";
import { Type } from "typebox";

/**
 * Resolve the mstore binary to an absolute path.
 *
 * Node's `spawn(bin, …, { shell: false })` on Windows calls `CreateProcess`
 * with `lpApplicationName = bin`. When `bin` is a bare name like `"mstore"`
 * (no extension, no path), `CreateProcess` does **not** search PATH and does
 * **not** append `.exe`, so it fails with `ENOENT` even though `mstore.exe` is
 * on PATH. This resolves `MSTORE_BIN` (or `"mstore"`) to a real file by walking
 * PATH + PATHEXT on Windows, returning an absolute path that `CreateProcess`
 * accepts directly. On POSIX we return the name as-is (`spawn` searches PATH).
 */
function resolveMstoreBin(): string {
	const raw = process.env.MSTORE_BIN || "mstore";
	// Already qualified with an extension (e.g. "mstore.exe", "/x/mstore.exe").
	if (extname(raw)) return raw;
	if (process.platform === "win32") {
		const exts = (process.env.PATHEXT || ".EXE;.CMD;.BAT")
			.split(";")
			.map((e) => e.toLowerCase());
		const dirs = (process.env.PATH || "").split(pathDelimiter);
		for (const dir of dirs) {
			if (!dir) continue;
			for (const ext of exts) {
				const candidate = `${dir}\\${raw}${ext}`;
				if (existsSync(candidate)) return candidate;
			}
		}
	}
	return raw; // Unresolved: let spawn surface a clear ENOENT.
}

const MSTORE_BIN = resolveMstoreBin();
const REMOTE_CONFIG = process.env.MSTORE_REMOTE_CONFIG || join(homedir(), ".config", "mstore", "remote.json");
const REMOTE_CLIENT = join(homedir(), ".config", "mstore", "mstore_remote.py");
const SHARED_MEMORY = existsSync(REMOTE_CONFIG);
const STDOUT_CAP = 1 * 1024 * 1024;

const ActionSchema = StringEnum(
	[
		"recall",
		"index",
		"store",
		"link",
		"walk",
		"stats",
		"dump",
		"invalidate",
		"set_status",
		"reflect",
		"consolidate",
		"alias_add",
		"alias_find",
		"alias_list",
	] as const,
	{
		description:
			"Memory operation. recall=top-k semantic search; store=embed+append; link=add edge; walk=BFS; consolidate=cluster+summarize via LLM; alias_*=manage entity intern map.",
	},
);

const NodeKindSchema = StringEnum(
	["observation", "fact", "event", "summary", "entity", "decision", "question", "rationale"] as const,
	{ description: "Node kind. Default observation." },
);

const EdgeKindSchema = StringEnum(
	[
		"related",
		"caused",
		"is-a",
		"refines",
		"contradicts",
		"mentions",
		"follows",
		"answers",
		"justifies",
		"supports",
		"supersedes",
		"derived-from",
	] as const,
	{ description: "Typed edge kind for link/walk/invalidate." },
);

const StatusSchema = StringEnum(["open", "resolved", "deprecated"] as const, {
	description: "Node lifecycle status.",
});

const MemoryParams = Type.Object({
	action: ActionSchema,
	silo: Type.Optional(Type.String({ description: "Project silo; shared reads default to all projects." })),
	topic_prefix: Type.Optional(Type.String({ description: "Topic prefix for the memory index." })),
	limit: Type.Optional(Type.Number({ description: "Maximum memory index rows." })),

	// recall / dump common
	query: Type.Optional(Type.String({ description: "Query text (recall)." })),
	k: Type.Optional(Type.Number({ description: "Top-k for recall (default 8)." })),
	lambda: Type.Optional(Type.Number({ description: "Per-second time decay (recall)." })),
	boost: Type.Optional(Type.Number({ description: "Reinforcement boost (recall)." })),
	importance_weight: Type.Optional(Type.Number({ description: "Importance multiplier (recall, default 0.1)." })),
	include_deprecated: Type.Optional(Type.Boolean({ description: "Include deprecated nodes in recall." })),
	hybrid: Type.Optional(Type.Boolean({ description: "Use BM25+dense RRF hybrid retrieval. Best for queries with proper nouns / IDs." })),
	hyde: Type.Optional(Type.Boolean({ description: "Generate a hypothetical answer first, embed THAT. Best for short/vague queries." })),
	rerank: Type.Optional(Type.Boolean({ description: "LLM-pointwise rerank top-K (slow but accurate)." })),
	rerank_k: Type.Optional(Type.Number({ description: "How many candidates to rerank. Default 10." })),
	ppr: Type.Optional(Type.Boolean({ description: "Graph-RAG-style Personalized PageRank graph recall. Best for multi-hop queries." })),
	ppr_seeds: Type.Optional(Type.Number({ description: "How many dense top-K matches to use as PPR seeds (default 5)." })),
	ppr_damping: Type.Optional(Type.Number({ description: "PPR damping (0.5 query-local, 0.85 global). Default 0.5." })),
	edge_layers: Type.Optional(Type.String({ description: "Comma-separated edge layers (0=explicit, 1=similar, 2=cooccurred, 3=hierarchical)." })),
	singleton: Type.Optional(Type.Boolean({ description: "On store: auto-supersede any prior open node with same kind+topic." })),
	supersede: Type.Optional(Type.Number({ description: "On store: explicitly mark a node id as superseded by the new one." })),
	canonical: Type.Optional(Type.String({ description: "Canonical name (for alias_add)." })),
	alias: Type.Optional(Type.String({ description: "Alias to register (for alias_add)." })),
	context: Type.Optional(Type.String({ description: "Recent conversation context. Prepended to query for active retrieval (MIRIX pattern)." })),
	auto_context: Type.Optional(Type.Boolean({ description: "Pull last N user+assistant turns from session history and prepend as context (MIRIX pattern). Default false." })),
	auto_context_n: Type.Optional(Type.Number({ description: "Number of recent turns to pull for auto_context. Default 5." })),
	fast: Type.Optional(Type.Boolean({ description: "Use SQ8 quantized vectors for ~4x faster dense scan." })),
	ttl_seconds: Type.Optional(Type.Number({ description: "On store: auto-deprecate after this many seconds via sweep." })),

	// store
	topic: Type.Optional(Type.String({ description: "Topic label (store)." })),
	content: Type.Optional(Type.String({ description: "Body text (store)." })),
	kind: Type.Optional(NodeKindSchema),
	importance: Type.Optional(Type.Number({ description: "0..10, default 1.0 (store)." })),
	link_to: Type.Optional(Type.String({ description: "ID:EDGE_KIND to link new node to (store)." })),

	// link / walk / invalidate
	from: Type.Optional(Type.Number({ description: "Source node id." })),
	to: Type.Optional(Type.Number({ description: "Target node id." })),
	edge_kind: Type.Optional(EdgeKindSchema),
	weight: Type.Optional(Type.Number({ description: "Edge weight (link)." })),
	decay: Type.Optional(Type.Number({ description: "Edge per-second decay (link)." })),
	depth: Type.Optional(Type.Number({ description: "Walk depth (default 2)." })),
	include_invalid: Type.Optional(Type.Boolean({ description: "Include invalidated edges in walk." })),

	// set_status
	id: Type.Optional(Type.Number({ description: "Node id (set_status / dump)." })),
	status: Type.Optional(StatusSchema),

	// scope
	dir: Type.Optional(Type.String({ description: "Override storage directory." })),
});

interface RunResult {
	exitCode: number;
	stdout: string;
	stderr: string;
}

function runMstore(args: string[], signal?: AbortSignal): Promise<RunResult> {
	return new Promise((resolve) => {
		// Explicit --dir retains access to an intentionally selected local store.
		// Shared connection failures never silently fall back to local memory.
		const remote = SHARED_MEMORY && !args.includes("--dir");
		const executable = remote ? (process.env.MSTORE_REMOTE_PYTHON || "python") : MSTORE_BIN;
		const argv = remote ? [REMOTE_CLIENT, "--config", REMOTE_CONFIG, "--cli", ...args] : args;
		const proc = spawn(executable, argv, { shell: false, windowsHide: true });
		let stdout = "";
		let stderr = "";
		let stdoutBytes = 0;
		proc.stdout.on("data", (d: Buffer) => {
			if (stdoutBytes < STDOUT_CAP) {
				const room = STDOUT_CAP - stdoutBytes;
				const slice = d.length > room ? d.subarray(0, room) : d;
				stdout += slice.toString("utf8");
				stdoutBytes += slice.length;
			}
		});
		proc.stderr.on("data", (d: Buffer) => {
			stderr += d.toString("utf8");
		});
		proc.on("close", (code) => resolve({ exitCode: code ?? 1, stdout, stderr }));
		proc.on("error", (err) => resolve({ exitCode: 127, stdout, stderr: stderr + String(err) }));
		if (signal) {
			const onAbort = () => {
				try {
					proc.kill("SIGTERM");
				} catch {
					/* ignore */
				}
			};
			if (signal.aborted) onAbort();
			else signal.addEventListener("abort", onAbort, { once: true });
		}
	});
}

function buildArgs(p: Record<string, any>): string[] {
	const action = p.action as string;
	const out: string[] = [action];
	const pushOpt = (flag: string, value: unknown) => {
		if (value === undefined || value === null) return;
		out.push(flag, String(value));
	};

	switch (action) {
		case "index":
			pushOpt("--topic-prefix", p.topic_prefix);
			pushOpt("--limit", p.limit);
			break;
		case "recall": {
			if (!p.query) throw new Error("memory.recall: --query required");
			const query: string = p.context ? `${p.context}\n\n${p.query}` : p.query;
			out.push("--query", query);
			if (p.fast) out.push("--fast");
			pushOpt("--k", p.k);
			pushOpt("--topic", p.topic);
			pushOpt("--kind", p.kind);
			pushOpt("--lambda", p.lambda);
			pushOpt("--boost", p.boost);
			pushOpt("--importance-weight", p.importance_weight);
			if (p.include_deprecated) out.push("--include-deprecated");
			if (p.hybrid) out.push("--hybrid");
			if (p.hyde) out.push("--hyde");
			if (p.rerank) out.push("--rerank");
			if (p.ppr) out.push("--ppr");
			pushOpt("--rerank-k", p.rerank_k);
			pushOpt("--ppr-seeds", p.ppr_seeds);
			pushOpt("--ppr-damping", p.ppr_damping);
			pushOpt("--edge-layers", p.edge_layers);
			break;
		}
		case "store": {
			if (!p.topic || p.content == null) throw new Error("memory.store: topic and content required");
			out.push("--topic", p.topic, "--content", p.content);
			pushOpt("--kind", p.kind);
			pushOpt("--importance", p.importance);
			pushOpt("--link-to", p.link_to);
			pushOpt("--supersede", p.supersede);
			pushOpt("--ttl-seconds", p.ttl_seconds);
			if (p.singleton) out.push("--singleton");
			break;
		}
		case "consolidate": {
			// Optional knobs; sensible defaults handled by mstore.
			pushOpt("--min-cluster", (p as any).min_cluster);
			pushOpt("--threshold", (p as any).threshold);
			pushOpt("--target-cluster", (p as any).target_cluster);
			pushOpt("--min-importance", (p as any).min_importance);
			break;
		}
		case "alias_add": {
			if (!p.canonical || !p.alias) throw new Error("memory.alias_add: canonical and alias required");
			out[0] = "alias";
			out.push("--add", "--canonical", p.canonical, "--alias", p.alias);
			break;
		}
		case "alias_find": {
			if (!p.topic) throw new Error("memory.alias_find: topic required");
			out[0] = "alias";
			out.push("--find", "--topic", p.topic);
			break;
		}
		case "alias_list": {
			out[0] = "alias";
			out.push("--list");
			break;
		}
		case "link": {
			if (p.from == null || p.to == null || !p.edge_kind) throw new Error("memory.link: from, to, edge_kind required");
			out.push("--from", String(p.from), "--to", String(p.to), "--kind", p.edge_kind);
			pushOpt("--weight", p.weight);
			pushOpt("--decay", p.decay);
			break;
		}
		case "walk": {
			if (p.from == null) throw new Error("memory.walk: from required");
			out.push("--from", String(p.from));
			pushOpt("--depth", p.depth);
			pushOpt("--kind", p.edge_kind);
			if (p.include_invalid) out.push("--include-invalid");
			break;
		}
		case "stats":
			break;
		case "dump":
			pushOpt("--id", p.id);
			break;
		case "invalidate": {
			if (p.from == null || p.to == null) throw new Error("memory.invalidate: from and to required");
			out.push("--from", String(p.from), "--to", String(p.to));
			pushOpt("--kind", p.edge_kind);
			break;
		}
		case "set_status": {
			if (p.id == null || !p.status) throw new Error("memory.set_status: id and status required");
			out.push("status", "--id", String(p.id), "--to", p.status);
			out.shift(); // remove the duplicate "set_status" we added at top
			break;
		}
		case "reflect":
			// mstore will refuse if it doesn't have the command yet; that's fine
			break;
		default:
			throw new Error(`memory: unknown action ${action}`);
	}

	pushOpt("--dir", p.dir);
	if (p.silo != null) pushOpt("--silo", p.silo);
	return out;
}

function tryParseJson<T = any>(s: string): T | null {
	try {
		return JSON.parse(s) as T;
	} catch {
		return null;
	}
}

export default function (pi: ExtensionAPI) {
	pi.registerTool({
		name: "memory",
		label: "Memory",
		description: [
			"Persistent semantic + graph + temporal memory across pi sessions.",
			SHARED_MEMORY ? "Uses the AI Stack shared Mstore service across computers. An explicit dir selects a local store." : "Uses the local Mstore binary.",
			"Use action=index to browse existing memories without a model call; use recall for semantic retrieval.",
			"USE THIS at the end with action=store to persist key findings (kind=fact|decision|rationale).",
			"Prefer standard recall; hybrid, PPR, HyDE and reranking are experimental and can add cost or reduce quality.",
			"For knowledge that supersedes prior facts, use singleton:true on store.",
			"Shared service operations include index, recall, store, link, walk, stats, dump and set_status. Other local maintenance actions require an explicit dir.",
			"Edge kinds: related, caused, refines, contradicts, follows, answers, justifies, supports, supersedes, derived-from, similar (auto), cooccurred (auto).",
			"Node kinds: observation, fact, event, summary, entity, decision, question, rationale.",
		].join(" "),
		parameters: MemoryParams,

		async execute(_id, params, signal, _onUpdate, ctx): Promise<AgentToolResult<unknown>> {
			// Feature: auto_context — pull recent session messages as retrieval prefix (MIRIX pattern).
			// Mutate a local copy of params so buildArgs sees the enriched context field.
			let enrichedParams = params as Record<string, any>;
			if (enrichedParams.action === "recall" && enrichedParams.auto_context) {
				const n: number = typeof enrichedParams.auto_context_n === "number" ? enrichedParams.auto_context_n : 5;
				try {
					const branch = ctx.sessionManager.getBranch();
					// Collect the last n user+assistant message turns from session history.
					const snippets: string[] = [];
					for (let i = branch.length - 1; i >= 0 && snippets.length < n; i--) {
						const entry = branch[i];
						if (entry.type !== "message") continue;
						const msg = (entry as any).message;
						if (msg.role !== "user" && msg.role !== "assistant") continue;
						// Extract text from content (array of parts or plain string).
						let text = "";
						if (typeof msg.content === "string") {
							text = msg.content;
						} else if (Array.isArray(msg.content)) {
							text = (msg.content as any[])
								.filter((p: any) => p.type === "text")
								.map((p: any) => p.text as string)
								.join(" ");
						}
						text = text.trim().slice(0, 300);
						if (text) snippets.unshift(`[${msg.role}]: ${text}`);
					}
					if (snippets.length > 0) {
						const autoCtx = snippets.join("\n");
						// Merge with any explicit context the agent also passed.
						const existing: string = enrichedParams.context ?? "";
						enrichedParams = {
							...enrichedParams,
							context: existing ? `${autoCtx}\n\n${existing}` : autoCtx,
						};
					}
				} catch {
					// Non-fatal: proceed without auto context if session access fails.
				}
			}

			let args: string[];
			try {
				args = buildArgs(enrichedParams);
			} catch (e: any) {
				return {
					content: [{ type: "text", text: `memory: ${e?.message ?? String(e)}` }],
					isError: true,
				};
			}

			const { exitCode, stdout, stderr } = await runMstore(args, signal ?? undefined);
			if (exitCode !== 0) {
				return {
					content: [
						{
							type: "text",
							text: `mstore exited ${exitCode}\nstdout: ${stdout || "(empty)"}\nstderr: ${stderr || "(empty)"}`,
						},
					],
					isError: true,
				};
			}

			const trimmed = stdout.trim();
			const parsed = tryParseJson<Record<string, any>>(trimmed);

			let summary = trimmed;
			if (parsed) {
				if (Array.isArray(parsed.results)) {
					summary = parsed.results.length === 0
						? "no matches"
						: parsed.results
								.map((r: any) => `[${r.id}] (${r.score.toFixed(3)}) ${r.topic}\n${r.content}`)
								.join("\n\n");
				} else if (Array.isArray(parsed.walk)) {
					summary = parsed.walk
						.map((w: any) => `${"  ".repeat(w.depth)}[${w.id}] (${w.via_kind}) ${w.topic}`)
						.join("\n");
				}
			}

			return {
				content: [{ type: "text", text: summary }],
				details: parsed ?? { raw: trimmed },
			};
		},

		renderCall(args, theme) {
			const action = (args.action as string) || "?";
			let preview = "";
			switch (action) {
				case "recall":
					preview = ` "${String(args.query ?? "").slice(0, 60)}"${args.k ? ` k=${args.k}` : ""}${args.hybrid ? " hybrid" : ""}`;
					break;
				case "store":
					preview = ` ${args.kind ?? "observation"} ${theme.fg("dim", "·")} "${String(args.topic ?? "").slice(0, 50)}"`;
					break;
				case "link":
					preview = ` ${args.from} -[${args.edge_kind}]-> ${args.to}`;
					break;
				case "walk":
					preview = ` from ${args.from} depth ${args.depth ?? 2}`;
					break;
				case "invalidate":
					preview = ` ${args.from} -X-> ${args.to}`;
					break;
				case "set_status":
					preview = ` ${args.id} -> ${args.status}`;
					break;
			}
			return new Text(
				theme.fg("toolTitle", theme.bold("memory ")) + theme.fg("accent", action) + theme.fg("dim", preview),
				0,
				0,
			);
		},

		renderResult(result, { expanded }, theme) {
			const details = result.details as any;
			const errorIcon = result.isError ? theme.fg("error", "✗ ") : theme.fg("success", "✓ ");

			if (!details || details.raw !== undefined) {
				const text = result.content[0];
				return new Text(errorIcon + (text?.type === "text" ? text.text : "(no output)"), 0, 0);
			}

			if (Array.isArray(details.results)) {
				const c = new Container();
				c.addChild(
					new Text(
						errorIcon +
							theme.fg("toolTitle", `${details.results.length} matches`) +
							(details.results.length === 0 ? theme.fg("muted", " (empty store?)") : ""),
						0,
						0,
					),
				);
				const limit = expanded ? details.results.length : Math.min(5, details.results.length);
				for (let i = 0; i < limit; i++) {
					const r = details.results[i];
					c.addChild(new Spacer(1));
					c.addChild(
						new Text(
							theme.fg("muted", `[${r.id}] `) +
								theme.fg("accent", r.topic) +
								theme.fg("dim", ` ${r.kind} score=${r.score.toFixed(3)} imp=${(r.importance ?? 1).toFixed(1)}`),
							0,
							0,
						),
					);
					const body = expanded ? r.content : (r.content || "").slice(0, 240);
					c.addChild(new Text(theme.fg("toolOutput", body), 0, 0));
				}
				if (!expanded && details.results.length > 5) {
					c.addChild(new Text(theme.fg("muted", `... ${details.results.length - 5} more (Ctrl+O to expand)`), 0, 0));
				}
				return c;
			}

			if (Array.isArray(details.walk)) {
				const c = new Container();
				c.addChild(new Text(errorIcon + theme.fg("toolTitle", `walk: ${details.walk.length} nodes`), 0, 0));
				const limit = expanded ? details.walk.length : Math.min(15, details.walk.length);
				for (let i = 0; i < limit; i++) {
					const w = details.walk[i];
					c.addChild(
						new Text(
							theme.fg("muted", "  ".repeat(w.depth)) +
								theme.fg("accent", `[${w.id}] `) +
								theme.fg("toolTitle", w.topic) +
								theme.fg("dim", ` ${w.kind} via=${w.via_kind} s=${w.score.toFixed(3)}`),
							0,
							0,
						),
					);
				}
				return c;
			}

			if (Array.isArray(details.nodes)) {
				const c = new Container();
				c.addChild(new Text(errorIcon + theme.fg("toolTitle", `dump: ${details.nodes.length} nodes`), 0, 0));
				const limit = expanded ? details.nodes.length : Math.min(10, details.nodes.length);
				for (let i = 0; i < limit; i++) {
					const n = details.nodes[i];
					c.addChild(
						new Text(
							theme.fg("muted", `[${n.id}] `) +
								theme.fg("accent", n.topic) +
								theme.fg("dim", ` ${n.kind} imp=${(n.importance ?? 1).toFixed(1)} st=${n.status}`),
							0,
							0,
						),
					);
				}
				return c;
			}

			if (typeof details.id === "number") {
				return new Text(
					errorIcon +
						theme.fg("toolTitle", `node ${details.id}`) +
						theme.fg("dim", ` (${details.kind ?? details.status ?? ""})`),
					0,
					0,
				);
			}

			if (typeof details.affected === "number") {
				return new Text(errorIcon + theme.fg("toolTitle", `invalidated ${details.affected} edges`), 0, 0);
			}

			if (typeof details.nodes === "number" || typeof details.dir === "string") {
				return new Text(
					errorIcon +
						theme.fg("toolTitle", "memory store") +
						theme.fg("dim", ` ${details.dir ?? ""} nodes=${details.nodes ?? 0} edges=${details.edges ?? 0}`),
					0,
					0,
				);
			}

			return new Text(JSON.stringify(details), 0, 0);
		},
	});
}
