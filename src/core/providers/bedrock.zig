//! Port of Pi 1.4.0 `pi-ai/dist/api/bedrock-converse-stream.js`: the
//! `bedrock-converse-stream` request body, for a Pi-profile run (P-26).
//!
//! This is the writer half of the dialect: it produces the Converse command
//! input pi builds (`stream`'s `commandInput`) as the JSON body of the request,
//! plus the request path the model id binds to. The endpoint host, the bearer
//! token, the region/credential chain and the `converse-stream` event decoder
//! belong to the client that is not in `src/` yet.
//!
//! **AWS SigV4 request signing is out of scope**: pz has no signer, so nothing
//! here (or anywhere in `src/`) can authorise an AWS request. `mapStopReason`
//! is the stream shape pi's decoder finishes a turn with; the rest of that
//! decoder (`messageStart`, the `contentBlock*` deltas, `metadata` usage and
//! the `cacheDetails` sum) has no caller until a signed transport exists.
//!
//! Bedrock runtime is a restJson1 service: `modelId` is a URI label
//! (`POST /model/{modelId}/converse-stream`, see `conversePath`), so the body
//! carries the remaining command members and nowhere `modelId`.
//!
//! What it ports, in pi's order:
//!
//! * `collapseSystemMessages` — Bedrock has no mid-conversation system
//!   messages, so every system message replays into the leading prompt.
//! * `buildSystemPrompt` — the prompt is the `system` blocks, followed by a
//!   `cachePoint` when retention asks for one and the model caches.
//! * `convertMessages` — `withoutInitialSystemMessage` then `transformMessages`
//!   (the image downgrade, foreign thinking dropped, Bedrock's tool-call id
//!   sanitizer, synthetic `No result provided` results, failed turns dropped,
//!   assistant turns with every block filtered out skipped), then the Converse
//!   blocks: `text`, `image`, `toolUse`, `reasoningContent`, and one `user`
//!   message holding every consecutive `toolResult` of a turn. A Claude error
//!   result's images move after the tool results, with pi's caption.
//! * `convertToolConfig` — `toolSpec` per tool, and `toolChoice` only when the
//!   caller names one (pz's `Request` names none).
//! * `buildAdditionalModelRequestFields` — adaptive thinking plus the
//!   `thinking-binding-controls-2026-08-01` beta and
//!   `block_binding.prefix_mismatch_behavior = "drop_block"` for the models
//!   that accept it, the token-budget form for the older Claude models, and
//!   the gpt/gpt-oss effort fields.
//! * `inferenceConfig` — `maxTokens` is the caller's, or a Claude model's own,
//!   and the caller's temperature.
//!
//! Deliberately absent: SigV4 signing; `requestMetadata`; `toolChoice` (pz
//! asks for none); the grammar variant of constrained sampling
//! (`resolveGrammarConstrainedSampling`); the `AWS_BEDROCK_FORCE_CACHE`,
//! `AWS_PROFILE` and `PI_CACHE_RETENTION` environment lookups (the app
//! resolves retention into `Request.cache_long`/`cache_none`, and the region
//! into `Spec.region`); `thinkingDisplay`/`thinkingBudgets`/`interleavedThinking`
//! options (pi's defaults are used); and the `cacheWrite1h` usage accounting.
//!
//! The JSON-schema half of constrained sampling is here: a tool that declares it
//! (`read`, `bash`, `powershell`, `edit`, `write`) sends the strict schema and
//! `toolSpec.strict: true` when the model's compat takes strict schemas
//! (`constrained_sampling.zig`).
const std = @import("std");
const testing = std.testing;
const api = @import("api.zig");
const transcript = @import("transcript.zig");
const text = @import("text.zig");
const pi_wire = @import("pi_wire.zig");
const cs = @import("constrained_sampling.zig");
const hc = @import("http_client.zig");
const jstext = @import("../jstext.zig");
const pi_args = @import("../tools/pi_args.zig");
const models_json = @import("models_json.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Msg = api.Msg;
const Value = std.json.Value;

/// The dialect id this writer serves: Pi's `model.api`, which decides whether a
/// replayed turn is the same model's.
pub const dialect_id = "bedrock-converse-stream";

/// `THINKING_BINDING_CONTROLS_BETA`: the beta that accepts
/// `thinking.block_binding`.
pub const thinking_binding_controls_beta = "thinking-binding-controls-2026-08-01";
/// The beta a replayed non-adaptive Claude turn asks for.
pub const interleaved_thinking_beta = "interleaved-thinking-2025-05-14";
/// `EMPTY_TEXT_PLACEHOLDER`: Bedrock rejects empty content, so a block that ends
/// up with nothing carries this.
pub const empty_text_placeholder = "<empty>";

/// `options.thinkingDisplay ?? "summarized"` (pz names no display).
const default_thinking_display = "summarized";
/// `NON_VISION_USER_IMAGE_PLACEHOLDER`.
const non_vision_user_placeholder = "(image omitted: model does not support images)";
/// `NON_VISION_TOOL_IMAGE_PLACEHOLDER`.
const non_vision_tool_placeholder = "(tool image omitted: model does not support images)";
/// `ERROR_TOOL_IMAGE_PLACEHOLDER`.
const error_tool_image_placeholder = "(image attached after the tool results)";
/// `No result provided`: the synthetic result an orphaned call gets.
const no_result_provided = "No result provided";
/// `normalizeToolCallId`'s `slice(0, 64)`.
const tool_call_id_max = 64;

pub const Error = error{ UnknownImageType, OutOfMemory };

/// What the internal writers can return: an allocating writer fails with
/// `WriteFailed` when it runs out of memory, and the public entry points report
/// that as `OutOfMemory`.
const IError = Error || Writer.Error;

fn narrow(err: IError) Error {
    return switch (err) {
        error.WriteFailed, error.OutOfMemory => error.OutOfMemory,
        error.UnknownImageType => error.UnknownImageType,
    };
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// ── The model a request is written for ─────────────────────────────────

/// The settings of the model the request goes to, resolved once per client.
pub const Spec = struct {
    /// `model.id`: also the model id the request path names, and the id Pi
    /// matches model families against.
    id: []const u8,
    /// `model.name`: the second spelling pi matches model families against.
    name: []const u8 = "",
    /// `model.provider`: only compared, never sent.
    provider: []const u8 = "",
    /// `model.baseUrl`. The caller builds the endpoint; the body does not carry it.
    base_url: []const u8 = "",
    /// `model.reasoning`: whether the model reasons at all.
    reasoning: bool = false,
    /// `model.input.includes("image")`: images survive the transcript transform.
    image_input: bool = false,
    /// `model.contextWindow`; 0 when the file sized none. Bedrock does not clamp
    /// the reply to it, so this is informational.
    context_window: u64 = 0,
    /// `model.maxTokens`; 0 when the file sized none.
    max_tokens: u64 = 0,
    /// `model.thinkingLevelMap`.
    levels: ?models_json.ThinkingLevelMap = null,
    /// `model.compat.supportsStrictMode`: the tool's strict schema and `toolSpec.strict` are
    /// sent for a tool that declares constrained sampling. Pi's default for this api is
    /// `false`, so a stock catalog writes neither.
    supports_strict_mode: bool = false,
    /// The AWS region the request names (`options.region`, or the ambient
    /// `AWS_REGION`/`AWS_DEFAULT_REGION` in pi). Only GovCloud changes the body
    /// (pi omits `thinking.display` and the block binding there); null when pz
    /// knows none.
    region: ?[]const u8 = null,
};

/// `specFromTarget`: the model settings a `models.json` entry resolved to.
pub fn specFromTarget(provider_name: []const u8, model_id: []const u8, target: models_json.ModelTarget) Spec {
    var spec: Spec = .{ .id = model_id, .provider = provider_name, .base_url = target.base_url };
    if (target.compat.get("supportsStrictMode")) |flag| {
        spec.supports_strict_mode = switch (flag) {
            .bool => |on| on,
            else => false,
        };
    }
    if (target.model) |m| {
        spec.name = m.name;
        spec.reasoning = m.reasoning;
        spec.image_input = m.modelSupports("image");
        spec.context_window = m.context_window;
        spec.max_tokens = m.max_tokens;
        spec.levels = m.thinking_level_map;
    }
    return spec;
}

// ── The model-family rules pi decides the body with ────────────────────

/// A JS `\s` code point, for the `[\s_.:]+` run `getModelMatchCandidates`
/// collapses. The Unicode-only spaces are rare in a model id; they are left as
/// they are rather than guessed at.
fn isJsSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

/// One `getModelMatchCandidates` spelling: lowercased, with every run of
/// `[\s_.:]+` replaced by `-`.
fn matchSpelling(a: Allocator, value: []const u8) IError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < value.len) {
        const c = value[i];
        if (isJsSpace(c) or c == '_' or c == '.' or c == ':') {
            while (i < value.len and (isJsSpace(value[i]) or value[i] == '_' or value[i] == '.' or value[i] == ':')) i += 1;
            try out.append(a, '-');
            continue;
        }
        try out.append(a, std.ascii.toLower(c));
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// A JS `toLowerCase`, for the spellings pi matches as they are.
fn lowerAlloc(a: Allocator, value: []const u8) IError![]u8 {
    const out = try a.alloc(u8, value.len);
    for (value, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

/// `getModelMatchCandidates`: for the id and then the name, the lowercased
/// spelling and then its dashed one. An application inference profile's ARN
/// carries no model name, so the name is the only spelling that can match.
fn matchCandidates(a: Allocator, spec: *const Spec) IError![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try appendCandidate(a, &out, try lowerAlloc(a, spec.id));
    if (spec.name.len != 0) try appendCandidate(a, &out, try lowerAlloc(a, spec.name));
    return out.toOwnedSlice(a);
}

fn appendCandidate(a: Allocator, out: *std.ArrayList([]const u8), plain: []const u8) IError!void {
    try out.append(a, plain);
    try out.append(a, try matchSpelling(a, plain));
}

fn anyCandidateHas(a: Allocator, spec: *const Spec, needles: []const []const u8) IError!bool {
    for (try matchCandidates(a, spec)) |candidate| {
        for (needles) |needle| {
            if (std.mem.indexOf(u8, candidate, needle) != null) return true;
        }
    }
    return false;
}

/// `isAnthropicClaudeModel`: the id or the name names a Claude model. pi also
/// accepts a bare `claude` in the name.
fn isAnthropicClaudeModel(a: Allocator, spec: *const Spec) IError!bool {
    for (try matchCandidates(a, spec)) |candidate| {
        if (std.mem.indexOf(u8, candidate, "anthropic.claude") != null) return true;
        if (std.mem.indexOf(u8, candidate, "anthropic/claude") != null) return true;
    }
    const name = try lowerAlloc(a, spec.name);
    return std.mem.indexOf(u8, name, "claude") != null;
}

/// `supportsAdaptiveThinking`: Claude Opus 4.6+ and Sonnet 4.6+, who take
/// `thinking.type: "adaptive"`.
fn supportsAdaptiveThinking(a: Allocator, spec: *const Spec) IError!bool {
    return anyCandidateHas(a, spec, &.{ "opus-4-6", "opus-4-7", "opus-4-8", "opus-5", "sonnet-4-6", "sonnet-5", "haiku-5", "fable-5" });
}

/// `supportsNativeXhighEffort`: the models that accept `effort: "xhigh"`.
fn supportsNativeXhighEffort(a: Allocator, spec: *const Spec) IError!bool {
    return anyCandidateHas(a, spec, &.{ "opus-4-7", "opus-4-8", "opus-5", "sonnet-5", "haiku-5", "fable-5" });
}

/// `supportsThinkingBlockBinding`: Opus 4.6 and Sonnet 4.6 reject
/// `thinking.adaptive.block_binding`, the 4.7+/5 generation accepts it.
fn supportsThinkingBlockBinding(a: Allocator, spec: *const Spec) IError!bool {
    return anyCandidateHas(a, spec, &.{ "opus-4-7", "opus-4-8", "opus-5", "sonnet-5", "haiku-5", "fable-5" });
}

/// `supportsPromptCaching`: the Claude generations that take an explicit
/// `cachePoint` (Nova caches implicitly).
fn supportsPromptCaching(a: Allocator, spec: *const Spec) IError!bool {
    const candidates = try matchCandidates(a, spec);
    var has_claude = false;
    for (candidates) |candidate| {
        if (std.mem.indexOf(u8, candidate, "claude") != null) has_claude = true;
    }
    // `AWS_BEDROCK_FORCE_CACHE=1` forces cache points for an application
    // inference profile whose ARN carries no model name; pz has no env here.
    if (!has_claude) return false;
    if (try anyCandidateHas(a, spec, &.{ "fable-5", "opus-5", "sonnet-5", "haiku-5" })) return true;
    if (try anyCandidateHas(a, spec, &.{"-4-"})) return true;
    if (try anyCandidateHas(a, spec, &.{"claude-3-7-sonnet"})) return true;
    if (try anyCandidateHas(a, spec, &.{"claude-3-5-haiku"})) return true;
    return false;
}

/// `isGovCloudBedrockTarget`: GovCloud rejects the Claude `thinking.display`
/// and the block binding until its Converse schema catches up.
fn isGovCloudTarget(spec: *const Spec) bool {
    if (spec.region) |region| {
        if (std.ascii.startsWithIgnoreCase(region, "us-gov-")) return true;
    }
    for ([_][]const u8{ "us-gov.", "arn:aws-us-gov:" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(spec.id, prefix)) return true;
    }
    return false;
}

// ── Cache retention ────────────────────────────────────────────────────

/// pi's `cacheRetention`: the caller's, defaulting to `"short"`.
const Retention = enum {
    short,
    long,
    none,

    fn of(req: api.Request) Retention {
        // pi falls back to `PI_CACHE_RETENTION=long`; pz's app resolves that
        // setting into `cache_long`, and a summarization request into `cache_none`.
        if (req.cache_none) return .none;
        if (req.cache_long) return .long;
        return .short;
    }
};

// ── The thinking fields ────────────────────────────────────────────────

/// `mapThinkingLevelToEffort`: the wire effort of a level.
fn mapThinkingLevelToEffort(a: Allocator, spec: *const Spec, level: []const u8) IError![]const u8 {
    if (eq(level, "xhigh") and try supportsNativeXhighEffort(a, spec)) return "xhigh";
    if (spec.levels) |map| {
        if (map.wire(level)) |mapped| return mapped;
    }
    if (eq(level, "minimal") or eq(level, "low")) return "low";
    if (eq(level, "medium")) return "medium";
    return "high";
}

/// `defaultBudgets`, for the token-budget thinking form.
fn defaultBudget(level: []const u8) u64 {
    if (eq(level, "minimal")) return 1024;
    if (eq(level, "low")) return 2048;
    if (eq(level, "medium")) return 8192;
    return 16384; // high, and the extended levels Claude clamps to high
}

/// `OPENAI_GPT_EFFORT`: the nested `reasoning.effort` of the GPT models.
fn gptEffort(level: []const u8) []const u8 {
    if (eq(level, "xhigh")) return "xhigh";
    if (eq(level, "max")) return "max";
    return plainEffort(level);
}

/// `OPENAI_GPT_OSS_EFFORT`: the flat `reasoning_effort` of gpt-oss, which takes
/// only low, medium and high.
fn gptOssEffort(level: []const u8) []const u8 {
    if (eq(level, "medium")) return "medium";
    if (eq(level, "high") or eq(level, "xhigh") or eq(level, "max")) return "high";
    return "low";
}

/// The effort of a level with no model map: minimal and low are `low`.
fn plainEffort(level: []const u8) []const u8 {
    if (eq(level, "medium")) return "medium";
    if (eq(level, "high")) return "high";
    return "low";
}

/// `buildAdditionalModelRequestFields`, as JSON, or null when pi returns
/// `undefined`.
fn additionalModelRequestFields(a: Allocator, spec: *const Spec, opts: api.Opts) IError!?[]u8 {
    // `if (!options.reasoning || !model.reasoning) return undefined;`
    const level = pi_wire.requestedLevel(opts) orelse return null;
    if (!spec.reasoning) return null;

    var buf: Writer.Allocating = .init(a);
    defer buf.deinit();
    const w = &buf.writer;

    if (try isAnthropicClaudeModel(a, spec)) {
        // GovCloud rejects both fields, so they are omitted there.
        const gov_cloud = isGovCloudTarget(spec);
        const display: ?[]const u8 = if (gov_cloud) null else default_thinking_display;
        const binding = !gov_cloud and try supportsThinkingBlockBinding(a, spec);
        const adaptive = try supportsAdaptiveThinking(a, spec);
        try w.writeAll("{\"thinking\":{");
        if (adaptive) {
            try w.writeAll("\"type\":\"adaptive\"");
            if (display) |value| {
                try w.writeAll(",\"display\":");
                try pi_args.writeJsonString(w, value);
            }
            if (binding) try w.writeAll(",\"block_binding\":{\"prefix_mismatch_behavior\":\"drop_block\"}");
        } else {
            // `options.thinkingBudgets?.[level] ?? defaultBudgets[level]`, with
            // xhigh/max clamped to high (pz names no per-level budgets).
            const budget_level: []const u8 = if (eq(level, "xhigh") or eq(level, "max")) "high" else level;
            try w.writeAll("\"type\":\"enabled\",\"budget_tokens\":");
            try w.print("{d}", .{defaultBudget(budget_level)});
            if (display) |value| {
                try w.writeAll(",\"display\":");
                try pi_args.writeJsonString(w, value);
            }
        }
        try w.writeByte('}');
        if (adaptive) {
            try w.writeAll(",\"output_config\":{\"effort\":");
            try pi_args.writeJsonString(w, try mapThinkingLevelToEffort(a, spec, level));
            try w.writeByte('}');
            if (binding) {
                try w.writeAll(",\"anthropic_beta\":[");
                try pi_args.writeJsonString(w, thinking_binding_controls_beta);
                try w.writeByte(']');
            }
        } else {
            try w.writeAll(",\"anthropic_beta\":[");
            try pi_args.writeJsonString(w, interleaved_thinking_beta);
            try w.writeByte(']');
        }
        try w.writeByte('}');
        return try buf.toOwnedSlice();
    }

    if (try anyCandidateHas(a, spec, &.{"gpt-oss"})) {
        try w.writeAll("{\"reasoning_effort\":");
        try pi_args.writeJsonString(w, gptOssEffort(level));
        try w.writeByte('}');
        return try buf.toOwnedSlice();
    }
    if (try anyCandidateHas(a, spec, &.{"gpt-"})) {
        const mapped: ?[]const u8 = if (spec.levels) |map| map.wire(level) else null;
        try w.writeAll("{\"reasoning\":{\"effort\":");
        try pi_args.writeJsonString(w, mapped orelse gptEffort(level));
        try w.writeAll("}}");
        return try buf.toOwnedSlice();
    }
    return null;
}

// ── Images ─────────────────────────────────────────────────────────────

/// `createImageBlock`'s `format` switch: an unknown media type is an error, the
/// way pi throws `Unknown image type: <mimeType>`.
fn imageFormat(mime_type: []const u8) Error![]const u8 {
    if (eq(mime_type, "image/jpeg") or eq(mime_type, "image/jpg")) return "jpeg";
    if (eq(mime_type, "image/png")) return "png";
    if (eq(mime_type, "image/gif")) return "gif";
    if (eq(mime_type, "image/webp")) return "webp";
    return error.UnknownImageType;
}

/// `{ image: { source: { bytes }, format } }`. pz already carries the base64 the
/// restJson1 serialiser puts in `bytes`, so the payload is written as it is.
fn writeImageBlock(w: *Writer, image: api.ImagePart) IError!void {
    try w.writeAll("{\"image\":{\"source\":{\"bytes\":");
    try pi_args.writeJsonString(w, image.data);
    try w.writeAll("},\"format\":");
    try pi_args.writeJsonString(w, try imageFormat(image.mime_type));
    try w.writeAll("}}");
}

/// `createNonBlankTextBlock`: null for text that is empty or only whitespace.
fn textBlock(a: Allocator, w: *Writer, raw: []const u8) IError!bool {
    const clean = try hc.sanitizeUtf8(a, raw);
    if (jstext.trim(clean).len == 0) return false;
    try w.writeAll("{\"text\":");
    try pi_args.writeJsonString(w, clean);
    try w.writeByte('}');
    return true;
}

/// `createRequiredTextBlock`: the placeholder when the text is blank.
fn requiredTextBlock(a: Allocator, w: *Writer, raw: []const u8) IError!void {
    if (try textBlock(a, w, raw)) return;
    try w.writeAll("{\"text\":");
    try pi_args.writeJsonString(w, empty_text_placeholder);
    try w.writeByte('}');
}

// ── `transformMessages` ────────────────────────────────────────────────

const UPart = union(enum) { text: []const u8, image: api.ImagePart };

const ThinkBlock = struct {
    text: []const u8,
    /// `thinkingSignature`: a Claude reasoning signature, or the encrypted
    /// payload of a redacted block.
    signature: ?[]const u8 = null,
    /// `redacted`: the block is opaque encrypted reasoning.
    redacted: bool = false,
};

const Block = union(enum) {
    text: []const u8,
    thinking: ThinkBlock,
    call: api.ToolCall,
};

/// One Pi assistant message: its blocks in logical order, and the identity Pi
/// compares to decide whether a replayed turn is this model's own.
const Asst = struct {
    blocks: std.ArrayList(Block) = .empty,
    /// Successive text parts of one turn are one Pi text block until another
    /// kind of block interrupts them.
    open_text: std.ArrayList(u8) = .empty,
    has_open_text: bool = false,
    snapshot_seen: bool = false,
    api: []const u8 = "",
    provider: []const u8 = "",
    model: []const u8 = "",
    failed: bool = false,
    turn: u32 = 0,

    fn closeText(self: *Asst, a: Allocator) IError!void {
        if (!self.has_open_text) return;
        self.has_open_text = false;
        try self.blocks.append(a, .{ .text = try self.open_text.toOwnedSlice(a) });
    }
};

const UserItem = struct { parts: []const UPart, string_form: bool = false };
const ToolItem = struct {
    id: []const u8,
    name: []const u8,
    output: []const u8,
    is_err: bool = false,
    images: []const api.ImagePart = &.{},
};

/// A transcript message after `transformMessages`. `collapseSystemMessages`
/// already folded every system message into the leading one, which
/// `withoutInitialSystemMessage` removed, so no system item reaches here.
const Item = union(enum) {
    user: UserItem,
    assistant: Asst,
    tool: ToolItem,
};

const PendingCall = struct { id: []const u8, name: []const u8 };

/// `normalizeToolCallId`: every character outside `[a-zA-Z0-9_-]` becomes `_`,
/// and the id is cut to 64 bytes.
fn normalizeToolCallId(a: Allocator, id: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (id) |c| {
        const keep = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
        try out.append(a, if (keep) c else '_');
    }
    if (out.items.len > tool_call_id_max) out.shrinkRetainingCapacity(tool_call_id_max);
    return out.toOwnedSlice(a);
}

/// Pi's `toolCallIdMap`: an id is normalised once and every result of it reads
/// the same mapping.
const IdMap = struct {
    pairs: std.ArrayList(Pair) = .empty,

    const Pair = struct { id: []const u8, mapped: []const u8 };

    fn mapped(self: *IdMap, id: []const u8) ?[]const u8 {
        for (self.pairs.items) |pair| {
            if (eq(pair.id, id)) return pair.mapped;
        }
        return null;
    }

    fn normalize(self: *IdMap, a: Allocator, id: []const u8) Allocator.Error![]const u8 {
        if (self.mapped(id)) |mapped_id| return mapped_id;
        const normalized = try normalizeToolCallId(a, id);
        try self.pairs.append(a, .{ .id = id, .mapped = normalized });
        return normalized;
    }
};

const Transform = struct {
    a: Allocator,
    spec: *const Spec,
    items: std.ArrayList(Item) = .empty,
    ids: IdMap = .{},

    /// The assistant item a pz message belongs to: Pi has one message per turn,
    /// pz stores one message per chunk of it.
    fn findAssistant(self: *Transform, turn: u32) ?*Asst {
        var i = self.items.items.len;
        while (i > 0) {
            i -= 1;
            switch (self.items.items[i]) {
                .tool => continue,
                .user => return null,
                .assistant => |*assistant| {
                    if (turn != 0) return if (assistant.turn == turn) assistant else null;
                    return if (assistant.turn == 0 and i == self.items.items.len - 1) assistant else null;
                },
            }
        }
        return null;
    }

    fn assistantItem(self: *Transform, msg: Msg) IError!*Asst {
        if (self.findAssistant(msg.turn)) |existing| return existing;
        try self.items.append(self.a, .{ .assistant = .{ .turn = msg.turn } });
        return &self.items.items[self.items.items.len - 1].assistant;
    }

    /// Pi's `isSameModel`: the turn's own api/provider/model against the model
    /// the request goes to. A turn with no snapshot came through pz's native
    /// writer, which keeps ids and blocks as they were.
    fn isForeign(self: *Transform, assistant: *const Asst) bool {
        if (assistant.api.len == 0 and assistant.provider.len == 0 and assistant.model.len == 0) return false;
        return !(eq(assistant.api, dialect_id) and eq(assistant.provider, self.spec.provider) and eq(assistant.model, self.spec.id));
    }

    fn transformCall(self: *Transform, call: api.ToolCall, foreign: bool) IError!api.ToolCall {
        if (!foreign) return call;
        var out = call;
        // `delete normalizedToolCall.thoughtSignature`: no other model may
        // replay this one's signature.
        out.pi_args = call.pi_args;
        out.id = try self.ids.normalize(self.a, call.id);
        return out;
    }

    fn addAssistant(self: *Transform, msg: Msg) IError!void {
        const assistant = try self.assistantItem(msg);
        if (msg.pi_assistant) |snapshot| {
            // A whole-turn carrier replaces every legacy chunk of its turn.
            assistant.snapshot_seen = true;
            assistant.api = snapshot.api;
            assistant.provider = snapshot.provider;
            assistant.model = snapshot.model;
            assistant.failed = snapshot.stop_reason == .err or snapshot.stop_reason == .canceled;
            assistant.blocks.clearRetainingCapacity();
            assistant.open_text.clearRetainingCapacity();
            assistant.has_open_text = false;
            const foreign = self.isForeign(assistant);
            for (snapshot.content) |block| {
                switch (block) {
                    .text => |t| try assistant.blocks.append(self.a, .{ .text = t }),
                    // Thinking from another model is dropped: signatures and
                    // encrypted reasoning are only valid for their own model.
                    .thinking => |t| {
                        if (foreign) continue;
                        try assistant.blocks.append(self.a, .{ .thinking = .{
                            .text = t.text,
                            .signature = t.signature,
                            .redacted = t.redacted orelse false,
                        } });
                    },
                    .tool_call => |t| try assistant.blocks.append(self.a, .{ .call = try self.transformCall(t.call, foreign) }),
                }
            }
            return;
        }
        if (assistant.snapshot_seen) return;
        assistant.failed = assistant.failed or msg.failed;
        if (msg.thinking.len > 0) try assistant.closeText(self.a);
        for (msg.thinking) |thinking| {
            try assistant.blocks.append(self.a, .{ .thinking = .{ .text = thinking.text, .signature = if (thinking.signature.len != 0) thinking.signature else null } });
        }
        for (msg.parts) |part| {
            switch (part) {
                .text => |t| {
                    assistant.has_open_text = true;
                    try assistant.open_text.appendSlice(self.a, t);
                },
                .tool_call => |call| {
                    try assistant.closeText(self.a);
                    try assistant.blocks.append(self.a, .{ .call = call });
                },
                else => {},
            }
        }
    }

    /// `transformMessages`: the image downgrade, the foreign-turn block rule and
    /// the tool-call id map, then pi's ordering pass with its synthetic results.
    fn run(self: *Transform, msgs: []const Msg) IError![]Item {
        for (msgs) |msg| {
            switch (msg.role) {
                // `collapseSystemMessages` left none behind.
                .system => {},
                .user => {
                    var parts: std.ArrayList(UPart) = .empty;
                    var previous_placeholder = false;
                    for (msg.parts) |part| {
                        switch (part) {
                            .text => |t| {
                                try parts.append(self.a, .{ .text = t });
                                previous_placeholder = eq(t, non_vision_user_placeholder);
                            },
                            .image => |image| {
                                if (self.spec.image_input) {
                                    try parts.append(self.a, .{ .image = image });
                                } else if (!previous_placeholder) {
                                    // `downgradeUnsupportedImages` writes one
                                    // caption for a run of images.
                                    try parts.append(self.a, .{ .text = non_vision_user_placeholder });
                                    previous_placeholder = true;
                                }
                            },
                            else => {},
                        }
                    }
                    const owned = try parts.toOwnedSlice(self.a);
                    try self.items.append(self.a, .{ .user = .{
                        .parts = owned,
                        .string_form = owned.len == 1 and std.meta.activeTag(owned[0]) == .text,
                    } });
                },
                .assistant => try self.addAssistant(msg),
                .tool => for (msg.parts) |part| switch (part) {
                    .tool_result => |result| {
                        var output = result.output;
                        var images = result.images;
                        if (!self.spec.image_input and images.len != 0) {
                            // The same downgrade for a tool result: one caption
                            // in its text and no image blocks.
                            output = if (output.len == 0)
                                non_vision_tool_placeholder
                            else
                                try std.fmt.allocPrint(self.a, "{s}\n{s}", .{ output, non_vision_tool_placeholder });
                            images = &.{};
                        }
                        try self.items.append(self.a, .{ .tool = .{
                            // Pi only ever looks a result id up in the map.
                            .id = self.ids.mapped(result.id) orelse result.id,
                            .name = callName(msgs, result.id),
                            .output = output,
                            .is_err = result.is_err,
                            .images = images,
                        } });
                    },
                    else => {},
                },
            }
        }

        // The last text run of a turn ends where the next message starts: pi
        // carries one text block per contiguous run.
        for (self.items.items) |*item| {
            switch (item.*) {
                .assistant => |*assistant| try assistant.closeText(self.a),
                else => {},
            }
        }

        return self.order();
    }

    /// The second pass of `transformMessages`: a failed turn is dropped, an
    /// orphaned call gets a synthetic `No result provided` error result.
    fn order(self: *Transform) IError![]Item {
        var out: std.ArrayList(Item) = .empty;
        var pending: std.ArrayList(PendingCall) = .empty;
        var answered: std.ArrayList([]const u8) = .empty;

        for (self.items.items) |item| {
            switch (item) {
                .assistant => |assistant| {
                    try self.closePending(&out, &pending, &answered);
                    if (assistant.failed) continue;
                    try out.append(self.a, item);
                    for (assistant.blocks.items) |block| {
                        switch (block) {
                            .call => |call| try pending.append(self.a, .{ .id = call.id, .name = call.name }),
                            else => {},
                        }
                    }
                },
                .tool => |tool| {
                    try answered.append(self.a, tool.id);
                    try out.append(self.a, item);
                },
                .user => {
                    try self.closePending(&out, &pending, &answered);
                    try out.append(self.a, item);
                },
            }
        }
        try self.closePending(&out, &pending, &answered);
        return out.toOwnedSlice(self.a);
    }

    fn closePending(self: *Transform, out: *std.ArrayList(Item), pending: *std.ArrayList(PendingCall), answered: *std.ArrayList([]const u8)) IError!void {
        for (pending.items) |call| {
            var found = false;
            for (answered.items) |id| {
                if (eq(id, call.id)) found = true;
            }
            if (found) continue;
            try out.append(self.a, .{ .tool = .{
                .id = call.id,
                .name = call.name,
                .output = no_result_provided,
                .is_err = true,
            } });
        }
        pending.clearRetainingCapacity();
        answered.clearRetainingCapacity();
    }
};

/// The name of the call a result answers, for the error-result image caption.
fn callName(msgs: []const Msg, id: []const u8) []const u8 {
    for (msgs) |msg| {
        if (msg.role != .assistant) continue;
        for (msg.parts) |part| {
            switch (part) {
                .tool_call => |call| if (eq(call.id, id)) return call.name,
                else => {},
            }
        }
        if (msg.pi_assistant) |snapshot| {
            for (snapshot.content) |block| {
                switch (block) {
                    .tool_call => |call| if (eq(call.call.id, id)) return call.call.name,
                    else => {},
                }
            }
        }
    }
    return "";
}

fn transform(a: Allocator, spec: *const Spec, msgs: []const Msg) IError![]Item {
    var t: Transform = .{ .a = a, .spec = spec };
    return t.run(msgs);
}

// ── The message list ───────────────────────────────────────────────────

/// One converted Converse message. Pi builds `result` first and patches the
/// trailing cache point afterwards, so the blocks and the role are kept apart
/// until the whole list is known.
const OutMessage = struct {
    role: []const u8,
    /// The inner blocks of the `content` array, already JSON.
    content: []const u8,
    user: bool,
};

fn appendContent(a: Allocator, out: *std.ArrayList(OutMessage), role: []const u8, user: bool, buf: *Writer.Allocating) Allocator.Error!void {
    try out.append(a, .{ .role = role, .content = try a.dupe(u8, buf.written()), .user = user });
}

fn writeMessages(a: Allocator, w: *Writer, items: []const Item, spec: *const Spec, retention: Retention) IError!void {
    var out: std.ArrayList(OutMessage) = .empty;
    const caches = try supportsPromptCaching(a, spec);
    const cache_tail = retention != .none and caches;
    const claude = try isAnthropicClaudeModel(a, spec);

    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        switch (items[i]) {
            .user => |user| {
                var buf: Writer.Allocating = .init(a);
                defer buf.deinit();
                try writeUserContent(a, &buf.writer, user, spec);
                try appendContent(a, &out, "user", true, &buf);
            },
            .assistant => |assistant| {
                var buf: Writer.Allocating = .init(a);
                defer buf.deinit();
                // `if (m.content.length === 0) continue;`: Bedrock rejects an
                // assistant message whose blocks were all filtered out.
                if (!try writeAssistantContent(a, &buf.writer, assistant, spec)) continue;
                try appendContent(a, &out, "assistant", false, &buf);
            },
            .tool => {
                var results: Writer.Allocating = .init(a);
                defer results.deinit();
                var extra: Writer.Allocating = .init(a);
                defer extra.deinit();
                var first_result = true;
                var first_extra = true;
                var j = i;
                while (j < items.len and items[j] == .tool) : (j += 1) {
                    const tool = items[j].tool;
                    // Claude rejects an error result that carries an image: the
                    // images follow every tool result of the turn instead.
                    const split = claude and tool.is_err and tool.images.len != 0;
                    if (!first_result) try results.writer.writeByte(',');
                    first_result = false;
                    try writeToolResult(a, &results.writer, tool, split);
                    if (split) {
                        if (!first_extra) try extra.writer.writeByte(',');
                        first_extra = false;
                        try writeErrorImages(a, &extra.writer, tool);
                    }
                }
                var buf: Writer.Allocating = .init(a);
                defer buf.deinit();
                try buf.writer.writeAll(results.written());
                if (extra.written().len != 0) {
                    if (results.written().len != 0) try buf.writer.writeByte(',');
                    try buf.writer.writeAll(extra.written());
                }
                try appendContent(a, &out, "user", true, &buf);
                // Every consecutive result was this one message.
                i = j - 1;
            },
        }
    }

    try w.writeByte('[');
    for (out.items, 0..) |message, index| {
        if (index != 0) try w.writeByte(',');
        try w.writeAll("{\"role\":");
        try pi_args.writeJsonString(w, message.role);
        try w.writeAll(",\"content\":[");
        try w.writeAll(message.content);
        // `Add cache point to the last user message`: the last message of the
        // request, when it is one a user turn produced.
        if (cache_tail and index == out.items.len - 1 and message.user) {
            if (message.content.len != 0) try w.writeByte(',');
            try writeCachePoint(w, retention);
        }
        try w.writeAll("]}");
    }
    try w.writeByte(']');
}

/// The `user` blocks of a user turn: a required text block for the string form,
/// or the non-blank text and image blocks of a block list. An empty result is
/// the placeholder Bedrock needs.
fn writeUserContent(a: Allocator, w: *Writer, user: UserItem, spec: *const Spec) IError!void {
    if (user.string_form) {
        try requiredTextBlock(a, w, user.parts[0].text);
        return;
    }
    var written: usize = 0;
    for (user.parts) |part| {
        switch (part) {
            .text => |t| {
                var buf: Writer.Allocating = .init(a);
                defer buf.deinit();
                if (!try textBlock(a, &buf.writer, t)) continue;
                if (written != 0) try w.writeByte(',');
                written += 1;
                try w.writeAll(buf.written());
            },
            .image => |image| {
                if (!spec.image_input) continue;
                if (written != 0) try w.writeByte(',');
                written += 1;
                try writeImageBlock(w, image);
            },
        }
    }
    if (written == 0) try requiredTextBlock(a, w, "");
}

/// The blocks of an assistant turn, in Pi's order. Returns false when not one
/// block survived, which drops the whole message.
fn writeAssistantContent(a: Allocator, w: *Writer, assistant: Asst, spec: *const Spec) IError!bool {
    const claude = try isAnthropicClaudeModel(a, spec);
    var written: usize = 0;
    for (assistant.blocks.items) |block| {
        var buf: Writer.Allocating = .init(a);
        defer buf.deinit();
        var emit = true;
        switch (block) {
            .text => |t| emit = try textBlock(a, &buf.writer, t),
            .call => |call| {
                try buf.writer.writeAll("{\"toolUse\":{\"toolUseId\":");
                try pi_args.writeJsonString(&buf.writer, call.id);
                try buf.writer.writeAll(",\"name\":");
                try pi_args.writeJsonString(&buf.writer, call.name);
                try buf.writer.writeAll(",\"input\":");
                try writeToolInput(a, &buf.writer, call);
                try buf.writer.writeAll("}}");
            },
            .thinking => |t| emit = try writeThinkingBlock(a, &buf.writer, t, claude),
        }
        if (!emit) continue;
        if (written != 0) try w.writeByte(',');
        written += 1;
        try w.writeAll(buf.written());
    }
    return written != 0;
}

/// A `reasoningContent` block. Encrypted reasoning replays as the stored
/// payload; a Claude reasoning signature is kept, and a Claude block that never
/// received one falls back to plain text the way the Anthropic provider does.
fn writeThinkingBlock(a: Allocator, w: *Writer, block: ThinkBlock, claude: bool) IError!bool {
    if (block.redacted) {
        const signature = block.signature orelse return false;
        if (signature.len == 0) return false;
        // `decodeRedactedContent`: a payload that is not base64 drops the block
        // instead of failing the request.
        _ = std.base64.standard.Decoder.calcSizeForSlice(signature) catch return false;
        try w.writeAll("{\"reasoningContent\":{\"redactedContent\":");
        try pi_args.writeJsonString(w, signature);
        try w.writeAll("}}");
        return true;
    }
    const clean = try hc.sanitizeUtf8(a, block.text);
    if (jstext.trim(clean).len == 0) return false;
    if (claude) {
        const signature = block.signature orelse "";
        if (jstext.trim(signature).len == 0) {
            // Bedrock rejects replayed reasoning without a signature, so a
            // partial block goes back as text.
            try w.writeAll("{\"text\":");
            try pi_args.writeJsonString(w, clean);
            try w.writeByte('}');
            return true;
        }
        try w.writeAll("{\"reasoningContent\":{\"reasoningText\":{\"text\":");
        try pi_args.writeJsonString(w, clean);
        try w.writeAll(",\"signature\":");
        try pi_args.writeJsonString(w, signature);
        try w.writeAll("}}}");
        return true;
    }
    // Only Anthropic models accept `reasoningText.signature`.
    try w.writeAll("{\"reasoningContent\":{\"reasoningText\":{\"text\":");
    try pi_args.writeJsonString(w, clean);
    try w.writeAll("}}}");
    return true;
}

/// One `toolResult` block. `split` is `splitErrorToolResultImages`: the images
/// are replaced by pi's placeholder and replayed after the results.
fn writeToolResult(a: Allocator, w: *Writer, tool: ToolItem, split: bool) IError!void {
    try w.writeAll("{\"toolResult\":{\"toolUseId\":");
    try pi_args.writeJsonString(w, tool.id);
    try w.writeAll(",\"content\":[");
    var written: usize = 0;
    var buf: Writer.Allocating = .init(a);
    defer buf.deinit();
    if (jstext.trim(tool.output).len != 0) {
        if (try textBlock(a, &buf.writer, tool.output)) written += 1;
    }
    if (split) {
        if (written != 0) try buf.writer.writeByte(',');
        written += 1;
        try buf.writer.writeAll("{\"text\":");
        try pi_args.writeJsonString(&buf.writer, error_tool_image_placeholder);
        try buf.writer.writeByte('}');
    } else {
        for (tool.images) |image| {
            if (written != 0) try buf.writer.writeByte(',');
            written += 1;
            try writeImageBlock(&buf.writer, image);
        }
    }
    if (written == 0) try requiredTextBlock(a, w, "");
    try w.writeAll(buf.written());
    try w.writeAll("],\"status\":");
    try pi_args.writeJsonString(w, if (tool.is_err) "error" else "success");
    try w.writeAll("}}");
}

/// `errorImages.push({ text: split.caption }, ...images)`.
fn writeErrorImages(a: Allocator, w: *Writer, tool: ToolItem) IError!void {
    const caption = try std.fmt.allocPrint(a, "Images from the error result of tool call {s} ({s}):", .{ tool.id, tool.name });
    try w.writeAll("{\"text\":");
    try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, caption));
    try w.writeByte('}');
    for (tool.images) |image| {
        try w.writeByte(',');
        try writeImageBlock(w, image);
    }
}

/// `sanitizeBedrockDocument`: an object entry with an empty key is dropped,
/// recursively. pz carries the arguments as text, so the document is parsed and
/// written back the way pi's own object round trip reaches the wire.
fn writeToolInput(a: Allocator, w: *Writer, call: api.ToolCall) IError!void {
    const raw: []const u8 = if (call.arguments_error != null or jstext.trim(call.args).len == 0) "{}" else call.args;
    const parsed = std.json.parseFromSliceLeaky(Value, a, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // `parseToolCallArguments` already refuses a non-object argument
        // (`arguments_error`); a value pz could not parse is sent as the empty
        // document Bedrock accepts.
        else => {
            try w.writeAll("{}");
            return;
        },
    };
    try writeSanitizedDocument(w, parsed);
}

fn writeSanitizedDocument(w: *Writer, value: Value) IError!void {
    switch (value) {
        .object => |map| {
            try w.writeByte('{');
            var first = true;
            var it = map.iterator();
            while (it.next()) |entry| {
                if (entry.key_ptr.*.len == 0) continue;
                if (!first) try w.writeByte(',');
                first = false;
                try pi_args.writeJsonString(w, entry.key_ptr.*);
                try w.writeByte(':');
                try writeSanitizedDocument(w, entry.value_ptr.*);
            }
            try w.writeByte('}');
        },
        .array => |arr| {
            try w.writeByte('[');
            for (arr.items, 0..) |item, index| {
                if (index != 0) try w.writeByte(',');
                try writeSanitizedDocument(w, item);
            }
            try w.writeByte(']');
        },
        .string => |s| try pi_args.writeJsonString(w, s),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .null => try w.writeAll("null"),
    }
}

// ── The rest of the body ───────────────────────────────────────────────

/// `{ cachePoint: { type: "default", ttl: "one_hour" (long retention only) } }`.
fn writeCachePoint(w: *Writer, retention: Retention) Writer.Error!void {
    try w.writeAll("{\"cachePoint\":{\"type\":\"default\"");
    if (retention == .long) try w.writeAll(",\"ttl\":\"one_hour\"");
    try w.writeAll("}}");
}

/// `buildSystemPrompt`: the prompt as a `system` block, then the cache point.
fn writeSystem(a: Allocator, w: *Writer, prompt: []const u8, spec: *const Spec, retention: Retention) IError!void {
    try w.writeByte('[');
    try w.writeAll("{\"text\":");
    try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, prompt));
    try w.writeByte('}');
    const caches = try supportsPromptCaching(a, spec);
    if (retention != .none and caches) {
        try w.writeByte(',');
        try writeCachePoint(w, retention);
    }
    try w.writeByte(']');
}

