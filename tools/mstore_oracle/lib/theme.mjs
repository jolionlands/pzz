/**
 * Recording theme.
 *
 * Pi renders with ANSI colours; the oracle captures the STRUCTURE (which theme
 * token was applied to which text) instead of escape sequences. The markers are
 * plain ASCII so that the reference files stay greppable:
 *
 *   theme.fg("dim", "x")  ->  "{fg:dim}x{/fg}"
 *   theme.bold("x")       ->  "{bold}x{/bold}"
 */

export function makeTheme() {
	return {
		fg(token, text) {
			return `{fg:${token}}${text}{/fg}`;
		},
		bold(text) {
			return `{bold}${text}{/bold}`;
		},
		dim(text) {
			return `{dim}${text}{/dim}`;
		},
	};
}
