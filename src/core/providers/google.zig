//! Google Generative AI (Gemini) client.
//!
//! Google's native API is neither the OpenAI chat-completions shape nor the
//! Anthropic Messages shape, so it gets its own dialect. The transport is
//! the shared `http_client` retry loop and SSE stream - the same machinery
//! every other provider uses, not a second HTTP stack.
//!
//! The endpoint follows pi's convention: the base URL carries the API
//! version ("https://generativelanguage.googleapis.com/v1beta") and the
//! model path is appended to it, so a custom base URL works the same way.
const std = @import("std");
const iog = @import("iog");
const providers = @import("api.zig");
const auth_mod = @import("auth.zig");
const hc = @import("http_client.zig");
/// Pi's thinking-level vocabulary (pz's budget back to a level), shared with the Pi writers.
const pi_wire = @import("pi_wire.zig");
const cs = @import("constrained_sampling.zig");
/// pi-ai 1.4.0 `utils/identity.js`: the `User-Agent` and attribution headers.
const identity = @import("identity.zig");
/// Pi 1.4.0 `transcript.js`: the leading-system-message replay the Pi writer reads.
const transcript = @import("transcript.zig");
/// Pi 1.4.0 `text.js`: `getSystemMessageText` and `contentText`.
const text = @import("text.zig");

/// The endpoint pz talks to when the user names no other.
pub const default_base_url = "https://generativelanguage.googleapis.com/v1beta";

/// The header Google's API takes the key in.
pub const api_key_header = "x-goog-api-key";

/// A model pz knows about for the Google provider.
pub const Model = struct {
    id: []const u8,
    name: []const u8,
    ctx_win: u32,
    max_tokens: u32,
    thinking: bool,
};

/// The models the built-in Google provider offers.
pub const builtin_models = [_]Model{
    .{ .id = "gemini-2.5-pro", .name = "Gemini 2.5 Pro", .ctx_win = 1_048_576, .max_tokens = 65_536, .thinking = true },
    .{ .id = "gemini-2.5-flash", .name = "Gemini 2.5 Flash", .ctx_win = 1_048_576, .max_tokens = 65_536, .thinking = true },
    .{ .id = "gemini-2.5-flash-lite", .name = "Gemini 2.5 Flash Lite", .ctx_win = 1_048_576, .max_tokens = 65_536, .thinking = true },
};

/// The built-in model with this id, if pz knows it.
pub fn findModel(id: []const u8) ?Model {
    for (builtin_models) |m| {
        if (std.mem.eql(u8, m.id, id)) return m;
    }
    return null;
}

/// A header the user configured for the endpoint.
pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

// ── Pi 1.4.0 dialect ───────────────────────────────────────────────────

/// The shape of the request body.
///
/// `pi` selects pi-ai 1.4.0's `google-generative-ai` writer: the `systemInstruction`
/// comes from the replayed leading system message (`getSystemMessageText`), the
/// function declarations from the transcript's tool deltas, and `thinkingConfig` from
/// the model's family (a discrete level for Gemini 3+/4+/Gemma 4, the family's token
/// budget otherwise). The zero value is pz's own writer, byte for byte unchanged.
pub const Dialect = struct {
    pi: bool = false,
};

/// pi-ai 1.4.0's writer shape, for a Pi profile (see `models_json.Api.requirePi`).
pub const pi_dialect: Dialect = .{ .pi = true };

// ── Request body ───────────────────────────────────────────────────────

/// The request body for the Google Generative AI API.
///
/// `contents` carries the conversation, `systemInstruction` the system
/// prompt, `tools` the function declarations, and `generationConfig` the
/// sampling and thinking settings.
pub fn buildBody(alloc: std.mem.Allocator, req: providers.Request) ![]u8 {
    return buildBodyFor(alloc, req, .{});
}

/// `buildBody` in a chosen shape: `.pi` is pi-ai 1.4.0's writer, the zero value pz's.
pub fn buildBodyFor(alloc: std.mem.Allocator, req: providers.Request, dialect: Dialect) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };

    try js.beginObject();
    try js.objectField("contents");
    try writeContents(ar, &js, req);

    if (try systemTextFor(ar, req.msgs, dialect)) |sys| {
        try js.objectField("systemInstruction");
        try js.beginObject();
        try js.objectField("parts");
        try js.beginArray();
        try js.beginObject();
        try js.objectField("text");
        try hc.writeJsonLossy(ar, &js, sys);
        try js.endObject();
        try js.endArray();
        try js.endObject();
    }

    var tools: []const providers.Tool = req.tools;
    if (dialect.pi) tools = try piTools(ar, req.msgs, req.tools);
    if (tools.len > 0) {
        // `supportsGoogleStrictToolSampling` (`google-shared.js:352-356`): Gemini 3 and
        // later take the strict tool schema, and one strict tool turns the function-calling
        // mode into `VALIDATED`.
        const strict_sampling = supportsStrictToolSampling(req.model);
        var validated = false;
        try js.objectField("tools");
        try js.beginArray();
        try js.beginObject();
        try js.objectField("functionDeclarations");
        try js.beginArray();
        for (tools) |tool| {
            try js.beginObject();
            try js.objectField("name");
            try hc.writeJsonLossy(ar, &js, tool.name);
            if (tool.desc.len > 0) {
                try js.objectField("description");
                try hc.writeJsonLossy(ar, &js, tool.desc);
            }
            // pi-ai convertTools: full JSON Schema, not the OpenAPI subset.
            const resolved = try cs.parameters(ar, tool.constrained_sampling, tool.schema, strict_sampling, null);
            if (resolved.strict) validated = true;
            try js.objectField("parametersJsonSchema");
            if (resolved.strict) {
                try js.beginWriteRaw();
                try js.writer.writeAll(resolved.parameters);
                js.endWriteRaw();
            } else if (tool.schema.len > 0) {
                try js.beginWriteRaw();
                try js.writer.writeAll(tool.schema);
                js.endWriteRaw();
            } else {
                try js.beginObject();
                try js.objectField("type");
                try js.write("object");
                try js.endObject();
            }
            try js.endObject();
        }
        try js.endArray();
        try js.endObject();
        try js.endArray();
        if (validated) {
            // `resolveGoogleFunctionCallingMode` (`google-shared.js:372-383`) with no
            // `toolChoice`: a strict tool selects the validated mode, nothing else does.
            try js.objectField("toolConfig");
            try js.beginObject();
            try js.objectField("functionCallingConfig");
            try js.beginObject();
            try js.objectField("mode");
            try js.write("VALIDATED");
            try js.endObject();
            try js.endObject();
        }
    }

    try js.objectField("generationConfig");
    try js.beginObject();
    if (req.opts.max_out) |max| {
        try js.objectField("maxOutputTokens");
        try js.write(max);
    }
    if (req.opts.temp) |t| {
        try js.objectField("temperature");
        try js.write(t);
    }
    if (req.opts.top_p) |p| {
        try js.objectField("topP");
        try js.write(p);
    }
    if (req.opts.stop.len > 0) {
        try js.objectField("stopSequences");
        try js.beginArray();
        for (req.opts.stop) |s| try js.write(s);
        try js.endArray();
    }
    if (dialect.pi) {
        try writeThinkingPi(&js, req.model, req.opts);
    } else {
        try writeThinking(&js, req.opts);
    }
    try js.endObject();

    try js.endObject();
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// The thinking settings. Google's API takes them in `thinkingConfig`: a
/// budget of tokens, and a flag that asks for the thoughts to come back.
///
/// `adaptive` - "the provider picks", this dialect's default - sends
/// nothing, so the endpoint keeps its own behaviour. An explicit level sends
/// the budget, and an explicit "off" sends a budget of zero, which is how
/// Gemini turns thinking off.
fn writeThinking(js: *std.json.Stringify, opts: providers.Opts) !void {
    switch (opts.thinking) {
        .off => {
            try js.objectField("thinkingConfig");
            try js.beginObject();
            try js.objectField("thinkingBudget");
            try js.write(0);
            try js.endObject();
        },
        .adaptive => {},
        .budget => {
            try js.objectField("thinkingConfig");
            try js.beginObject();
            try js.objectField("thinkingBudget");
            try js.write(opts.thinking_budget);
            try js.objectField("includeThoughts");
            try js.write(true);
            try js.endObject();
        },
    }
}