/// `inferenceConfig`: `maxTokens` (the caller's, else a Claude model's own) and
/// the caller's temperature.
fn writeInferenceConfig(a: Allocator, w: *Writer, req: api.Request, spec: *const Spec) IError!void {
    try w.writeByte('{');
    var first = true;
    const claude = try isAnthropicClaudeModel(a, spec);
    const model_limit: ?u64 = if (claude and spec.max_tokens != 0) spec.max_tokens else null;
    const limit: ?u64 = if (req.opts.max_out) |value| @as(u64, value) else model_limit;
    if (limit) |max| {
        try w.writeAll("\"maxTokens\":");
        try w.print("{d}", .{max});
        first = false;
    }
    if (req.opts.temp) |temperature| {
        if (!first) try w.writeByte(',');
        // The caller's temperature: the shortest text that round-trips the f32
        // pz carries is the number the caller asked for.
        try w.writeAll("\"temperature\":");
        try w.print("{d}", .{temperature});
    }
    try w.writeByte('}');
}

/// `convertToolConfig` (`bedrock-converse-stream.js:927-948`): one `toolSpec` per tool.
/// `toolChoice` is only written when the caller names one, and pz names none.
///
/// `strict: true` rides on the spec only when the tool's schema was made strict — Pi's
/// `...(strict === true ? { strict: true } : {})` — so a model whose compat says
/// `supportsStrictMode` and a tool that declares no constrained sampling sends no `strict`
/// key at all.
fn writeToolConfig(a: Allocator, w: *Writer, tools: []const api.Tool, spec: *const Spec) IError!void {
    try w.writeAll("{\"tools\":[");
    for (tools, 0..) |tool, index| {
        if (index != 0) try w.writeByte(',');
        try w.writeAll("{\"toolSpec\":{\"name\":");
        try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, tool.name));
        try w.writeAll(",\"description\":");
        try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, tool.desc));
        try w.writeAll(",\"inputSchema\":{\"json\":");
        const resolved = try cs.parameters(a, tool.constrained_sampling, tool.schema, spec.supports_strict_mode, null);
        if (resolved.strict) {
            try w.writeAll(resolved.parameters);
        } else {
            const schema: []const u8 = if (tool.schema.len != 0) tool.schema else "{}";
            try w.writeAll(schema);
        }
        try w.writeByte('}');
        if (resolved.strict) try w.writeAll(",\"strict\":true");
        try w.writeAll("}}");
    }
    try w.writeByte(']');
    try w.writeByte('}');
}

