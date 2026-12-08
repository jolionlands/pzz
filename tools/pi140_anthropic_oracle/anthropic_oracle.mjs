// Offline Pi 1.4.0 anthropic-messages oracle: the request bytes Pi's own
// writer produces.
//
// Usage:
//   node tools/pi140_anthropic_oracle/anthropic_oracle.mjs [<pi-ai package dir>] [--check]
//
// The package dir defaults to the owner's Pi 1.4.0 install
// (.parity-notes/oracle140/node_modules/@earendil-works/pi-ai). The harness
// reads the recorded fixture, runs pi-ai's own request builder over its
// requests and compares what Pi produced with what is recorded. With
// `--check` it only reports the drift; without, it rewrites the fixture.
//
// Nothing is sent: the builder only produces the request. No network, no
// credentials, no profile.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { register } from "node:module";

const workspace = resolve(dirname(new URL(import.meta.url).pathname), "../..");
const args = process.argv.slice(2);
const check = args.includes("--check");
const piAi = resolve(
    workspace,
    args.find((a) => !a.startsWith("--")) ??
        ".parity-notes/oracle140/node_modules/@earendil-works/pi-ai",
);
const fixturePath = join(workspace, "src/core/providers/pi140_anthropic_messages_reference.json");

register("./pi140_loader.mjs", import.meta.url);

const dist = join(piAi, "dist");
const imp = (rel) => import(pathToFileURL(join(dist, rel)).href);
const { buildParams } = await imp("api/anthropic-messages.js");
const { resolveTranscript } = await imp("utils/transcript.js");
const sha = (rel) => createHash("sha256").update(readFileSync(join(dist, rel))).digest("hex");

// pz's request shape, translated into the transcript pi-ai's writer reads.
function toPiTool(tool) {
    return {
        name: tool.name,
        description: tool.desc ?? "",
        parameters: tool.schema ? JSON.parse(tool.schema) : { type: "object", properties: {} },
    };
}

function toPiMessage(msg, model) {
    switch (msg.role) {
        case "system": {
            const out = { role: "system", content: msg.text ?? "", timestamp: msg.timestamp ?? 0 };
            if (msg.sections) {
                const sections = {};
                for (const section of msg.sections) sections[section.name] = section.text ?? null;
                out.sections = sections;
            }
            if (msg.tools_added) out.toolsAdded = msg.tools_added.map(toPiTool);
            if (msg.tools_removed) out.toolsRemoved = msg.tools_removed.map((t) => ({ name: t.name ?? t }));
            return out;
        }
        case "user": {
            const content = [];
            if (msg.text !== undefined) content.push({ type: "text", text: msg.text });
            for (const image of msg.images ?? []) content.push({ type: "image", mimeType: image.mime_type, data: image.data });
            return { role: "user", content };
        }
        case "assistant": {
            const content = [];
            for (const block of msg.blocks ?? []) {
                if (block.type === "text") content.push({ type: "text", text: block.text });
                else if (block.type === "thinking") {
                    content.push({
                        type: "thinking",
                        thinking: block.text,
                        thinkingSignature: block.signature,
                        redacted: block.redacted,
                    });
                } else if (block.type === "tool_call") {
                    content.push({
                        type: "toolCall",
                        id: block.id,
                        name: block.name,
                        arguments: block.args ? JSON.parse(block.args) : {},
                    });
                }
            }
            return {
                role: "assistant",
                content,
                api: model.api,
                provider: model.provider,
                model: model.id,
                stopReason: "stop",
                timestamp: 0,
            };
        }
        case "tool": {
            const content = [{ type: "text", text: msg.output }];
            for (const image of msg.images ?? []) content.push({ type: "image", mimeType: image.mime_type, data: image.data });
            return {
                role: "toolResult",
                toolCallId: msg.tool_call_id,
                toolName: msg.tool_name ?? "",
                content,
                isError: msg.is_error ?? false,
                timestamp: 0,
            };
        }
        default:
            throw new Error(`unknown role ${msg.role}`);
    }
}

function toPiContext(request, model) {
    const messages = request.msgs.map((m) => toPiMessage(m, model));
    // pz hands the tool list over separately; pi-ai's transcript declares it
    // on the leading system message.
    if (
        messages.length > 0 &&
        messages[0].role === "system" &&
        !(messages[0].toolsAdded?.length > 0) &&
        request.tools?.length > 0
    ) {
        messages[0] = { ...messages[0], toolsAdded: request.tools.map(toPiTool) };
    }
    return { messages };
}

// pz's request options, translated into pi-ai's options.
function toPiOptions(entry, model) {
    const opts = entry.request.opts ?? {};
    const options = {
        maxTokens: opts.max_out ?? model.maxTokens,
        cacheRetention: entry.cache_retention ?? "short",
    };
    const mode = opts.thinking ?? "adaptive";
    if (mode === "off") {
        options.thinkingEnabled = false;
    } else if (mode === "budget") {
        options.thinkingEnabled = true;
        options.thinkingBudgetTokens = opts.thinking_budget ?? 0;
    } else {
        options.thinkingEnabled = true;
        options.effort = "high";
    }
    if (opts.temp !== undefined) options.temperature = opts.temp;
    return options;
}

const fixture = JSON.parse(readFileSync(fixturePath, "utf8"));
const fresh = [];
for (const entry of fixture.cases) {
    const model = entry.model;
    const context = toPiContext(entry.request, model);
    const resolved = resolveTranscript(context, model.compat?.supportsMidConvoSystemMessages ?? false);
    const built = buildParams(model, resolved, entry.oauth ?? false, toPiOptions(entry, model));
    // The Anthropic SDK moves the `betas` field of the params into the
    // `anthropic-beta` header and sends the rest as the body.
    const { betas, ...body } = built.params;
    fresh.push({
        ...entry,
        expect: {
            body: JSON.stringify(body),
            beta_header: betas ? betas.toString() : "",
        },
    });
}

if (check) {
    for (let i = 0; i < fresh.length; i += 1) {
        const id = fixture.cases[i].id;
        assert.equal(fresh[i].expect.body, fixture.cases[i].expect.body, `body drift in ${id}`);
        assert.equal(fresh[i].expect.beta_header, fixture.cases[i].expect.beta_header, `beta drift in ${id}`);
    }
    console.log(`ok: ${fresh.length} cases match pi-ai's writer`);
} else {
    writeFileSync(fixturePath, JSON.stringify({ ...fixture, cases: fresh }, null, 2) + "\n");
    console.log(`wrote ${fixturePath} (${fresh.length} cases)`);
}

console.log(`pi-ai/dist/api/anthropic-messages.js sha256 ${sha("api/anthropic-messages.js")}`);