// ── Pi 1.4.0 thinking families (P-23) ──────────────────────────────────

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    return true;
}

fn indexOfIgnoreCase(hay: []const u8, needle: []const u8, from: usize) ?usize {
    if (needle.len == 0 or from >= hay.len) return null;
    var i = from;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (eqlIgnoreCase(hay[i..][0..needle.len], needle)) return i;
    }
    return null;
}

fn eqAt(hay: []const u8, at: usize, needle: []const u8) bool {
    return at + needle.len <= hay.len and eqlIgnoreCase(hay[at..][0..needle.len], needle);
}

/// `getGeminiMajorVersion` (`google-shared.js:131-136`):
/// `modelId.toLowerCase().match(/^gemini(?:-live)?-(\d+)/)`. Null when the id is not a
/// Gemini one — a Claude or `gpt-oss` model routed through the Google apis, say.
pub fn geminiMajorVersion(model_id: []const u8) ?u32 {
    if (!eqAt(model_id, 0, "gemini")) return null;
    var i: usize = "gemini".len;
    if (eqAt(model_id, i, "-live")) i += "-live".len;
    if (i >= model_id.len or model_id[i] != '-') return null;
    i += 1;
    var value: u32 = 0;
    var digits: usize = 0;
    while (i < model_id.len and std.ascii.isDigit(model_id[i])) : (i += 1) {
        value = value * 10 + (model_id[i] - '0');
        digits += 1;
    }
    return if (digits == 0) null else value;
}

/// `supportsGoogleStrictToolSampling` (`google-shared.js:352-356`): Gemini 3 and later
/// enforce the required function parameters, so a tool that declares constrained sampling
/// sends the strict schema and turns the function-calling mode into `VALIDATED`.
pub fn supportsStrictToolSampling(model_id: []const u8) bool {
    const major = geminiMajorVersion(model_id) orelse return false;
    return major >= 3;
}

/// pi-ai `usesGoogleThinkingLevel` (`google-shared.js:37`): Gemini 3 Pro/Flash - with or
/// without a minor version - Gemini 4 and later, the two rolling `-latest` aliases and
/// Gemma 4 take the discrete `thinkingLevel`; every other model takes the token
/// `thinkingBudget`. Pi matches on the lowercased model id.
pub fn usesGoogleThinkingLevel(model_id: []const u8) bool {
    // /gemini-3(?:\.\d+)?-(?:pro|flash)/
    var from: usize = 0;
    while (indexOfIgnoreCase(model_id, "gemini-3", from)) |at| {
        var p = at + "gemini-3".len;
        if (p < model_id.len and model_id[p] == '.') {
            var q = p + 1;
            while (q < model_id.len and std.ascii.isDigit(model_id[q])) q += 1;
            // The minor version is optional: a dot with no digits is left untouched,
            // the way the regex backtracks.
            if (q > p + 1) p = q;
        }
        if (eqAt(model_id, p, "-pro") or eqAt(model_id, p, "-flash")) return true;
        from = at + 1;
    }
    // /gemini-(?:[4-9]|[1-9]\d)/
    from = 0;
    while (indexOfIgnoreCase(model_id, "gemini-", from)) |at| {
        const p = at + "gemini-".len;
        if (p < model_id.len) {
            const c = model_id[p];
            if (c >= '4' and c <= '9') return true;
            if (c >= '1' and c <= '9' and p + 1 < model_id.len and std.ascii.isDigit(model_id[p + 1])) return true;
        }
        from = at + 1;
    }
    // `gemini-flash-latest`, `gemini-flash-lite-latest` and /gemma-?4/.
    return eqlIgnoreCase(model_id, "gemini-flash-latest") or
        eqlIgnoreCase(model_id, "gemini-flash-lite-latest") or
        indexOfIgnoreCase(model_id, "gemma4", 0) != null or
        indexOfIgnoreCase(model_id, "gemma-4", 0) != null;
}

const FamilyBudget = struct { level: []const u8, tokens: i64 };

const pro_25_budgets = [_]FamilyBudget{
    .{ .level = "minimal", .tokens = 128 },
    .{ .level = "low", .tokens = 2048 },
    .{ .level = "medium", .tokens = 8192 },
    .{ .level = "high", .tokens = 32768 },
};

const flash_25_budgets = [_]FamilyBudget{
    .{ .level = "minimal", .tokens = 128 },
    .{ .level = "low", .tokens = 2048 },
    .{ .level = "medium", .tokens = 8192 },
    .{ .level = "high", .tokens = 24576 },
};

const flash_lite_25_budgets = [_]FamilyBudget{
    .{ .level = "minimal", .tokens = 512 },
    .{ .level = "low", .tokens = 2048 },
    .{ .level = "medium", .tokens = 8192 },
    .{ .level = "high", .tokens = 24576 },
};

/// pi-ai `getGoogleBudget` (`google-generative-ai.js:337`): the family's token budget for
/// a level. `-1` is pi's "no table for this id" - the endpoint picks the budget. Null is
/// a family that knows the id but names no budget for that level, where pi omits the
/// field.
pub fn googleBudget(model_id: []const u8, level: []const u8) ?i64 {
    var table: []const FamilyBudget = &.{};
    if (indexOfIgnoreCase(model_id, "2.5-pro", 0) != null) {
        table = &pro_25_budgets;
    } else if (indexOfIgnoreCase(model_id, "2.5-flash-lite", 0) != null) {
        // The lite table first: its ids contain "2.5-flash" too.
        table = &flash_lite_25_budgets;
    } else if (indexOfIgnoreCase(model_id, "2.5-flash", 0) != null) {
        table = &flash_25_budgets;
    } else {
        return -1;
    }
    for (table) |b| if (eqlIgnoreCase(b.level, level)) return b.tokens;
    return null;
}