// ── The request body ───────────────────────────────────────────────────

/// The `bedrock-converse-stream` command input pi-ai writes for this request,
/// as the JSON body of the Converse request (`modelId` rides in the path).
///
/// Everything the body borrows or builds is allocated with `a`; pass an arena.
pub fn writeBody(a: Allocator, req: api.Request, spec: *const Spec) Error![]u8 {
    return writeBodyInner(a, req, spec) catch |err| narrow(err);
}

fn writeBodyInner(a: Allocator, req: api.Request, spec: *const Spec) IError![]u8 {
    // Bedrock has no mid-conversation system messages: fold them in.
    const normalized = try collapseContext(a, req);
    const initial = transcript.getInitialSystemMessage(normalized.msgs);
    const prompt: ?[]const u8 = if (initial) |message| blk: {
        const rendered = try text.getSystemMessageText(a, message);
        break :blk if (rendered.len == 0) null else rendered;
    } else null;
    const retention = Retention.of(req);
    const current_tools = try transcript.getCurrentTools(a, normalized.msgs);
    const items = try transform(a, spec, transcript.withoutInitialSystemMessage(normalized.msgs));
    const extra = try additionalModelRequestFields(a, spec, req.opts);

    var body: Writer.Allocating = .init(a);
    errdefer body.deinit();
    const w = &body.writer;
    try w.writeAll("{\"messages\":");
    try writeMessages(a, w, items, spec, retention);
    if (prompt) |rendered| {
        try w.writeAll(",\"system\":");
        try writeSystem(a, w, rendered, spec, retention);
    }
    try w.writeAll(",\"inferenceConfig\":");
    try writeInferenceConfig(a, w, req, spec);
    if (current_tools.len != 0) {
        try w.writeAll(",\"toolConfig\":");
        try writeToolConfig(a, w, current_tools, spec);
    }
    if (extra) |fields| {
        try w.writeAll(",\"additionalModelRequestFields\":");
        try w.writeAll(fields);
    }
    try w.writeByte('}');
    return body.toOwnedSlice();
}

