/**
 * Shared event timeline.
 *
 * The harness records load-time events (spawn calls, registrations) in one
 * ordered list so that the ORDER of a load side effect and a registration can
 * be observed (S7).
 */

export const events = [];

export function resetTimeline() {
	events.length = 0;
}