/// The level a request asks for, in pi's vocabulary (`pi_wire.requestedLevel`): pz's
/// unset level is pi's default `medium`, and `xhigh`/`max` clamp to `high`, which is
/// `clampThinkingLevel` for a model with no `thinkingLevelMap`. Null is pi's
/// `reasoning: undefined`: thinking off, not a level.
pub fn piLevel(opts: providers.Opts) ?[]const u8 {
    const requested = pi_wire.requestedLevel(opts) orelse return null;
    if (eqlIgnoreCase(requested, "off")) return null;
    if (eqlIgnoreCase(requested, "xhigh") or eqlIgnoreCase(requested, "max")) return "high";
    return requested;
}

/// pi `toGoogleThinkingLevel` (`google-shared.js:50`): the SDK enum's wire name.
fn googleThinkingLevelName(level: []const u8) ?[]const u8 {
    if (eqlIgnoreCase(level, "minimal")) return "MINIMAL";
    if (eqlIgnoreCase(level, "low")) return "LOW";
    if (eqlIgnoreCase(level, "medium")) return "MEDIUM";
    if (eqlIgnoreCase(level, "high")) return "HIGH";
    return null;
}

/// pi-ai 1.4.0's `thinkingConfig` for one model (`buildParams`,
/// `google-generative-ai.js:312`).
pub const PiThinking = union(enum) {
    /// `getDisabledGoogleThinkingConfig`: thinking off is a zero budget, never a level.
    /// (A model whose `thinkingLevelMap` cannot express `off` would map the level up
    /// here; pz carries no level map for Google yet.)
    disabled,
    /// The level families: `{includeThoughts: true, thinkingLevel}`.
    level: []const u8,
    /// The token families: `{includeThoughts: true, thinkingBudget}` from the family table.
    budget: i64,
    /// A reasoning model whose family names no budget for the level: pi sends
    /// `includeThoughts` alone.
    thoughts_only,
};

pub fn piThinking(model_id: []const u8, opts: providers.Opts) PiThinking {
    const level = piLevel(opts) orelse return .disabled;
    if (usesGoogleThinkingLevel(model_id)) {
        const name = googleThinkingLevelName(level) orelse return .thoughts_only;
        return .{ .level = name };
    }
    const budget = googleBudget(model_id, level) orelse return .thoughts_only;
    return .{ .budget = budget };
}

fn writeThinkingPi(js: *std.json.Stringify, model: []const u8, opts: providers.Opts) !void {
    const thinking = piThinking(model, opts);
    try js.objectField("thinkingConfig");
    try js.beginObject();
    switch (thinking) {
        .disabled => {
            try js.objectField("thinkingBudget");
            try js.write(0);
        },
        .level => |level| {
            try js.objectField("includeThoughts");
            try js.write(true);
            try js.objectField("thinkingLevel");
            try js.write(level);
        },
        .budget => |budget| {
            try js.objectField("includeThoughts");
            try js.write(true);
            try js.objectField("thinkingBudget");
            try js.write(budget);
        },
        .thoughts_only => {
            try js.objectField("includeThoughts");
            try js.write(true);
        },
    }
    try js.endObject();
}

/// The `systemInstruction` in the chosen shape. The native writer joins every system
/// message's flat text, as it always has; the Pi writer replays the leading system
/// message (Pi's `collapseSystemMessages` + `getInitialSystemMessage`) and reads its
/// content and named sections (`getSystemMessageText`).
fn systemTextFor(ar: std.mem.Allocator, msgs: []const providers.Msg, dialect: Dialect) !?[]const u8 {
    if (!dialect.pi) return systemText(ar, msgs);
    const ctx = try transcript.collapseSystemMessages(ar, .{ .msgs = msgs });
    const head = transcript.getInitialSystemMessage(ctx.msgs) orelse return null;
    const joined = try text.getSystemMessageText(ar, head);
    if (joined.len == 0) return null;
    return joined;
}

/// The function declarations in the Pi shape: the transcript's tool deltas when it
/// carries any, else the request's tool list (pz's own source for every writer).
fn piTools(ar: std.mem.Allocator, msgs: []const providers.Msg, fallback: []const providers.Tool) ![]const providers.Tool {
    const current = try transcript.getCurrentTools(ar, msgs);
    if (current.len > 0) return current;
    return fallback;
}

/// The conversation, in Google's shape: user turns are "user", assistant
/// turns are "model", and a tool result rides on a "user" turn as a
/// function response.

/// A picture rides as an inline data part: the media type and the base64
/// bytes.
fn writeInlineData(js: *std.json.Stringify, img: providers.ImagePart) !void {
    if (img.data.len == 0) return error.InvalidImagePart;
    try js.beginObject();
    try js.objectField("inlineData");
    try js.beginObject();
    try js.objectField("mimeType");
    try js.write(img.mime_type);
    try js.objectField("data");
    try js.write(img.data);
    try js.endObject();
    try js.endObject();
}
fn writeContents(ar: std.mem.Allocator, js: *std.json.Stringify, req: providers.Request) !void {
    try js.beginArray();
    for (req.msgs) |msg| {
        switch (msg.role) {
            .system => continue,
            .user => {
                // A user turn carries its parts: the text, and a picture as an
                // inline data part.
                var txt: std.ArrayListUnmanaged(u8) = .empty;
                defer txt.deinit(ar);
                var images: std.ArrayListUnmanaged(providers.ImagePart) = .empty;
                defer images.deinit(ar);
                for (msg.parts) |part| switch (part) {
                    .text => |t| {
                        if (txt.items.len > 0) try txt.appendSlice(ar, "\n");
                        try txt.appendSlice(ar, t);
                    },
                    .image => |img| {
                        // Fail closed: a picture with no bytes is refused
                        // rather than sent as an empty part.
                        if (img.data.len == 0) return error.InvalidImagePart;
                        try images.append(ar, img);
                    },
                    else => {},
                };
                if (txt.items.len == 0 and images.items.len == 0) continue;
                try js.beginObject();
                try js.objectField("role");
                try js.write("user");
                try js.objectField("parts");
                try js.beginArray();
                if (txt.items.len > 0) {
                    try js.beginObject();
                    try js.objectField("text");
                    try hc.writeJsonLossy(ar, js, txt.items);
                    try js.endObject();
                }
                for (images.items) |img| try writeInlineData(js, img);
                try js.endArray();
                try js.endObject();
            },
            .assistant => {
                var parts: std.ArrayListUnmanaged(u8) = .empty;
                defer parts.deinit(ar);
                for (msg.parts) |part| switch (part) {
                    .text => |t| {
                        if (parts.items.len > 0) try parts.appendSlice(ar, "\n");
                        try parts.appendSlice(ar, t);
                    },
                    .tool_call => |call| {
                        try parts.appendSlice(ar, call.name);
                        try parts.appendSlice(ar, ":");
                        try parts.appendSlice(ar, call.args);
                        try parts.appendSlice(ar, "\n");
                    },
                    else => {},
                };
                if (parts.items.len == 0) continue;
                try js.beginObject();
                try js.objectField("role");
                try js.write("model");
                try js.objectField("parts");
                try js.beginArray();
                try js.beginObject();
                try js.objectField("text");
                try hc.writeJsonLossy(ar, js, parts.items);
                try js.endObject();
                try js.endArray();
                try js.endObject();
            },
            .tool => {
                for (msg.parts) |part| switch (part) {
                    .tool_result => |r| {
                        try js.beginObject();
                        try js.objectField("role");
                        try js.write("user");
                        try js.objectField("parts");
                        try js.beginArray();
                        try js.beginObject();
                        try js.objectField("functionResponse");
                        try js.beginObject();
                        try js.objectField("name");
                        try hc.writeJsonLossy(ar, js, toolName(req.msgs, r.id));
                        try js.objectField("response");
                        try js.beginObject();
                        try js.objectField("output");
                        try hc.writeJsonLossy(ar, js, r.output);
                        try js.endObject();
                        try js.endObject();
                        try js.endObject();
                        try js.endArray();
                        try js.endObject();
                    },
                    else => {},
                };
            },
        }
    }
    try js.endArray();
}

