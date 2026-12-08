/**
 * Recording stub for `@mariozechner/pi-tui`.
 *
 * The pinned plugin sources build UI with `Text`, `Container` and `Spacer`. For the
 * evidence capture the harness needs the COMPONENT TREE (and the theme tokens that
 * were requested), not ANSI escape sequences, so this stub records exactly what the
 * plugin asked for. The real installed pi-tui is used in a second pass (see
 * `lib/render.mjs`) to obtain width-rendered lines.
 *
 * The stub is API-compatible with the plugin's usage only:
 *   new Text(text, paddingX, paddingY)
 *   new Container(); container.addChild(child)
 *   new Spacer(lines)
 */

export class Text {
	constructor(text = "", paddingX = 1, paddingY = 1) {
		this.text = text;
		this.paddingX = paddingX;
		this.paddingY = paddingY;
	}
	render() {
		return [this.text];
	}
}

export class Container {
	constructor() {
		this.children = [];
	}
	addChild(component) {
		this.children.push(component);
	}
	render() {
		return this.children.flatMap((c) => c.render());
	}
}

export class Spacer {
	constructor(lines = 1) {
		this.lines = lines;
	}
	render() {
		return Array.from({ length: this.lines }, () => "");
	}
}