/// `ConverseStreamCommand`'s request path: `POST /model/{modelId}/converse-stream`,
/// with the model id percent-encoded as one path segment - an inference-profile
/// ARN carries `:`, `/` and `.`, and only the last is unreserved.
pub fn conversePath(a: Allocator, model_id: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "/model/");
    for (model_id) |c| {
        const unreserved = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
        if (unreserved) {
            try out.append(a, c);
        } else {
            const hex = "0123456789ABCDEF";
            try out.append(a, '%');
            try out.append(a, hex[c >> 4]);
            try out.append(a, hex[c & 0x0f]);
        }
    }
    try out.appendSlice(a, "/converse-stream");
    return out.toOwnedSlice(a);
}

/// Pi's `normalizeContext` for this dialect: the loop sends the prompt as the
/// leading system message and the tools beside it in the request, so a leading
/// system message that declares no tools takes the request's - which is what
/// `getCurrentTools` would otherwise find missing.
fn collapseContext(a: Allocator, req: api.Request) IError!transcript.Context {
    if (req.msgs.len != 0 and req.msgs[0].role == .system) {
        const out = try a.alloc(Msg, req.msgs.len);
        out[0] = req.msgs[0];
        if (out[0].tools_added.len == 0 and req.tools.len != 0) out[0].tools_added = req.tools;
        @memcpy(out[1..], req.msgs[1..]);
        return transcript.collapseSystemMessages(a, .{ .msgs = out });
    }
    return transcript.collapseSystemMessages(a, try transcript.normalizeContext(a, null, req.tools, req.msgs));
}