/// The system prompt, as one string. The slice lives in `ar`.
fn systemText(ar: std.mem.Allocator, msgs: []const providers.Msg) ?[]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (msgs) |msg| {
        if (msg.role != .system) continue;
        for (msg.parts) |part| switch (part) {
            .text => |t| {
                if (out.items.len > 0) out.appendSlice(ar, "\n") catch return null;
                out.appendSlice(ar, t) catch return null;
            },
            else => {},
        };
    }
    if (out.items.len == 0) return null;
    return out.items;
}

/// The name of the tool a result answers. Google's function response names
/// the function, and pz's tool result carries only the call's id.
fn toolName(msgs: []const providers.Msg, id: []const u8) []const u8 {
    for (msgs) |msg| {
        for (msg.parts) |part| switch (part) {
            .tool_call => |call| {
                if (std.mem.eql(u8, call.id, id)) return call.name;
            },
            else => {},
        };
    }
    return "";
}

// ── Stream ─────────────────────────────────────────────────────────────

/// The stream type for the Google dialect.
pub const Stream = hc.SseStream(Cfg);

pub const Cfg = struct {
    pub const provider_tag = auth_mod.Provider.google;

    pub const ExtFields = struct {
        /// The number of function calls seen, for the synthesised call ids.
        call_seq: u32 = 0,
        /// Whether the turn asked for a tool. Google's finish reason does
        /// not say so, and the agent loop needs to know.
        saw_call: bool = false,
    };

    pub fn ext_init() ExtFields {
        return .{};
    }

    pub fn ext_deinit(_: *Stream, _: std.mem.Allocator) void {}

    pub fn ext_reset(self: *Stream) void {
        self.ext.call_seq = 0;
        self.ext.saw_call = false;
    }

    pub fn parseSseData(self: *Stream, data: []const u8) anyerror!?providers.Event {
        return parseSseDataImpl(self, data);
    }
};

