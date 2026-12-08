// Minimal stand-in for `@earendil-works/pi-telemetry`, which ships outside the pi-ai dist
// tree in the 1.4.0 reference. The P-20 oracle only needs pi-ai's request builder, and the
// telemetry layer is a no-op by default; every call is swallowed.
const noop = () => {};
const anyKey = (target) => new Proxy(noop, { get: () => anyKey(target), apply: () => anyKey(target) });
const noopObject = () => anyKey();

export const NOOP_TELEMETRY_CONTEXT = noopObject();
export const NOOP_TELEMETRY_METRICS = noopObject();
export function defineTelemetrySchema(schema) {
    return schema;
}
export function createTypedMetrics() {
    return noopObject();
}
export function createTypedSpanStarter() {
    return () => noopObject();
}
