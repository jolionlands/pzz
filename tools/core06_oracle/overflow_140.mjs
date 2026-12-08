// CORE-06 retarget: the Pi 1.4.0 context-overflow classifiers.
//
// The pattern tables and every recorded classification come from the installed
// Pi 1.4.0 `pi-ai/dist/utils/overflow.js`; nothing here is hand-written parity.
// The 71 F-OVERFLOW inputs are the frozen Pi 0.85.1 oracle vectors
// (`core06_vectors_reference.json`); Pi 1.4.0 reclassifies two of them, and
// this generator records what Pi 1.4.0 answers for every one of them.
//
// Usage:
//   node tools/core06_oracle/overflow_140.mjs [<pi-ai package dir>] [--check]
// The package dir defaults to the owner's Pi 1.4.0 install. `--check` fails on
// any drift between the installed Pi and the recorded fixture.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const workspace = resolve(dirname(new URL(import.meta.url).pathname), "../..");
const piAi = resolve(workspace, process.argv[2] ?? ".parity-notes/oracle140/node_modules/@earendil-works/pi-ai");
const outDir = resolve(workspace, "src/core/providers");
const fixtureName = "core06_overflow_140_reference.json";
const vectorsName = "core06_vectors_reference.json";

const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
const canonical = (value) => {
    if (Array.isArray(value)) return value.map(canonical);
    if (value && typeof value === "object") {
        return Object.fromEntries(Object.keys(value).sort().filter((key) => value[key] !== undefined).map((key) => [key, canonical(value[key])]));
    }
    return value;
};
const jsonBytes = (value) => `${JSON.stringify(canonical(value), null, 2)}\n`;

const metadata = JSON.parse(readFileSync(join(piAi, "package.json"), "utf8"));
assert.equal(metadata.version, "1.4.0", `pi-ai version: ${metadata.version}`);
const overflowSource = readFileSync(join(piAi, "dist/utils/overflow.js"), "utf8");

const { isContextOverflow, isRecoverableLength, getOverflowPatterns } = await import(pathToFileURL(join(piAi, "dist/utils/overflow.js")).href);

// The literal entries of the three tables, in source order. `getOverflowPatterns`
// is Pi's own accessor; the other two are module-private, so they are read from
// the source text the same way `vectors_140.mjs` reads the retry tables.
const overflowPatterns = getOverflowPatterns().map((pattern) => pattern.source);
assert.equal(overflowPatterns.length, 26, `overflow pattern count: ${overflowPatterns.length}`);

function regexSources(source, name) {
    const start = source.indexOf(`const ${name} = [`);
    assert(start >= 0, `missing ${name}`);
    const end = source.indexOf("];", start);
    assert(end >= 0, `unterminated ${name}`);
    return [...source.slice(start, end).matchAll(/^\s*\/((?:[^/\\\n]|\\.)*)\/([a-z]*)\s*,/gm)].map((match) => match[1]);
}

const nonOverflowPatterns = regexSources(overflowSource, "NON_OVERFLOW_PATTERNS");
assert.equal(nonOverflowPatterns.length, 3, `non-overflow pattern count: ${nonOverflowPatterns.length}`);

const cerebrasStart = overflowSource.indexOf("const CEREBRAS_BODYLESS_OVERFLOW_PATTERN = ");
assert(cerebrasStart >= 0, "missing CEREBRAS_BODYLESS_OVERFLOW_PATTERN");
const cerebrasBodylessPattern = /\/((?:[^/\\\n]|\\.)*)\/([a-z]*)/.exec(overflowSource.slice(cerebrasStart))[1];
assert.equal(cerebrasBodylessPattern, "^4(?:00|13)\\s*(?:status code)?\\s*\\(no body\\)");

// The 71 frozen Pi 0.85.1 vectors, reclassified by Pi 1.4.0.
const vectors = JSON.parse(readFileSync(join(outDir, vectorsName), "utf8"));
const overflowVectors = vectors.cases.filter((item) => item.group === "F-OVERFLOW");
assert.equal(overflowVectors.length, 71, `F-OVERFLOW vector count: ${overflowVectors.length}`);

const cases = [];
for (const item of overflowVectors) {
    const message = item.input.message;
    const contextWindow = item.input.contextWindow ?? undefined;
    const desiredMaxOutput = item.input.desiredMaxOutput ?? undefined;
    cases.push({
        id: item.id,
        group: "F-OVERFLOW-140",
        name: item.name,
        input: item.input,
        output: {
            isContextOverflow: isContextOverflow(message, contextWindow),
            isRecoverableLength: isRecoverableLength(message, desiredMaxOutput),
        },
    });
}