fn strOf(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// Decode one `data:` frame of a Google stream.
///
/// A frame can carry a text part, a function call, the finish reason and the
/// usage at once. The first event is returned and the rest go to the stream
/// queue, so the caller sees them one at a time.
fn parseSseDataImpl(self: *Stream, data: []const u8) anyerror!?providers.Event {
    const ar = self.arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, ar, data, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return null;
    return parseSseDataValue(self, root);
}

/// Decode an already-parsed `GenerateContentResponse` frame.
///
/// Cloud Code Assist wraps each frame as `{response: GenerateContentResponse}`;
/// its client unwraps the object and hands the inner value here, so the
/// Gemini half of the schema is parsed by one implementation for both the
/// direct Google endpoint and the Code Assist transport.
pub fn parseSseDataValue(self: anytype, root: std.json.Value) anyerror!?providers.Event {
    const ar = self.arena.allocator();
    const obj = switch (root) {
        .object => |o| o,
        else => return null,
    };

    var out: std.ArrayListUnmanaged(providers.Event) = .empty;

    if (obj.get("error")) |e| {
        if (e == .object) {
            if (strOf(e.object, "message")) |msg| try out.append(ar, .{ .err = msg });
        }
    }

    // The usage comes first, the way the OpenAI-compatible stream reports
    // it: the numbers before the stop.
    if (obj.get("usageMetadata")) |u| {
        if (u == .object) {
            try out.append(ar, .{ .usage = .{
                .in_tok = hc.jsonU64(u.object.get("promptTokenCount")),
                .out_tok = hc.jsonU64(u.object.get("candidatesTokenCount")),
                .tot_tok = hc.jsonU64(u.object.get("totalTokenCount")),
                .cache_read = hc.jsonU64(u.object.get("cachedContentTokenCount")),
            } });
        }
    }

    if (obj.get("candidates")) |cands| {
        if (cands == .array and cands.array.items.len > 0 and cands.array.items[0] == .object) {
            const cand = cands.array.items[0].object;
            if (cand.get("content")) |content| {
                if (content == .object) {
                    if (content.object.get("parts")) |parts| {
                        if (parts == .array) {
                            for (parts.array.items) |part| {
                                if (part != .object) continue;
                                const p = part.object;
                                if (p.get("functionCall")) |fc| {
                                    if (fc != .object) continue;
                                    const name = strOf(fc.object, "name") orelse continue;
                                    self.ext.call_seq += 1;
                                    self.ext.saw_call = true;
                                    const id = try std.fmt.allocPrint(ar, "google_call_{d}", .{self.ext.call_seq});
                                    const args = if (fc.object.get("args")) |a| blk: {
                                        if (a != .object) break :blk "{}";
                                        break :blk try std.json.Stringify.valueAlloc(ar, a, .{});
                                    } else "{}";
                                    try out.append(ar, .{ .tool_call = .{
                                        .id = id,
                                        .name = try ar.dupe(u8, name),
                                        .args = args,
                                    } });
                                    continue;
                                }
                                const part_text = strOf(p, "text") orelse continue;
                                if (part_text.len == 0) continue;
                                const thought = if (p.get("thought")) |t| (t == .bool and t.bool) else false;
                                if (thought) {
                                    try out.append(ar, .{ .thinking = part_text });
                                } else {
                                    try out.append(ar, .{ .text = part_text });
                                }
                            }
                        }
                    }
                }
            }
            if (strOf(cand, "finishReason")) |reason| {
                try out.append(ar, .{ .stop = .{ .reason = stopReason(reason, self.ext.saw_call) } });
            }
        }
    }

    if (out.items.len == 0) return null;
    for (out.items[1..]) |ev| try self.queue.append(self.alloc, ev);
    return out.items[0];
}

/// Google's finish reasons, mapped to pz's. A turn that asked for a tool
/// stops with "tool" so the agent loop runs it.
fn stopReason(reason: []const u8, saw_call: bool) providers.StopReason {
    if (saw_call) return .tool;
    if (std.mem.eql(u8, reason, "MAX_TOKENS")) return .max_out;
    if (std.mem.eql(u8, reason, "STOP")) return .done;
    return .done;
}

// ── Client ─────────────────────────────────────────────────────────────

/// Settings for one Google endpoint.
pub const Config = struct {
    /// The endpoint root. The default carries the API version, as pi's
    /// Google configuration does.
    base_url: []const u8 = default_base_url,
    /// The credential. Null sends no key at all.
    api_key: ?[]const u8 = null,
    headers: []const Header = &.{},
    /// The request-body shape. A Pi profile names `.pi`; pz's default is unchanged.
    dialect: Dialect = .{},
};

/// A client for a Google Generative AI endpoint.
pub const Client = struct {
    alloc: std.mem.Allocator,
    /// Owns the endpoint strings (base URL, key, header names and values).
    arena: std.heap.ArenaAllocator,
    base: hc.BaseUrl,
    api_key: ?[]const u8,
    headers: []const Header,
    /// The request-body shape this endpoint speaks.
    dialect: Dialect = .{},
    /// Never OAuth: the endpoint carries its own key.
    auth: auth_mod.Result,
    provider: providers.Provider = .{ .vt = &provider_vt },
    /// Heap-allocated so the client keeps pointer alignment: `Provider.Bind`
    /// reaches the client with @fieldParentPtr, which needs that.
    http: *std.http.Client,
    el: ?*hc.EventLoop = null,
    cancel: ?*providers.CancelPoll = null,

    pub const InitError = error{ OutOfMemory, InvalidEndpoint };

    /// Copies everything it keeps. A base URL without a host, or with a
    /// scheme pz cannot speak, is an error here: the session fails at
    /// startup instead of on the first turn.
    pub fn init(alloc: std.mem.Allocator, cfg: Config) InitError!Client {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const ar = arena.allocator();

        const base = hc.BaseUrl.parse(cfg.base_url);
        if (base.host.len == 0) return error.InvalidEndpoint;
        if (!base.supportedScheme()) return error.InvalidEndpoint;

        const headers = try ar.alloc(Header, cfg.headers.len);
        for (cfg.headers, headers) |src, *dst| {
            dst.* = .{
                .name = try ar.dupe(u8, src.name),
                .value = try ar.dupe(u8, src.value),
            };
        }
        const key: ?[]const u8 = if (cfg.api_key) |k| try ar.dupe(u8, k) else null;

        var auth_res: auth_mod.Result = .{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .auth = .{ .api_key = "" },
        };
        errdefer auth_res.deinit();

        const http = try alloc.create(std.http.Client);
        http.* = .{ .allocator = alloc, .io = iog.get() };
        return .{
            .alloc = alloc,
            .arena = arena,
            .base = base,
            .api_key = key,
            .headers = headers,
            .dialect = cfg.dialect,
            .auth = auth_res,
            .http = http,
        };
    }

    pub fn deinit(self: *Client) void {
        self.http.deinit();
        self.alloc.destroy(self.http);
        self.auth.deinit();
        self.arena.deinit();
    }

    pub fn isSub(_: *const Client) bool {
        return false;
    }

    fn start(self: *Client, req: providers.Request) anyerror!*providers.Stream {
        const stream = try self.alloc.create(Stream);
        stream.* = Stream.initFields(self.alloc);
        errdefer {
            stream.arena.deinit();
            self.alloc.destroy(stream);
        }
        // pi-ai `onProviderStreamEvent`: the request's observer sees every raw event.
        try hc.armObserver(stream, self.alloc, req);
        errdefer hc.dropObserver(stream, self.alloc);
        const ar = stream.arena.allocator();

        const body = try buildBodyFor(ar, req, self.dialect);
        var hdrs = try self.buildHeaders(ar, req);
        const uri = try self.toUri(ar, req.model);

        var slp = hc.RealSleeper{ .el = self.el };
        try hc.retryLoop(
            stream,
            self.http,
            uri,
            body,
            &hdrs,
            &self.auth,
            self.alloc,
            .google,
            null,
            false,
            ar,
            &slp,
            rebuildUnsupported,
            self.cancel,
        );

        if (stream.response.head.status != .ok) {
            const secrets: []const []const u8 = if (self.api_key) |key| try ar.dupe([]const u8, &.{key}) else &.{};
            // A Pi profile prints what pi prints: @google/genai's ApiError
            // message, `JSON.stringify(body)` (or the client's wrapper for a
            // non-JSON body), with no status prefix (`google-generative-ai.js:229`).
            if (self.dialect.pi) {
                try hc.formatPiErrBody(stream, ar, .google_generative_ai, "google", secrets);
            } else {
                try hc.formatErrBody(stream, ar, hc.extractJsonErrMsg, secrets);
            }
        } else {
            stream.body_rdr = stream.response.reader(&stream.transfer_buf);
        }
        return &stream.stream;
    }

    /// The request target: the endpoint's own path plus the model, and the
    /// `alt=sse` that makes Google stream server-sent events.
    fn toUri(self: *Client, ar: std.mem.Allocator, model: []const u8) !std.Uri {
        const route = try std.fmt.allocPrint(ar, "/models/{s}:streamGenerateContent", .{model});
        const path = try self.base.path(ar, route);
        return .{
            .scheme = self.base.scheme,
            .host = .{ .raw = self.base.host },
            .port = self.base.port,
            .path = .{ .raw = path },
            .query = .{ .raw = "alt=sse" },
        };
    }

    /// The host this client posts to, for a report that has to name it
    /// (`Provider.Vt.endpoint`).
    pub fn endpointName(self: *Client, buf: []u8) ?[]const u8 {
        return hc.hostPort(self.base, buf);
    }

    /// The headers of one request. A Pi-profile request carries pi's client
    /// identity (`utils/identity.js`) below the endpoint's own headers, so a
    /// declared `User-Agent` wins.
    pub fn buildHeaders(self: *Client, ar: std.mem.Allocator, req: providers.Request) !std.ArrayListUnmanaged(std.http.Header) {
        var hdrs: std.ArrayListUnmanaged(std.http.Header) = .empty;
        try hdrs.append(ar, .{ .name = "content-type", .value = "application/json" });
        if (self.api_key) |key| {
            try hdrs.append(ar, .{ .name = api_key_header, .value = key });
        }
        for (self.headers) |h| {
            try hdrs.append(ar, .{ .name = h.name, .value = h.value });
        }
        if (req.pi_profile) {
            try identity.appendIdentityHeaders(ar, std.http.Header, &hdrs, .{
                .provider = "google",
                .base_url = try baseUrlAlloc(self.base, ar),
            }, identity.runIdentity());
        }
        return hdrs;
    }
};

const provider_vt = providers.Provider.Bind(Client, Client.start).vt;

/// The endpoint as a base URL, for pi's attribution rules (`identity.zig`).
fn baseUrlAlloc(base: hc.BaseUrl, ar: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    if (base.port) |port| {
        return std.fmt.allocPrint(ar, "{s}://{s}:{d}", .{ base.scheme, base.host, port });
    }
    return std.fmt.allocPrint(ar, "{s}://{s}", .{ base.scheme, base.host });
}

/// Only called after an OAuth 401, which this endpoint never produces.
fn rebuildUnsupported(_: *auth_mod.Result, _: std.mem.Allocator) anyerror!std.ArrayListUnmanaged(std.http.Header) {
    return error.NotOAuth;
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

test "google body: contents, system instruction, tools and generation config" {
    const sys_parts = [_]providers.Part{.{ .text = "be brief" }};
    const user_parts = [_]providers.Part{.{ .text = "hello" }};
    const msgs = [_]providers.Msg{
        .{ .role = .system, .parts = &sys_parts },
        .{ .role = .user, .parts = &user_parts },
    };
    const tools = [_]providers.Tool{.{ .name = "read", .desc = "Read a file", .schema = "{\"type\":\"object\"}" }};

    const body = try buildBody(testing.allocator, .{
        .model = "gemini-2.5-pro",
        .msgs = &msgs,
        .tools = &tools,
        .opts = .{ .max_out = 512, .temp = 0.5 },
    });
    defer testing.allocator.free(body);

    try testing.expect(std.mem.indexOf(u8, body, "\"contents\":[{\"role\":\"user\",\"parts\":[{\"text\":\"hello\"}]}]") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"systemInstruction\":{\"parts\":[{\"text\":\"be brief\"}]}") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"functionDeclarations\":[{\"name\":\"read\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"maxOutputTokens\":512") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"temperature\":0.5") != null);
}

