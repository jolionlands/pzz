// P-30a classifier/decision/system-one writer oracle (evidence only, no network).
//
// It imports pi-ai 1.4.0's own classifier adapters — `api/openai-decisions.js`,
// `api/llama-cpp-classify.js`, `api/typesafe-system-one.js` and
// `api/cloudflare-workers-ai-system-one.js` — and calls each one's `classify`
// with a stub `fetch`. Every request pi hands to fetch is recorded with its
// exact url, headers and body; every response is recorded too, so the fixture
// holds both sides: what pi sends, and what pi decodes out of a known reply.
//
// usage: node tools/p30_oracle/oracle.mjs <pi package root> <out.json>
//   <pi package root> holds node_modules/@earendil-works/pi-ai/dist and
//   node_modules/@earendil-works/pi-telemetry/dist. Extract them from the
//   integ-1.4 ref (git show, never a checkout):
//     git ls-tree -r --name-only integ-1.4 .pi-ref/1.4.0/pi-ai
//     git ls-tree -r --name-only integ-1.4 .pi-ref/1.4.0/pi-telemetry
//   and make the two directories <root>/node_modules/@earendil-works/pi-ai and
//   <root>/node_modules/@earendil-works/pi-telemetry. No other package is
//   needed: the classifier modules reach `utils/identity.js`,
//   `utils/headers.js`, `utils/provider-retry.js`, `utils/error-body.js` and
//   `models.js`, whose own imports are inside pi-ai except for
//   `@earendil-works/pi-telemetry` (which the ref ships).
import { writeFileSync, readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
import { join } from "node:path";

const [root, out] = process.argv.slice(2);
if (!root || !out) {
    console.error("usage: node oracle.mjs <pi package root> <out.json>");
    process.exit(2);
}
const aiDir = join(root, "node_modules/@earendil-works/pi-ai/dist");
const imp = (rel) => import(pathToFileURL(join(aiDir, rel)).href);
const decisions = await imp("api/openai-decisions.js");
const llama = await imp("api/llama-cpp-classify.js");
const typesafe = await imp("api/typesafe-system-one.js");
const cloudflare = await imp("api/cloudflare-workers-ai-system-one.js");
const pkg = JSON.parse(readFileSync(join(root, "node_modules/@earendil-works/pi-ai/package.json"), "utf8"));
const sha = (rel) => createHash("sha256").update(readFileSync(join(aiDir, rel))).digest("hex");

const zeroCost = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
function model(over) {
    return {
        id: "m",
        name: "Model",
        api: "openai-decisions",
        provider: "acme",
        baseUrl: "https://api.example.com/v1",
        input: ["text"],
        cost: zeroCost,
        contextWindow: 200000,
        maxTokens: 8192,
        ...over,
    };
}

const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const jpeg = "/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwcJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPDs0NDT/wAALCAABAAEBAREA/8QAFAABAQAAAAAAAAAAAAAAAAAAAAX/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwA=";

function wire(init) {
    const headers = {};
    for (const [name, value] of Object.entries(init.headers ?? {})) headers[name] = value;
    return { url: String(init.url), method: init.method, headers, body: init.body };
}

/// Runs one adapter over a stub fetch. `route(url, body, index)` returns the
/// JSON value the stub answers with; the recorded request keeps the exact body
/// string pi produced, and the recorded response keeps the exact JSON value the
/// adapter decoded, so the fixture proves both directions.
async function run(adapter, model_, context, options, route) {
    const requests = [];
    const responses = [];
    let index = 0;
    const fetch = async (url, init) => {
        const request = wire({ url, method: init.method, headers: init.headers, body: init.body });
        const answer = route(String(url), JSON.parse(String(init.body)), index);
        index += 1;
        requests.push(request);
        responses.push({ url: String(url), body: JSON.stringify(answer) });
        return new Response(JSON.stringify(answer), { status: 200, headers: { "content-type": "application/json" } });
    };
    const output = await adapter.classify(model_, context, { apiKey: "test-key", fetch, ...options });
    return { requests, responses, output };
}

// ── cases ─────────────────────────────────────────────────────────────────────

const pending = [];
const cases = [];

/// Case 1-3: the OpenAI Decisions API. The state goes as JSON text; questions map
/// choice -> choice, score -> score and bool -> predicate, and predicates carry
/// their true/false meanings in the instructions.
const decisionsContext = {
    state: { ticket: "T-1", subject: "Printer on fire", body: "Smoke from tray 2.\nThird one this week.", severity_hint: 9 },
    questions: {
        topic: {
            type: "choice",
            instructions: "What is this about?",
            criteria: { hardware: "Physical devices", billing: null, other: "" },
        },
        urgency: { type: "score", instructions: "How urgent is it?", criteria: ["low", "normal", "high"] },
        needs_human: {
            type: "bool",
            instructions: "Does a human need to reply?",
            criteria: { true: "a person must answer", false: "a canned reply is enough" },
        },
    },
};
const decisionsAnswer = {
    answers: [
        { type: "choice", name: "topic", choice: "hardware", probabilities: [{ value: "hardware", probability: 0.75 }, { value: "billing", probability: 0.2 }, { value: "other", probability: 0.05 }], confidence: 0.62 },
        { type: "score", name: "urgency", score: 2.25, confidence: 0.5 },
        { type: "predicate", name: "needs_human", probability: 0.875 },
    ],
    usage: { input_tokens: 120, output_tokens: 30 },
};
const decisionsModel = model({ id: "gpt-5-mini", provider: "openai", api: "openai-decisions", baseUrl: "https://api.openai.com/v1" });
cases.push({
    name: "decisions-choice-score-bool",
    adapter: "decisions",
    model: decisionsModel,
    context: decisionsContext,
    options: {},
    route: () => decisionsAnswer,
});

/// Case 2: the state with one image becomes a user message: `input_text` first,
/// then one `input_image` data URL.
const imageQuestion = {
    q: { type: "choice", instructions: "Which colour is the button?", criteria: { green: "confirm", grey: "disabled" } },
};
cases.push({
    name: "decisions-images",
    adapter: "decisions",
    model: model({ id: "gpt-5", provider: "openai", api: "openai-decisions", baseUrl: "https://api.openai.com/v1///", input: ["text", "image"] }),
    context: { state: { step: 3, screen: "checkout" }, questions: imageQuestion, images: [{ mimeType: "image/png", data: png }] },
    options: {},
    route: () => ({
        answers: [{ type: "choice", name: "q", choice: "green", probabilities: [{ value: "green", probability: 0.9 }, { value: "grey", probability: 0.1 }], confidence: 0.8 }],
        usage: { input_tokens: 800, output_tokens: 4, cached_tokens: 700 },
    }),
});

/// Case 3: a refusal is an error, reported in `errorMessage`, with no answers.
cases.push({
    name: "decisions-refused",
    adapter: "decisions",
    model: decisionsModel,
    context: { state: null, questions: { q: { type: "bool", instructions: "Is it spam?", criteria: {} } } },
    options: {},
    route: () => ({ answers: [{ type: "refusal", name: "q", reason: "I cannot judge that" }] }),
});

/// Case 4-5: TypeSafe's System One protocol. The request is
/// `{ model, state, questions }`, and a bool question is sent as `noul`.
const systemOneQuestions = {
    route: { type: "choice", instructions: "Which queue?", criteria: { sales: "Revenues", support: "Customers", spam: null } },
    escalation: { type: "bool", instructions: "Escalate now?", criteria: { true: "a manager must look", false: "the bot may answer" } },
    sentiment: { type: "score", instructions: "How happy is the customer?", criteria: ["angry", "neutral", "happy"] },
};
const systemOneAnswer = {
    answers: {
        route: { type: "choice", choice: "support", probabilities: { sales: 0.1, support: 0.8, spam: 0.1 }, confidence: 0.7 },
        escalation: { type: "noul", noul: 0.4 },
        sentiment: { type: "score", score: 1.5, confidence: 0.25 },
    },
    usage: { input_tokens: 64, output_tokens: 8 },
};
cases.push({
    name: "typesafe-choice-bool-score",
    adapter: "typesafe",
    model: model({ id: "jev", provider: "typesafe", api: "typesafe-system-one", baseUrl: "https://api.typesafe.example", input: ["text", "image"] }),
    context: { state: { message: "The invoice is wrong again.", customer: "acme" }, questions: systemOneQuestions },
    options: {},
    route: () => systemOneAnswer,
});

/// Case 5: images. TypeSafe takes them as `assets` and needs the
/// `TypeSafe-Danger-Zone-Images` opt-in header; the names are prefixed to the
/// state.
cases.push({
    name: "typesafe-images-assets",
    adapter: "typesafe",
    model: model({ id: "jev", provider: "typesafe", api: "typesafe-system-one", baseUrl: "https://api.typesafe.example", input: ["text", "image"] }),
    context: {
        state: { message: "What is in this screenshot?" },
        questions: { spam: { type: "bool", instructions: "Is it spam?", criteria: {} } },
        images: [{ mimeType: "image/png", data: png }, { mimeType: "image/jpeg", data: jpeg }],
    },
    options: {},
    route: () => ({ answers: { spam: { type: "noul", noul: 0.02 } }, usage: { input_tokens: 900, output_tokens: 2 } }),
});

/// Case 6: a System One model reached through OpenRouter: images become
/// `image_url` parts in front of the state and no opt-in header is sent.
cases.push({
    name: "typesafe-openrouter-image-urls",
    adapter: "typesafe",
    model: model({ id: "jev", provider: "openrouter", api: "typesafe-system-one", baseUrl: "https://openrouter.ai/api/v1", input: ["text", "image"] }),
    context: {
        state: { message: "Read the receipt." },
        questions: { total: { type: "score", instructions: "Is the total plausible?", criteria: ["no", "maybe", "yes"] } },
        images: [{ mimeType: "image/webp", data: png }],
    },
    options: {},
    route: () => ({ answers: { total: { type: "score", score: 2, confidence: 0.5 } } }),
});

/// Case 7: Cloudflare Workers AI, the REST envelope of a Cloudflare-hosted model
/// (`@cf/cloudflare/clef`): the answer sits directly under `result`, and images
/// are an `images` list of data URLs.
cases.push({
    name: "cloudflare-clef-direct",
    adapter: "cloudflare",
    model: model({ id: "@cf/cloudflare/clef", provider: "cloudflare-workers-ai", api: "cloudflare-workers-ai-system-one", baseUrl: "https://api.cloudflare.com/client/v4/accounts/acct123/ai", input: ["text", "image"] }),
    context: {
        state: { message: "Refund this order?" },
        questions: { abusive: { type: "bool", instructions: "Is the message abusive?", criteria: {} } },
        images: [{ mimeType: "image/png", data: png }],
    },
    options: {},
    route: () => ({ success: true, result: { model: "@cf/cloudflare/clef", answers: { abusive: { type: "noul", noul: 0.03 } }, usage: { input_tokens: 700, output_tokens: 1 } } }),
});

/// Case 8: a third-party model on Workers AI (`typesafe/jev`) wraps its output in
/// a run record: `{ success, result: { state: "Completed", result: { answers } } }`.
cases.push({
    name: "cloudflare-jev-run-record",
    adapter: "cloudflare",
    model: model({ id: "typesafe/jev", provider: "cloudflare-workers-ai", api: "cloudflare-workers-ai-system-one", baseUrl: "https://api.cloudflare.com/client/v4/accounts/acct123/ai/", input: ["text", "image"] }),
    context: { state: { message: "Ship it?" }, questions: { go: { type: "choice", instructions: "Ship?", criteria: { yes: "send it", no: "hold" } } } },
    options: {},
    route: () => ({ success: true, result: { state: "Completed", result: { answers: { go: { type: "choice", choice: "hold", probabilities: { yes: 0.3, no: 0.7 }, confidence: 0.4 } }, usage: { input_tokens: 12, output_tokens: 2 } } } }),
});

// ── llama.cpp ────────────────────────────────────────────────────────────────
//
// The model never answers: pi tokenizes each answer label, renders the prompt
// through the server's own chat template and reads the pre-sampling
// log-probabilities of the label tokens. `LABEL_IDS` pins the vocabulary so the
// recorded tokenize and completion replies are stable.
const LABEL_IDS = { "\n": 198, A: 32, B: 33, C: 34, Yes: 9642, No: 645, 0: 15, 1: 16, 2: 17 };
function tokenId(text) {
    const id = LABEL_IDS[text];
    if (id === undefined) throw new Error(`no fixture token id for ${JSON.stringify(text)}`);
    return id;
}
function tokenizeReply(content) {
    if (content === "\n") return { tokens: [{ id: tokenId("\n") }] };
    if (content.startsWith("\n")) return { tokens: [{ id: tokenId("\n") }, { id: tokenId(content.slice(1)) }] };
    return { tokens: [{ id: tokenId(content) }] };
}
function templateReply(body) {
    const user = body.messages.find((message) => message.role === "user").content;
    const prompt = `<|im_start|>system\n${body.messages[0].content}<|im_end|>\n<|im_start|>user\n${user}<|im_end|>\n<|im_start|>assistant\n`;
    // Some chat templates always open a reasoning block for the reply; pi closes
    // it at once so the next token is the answer (`renderPrompt`).
    return { prompt: body.chat_template_kwargs?.enable_thinking === false && body.open_think ? prompt + "<think>" : prompt };
}
/// The completion reply: the label tokens of the question being asked, in a list
/// with decoy tokens around them, so the decoder must match by token id.
function completionReply(labels, logprobs) {
    const top = [{ id: 7, logprob: -0.4 }];
    for (const [i, label] of labels.entries()) top.push({ id: tokenId(label), logprob: logprobs[i] });
    top.push({ id: 8, logprob: -3 });
    return { completion_probabilities: [{ top_logprobs: top }] };
}

const llamaModel = model({ id: "qwen3-4b", provider: "llama-cpp", api: "llama-cpp-classify", baseUrl: "http://127.0.0.1:8080/v1" });

/// Case 9: one choice question with three options. The labels are A, B and C.
{
    const context = {
        state: { diff: "--- a\n+++ b\n@@ -1 +1 @@\n-let x = 1;\n+let x = 2;", file: "src/main.zig" },
        questions: { kind: { type: "choice", instructions: "What does this diff do?", criteria: { rename: null, value: "Changes a value", doc: "" } } },
    };
    const labels = ["A", "B", "C"];
    const collected = await run(
        llama,
        llamaModel,
        context,
        {},
        (url, body, index) => {
            if (url.endsWith("/tokenize")) return tokenizeReply(body.content);
            if (url.endsWith("/apply-template")) return templateReply({ ...body, open_think: true });
            if (url.endsWith("/completion")) return completionReply(labels, [-2.1, -0.15, -3.4]);
            throw new Error(`unexpected url ${url}`);
        },
    );
    cases.push({ name: "llama-choice", adapter: "llama", model: llamaModel, context, options: {}, expected_labels: labels, ...collected });
}

/// Case 10: a bool and a score question. Two questions, so the request sequence
/// covers the second question's own labels; the score's level count decides how
/// many digit labels are used. Also covers a base URL that is not `/v1`.
{
    const context = {
        state: { message: "Thanks, that fixed it!", rating: 5 },
        questions: {
            happy: { type: "bool", instructions: "Is the customer happy?", criteria: { true: "pleased", false: "unhappy" } },
            score: { type: "score", instructions: "Rate the sentiment.", criteria: ["negative", "neutral", "positive"] },
        },
    };
    let completion = 0;
    const collected = await run(
        llama,
        model({ id: "qwen3-4b", provider: "llama-cpp", api: "llama-cpp-classify", baseUrl: "http://gpu.local:9000" }),
        context,
        { temperature: 2 },
        (url, body) => {
            if (url.endsWith("/tokenize")) return tokenizeReply(body.content);
            if (url.endsWith("/apply-template")) return templateReply(body);
            if (url.endsWith("/completion")) {
                completion += 1;
                return completion === 1
                    ? completionReply(["Yes", "No"], [-0.05, -3.1])
                    : completionReply(["0", "1", "2"], [-1.2, -1.3, -0.9]);
            }
            throw new Error(`unexpected url ${url}`);
        },
    );
    cases.push({ name: "llama-bool-and-score", adapter: "llama", model: { id: "qwen3-4b", provider: "llama-cpp", api: "llama-cpp-classify", baseUrl: "http://gpu.local:9000" }, context, options: { temperature: 2 }, ...collected });
}

// ── record ───────────────────────────────────────────────────────────────────

/// Every case that only declared its route is driven here, so the fixture's
/// requests and responses are pi's own bytes for the exact inputs beside them.
const modules = { decisions, llama, typesafe, cloudflare };
const recorded = [];
for (const c of cases) {
    if (c.requests) {
        recorded.push(c);
        continue;
    }
    const adapter = modules[c.adapter];
    if (!adapter) throw new Error(`unknown adapter ${c.adapter}`);
    recorded.push({ ...c, ...(await run(adapter, c.model, c.context, c.options, c.route)) });
}

const fixture = {
    schema: "p30-classifier-reference-v1",
    pi: { package: pkg.name, version: pkg.version, dist: ".pi-ref/1.4.0/pi-ai/dist" },
    node: process.version,
    sourceSha256: {
        "api/openai-decisions.js": sha("api/openai-decisions.js"),
        "api/llama-cpp-classify.js": sha("api/llama-cpp-classify.js"),
        "api/classifier-shared.js": sha("api/classifier-shared.js"),
        "api/system-one-shared.js": sha("api/system-one-shared.js"),
        "api/typesafe-system-one.js": sha("api/typesafe-system-one.js"),
        "api/cloudflare-workers-ai-system-one.js": sha("api/cloudflare-workers-ai-system-one.js"),
    },
    cases: recorded.map((c) => ({
        name: c.name,
        adapter: c.adapter,
        model: c.model,
        context: c.context,
        options: c.options,
        ...(c.labels ? { labels: c.labels } : {}),
        requests: c.requests,
        responses: c.responses,
        // What pi returned. The timestamp is dropped so the file is reproducible;
        // the answers are the exact bytes pi's own JSON.stringify produced.
        output: {
            api: c.output.api,
            provider: c.output.provider,
            model: c.output.model,
            stop_reason: c.output.stopReason,
            error_message: c.output.errorMessage ?? null,
            answers_text: JSON.stringify(c.output.answers),
            usage: c.output.usage ? { input: c.output.usage.input, output: c.output.usage.output, total: c.output.usage.totalTokens } : null,
        },
    })),
};
writeFileSync(out, JSON.stringify(fixture, null, 2) + "\n");
console.log(`wrote ${fixture.cases.length} cases to ${out}`);
for (const c of fixture.cases) console.log(`${c.name}: ${c.requests.length} requests, output ${c.output.stop_reason}${c.output.error_message ? ` (${c.output.error_message})` : ""}`);