// The edges of the patterns Pi 1.4.0 added or moved. The generator asserts the
// expected answer, so the recording can never drift into a self-fulfilling file.
const assistant = (errorMessage, provider = "oracle") => ({
    role: "assistant",
    content: [],
    api: "openai-completions",
    provider,
    model: "oracle-model",
    usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
    stopReason: "error",
    errorMessage,
    timestamp: 0,
});

const edges = [
    ["prompt is too long: 213462 tokens > 200000 maximum", "oracle", true],
    ["prompt too long", "oracle", true],
    ["prompt exceeds max length", "oracle", true],
    ["429 API error (413): x", "oracle", true],
    ["413: too large", "oracle", true],
    ["4130 tokens", "oracle", false],
    ["413", "oracle", true],
    ["413 too large", "oracle", true],
    ["413x", "oracle", false],
    ["x413", "oracle", false],
    ["github-copilot API error (413): {\"message\":\"failed to parse request\"}", "oracle", true],
    ["400 status code (no body)", "oracle", false],
    ["400 status code (no body)", "cerebras", true],
    ["413 status code (no body)", "cerebras", true],
    ["prefix 413 (no body)", "cerebras", false],
    ["prompt too long; approached max context length by 20 tokens", "oracle", true],
    // Pi's own comment claims the non-overflow table excludes this Bedrock
    // throttling text, but its exclusion is `^(Throttling error|Service
    // unavailable):`, which "ThrottlingException:" does not match: Pi 1.4.0
    // answers `true` and the recording keeps that answer.
    ["ThrottlingException: Too many tokens, please wait before trying again.", "oracle", true],
];
for (const [errorMessage, provider, expected] of edges) {
    const message = assistant(errorMessage, provider);
    const got = isContextOverflow(message, undefined);
    assert.equal(got, expected, `edge classification drifted: ${errorMessage} (${provider})`);
    cases.push({
        id: `F-OVERFLOW-140-EDGE-${String(cases.length - overflowVectors.length + 1).padStart(3, "0")}`,
        group: "F-OVERFLOW-140-EDGE",
        name: `edge: ${errorMessage} (${provider})`,
        input: { message },
        output: { isContextOverflow: got, isRecoverableLength: isRecoverableLength(message, undefined) },
    });
}

// The two vectors Pi 1.4.0 reclassifies: the pinned delta of this port.
const reclassified = cases.slice(0, overflowVectors.length).filter((item, index) => item.output.isContextOverflow !== overflowVectors[index].output.isContextOverflow).map((item) => item.id);
assert.deepEqual(reclassified, ["F-OVERFLOW-040", "F-OVERFLOW-049"], `reclassified vectors: ${reclassified.join(", ")}`);

const fixture = {
    schema: "core06-oracle-fixture-v1",
    caseCount: cases.length,
    counts: { "F-OVERFLOW-140": overflowVectors.length, "F-OVERFLOW-140-EDGE": edges.length },
    package: "1.4.0",
    sourceSha256: { "pi-ai/dist/utils/overflow.js": sha(overflowSource) },
    overflowPatterns,
    nonOverflowPatterns,
    cerebrasBodylessPattern,
    reclassified,
    cases,
};
const bytes = jsonBytes(fixture);
const sidecar = jsonBytes({
    schema: "core06-oracle-provenance-v1",
    fixture: fixtureName,
    caseCount: fixture.caseCount,
    counts: fixture.counts,
    fixtureSha256: sha(bytes),
    packages: { "pi-ai": metadata.version },
    sourceSha256: fixture.sourceSha256,
    normalization: "JSON object keys sorted; arrays and all text verbatim",
});
if (process.argv.includes("--check")) {
    assert.equal(readFileSync(join(outDir, fixtureName), "utf8"), bytes, `${fixtureName}: fixture drift`);
    assert.equal(readFileSync(join(outDir, `${fixtureName}.provenance.json`), "utf8"), sidecar, `${fixtureName}: provenance drift`);
    console.log(`core06 overflow 1.4.0: fixture matches (${fixture.caseCount} vectors)`);
} else {
    mkdirSync(outDir, { recursive: true });
    writeFileSync(join(outDir, fixtureName), bytes);
    writeFileSync(join(outDir, `${fixtureName}.provenance.json`), sidecar);
    console.log(JSON.stringify({ fixture: fixtureName, cases: fixture.caseCount, counts: fixture.counts, sha256: sha(bytes) }));
}