// pi-ai convertTools: Gemini takes the full JSON Schema (anyOf, const, ...)
// in parametersJsonSchema; the OpenAPI-subset `parameters` field is not used.
test "google body: tools carry their JSON Schema verbatim in parametersJsonSchema" {
    const parts = [_]providers.Part{.{ .text = "x" }};
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};
    const schema = "{\"type\":\"object\",\"properties\":{\"status\":{\"anyOf\":[{\"type\":\"string\",\"const\":\"pending\"},{\"type\":\"string\",\"const\":\"completed\"}]}},\"required\":[\"status\"]}";
    const tools = [_]providers.Tool{
        .{ .name = "todo_write", .desc = "Replace the list", .schema = schema },
        .{ .name = "noargs", .desc = "", .schema = "" },
    };
    const body = try buildBody(testing.allocator, .{ .model = "gemini-2.5-pro", .msgs = &msgs, .tools = &tools });
    defer testing.allocator.free(body);
    const expected = "\"functionDeclarations\":[{\"name\":\"todo_write\",\"description\":\"Replace the list\",\"parametersJsonSchema\":" ++ schema ++
        "},{\"name\":\"noargs\",\"parametersJsonSchema\":{\"type\":\"object\"}}]";
    try testing.expect(std.mem.indexOf(u8, body, expected) != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"parameters\":") == null);
}

test "google body: the thinking level reaches generationConfig" {
    const parts = [_]providers.Part{.{ .text = "x" }};
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};

    const on = try buildBody(testing.allocator, .{
        .model = "gemini-2.5-pro",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 4096 },
    });
    defer testing.allocator.free(on);
    try testing.expect(std.mem.indexOf(u8, on, "\"thinkingConfig\":{\"thinkingBudget\":4096,\"includeThoughts\":true}") != null);

    const off = try buildBody(testing.allocator, .{
        .model = "gemini-2.5-pro",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
    });
    defer testing.allocator.free(off);
    try testing.expect(std.mem.indexOf(u8, off, "\"thinkingConfig\":{\"thinkingBudget\":0}") != null);

    // "adaptive" means the endpoint picks: no field at all.
    const adaptive = try buildBody(testing.allocator, .{
        .model = "gemini-2.5-pro",
        .msgs = &msgs,
        .opts = .{ .thinking = .adaptive },
    });
    defer testing.allocator.free(adaptive);
    try testing.expect(std.mem.indexOf(u8, adaptive, "thinkingConfig") == null);
}

test "google body: a tool result names the function it answers" {
    const call_parts = [_]providers.Part{.{ .tool_call = .{ .id = "c1", .name = "read_file", .args = "{}" } }};
    const result_parts = [_]providers.Part{.{ .tool_result = .{ .id = "c1", .output = "contents" } }};
    const msgs = [_]providers.Msg{
        .{ .role = .assistant, .parts = &call_parts },
        .{ .role = .tool, .parts = &result_parts },
    };

    const body = try buildBody(testing.allocator, .{
        .model = "gemini-2.5-pro",
        .msgs = &msgs,
    });
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"functionResponse\":{\"name\":\"read_file\"") != null);
}

test "google stream: text, tool call, usage and stop, in order" {
    var s = Stream.initFields(testing.allocator);
    defer {
        Cfg.ext_deinit(&s, testing.allocator);
        s.queue.deinit(testing.allocator);
        s.arena.deinit();
    }

    const got = (try hc.testParse(Cfg, &s,
        \\{"candidates":[{"content":{"role":"model","parts":[{"text":"Hel"}]}}]}
    )).?;
    try testing.expectEqualStrings("Hel", got.text);

    const call = (try hc.testParse(Cfg, &s,
        \\{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"read","args":{"p":1}}}]}}]}
    )).?;
    try testing.expectEqualStrings("read", call.tool_call.name);
    try testing.expectEqualStrings("{\"p\":1}", call.tool_call.args);
    try testing.expect(call.tool_call.id.len > 0);

    const usage = (try hc.testParse(Cfg, &s,
        \\{"candidates":[{"content":{"role":"model","parts":[]},"finishReason":"STOP"}],
        \\ "usageMetadata":{"promptTokenCount":3,"candidatesTokenCount":5,"totalTokenCount":8}}
    )).?;
    try testing.expectEqual(@as(u64, 3), usage.usage.in_tok);
    try testing.expectEqual(@as(u64, 5), usage.usage.out_tok);
    try testing.expectEqual(@as(u64, 8), usage.usage.tot_tok);

    // The stop came with the same frame and waits behind the usage. The
    // turn asked for a tool, so that is how it ends.
    try testing.expectEqual(@as(usize, 1), s.queue.items.len);
    try testing.expectEqual(providers.StopReason.tool, s.queue.items[0].stop.reason);
}

test "google stream: a turn with no tool stops with done" {
    var s = Stream.initFields(testing.allocator);
    defer {
        Cfg.ext_deinit(&s, testing.allocator);
        s.queue.deinit(testing.allocator);
        s.arena.deinit();
    }

    const usage = (try hc.testParse(Cfg, &s,
        \\{"candidates":[{"content":{"role":"model","parts":[{"text":"hi"}]},"finishReason":"STOP"}],
        \\ "usageMetadata":{"promptTokenCount":1,"candidatesTokenCount":2,"totalTokenCount":3}}
    )).?;
    try testing.expectEqual(@as(u64, 1), usage.usage.in_tok);
    // The text and the stop came with the same frame and wait behind the
    // usage.
    try testing.expectEqual(@as(usize, 2), s.queue.items.len);
    try testing.expectEqualStrings("hi", s.queue.items[0].text);
    try testing.expectEqual(providers.StopReason.done, s.queue.items[1].stop.reason);
}