// ── The stream's stop reasons ──────────────────────────────────────────

/// pi `mapStopReason`, the shape the `converse-stream` decoder finishes a turn
/// with. The rest of that decoder has no caller until pz has a signed transport.
pub const MappedStop = struct {
    stop_reason: api.StopReason,
    /// `Provider stopped with: <reason>`, for a reason Bedrock reported and pi
    /// does not know.
    message: ?[]const u8 = null,
};

pub fn mapStopReason(a: Allocator, reason: []const u8) Allocator.Error!MappedStop {
    if (eq(reason, "end_turn") or eq(reason, "stop_sequence")) return .{ .stop_reason = .done };
    if (eq(reason, "max_tokens") or eq(reason, "model_context_window_exceeded")) return .{ .stop_reason = .max_out };
    if (eq(reason, "tool_use")) return .{ .stop_reason = .tool };
    // `reason ? { error, "Provider stopped with: <reason>" } : { error }`.
    if (reason.len == 0) return .{ .stop_reason = .err };
    return .{ .stop_reason = .err, .message = try std.fmt.allocPrint(a, "Provider stopped with: {s}", .{reason}) };
}

test "PI140-P26-bedrock-writer: the model-family rules pi reads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The three gates are keyed on the model family, and `getModelMatchCandidates`
    // is what makes an inference-profile ARN match its model name.
    const Case = struct { id: []const u8, adaptive: bool, binding: bool, caching: bool };
    const cases = [_]Case{
        .{ .id = "anthropic.claude-opus-4-6-v1:0", .adaptive = true, .binding = false, .caching = true },
        .{ .id = "anthropic.claude-opus-4-7-v1:0", .adaptive = true, .binding = true, .caching = true },
        .{ .id = "anthropic.claude-sonnet-4-6-v1:0", .adaptive = true, .binding = false, .caching = true },
        .{ .id = "anthropic.claude-haiku-5-v1:0", .adaptive = true, .binding = true, .caching = true },
        .{ .id = "anthropic.claude-3-5-sonnet-20241022-v2:0", .adaptive = false, .binding = false, .caching = false },
        .{ .id = "amazon.nova-pro-v1:0", .adaptive = false, .binding = false, .caching = false },
    };
    for (cases) |case| {
        const spec: Spec = .{ .id = case.id };
        try testing.expectEqual(case.adaptive, try supportsAdaptiveThinking(a, &spec));
        try testing.expectEqual(case.binding, try supportsThinkingBlockBinding(a, &spec));
        try testing.expectEqual(case.caching, try supportsPromptCaching(a, &spec));
    }

    // A model name is the second spelling pi matches: an application inference
    // profile's ARN carries no model name of its own.
    const profile: Spec = .{ .id = "arn:aws:bedrock:us-east-1:111111111111:application-inference-profile/abc", .name = "Claude Opus 4.7" };
    try testing.expect(try supportsThinkingBlockBinding(a, &profile));
    try testing.expect(try isAnthropicClaudeModel(a, &profile));
    try testing.expect(try supportsPromptCaching(a, &profile));

    // The id alone decides too: a display name that never says `claude` still
    // resolves the Claude path from `anthropic.claude`.
    const renamed: Spec = .{ .id = "anthropic.claude-3-5-sonnet-20241022-v2:0", .name = "Sonnet v2" };
    try testing.expect(try isAnthropicClaudeModel(a, &renamed));

    // GovCloud drops the display and the block binding.
    const gov: Spec = .{ .id = "us-gov.anthropic.claude-opus-4-7-v1:0" };
    try testing.expect(isGovCloudTarget(&gov));
    try testing.expect(!isGovCloudTarget(&profile));
}
