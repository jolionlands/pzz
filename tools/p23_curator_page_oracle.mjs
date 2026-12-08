// Oracle for the `pi-web-access` 0.33.0 curator page (`curator-page.ts`).
//
// The package builds the page with `generateCuratorPage(queries, sessionToken,
// timeout, availableProviders, defaultProvider, searchProvider, summaryModels,
// defaultSummaryModel)`. Everything in the page is a constant (`CSS`, `SCRIPT`)
// except three values: the provider buttons (`buildProviderButtons`), the
// timeout field (`value="${timeout}"`) and the inline data
// (`SCRIPT.replace("__INLINE_DATA__", () => inlineData)`).
//
// This script runs the package's own `generateCuratorPage` and
//   1. cuts the three dynamic values out of its output, leaving the constants
//      byte for byte, as `src/core/tools/plugins/curator_page_template.html`
//      with the placeholders @@PZ_TIMEOUT@@, @@PZ_PROVIDER_BUTTONS@@ and
//      @@PZ_INLINE_DATA@@;
//   2. renders a fixed list of fixtures (including one whose strings carry
//      `</script>`, `&`, quotes and U+2028) and records the SHA-256 of every
//      full page, which `curator_page.zig` must reproduce.
//
// Usage:
//   node tools/p23_curator_page_oracle.mjs <pi-web-access@0.33.0 dir> <out dir>
// writes <out dir>/curator_page_template.html and
// <out dir>/curator_page_template.html.provenance.json.
//
// Node must be able to import a `.ts` file (v22.6+ with type stripping; v25
// does it by default). `curator-page.ts` imports only a type, so nothing else
// of the package is loaded.
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const [pkgDir, outDir] = process.argv.slice(2);
if (!pkgDir || !outDir) {
  console.error("usage: node p23_curator_page_oracle.mjs <pi-web-access@0.33.0 dir> <out dir>");
  process.exit(2);
}

const sha = (text) => createHash("sha256").update(text).digest("hex");
const pageUrl = pathToFileURL(path.join(pkgDir, "curator-page.ts")).href;
const { generateCuratorPage } = await import(pageUrl);

// The order of `getProviderAvailability`'s object (`index.ts:467-505`): `all`
// first, then the providers.
const availabilityKeys = [
  "all", "openai", "brave", "parallel", "parallel-mcp", "tinyfish", "search1api", "searchinfinity",
  "querit", "tavily", "you", "firecrawl", "jina", "serpdive", "kagi", "bocha", "ollama", "searxng",
  "duckduckgo", "perplexity", "exa", "gemini", "kimi", "anysearch", "xcrawl", "xai", "mistral",
  "brightdata", "serpbase", "serpapi", "serper", "serply", "baizhi", "valyu",
];
const availability = (on) => {
  const out = {};
  for (const key of availabilityKeys) out[key] = on.includes(key);
  return out;
};

// `safeInlineJSON` (`curator-page.ts:3-10`), copied so the oracle can find the
// inline data in the page it cuts.
function safeInlineJSON(data) {
  return JSON.stringify(data)
    .replace(/</g, "\\u003c")
    .replace(/>/g, "\\u003e")
    .replace(/&/g, "\\u0026")
    .replace(/\u2028/g, "\\u2028")
    .replace(/\u2029/g, "\\u2029");
}

function once(text, needle, what) {
  const first = text.indexOf(needle);
  if (first < 0) throw new Error(`${what}: not found`);
  if (text.indexOf(needle, first + 1) >= 0) throw new Error(`${what}: found more than once`);
  return first;
}

// 1. The template.
const cut = {
  queries: ["PZ_QUERY"],
  sessionToken: "PZ_TOKEN",
  timeout: 987654321,
  available: availability([]),
  defaultProvider: "exa",
  searchProvider: "auto",
  summaryModels: [],
  defaultSummaryModel: null,
};
const cutPage = generateCuratorPage(
  cut.queries, cut.sessionToken, cut.timeout, cut.available,
  cut.defaultProvider, cut.searchProvider, cut.summaryModels, cut.defaultSummaryModel,
);
// The key order of the inline object is the one in `generateCuratorPage`.
const cutInline = safeInlineJSON({
  queries: cut.queries, sessionToken: cut.sessionToken, timeout: cut.timeout,
  defaultProvider: cut.defaultProvider, searchProvider: cut.searchProvider,
  summaryModels: cut.summaryModels, defaultSummaryModel: cut.defaultSummaryModel,
  availableProviders: cut.available,
});
let template = cutPage;
const inlineAt = once(template, cutInline, "inline data");
template = template.slice(0, inlineAt) + "@@PZ_INLINE_DATA@@" + template.slice(inlineAt + cutInline.length);
const timeoutField = 'value="987654321"';
const timeoutAt = once(template, timeoutField, "timeout field");
template = template.slice(0, timeoutAt) + 'value="@@PZ_TIMEOUT@@"' + template.slice(timeoutAt + timeoutField.length);
const buttonsEmpty = '<div class="provider-buttons" id="provider-buttons"></div>';
const buttonsAt = once(template, buttonsEmpty, "provider buttons");
template = template.slice(0, buttonsAt)
  + '<div class="provider-buttons" id="provider-buttons">@@PZ_PROVIDER_BUTTONS@@</div>'
  + template.slice(buttonsAt + buttonsEmpty.length);