test "google stream: a turn that called a tool stops with the tool reason" {
    var s = Stream.initFields(testing.allocator);
    defer {
        Cfg.ext_deinit(&s, testing.allocator);
        s.queue.deinit(testing.allocator);
        s.arena.deinit();
    }

    _ = try hc.testParse(Cfg, &s,
        \\{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"read","args":{}}}]},"finishReason":"STOP"}]}
    );
    try testing.expectEqual(@as(usize, 1), s.queue.items.len);
    try testing.expectEqual(providers.StopReason.tool, s.queue.items[0].stop.reason);
}

test "google stream: a thought part is thinking, not text" {
    var s = Stream.initFields(testing.allocator);
    defer {
        Cfg.ext_deinit(&s, testing.allocator);
        s.queue.deinit(testing.allocator);
        s.arena.deinit();
    }

    const ev = (try hc.testParse(Cfg, &s,
        \\{"candidates":[{"content":{"role":"model","parts":[{"text":"pondering","thought":true}]}}]}
    )).?;
    try testing.expectEqualStrings("pondering", ev.thinking);
}

test "google client: the request target is the user's endpoint, never Google's" {
    var c = try Client.init(testing.allocator, .{
        .base_url = "http://127.0.0.1:8080/gw",
        .api_key = "key",
    });
    defer c.deinit();

    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const uri = try c.toUri(ar.allocator(), "gemini-2.5-pro");
    try testing.expectEqualStrings("http", uri.scheme);
    try testing.expectEqualStrings("127.0.0.1", uri.host.?.raw);
    try testing.expectEqual(@as(?u16, 8080), uri.port);
    try testing.expectEqualStrings("/gw/models/gemini-2.5-pro:streamGenerateContent", uri.path.raw);
    try testing.expectEqualStrings("alt=sse", uri.query.?.raw);
}

test "google client: an endpoint without a host is refused" {
    try testing.expectError(error.InvalidEndpoint, Client.init(testing.allocator, .{ .base_url = "" }));
    try testing.expectError(error.InvalidEndpoint, Client.init(testing.allocator, .{ .base_url = "ftp://x.test" }));
}

test "google body: a picture rides as an inline data part" {
    // pi sends a picture to Gemini as an inline data part: the media type
    // and the base64 bytes, in the `parts` array of the turn.
    const parts = [_]providers.Part{
        .{ .text = "what is this?" },
        .{ .image = .{ .mime_type = "image/png", .data = "AAEC" } },
    };
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};

    const body = try buildBody(testing.allocator, .{
        .model = "gemini-2.5-pro",
        .msgs = &msgs,
    });
    defer testing.allocator.free(body);

    try testing.expectEqualStrings(
        "{\"contents\":[{\"role\":\"user\",\"parts\":[" ++
            "{\"text\":\"what is this?\"}," ++
            "{\"inlineData\":{\"mimeType\":\"image/png\",\"data\":\"AAEC\"}}]}],\"generationConfig\":{}}",
        body,
    );
}

test "google body: a turn that carries only a picture is still a turn" {
    const parts = [_]providers.Part{
        .{ .image = .{ .mime_type = "image/jpeg", .data = "AAEC" } },
    };
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};

    const body = try buildBody(testing.allocator, .{
        .model = "gemini-2.5-pro",
        .msgs = &msgs,
    });
    defer testing.allocator.free(body);

    try testing.expectEqualStrings(
        "{\"contents\":[{\"role\":\"user\",\"parts\":[" ++
            "{\"inlineData\":{\"mimeType\":\"image/jpeg\",\"data\":\"AAEC\"}}]}],\"generationConfig\":{}}",
        body,
    );
}

test "google body: a picture with no bytes is refused" {
    // Fail closed: a model must never be told it saw a picture that was
    // never encoded.
    const parts = [_]providers.Part{
        .{ .image = .{ .mime_type = "image/png", .data = "" } },
    };
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};

    try testing.expectError(error.InvalidImagePart, buildBody(testing.allocator, .{
        .model = "gemini-2.5-pro",
        .msgs = &msgs,
    }));
}

// ── Pi 1.4.0 (P-23): the thinking-level families and the Pi-shaped writer ─────

const pi_reference = @embedFile("google_pi_reference.json");

test "PI140-P23-google-thinking-levels: the level families, off, and the per-family budgets" {
    // pi-ai `usesGoogleThinkingLevel` (google-shared.js:37): Gemini 3 Pro/Flash - with
    // or without a minor version - Gemini 4 and later, the two `-latest` aliases and
    // Gemma 4 name the discrete `thinkingLevel`; every other model keeps the token
    // `thinkingBudget`.
    for ([_][]const u8{
        "gemini-3-pro",
        "gemini-3-flash",
        "gemini-3-flash-preview",
        "gemini-3.1-pro-preview",
        "gemini-3.8-flash",
        "gemini-4-flash",
        "gemini-4-argon",
        "gemini-9-pro",
        "gemini-10-pro",
        "gemini-flash-latest",
        "gemini-flash-lite-latest",
        "gemma-4-1b",
        "gemma4-27b",
    }) |id| try testing.expect(usesGoogleThinkingLevel(id));

    for ([_][]const u8{
        "gemini-2.5-pro",
        "gemini-2.5-flash",
        "gemini-2.5-flash-lite",
        "gemini-2.0-flash",
        "gemini-1.5-pro",
        "gemma-3-27b",
    }) |id| try testing.expect(!usesGoogleThinkingLevel(id));

    // `getGoogleBudget` (google-generative-ai.js:337): the 2.5 families' own tables,
    // -1 (dynamic) for a family pz does not know, and no budget field at all for a
    // level the family's table does not name.
    try testing.expectEqual(@as(i64, 128), googleBudget("gemini-2.5-pro", "minimal").?);
    try testing.expectEqual(@as(i64, 2048), googleBudget("gemini-2.5-pro", "low").?);
    try testing.expectEqual(@as(i64, 8192), googleBudget("gemini-2.5-pro", "medium").?);
    try testing.expectEqual(@as(i64, 32768), googleBudget("gemini-2.5-pro", "high").?);
    try testing.expectEqual(@as(i64, 512), googleBudget("gemini-2.5-flash-lite", "minimal").?);
    try testing.expectEqual(@as(i64, 24576), googleBudget("gemini-2.5-flash-lite", "high").?);
    try testing.expectEqual(@as(i64, 24576), googleBudget("gemini-2.5-flash", "high").?);
    try testing.expectEqual(@as(i64, -1), googleBudget("gemini-2.0-flash", "high").?);
    try testing.expect(googleBudget("gemini-2.5-pro", "max") == null);

    // The level a request asks for, in pi's vocabulary: pz's unset level is pi's
    // default (`medium`), `xhigh`/`max` clamp to `high` because no `thinkingLevelMap`
    // says otherwise, and `off` is no level at all (pi passes `reasoning: undefined`).
    try testing.expectEqualStrings("medium", piLevel(.{ .thinking = .adaptive }).?);
    try testing.expectEqualStrings("high", piLevel(.{ .thinking = .budget, .thinking_budget = 32768 }).?);
    try testing.expectEqualStrings("high", piLevel(.{ .thinking = .budget, .thinking_budget = 131072 }).?);
    try testing.expect(piLevel(.{ .thinking = .off }) == null);

    const parts = [_]providers.Part{.{ .text = "x" }};
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};

    // "off" is not coerced to a level: a level-family model turns thinking off with a
    // zero budget, exactly as `getDisabledGoogleThinkingConfig` does when the model
    // maps `off` to itself.
    const off = try buildBodyFor(testing.allocator, .{
        .model = "gemini-3-pro",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
    }, pi_dialect);
    defer testing.allocator.free(off);
    try testing.expectEqualStrings(
        "{\"contents\":[{\"role\":\"user\",\"parts\":[{\"text\":\"x\"}]}]," ++
            "\"generationConfig\":{\"thinkingConfig\":{\"thinkingBudget\":0}}}",
        off,
    );

    // The level family sends the discrete level; the token family sends its own
    // family budget, not the session's number.
    const level = try buildBodyFor(testing.allocator, .{
        .model = "gemini-3-pro",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
    }, pi_dialect);
    defer testing.allocator.free(level);
    try testing.expect(std.mem.indexOf(u8, level, "\"thinkingConfig\":{\"includeThoughts\":true,\"thinkingLevel\":\"HIGH\"}") != null);

    const budget = try buildBodyFor(testing.allocator, .{
        .model = "gemini-2.5-flash",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
    }, pi_dialect);
    defer testing.allocator.free(budget);
    try testing.expect(std.mem.indexOf(u8, budget, "\"thinkingConfig\":{\"includeThoughts\":true,\"thinkingBudget\":24576}") != null);

    // The native writer keeps pz's own shape and its own number.
    const native = try buildBody(testing.allocator, .{
        .model = "gemini-2.5-flash",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
    });
    defer testing.allocator.free(native);
    try testing.expect(std.mem.indexOf(u8, native, "\"thinkingConfig\":{\"thinkingBudget\":32768,\"includeThoughts\":true}") != null);
    try testing.expect(std.mem.indexOf(u8, native, "24576") == null);
}

