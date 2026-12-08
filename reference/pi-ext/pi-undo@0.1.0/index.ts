/**
 * /undo - walk the active session branch back one user turn.
 *
 * Uses ctx.navigateTree() so session state stays append-only (tree branch),
 * agent messages rebuild from the retained prefix, and prompt-cache affinity
 * is preserved for everything still on the active path.
 *
 * Does not revert filesystem changes made by tools during the undone turn.
 * Pair with git-checkpoint (or similar) if you need code restore on branch.
 */

import type { ExtensionAPI, ExtensionCommandContext } from "@earendil-works/pi-coding-agent";

function findLastUserMessageId(ctx: ExtensionCommandContext): string | undefined {
	const branch = ctx.sessionManager.getBranch();
	for (let i = branch.length - 1; i >= 0; i--) {
		const entry = branch[i];
		if (entry.type === "message" && entry.message.role === "user") {
			return entry.id;
		}
	}
	return undefined;
}

function parseSteps(args: string): number | undefined {
	const trimmed = args.trim();
	if (!trimmed) return 1;
	if (!/^\d+$/.test(trimmed)) return undefined;
	const n = Number(trimmed);
	if (!Number.isInteger(n) || n < 1) return undefined;
	return n;
}

export default function (pi: ExtensionAPI) {
	pi.registerCommand("undo", {
		description: "Undo the last user turn (usage: /undo [n])",
		handler: async (args, ctx) => {
			const steps = parseSteps(args);
			if (steps === undefined) {
				ctx.ui.notify("Usage: /undo [n]  (n = positive integer, default 1)", "warning");
				return;
			}

			if (!ctx.isIdle()) {
				ctx.ui.notify("Agent is busy. Abort the current turn first, then /undo.", "warning");
				return;
			}

			let undone = 0;
			for (let i = 0; i < steps; i++) {
				const targetId = findLastUserMessageId(ctx);
				if (!targetId) {
					if (undone === 0) {
						ctx.ui.notify("Nothing to undo", "info");
					} else {
						ctx.ui.notify(`Undid ${undone} turn${undone === 1 ? "" : "s"} (no more on this branch)`, "info");
					}
					return;
				}

				// Navigate to the user message: leaf moves to its parent, prompt
				// text is restored to the editor. No branch summary — undo is a
				// deliberate rewind, not a context-preserving switch.
				const result = await ctx.navigateTree(targetId, { summarize: false });
				if (result.cancelled) {
					ctx.ui.notify(undone === 0 ? "Undo cancelled" : `Undid ${undone}, then cancelled`, "warning");
					return;
				}
				undone++;
			}

			ctx.ui.notify(undone === 1 ? "Undid last turn" : `Undid ${undone} turns`, "info");
		},
	});
}