for (const marker of ["@@PZ_INLINE_DATA@@", "@@PZ_TIMEOUT@@", "@@PZ_PROVIDER_BUTTONS@@"]) once(template, marker, marker);
if (template.includes("PZ_QUERY") || template.includes("PZ_TOKEN")) throw new Error("a fixture value leaked into the template");

// 2. The fixtures: what the Zig renderer must reproduce.
const fixtures = [
  {
    name: "empty",
    queries: [], sessionToken: "11111111-2222-4333-8444-555555555555", timeout: 20,
    available: availability([]),
    defaultProvider: "exa", searchProvider: "auto", summaryModels: [], defaultSummaryModel: null,
  },
  {
    name: "loaded",
    queries: ["react hooks", "next.js caching"], sessionToken: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", timeout: 60,
    available: availability(["all", "brave", "exa", "searxng", "serper", "valyu"]),
    defaultProvider: "brave", searchProvider: "brave",
    summaryModels: [{ value: "anthropic/claude-haiku-4-5", label: "anthropic/claude-haiku-4-5" }],
    defaultSummaryModel: "anthropic/claude-haiku-4-5",
  },
  {
    name: "everything",
    queries: ["one"], sessionToken: "00000000-0000-4000-8000-000000000000", timeout: 600,
    available: availability(availabilityKeys),
    defaultProvider: "all", searchProvider: "all", summaryModels: [], defaultSummaryModel: null,
  },
  {
    name: "escapes",
    queries: ["</script><b>&\"'\\ \n\t\u2028\u2029 \u00e9\u4e2d\ud83d\ude00 \u0001"], sessionToken: "t</script>", timeout: 1,
    available: availability(["exa"]),
    defaultProvider: "exa", searchProvider: "auto",
    summaryModels: [{ value: "a/b&c", label: "<b>" }], defaultSummaryModel: "a/b&c",
  },
];
const rendered = fixtures.map((f) => {
  const page = generateCuratorPage(f.queries, f.sessionToken, f.timeout, f.available, f.defaultProvider, f.searchProvider, f.summaryModels, f.defaultSummaryModel);
  return { ...f, pageBytes: Buffer.byteLength(page), pageSha256: sha(page) };
});

writeFileSync(path.join(outDir, "curator_page_template.html"), template);
const provenance = {
  schema: "p23-curator-page-provenance-v1",
  package: "pi-web-access@0.33.0",
  source: "curator-page.ts",
  sourceSha256: sha(readFileSync(path.join(pkgDir, "curator-page.ts"))),
  generator: "tools/p23_curator_page_oracle.mjs",
  node: process.version,
  template: "curator_page_template.html",
  templateBytes: Buffer.byteLength(template),
  templateSha256: sha(template),
  placeholders: {
    "@@PZ_TIMEOUT@@": 'the number in value="${timeout}" (curator-page.ts:97)',
    "@@PZ_PROVIDER_BUTTONS@@": "buildProviderButtons(...) (curator-page.ts:12-64, :110)",
    "@@PZ_INLINE_DATA@@": 'SCRIPT.replace("__INLINE_DATA__", () => inlineData) (curator-page.ts:77, :209)',
  },
  note: "Everything outside the three placeholders is the output of generateCuratorPage byte for byte (CSS, markup, script). The fixtures below are the inputs of full renders; the Zig renderer must reproduce each pageSha256.",
  fixtures: rendered,
};
writeFileSync(path.join(outDir, "curator_page_template.html.provenance.json"), JSON.stringify(provenance, null, 2) + "\n");
console.log(`template ${provenance.templateBytes} bytes sha256 ${provenance.templateSha256}`);
for (const f of rendered) console.log(`${f.name}: ${f.pageBytes} bytes ${f.pageSha256}`);
