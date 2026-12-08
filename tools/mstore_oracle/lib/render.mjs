/**
 * Component tree capture.
 *
 * Two passes are possible:
 *
 *  * RECORDING PASS (default): `@mariozechner/pi-tui` resolves to the recording
 *    stub, so the captured tree is the exact text the plugin asked for.
 *  * REAL PASS: `@mariozechner/pi-tui` resolves to the installed pi-tui, so the
 *    same components are rendered by the real implementation at a given width.
 *
 * The real pass renders each component on its own (Text -> Text.render(width),
 * Spacer -> Spacer.render(width), Container -> its children). That is a
 * component-level rendering, NOT Pi's full layout pass, and it is recorded as
 * such.
 */

/** Serialize a component tree built from the recording stub. */
export function serializeTree(component) {
	if (!component) return null;
	const name = component.constructor?.name ?? "Unknown";
	if (name === "Text") {
		return { type: "Text", text: component.text, paddingX: component.paddingX, paddingY: component.paddingY };
	}
	if (name === "Spacer") {
		return { type: "Spacer", lines: component.lines };
	}
	if (name === "Container") {
		return { type: "Container", children: component.children.map((c) => serializeTree(c)) };
	}
	return { type: name };
}

/** Render a component tree (real pi-tui components) at a given width. */
export function renderTree(component, width) {
	if (!component) return null;
	const name = component.constructor?.name ?? "Unknown";
	if (name === "Text") {
		return { type: "Text", lines: component.render(width) };
	}
	if (name === "Spacer") {
		return { type: "Spacer", lines: component.render(width) };
	}
	if (name === "Container") {
		return { type: "Container", children: component.children.map((c) => renderTree(c, width)) };
	}
	return { type: name };
}
