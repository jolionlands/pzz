/**
 * Registry of volatile values (OS-assigned PIDs).
 *
 * The oracle runs real child processes, so a few PIDs change on every run.
 * They are registered here while the cases run and are replaced with the
 * `$PID` token by the normalizer. Nothing else is normalized: deliberate
 * values (the PID-file corpus in S2, the probe PIDs in S3, the daemon PID
 * file contents) are stable and stay verbatim.
 */

/** @type {Set<string>} */
export const volatilePids = new Set();

/** Register a PID (number or digit string) as volatile. */
export function markVolatilePid(pid) {
	if (typeof pid === "number" && Number.isFinite(pid)) {
		volatilePids.add(String(pid));
		return;
	}
	if (typeof pid === "string" && /^\d+$/.test(pid)) {
		volatilePids.add(pid);
	}
}

/** Every registered volatile PID. */
export function volatilePidList() {
	return [...volatilePids].sort();
}