test "PI140-P23-google-pi-writer: systemInstruction from the leading system message, byte for byte" {
    // The bodies are pi-ai 1.4.0's own request shape for these requests; the fixture
    // names the source lines they were transcribed from.
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, pi_reference, .{});
    defer parsed.deinit();
    const bodies = parsed.value.object.get("bodies").?.object;

    // A Pi 1.4.0 profile's system message carries the prompt in named sections and its
    // `parts` content is empty (P-18). The Pi writer replays it into
    // `systemInstruction`; the native writer does not read sections.
    const sections = [_]providers.Section{
        .{ .name = "preamble", .text = "You are pz." },
        .{ .name = "addendum", .text = "Be brief." },
    };
    const empty_parts = [_]providers.Part{.{ .text = "" }};
    const user_parts = [_]providers.Part{.{ .text = "hello" }};
    const tools = [_]providers.Tool{.{ .name = "read", .desc = "Read a file", .schema = "{\"type\":\"object\"}" }};
    const sectioned = [_]providers.Msg{
        .{ .role = .system, .parts = &empty_parts, .sections = &sections },
        .{ .role = .user, .parts = &user_parts },
    };

    const level_body = try buildBodyFor(testing.allocator, .{
        .model = "gemini-3-pro",
        .msgs = &sectioned,
        .tools = &tools,
        .opts = .{ .max_out = 512, .thinking = .budget, .thinking_budget = 32768 },
    }, pi_dialect);
    defer testing.allocator.free(level_body);
    try testing.expectEqualStrings(bodies.get("gemini-3-pro-sections-high").?.string, level_body);

    // The native writer reads the flat prompt only, so this message has no
    // systemInstruction there: the sections reach the wire in the Pi dialect alone.
    const native = try buildBody(testing.allocator, .{
        .model = "gemini-3-pro",
        .msgs = &sectioned,
        .tools = &tools,
        .opts = .{ .max_out = 512, .thinking = .budget, .thinking_budget = 32768 },
    });
    defer testing.allocator.free(native);
    try testing.expect(std.mem.indexOf(u8, native, "systemInstruction") == null);

    // A flat prompt replays as it is, and the token family's budget is the family's.
    const flat_parts = [_]providers.Part{.{ .text = "be brief" }};
    const flat = [_]providers.Msg{
        .{ .role = .system, .parts = &flat_parts },
        .{ .role = .user, .parts = &user_parts },
    };
    const flat_body = try buildBodyFor(testing.allocator, .{
        .model = "gemini-2.5-flash",
        .msgs = &flat,
        .opts = .{ .max_out = 512, .temp = 0.5, .thinking = .budget, .thinking_budget = 32768 },
    }, pi_dialect);
    defer testing.allocator.free(flat_body);
    try testing.expectEqualStrings(bodies.get("gemini-2.5-flash-flat-high").?.string, flat_body);

    const off_body = try buildBodyFor(testing.allocator, .{
        .model = "gemini-3-pro",
        .msgs = &flat,
        .opts = .{ .thinking = .off },
    }, pi_dialect);
    defer testing.allocator.free(off_body);
    try testing.expectEqualStrings(bodies.get("gemini-3-pro-off").?.string, off_body);

    // Gemini has no mid-conversation system message: a later one is folded into the
    // leading message (content joined, sections patched) and its tools are replayed,
    // when the request itself carries no tool list.
    const later_sections = [_]providers.Section{
        .{ .name = "preamble", .text = "You are pz, briefly." },
        .{ .name = "docs", .text = null },
    };
    const added = [_]providers.Tool{.{ .name = "write", .desc = "Write a file", .schema = "{\"type\":\"object\"}" }};
    const replayed = [_]providers.Msg{
        .{ .role = .system, .parts = &flat_parts },
        .{ .role = .user, .parts = &user_parts },
        .{ .role = .system, .parts = &[_]providers.Part{}, .sections = &later_sections, .tools_added = &added },
        .{ .role = .assistant, .parts = &user_parts },
    };
    const replayed_body = try buildBodyFor(testing.allocator, .{
        .model = "gemini-2.5-pro",
        .msgs = &replayed,
        .opts = .{ .thinking = .off },
    }, pi_dialect);
    defer testing.allocator.free(replayed_body);
    try testing.expect(std.mem.indexOf(u8, replayed_body, "\"systemInstruction\":{\"parts\":[{\"text\":\"be brief\\n\\nYou are pz, briefly.\"}]}") != null);
    try testing.expect(std.mem.indexOf(u8, replayed_body, "\"functionDeclarations\":[{\"name\":\"write\",\"description\":\"Write a file\"") != null);
    // The later system message never becomes a turn of its own.
    try testing.expect(std.mem.indexOf(u8, replayed_body, "\"docs\"") == null);
}

