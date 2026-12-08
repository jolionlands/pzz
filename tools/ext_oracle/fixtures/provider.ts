// Both calls go through the real queued/direct provider-registration boundary.
export default function (pi: any) {
  pi.registerProvider("queued-fixture", { baseUrl: "https://oracle.invalid", models: [] });
  pi.on("session_start", () => pi.registerProvider("direct-fixture", { models: [] }));
}
