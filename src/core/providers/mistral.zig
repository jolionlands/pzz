//! Port of Pi 1.4.0 `pi-ai/dist/api/mistral-conversations.js`: the
//! `mistral-conversations` request body, for a Pi-profile run (P-25).
//!
//! This is the writer half of the dialect: it produces the bytes Pi's
//! `toMistralWirePayload` hands to `JSON.stringify`, and nothing else. The
//! endpoint, the `x-affinity` header Pi sets beside the cache key and the
//! streaming decoder belong to the client, not here.
//!
//! What it ports, in Pi's order:
//!
//! * `streamSimple` — `clampThinkingLevel`, then either `reasoning_effort`
//!   through the model's `thinkingLevelMap` (an unmapped but supported level
//!   falls back to `"high"`) or `prompt_mode:"reasoning"` for a reasoning
//!   model with no map.
//! * `resolveTranscript` — a model whose compat says
//!   `supportsMidConvoSystemMessages` keeps every system message in place;
//!   otherwise they replay into the leading prompt.
//! * `transformMessages` — images a model cannot see become Pi's placeholder,
//!   a failed/aborted turn is dropped, a foreign turn loses its thinking and
//!   has its tool-call ids rewritten to Mistral's nine alphanumerics, and an
//!   orphaned call gets a synthetic `No result provided` result.
//! * `buildChatPayload` + `toMistralWirePayload` — the field map
//!   (`maxTokens` -> `max_tokens`, `promptCacheKey` -> `prompt_cache_key`,
//!   `promptMode` -> `prompt_mode`, `reasoningEffort` -> `reasoning_effort`)
//!   and the in-place system message: index 0 is `getSystemMessageText`, a
//!   later one is `renderSystemMessageUpdate`.
//! * `clampMaxTokensToContext` — the reply length is the caller's or the
//!   model's, clamped to the room the context estimate leaves.
//!
//! Not modelled: `toolChoice`, `parallelToolCalls`, `responseFormat`,
//! `randomSeed`, `safePrompt` and the penalties (pz asks for none of them), and
//! grammar tools. `constrainedSampling` is modelled for the JSON-schema variant only
//! (Pi's `read`, `bash`, `powershell`, `edit` and `write`): a tool that declares it
//! sends the strict schema and `strict: true`, every other tool `strict: false`
//! (`constrained_sampling.zig`).
//!
//! The context estimate is Pi's `estimate.js` over pz's transcript, without the
//! `getLastAssistantUsageInfo` timestamp fence: pz keeps one recorded usage per
//! turn, which is what that fence exists to disqualify.
const std = @import("std");
const api = @import("api.zig");
const transcript = @import("transcript.zig");
const text = @import("text.zig");
const pi_wire = @import("pi_wire.zig");
const hc = @import("http_client.zig");
const jstext = @import("../jstext.zig");
const pi_args = @import("../tools/pi_args.zig");
const cs = @import("constrained_sampling.zig");
const models_json = @import("models_json.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Msg = api.Msg;

/// The dialect id this writer serves: Pi's `model.api`, which decides whether a
/// replayed turn is the same model's.
pub const dialect_id = "mistral-conversations";

/// `CONTEXT_SAFETY_TOKENS`: tokens Pi always leaves free beyond its estimate.
const context_safety_tokens: i128 = 4096;
/// `ESTIMATED_IMAGE_CHARS`: what Pi counts an image as.
const image_chars: usize = 4800;
const non_vision_user_placeholder = "(image omitted: model does not support images)";
const non_vision_tool_placeholder = "(tool image omitted: model does not support images)";
const no_result_provided = "No result provided";
/// `MISTRAL_TOOL_CALL_ID_LENGTH`.
const tool_call_id_length = 9;

pub const Error = error{ InvalidImagePart, OutOfMemory };

/// What the internal writers can return: an allocating writer fails with
/// `WriteFailed` when it runs out of memory, and the public entry points report
/// that as `OutOfMemory`.
const IError = Error || Writer.Error;

fn narrow(err: IError) Error {
    return switch (err) {
        error.WriteFailed, error.OutOfMemory => error.OutOfMemory,
        error.InvalidImagePart => error.InvalidImagePart,
    };
}

// ── The model a request is written for ─────────────────────────────────

/// The settings of the model the request goes to, resolved once per client.
pub const Spec = struct {
    /// `model.id`.
    id: []const u8,
    /// `model.provider`: only compared, never sent.
    provider: []const u8 = "",
    /// `model.baseUrl`. The caller builds the URL; the body does not carry it.
    base_url: []const u8 = "",
    /// `model.reasoning`: whether the model reasons at all.
    reasoning: bool = false,
    /// `model.input.includes("image")`: images survive the transcript transform.
    image_input: bool = false,
    /// `model.contextWindow`; 0 when the file sized none, which sends no clamp.
    context_window: u64 = 0,
    /// `model.maxTokens`; 0 when the file sized none.
    max_tokens: u64 = 0,
    /// `model.thinkingLevelMap`.
    levels: ?models_json.ThinkingLevelMap = null,
    /// `compat.supportsMidConvoSystemMessages`: later system messages stay in place.
    mid_convo_system: bool = false,
};

/// `specFromTarget`: the model settings a `models.json` entry resolved to.
pub fn specFromTarget(provider_name: []const u8, model_id: []const u8, target: models_json.ModelTarget) Spec {
    var spec: Spec = .{ .id = model_id, .provider = provider_name, .base_url = target.base_url };
    if (target.compat.get("supportsMidConvoSystemMessages")) |flag| {
        spec.mid_convo_system = switch (flag) {
            .bool => |on| on,
            else => false,
        };
    }
    if (target.model) |m| {
        spec.reasoning = m.reasoning;
        spec.image_input = m.modelSupports("image");
        spec.context_window = m.context_window;
        spec.max_tokens = m.max_tokens;
        spec.levels = m.thinking_level_map;
    }
    return spec;
}

// ── Thinking ───────────────────────────────────────────────────────────

/// Pi's `EXTENDED_THINKING_LEVELS`, in its order.
const level_names = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// `getSupportedThinkingLevels(model).includes(level)`, by index.
fn levelSupported(spec: *const Spec, idx: usize) bool {
    if (!spec.reasoning) return idx == 0;
    const map = spec.levels orelse return idx < 5;
    if (map.unsupported(level_names[idx])) return false;
    // `xhigh` and `max` exist only for a model that names them.
    if (idx >= 5) return map.wire(level_names[idx]) != null;
    return true;
}

fn firstSupported(spec: *const Spec) []const u8 {
    for (level_names, 0..) |name, i| {
        if (levelSupported(spec, i)) return name;
    }
    return "off";
}

/// `clampThinkingLevel`: the level itself when the model offers it, else the
/// nearest one it does, preferring a higher level.
fn clampLevel(spec: *const Spec, requested: []const u8) []const u8 {
    var want: ?usize = null;
    for (level_names, 0..) |name, i| {
        if (eq(name, requested)) want = i;
    }
    const idx = want orelse return firstSupported(spec);
    if (levelSupported(spec, idx)) return level_names[idx];
    var up = idx;
    while (up < level_names.len) : (up += 1) {
        if (levelSupported(spec, up)) return level_names[up];
    }
    var down = idx;
    while (down > 0) {
        down -= 1;
        if (levelSupported(spec, down)) return level_names[down];
    }
    return firstSupported(spec);
}

/// The two ways Pi asks Mistral to reason: `reasoning_effort` from the model's
/// level map, or `prompt_mode:"reasoning"` when it has no map.
const ThinkingFields = struct { effort: ?[]const u8 = null, mode: ?[]const u8 = null };

fn thinkingFields(spec: *const Spec, opts: api.Opts) ThinkingFields {
    const requested = pi_wire.requestedLevel(opts) orelse return .{};
    const clamped = clampLevel(spec, requested);
    const reasoning: ?[]const u8 = if (eq(clamped, "off")) null else clamped;
    // `model.reasoning ? model.thinkingLevelMap : undefined`.
    const map: ?models_json.ThinkingLevelMap = if (spec.reasoning) spec.levels else null;
    if (map) |levels| {
        if (reasoning) |level| return .{ .effort = levels.wire(level) orelse "high" };
        return .{ .effort = levels.wire("off") };
    }
    if (spec.reasoning and reasoning != null) return .{ .mode = "reasoning" };
    return .{};
}

// ── The request body ───────────────────────────────────────────────────

/// The `mistral-conversations` request body pi-ai writes for this request.
///
/// Everything the body borrows or builds is allocated with `a`; pass an arena.
pub fn writeBody(a: Allocator, req: api.Request, spec: *const Spec) Error![]u8 {
    return writeBodyInner(a, req, spec) catch |err| narrow(err);
}

fn writeBodyInner(a: Allocator, req: api.Request, spec: *const Spec) IError![]u8 {
    const normalized = try normalizeContext(a, req);
    const resolved = try transcript.resolveTranscript(a, normalized, spec.mid_convo_system);
    const current_tools = try transcript.getCurrentTools(a, resolved.msgs);
    const items = try transform(a, spec, resolved.msgs);

    const thinking = thinkingFields(spec, req.opts);
    const limit = try replyLimit(a, req, spec, items);

    var body: Writer.Allocating = .init(a);
    errdefer body.deinit();
    const w = &body.writer;
    try w.writeAll("{\"model\":");
    try pi_args.writeJsonString(w, spec.id);
    try w.writeAll(",\"stream\":true,\"messages\":");
    try writeChatMessages(a, w, items, spec);
    if (current_tools.len > 0) {
        try w.writeAll(",\"tools\":");
        try writeTools(a, w, current_tools);
    }
    if (req.opts.temp) |temperature| {
        try w.writeAll(",\"temperature\":");
        // Pi's temperature is the caller's number. pz carries f32, and the
        // shortest text that round-trips it is the number the caller asked for.
        try w.print("{d}", .{temperature});
    }
    if (limit > 0) {
        try w.writeAll(",\"max_tokens\":");
        try w.print("{d}", .{limit});
    }
    if (thinking.effort) |effort| {
        try w.writeAll(",\"reasoning_effort\":");
        try pi_args.writeJsonString(w, effort);
    }
    if (thinking.mode) |mode| {
        try w.writeAll(",\"prompt_mode\":");
        try pi_args.writeJsonString(w, mode);
    }
    // `shouldUsePromptCaching(options)`: a cache retention of "none" and a
    // missing session both drop the key. Pi sets `x-affinity` from the same
    // pair; that header belongs to the client.
    if (req.session_id) |session| {
        if (!req.cache_none) {
            try w.writeAll(",\"prompt_cache_key\":");
            try pi_args.writeJsonString(w, session);
        }
    }
    try w.writeByte('}');
    return body.toOwnedSlice();
}

/// Pi's `normalizeContext`: the leading system message holds the prompt and the
/// tools. The loop sends the prompt that way and the tools beside it, so a
/// leading system message that declares no tools takes the request's.
fn normalizeContext(a: Allocator, req: api.Request) IError!transcript.Context {
    if (req.msgs.len != 0 and req.msgs[0].role == .system) {
        const out = try a.alloc(Msg, req.msgs.len);
        out[0] = req.msgs[0];
        if (out[0].tools_added.len == 0 and req.tools.len != 0) out[0].tools_added = req.tools;
        @memcpy(out[1..], req.msgs[1..]);
        return .{ .msgs = out };
    }
    return transcript.normalizeContext(a, null, req.tools, req.msgs);
}

fn nextMessage(w: *Writer, first: *bool) Writer.Error!void {
    if (!first.*) try w.writeByte(',');
    first.* = false;
}

/// `toChatMessages(transformedMessages, supportsImages)`.
fn writeChatMessages(a: Allocator, w: *Writer, items: []const Item, spec: *const Spec) IError!void {
    // `toChatMessages` returns the array of chat messages; the body carries it
    // as one.
    try w.writeByte('[');
    var first = true;
    for (items, 0..) |item, index| {
        switch (item) {
            // Pi renders the transcript-wide first message as the prompt and
            // every later system message as a framed section update.
            .system => |sys| {
                const rendered = if (index == 0)
                    try text.getSystemMessageText(a, sys.msg)
                else
                    try text.renderSystemMessageUpdate(a, sys.msg);
                if (rendered.len == 0) continue;
                try nextMessage(w, &first);
                try w.writeAll("{\"role\":\"system\",\"content\":");
                try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, rendered));
                try w.writeByte('}');
            },
            .user => |user| {
                // A user message with one text part is Pi's string content; a
                // message with images or several blocks is the block content Pi
                // writes as chunks.
                if (!user.string_form and countUserChunks(user.parts, spec.image_input) == 0) continue;
                try nextMessage(w, &first);
                try w.writeAll("{\"role\":\"user\",\"content\":");
                if (user.string_form) {
                    try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, user.parts[0].text));
                } else {
                    try w.writeByte('[');
                    var chunks: usize = 0;
                    for (user.parts) |part| {
                        switch (part) {
                            .text => |t| {
                                if (chunks != 0) try w.writeByte(',');
                                chunks += 1;
                                try w.writeAll("{\"type\":\"text\",\"text\":");
                                try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, t));
                                try w.writeByte('}');
                            },
                            .image => |image| {
                                if (!spec.image_input) continue;
                                if (chunks != 0) try w.writeByte(',');
                                chunks += 1;
                                try writeImageUrl(w, image);
                            },
                        }
                    }
                    try w.writeByte(']');
                }
                try w.writeByte('}');
            },
            .assistant => |assistant| {
                var content: Writer.Allocating = .init(a);
                defer content.deinit();
                var calls: Writer.Allocating = .init(a);
                defer calls.deinit();
                var chunks: usize = 0;
                var calls_written: usize = 0;
                for (assistant.blocks.items) |block| {
                    switch (block) {
                        .text => |t| {
                            // `block.text.trim().length > 0`.
                            if (jstext.trim(t).len == 0) continue;
                            if (chunks != 0) try content.writer.writeByte(',');
                            chunks += 1;
                            try content.writer.writeAll("{\"type\":\"text\",\"text\":");
                            try pi_args.writeJsonString(&content.writer, try hc.sanitizeUtf8(a, t));
                            try content.writer.writeByte('}');
                        },
                        .thinking => |t| {
                            if (jstext.trim(t).len == 0) continue;
                            if (chunks != 0) try content.writer.writeByte(',');
                            chunks += 1;
                            try content.writer.writeAll("{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":");
                            try pi_args.writeJsonString(&content.writer, try hc.sanitizeUtf8(a, t));
                            try content.writer.writeAll("}]}");
                        },
                        .call => |call| try writeToolCall(&calls.writer, &calls_written, &call),
                    }
                }
                if (chunks == 0 and calls.written().len == 0) continue;
                try nextMessage(w, &first);
                try w.writeAll("{\"role\":\"assistant\",\"prefix\":false");
                if (chunks != 0) {
                    try w.writeAll(",\"content\":[");
                    try w.writeAll(content.written());
                    try w.writeByte(']');
                }
                if (calls.written().len != 0) {
                    try w.writeAll(",\"tool_calls\":[");
                    try w.writeAll(calls.written());
                    try w.writeByte(']');
                }
                try w.writeByte('}');
            },
            .tool => |tool| {
                const tool_text = try toolResultText(a, tool, spec.image_input);
                try nextMessage(w, &first);
                try w.writeAll("{\"role\":\"tool\",\"name\":");
                try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, tool.name));
                try w.writeAll(",\"content\":[{\"type\":\"text\",\"text\":");
                try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, tool_text));
                try w.writeByte('}');
                if (spec.image_input) {
                    for (tool.images) |image| {
                        try w.writeByte(',');
                        try writeImageUrl(w, image);
                    }
                }
                try w.writeAll("],\"tool_call_id\":");
                try pi_args.writeJsonString(w, tool.id);
                try w.writeByte('}');
            },
        }
    }
    try w.writeByte(']');
}

fn writeImageUrl(w: *Writer, image: api.ImagePart) IError!void {
    try w.writeAll("{\"type\":\"image_url\",\"image_url\":\"data:");
    try w.writeAll(image.mime_type);
    try w.writeAll(";base64,");
    try w.writeAll(image.data);
    try w.writeAll("\"}");
}

fn countUserChunks(parts: []const UPart, image_input: bool) usize {
    var count: usize = 0;
    for (parts) |part| {
        switch (part) {
            .text => count += 1,
            .image => count += @intFromBool(image_input),
        }
    }
    return count;
}

/// One `toolCalls` entry, in Pi's field order.
fn writeToolCall(out: *Writer, written: *usize, call: *const api.ToolCall) IError!void {
    if (written.* != 0) try out.writeByte(',');
    written.* += 1;
    try out.writeAll("{\"id\":");
    try pi_args.writeJsonString(out, call.id);
    try out.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
    try pi_args.writeJsonString(out, call.name);
    try out.writeAll(",\"arguments\":");
    // `JSON.stringify(block.arguments || {})`: pz keeps Pi's own projection of
    // the arguments, and marks a call whose arguments were not an object.
    const args: []const u8 = if (call.arguments_error != null or call.args.len == 0) "{}" else call.args;
    try pi_args.writeJsonString(out, args);
    try out.writeAll("},\"index\":0}");
}

/// `buildToolResultText`: the text, the error prefix, and the image note.
fn toolResultText(a: Allocator, tool: ToolItem, supports_images: bool) IError![]u8 {
    const trimmed = jstext.trim(tool.output);
    var out: std.ArrayList(u8) = .empty;
    if (trimmed.len != 0) {
        if (tool.is_err) try out.appendSlice(a, "[tool error] ");
        try out.appendSlice(a, trimmed);
        if (tool.images.len != 0 and !supports_images) {
            try out.appendSlice(a, "\n" ++ non_vision_tool_placeholder);
        }
        return out.toOwnedSlice(a);
    }
    if (tool.images.len != 0) {
        const caption: []const u8 = if (tool.is_err) "[tool error] (see attached image)" else "(see attached image)";
        try out.appendSlice(a, caption);
        return out.toOwnedSlice(a);
    }
    const empty: []const u8 = if (tool.is_err) "[tool error] (no tool output)" else "(no tool output)";
    try out.appendSlice(a, empty);
    return out.toOwnedSlice(a);
}

/// `toFunctionTools` (`mistral-conversations.js:600-613`): `resolveJsonSchemaStrictSampling`
/// runs with `supportsStrictMode = true` here — Mistral's tool shape takes the flag
/// unconditionally — so a tool that declares constrained sampling sends the strict schema
/// and `strict: true`, and every other tool sends `strict: false`. `stripSymbolKeys` is a
/// JSON no-op: a parsed schema has no symbol keys.
fn writeTools(a: Allocator, w: *Writer, tools: []const api.Tool) IError!void {
    try w.writeByte('[');
    for (tools, 0..) |tool, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
        try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, tool.name));
        try w.writeAll(",\"description\":");
        try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, tool.desc));
        try w.writeAll(",\"parameters\":");
        const resolved = try cs.parameters(a, tool.constrained_sampling, tool.schema, true, null);
        const parameters: []const u8 = if (resolved.parameters.len != 0) resolved.parameters else "{}";
        try w.writeAll(parameters);
        try w.writeAll(if (resolved.strict) ",\"strict\":true}}" else ",\"strict\":false}}");
    }
    try w.writeByte(']');
}

// ── `transformMessages` ────────────────────────────────────────────────

const UPart = union(enum) { text: []const u8, image: api.ImagePart };

const Block = union(enum) {
    text: []const u8,
    thinking: []const u8,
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
    usage: ?u64 = null,
    failed: bool = false,
    turn: u32 = 0,

    fn closeText(self: *Asst, a: Allocator) IError!void {
        if (!self.has_open_text) return;
        self.has_open_text = false;
        try self.blocks.append(a, .{ .text = try self.open_text.toOwnedSlice(a) });
    }
};

const SystemItem = struct { msg: Msg, at_ms: ?i64 = null };
const UserItem = struct { parts: []const UPart, string_form: bool = false, at_ms: ?i64 = null };
const ToolItem = struct {
    id: []const u8,
    name: []const u8,
    output: []const u8,
    is_err: bool = false,
    images: []const api.ImagePart = &.{},
    at_ms: ?i64 = null,
};

const Item = union(enum) {
    system: SystemItem,
    user: UserItem,
    assistant: Asst,
    tool: ToolItem,
};

const PendingCall = struct { id: []const u8, name: []const u8 };

const Transform = struct {
    a: Allocator,
    spec: *const Spec,
    items: std.ArrayList(Item) = .empty,
    /// Pi's `toolCallIdMap`, in declaration order.
    ids: IdNormalizer = .{},

    /// The assistant item a pz message belongs to: Pi has one message per turn,
    /// pz stores one per chunk.
    fn findAssistant(self: *Transform, turn: u32) ?*Asst {
        var i = self.items.items.len;
        while (i > 0) {
            i -= 1;
            switch (self.items.items[i]) {
                .tool => continue,
                .user, .system => return null,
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
            assistant.usage = if (assistant.failed) null else msg.usage_tokens;
            assistant.blocks.clearRetainingCapacity();
            assistant.open_text.clearRetainingCapacity();
            assistant.has_open_text = false;
            const foreign = self.isForeign(assistant);
            for (snapshot.content) |block| {
                switch (block) {
                    .text => |t| try assistant.blocks.append(self.a, .{ .text = t }),
                    // Thinking from another model is dropped: only the model that
                    // produced a block may replay it.
                    .thinking => |t| {
                        if (foreign) continue;
                        try assistant.blocks.append(self.a, .{ .thinking = t.text });
                    },
                    .tool_call => |t| try assistant.blocks.append(self.a, .{ .call = try self.transformCall(t.call, foreign) }),
                }
            }
            return;
        }
        if (assistant.snapshot_seen) return;
        assistant.failed = assistant.failed or msg.failed;
        if (msg.usage_tokens) |tokens| assistant.usage = tokens;
        if (msg.thinking.len > 0) try assistant.closeText(self.a);
        for (msg.thinking) |thinking| {
            try assistant.blocks.append(self.a, .{ .thinking = thinking.text });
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
    /// the tool-call id map, then Pi's ordering pass with its synthetic results.
    fn run(self: *Transform, msgs: []const Msg) IError![]Item {
        for (msgs) |msg| {
            switch (msg.role) {
                .system => try self.items.append(self.a, .{ .system = .{ .msg = msg, .at_ms = msg.at_ms } }),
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
                                if (image.data.len == 0) return error.InvalidImagePart;
                                if (self.spec.image_input) {
                                    try parts.append(self.a, .{ .image = image });
                                } else if (!previous_placeholder) {
                                    // `downgradeUnsupportedImages` writes one caption
                                    // for a run of images the model cannot see.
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
                        .at_ms = msg.at_ms,
                    } });
                },
                .assistant => try self.addAssistant(msg),
                .tool => for (msg.parts) |part| switch (part) {
                    .tool_result => |result| {
                        var output = result.output;
                        var images = result.images;
                        if (!self.spec.image_input and images.len != 0) {
                            // The same downgrade for a tool result: one caption in
                            // its text and no image chunks.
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
                            .at_ms = msg.at_ms,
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
    /// orphaned call gets a synthetic result, and a system message that lands
    /// between a call and its results is held back until they are answered.
    fn order(self: *Transform) IError![]Item {
        var out: std.ArrayList(Item) = .empty;
        var pending: std.ArrayList(PendingCall) = .empty;
        var answered: std.ArrayList([]const u8) = .empty;
        var held: std.ArrayList(Item) = .empty;

        for (self.items.items) |item| {
            switch (item) {
                .assistant => |assistant| {
                    try self.closePending(&out, &pending, &answered, &held);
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
                .system => {
                    if (pending.items.len != 0) {
                        try held.append(self.a, item);
                    } else {
                        try out.append(self.a, item);
                    }
                },
                .user => {
                    try self.closePending(&out, &pending, &answered, &held);
                    try out.append(self.a, item);
                },
            }
        }
        try self.closePending(&out, &pending, &answered, &held);
        return out.toOwnedSlice(self.a);
    }

    fn closePending(
        self: *Transform,
        out: *std.ArrayList(Item),
        pending: *std.ArrayList(PendingCall),
        answered: *std.ArrayList([]const u8),
        held: *std.ArrayList(Item),
    ) IError!void {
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
        try out.appendSlice(self.a, held.items);
        held.clearRetainingCapacity();
    }
};

fn transform(a: Allocator, spec: *const Spec, msgs: []const Msg) IError![]Item {
    var worker: Transform = .{ .a = a, .spec = spec };
    return worker.run(msgs);
}

/// The name of the call `id` answers, from the turn that made it.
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

// ── Tool-call ids ──────────────────────────────────────────────────────

/// pi `shortHash` (`utils/hash.js`): two 32-bit accumulators over the string's
/// UTF-16 code units, formatted base 36 and concatenated.
fn shortHash(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    var h1: u32 = 0xdeadbeef;
    var h2: u32 = 0x41c6ce57;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        var units: [2]u16 = .{ 0, 0 };
        var unit_count: usize = 1;
        if (len > 1 and len <= s.len - i) {
            if (std.unicode.utf8Decode(s[i .. i + len])) |codepoint| {
                if (codepoint >= 0x10000) {
                    // A JavaScript string holds an astral scalar as a pair.
                    const value = codepoint - 0x10000;
                    units[0] = @intCast(0xd800 + (value >> 10));
                    units[1] = @intCast(0xdc00 + (value & 0x3ff));
                    unit_count = 2;
                } else {
                    units[0] = @intCast(codepoint);
                }
            } else |_| {
                units[0] = s[i];
            }
        } else {
            units[0] = s[i];
        }
        for (units[0..unit_count]) |unit| {
            h1 = (h1 ^ unit) *% 2654435761;
            h2 = (h2 ^ unit) *% 1597334677;
        }
        i += if (len <= s.len - i) len else 1;
    }
    h1 = ((h1 ^ (h1 >> 16)) *% 2246822507) ^ ((h2 ^ (h2 >> 13)) *% 3266489909);
    h2 = ((h2 ^ (h2 >> 16)) *% 2246822507) ^ ((h1 ^ (h1 >> 13)) *% 3266489909);

    var out: Writer.Allocating = .init(a);
    errdefer out.deinit();
    // An allocating writer fails with `WriteFailed` only when it runs out of memory.
    writeBase36(&out.writer, h2) catch return error.OutOfMemory;
    writeBase36(&out.writer, h1) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeBase36(w: *Writer, value: u32) Writer.Error!void {
    const digits = "0123456789abcdefghijklmnopqrstuvwxyz";
    var buf: [8]u8 = undefined;
    var i: usize = buf.len;
    var left: usize = @intCast(value);
    if (left == 0) return w.writeByte('0');
    while (left != 0) {
        i -= 1;
        buf[i] = digits[@intCast(left % 36)];
        left /= 36;
    }
    try w.writeAll(buf[i..]);
}

/// pi `deriveMistralToolCallId`: an id that already is nine alphanumerics is
/// kept, and anything else becomes a short hash cut to nine.
pub fn deriveToolCallId(a: Allocator, id: []const u8, attempt: usize) Allocator.Error![]u8 {
    var normalized: std.ArrayList(u8) = .empty;
    for (id) |c| {
        if (std.ascii.isAlphanumeric(c)) try normalized.append(a, c);
    }
    const alphanumeric = normalized.items;
    if (attempt == 0 and alphanumeric.len == tool_call_id_length) return a.dupe(u8, alphanumeric);
    const seed_base: []const u8 = if (alphanumeric.len != 0) alphanumeric else id;
    const seed = if (attempt == 0)
        try a.dupe(u8, seed_base)
    else
        try std.fmt.allocPrint(a, "{s}:{d}", .{ seed_base, attempt });
    const hash = try shortHash(a, seed);
    var out: std.ArrayList(u8) = .empty;
    for (hash) |c| {
        if (out.items.len == tool_call_id_length) break;
        if (std.ascii.isAlphanumeric(c)) try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

/// Pi's `createMistralToolCallIdNormalizer`: one mapping per id for the whole
/// transcript, so a call and the result that answers it agree.
const IdNormalizer = struct {
    pairs: std.ArrayList(Pair) = .empty,

    const Pair = struct { id: []const u8, mapped: []const u8 };

    /// `toolCallIdMap.get(id)`: a result only ever reads the map.
    fn mapped(self: *IdNormalizer, id: []const u8) ?[]const u8 {
        for (self.pairs.items) |pair| {
            if (eq(pair.id, id)) return pair.mapped;
        }
        return null;
    }

    fn normalize(self: *IdNormalizer, a: Allocator, id: []const u8) Allocator.Error![]const u8 {
        if (self.mapped(id)) |mapped_id| return mapped_id;
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const candidate = try deriveToolCallId(a, id, attempt);
            var owned_by_other = false;
            for (self.pairs.items) |pair| {
                if (!eq(pair.mapped, candidate)) continue;
                if (!eq(pair.id, id)) owned_by_other = true;
            }
            if (owned_by_other) continue;
            try self.pairs.append(a, .{ .id = id, .mapped = candidate });
            return candidate;
        }
    }
};

// ── The reply-length clamp ─────────────────────────────────────────────

/// `clampMaxTokensToContext(model, context, options.maxTokens ?? model.maxTokens)`.
/// 0 means the request carries no reply-length field at all.
fn replyLimit(a: Allocator, req: api.Request, spec: *const Spec, items: []const Item) IError!u64 {
    const base: u64 = req.opts.max_out orelse spec.max_tokens;
    if (base == 0) return 0;
    if (spec.context_window == 0) return @max(1, base);
    const used = try estimateTokens(a, items);
    const room: i128 = @as(i128, spec.context_window) - @as(i128, used) - context_safety_tokens;
    const available: i128 = @max(1, room);
    return @intCast(@min(@as(i128, base), available));
}

/// Pi's `estimateContextTokens(context).tokens` over the written transcript. A
/// turn that reported its usage anchors the count, and only the messages after
/// it are estimated.
fn estimateTokens(a: Allocator, items: []const Item) IError!u64 {
    var anchor: ?usize = null;
    for (items, 0..) |item, i| {
        switch (item) {
            .assistant => |assistant| {
                if (assistant.failed) continue;
                if (assistant.usage) |tokens| {
                    if (tokens > 0) anchor = i;
                }
            },
            else => {},
        }
    }
    if (anchor) |index| {
        var total: u64 = items[index].assistant.usage orelse 0;
        for (items[index + 1 ..]) |item| total += try estimateItem(a, item);
        return total;
    }
    var total: u64 = 0;
    for (items) |item| total += try estimateItem(a, item);
    return total;
}

fn estimateItem(a: Allocator, item: Item) IError!u64 {
    var chars: usize = 0;
    switch (item) {
        .system => |system| {
            const rendered = try text.getSystemMessageText(a, system.msg);
            chars += utf16Len(rendered);
            chars += try estimateTools(a, system.msg.tools_added);
            chars += try estimateTools(a, system.msg.tools_removed);
        },
        .user => |user| for (user.parts) |part| switch (part) {
            .text => |t| chars += utf16Len(t),
            .image => chars += image_chars,
        },
        .tool => |tool| {
            chars += utf16Len(tool.output);
            chars += image_chars * tool.images.len;
        },
        .assistant => |assistant| for (assistant.blocks.items) |block| switch (block) {
            .text => |t| chars += utf16Len(t),
            .thinking => |t| chars += utf16Len(t),
            .call => |call| {
                chars += utf16Len(call.name);
                chars += utf16Len(if (call.args.len != 0) call.args else "{}");
            },
        },
    }
    return tokensOfChars(chars);
}

/// `estimateToolsTokens(JSON.stringify(tools))`: the names pz's declarations
/// carry, which is what a transcript delta holds.
fn estimateTools(a: Allocator, tools: anytype) IError!u64 {
    if (tools.len == 0) return 0;
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    try out.writer.writeByte('[');
    for (tools, 0..) |tool, i| {
        if (i != 0) try out.writer.writeByte(',');
        try out.writer.writeAll("{\"name\":");
        try pi_args.writeJsonString(&out.writer, tool.name);
        try out.writer.writeByte('}');
    }
    try out.writer.writeByte(']');
    return tokensOfChars(utf16Len(out.written()));
}

/// `Math.ceil(chars / 3.5)`: `CHARS_PER_TOKEN` is 3.5, so twice the chars over
/// seven, rounded up.
fn tokensOfChars(chars: usize) u64 {
    const twice: u64 = @as(u64, chars) * 2;
    return twice / 7 + @intFromBool(twice % 7 != 0);
}

/// `text.length` of a JavaScript string: UTF-16 code units, not bytes.
fn utf16Len(s: []const u8) usize {
    var units: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const width: usize = if (len == 0 or len > s.len - i) 1 else len;
        const codepoint: u21 = if (width == 1)
            s[i]
        else
            std.unicode.utf8Decode(s[i .. i + width]) catch s[i];
        units += if (codepoint >= 0x10000) 2 else 1;
        i += width;
    }
    return units;
}

test "PI140-P25-mistral-writer: derived ids and thinking fields follow pi" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `deriveMistralToolCallId`: nine alphanumerics are kept as they are.
    try std.testing.expectEqualStrings("callabcde", try deriveToolCallId(a, "call-abcde", 0));
    // Anything else is `shortHash(seed)` cut to nine. This is the id the
    // oracle's foreign turn put on the wire.
    try std.testing.expectEqualStrings("g8vyt41bj", try deriveToolCallId(a, "call_abcdefghijklmnop", 0));
    // A collision takes the next attempt: `shortHash(seed:)` differs.
    try std.testing.expect(!std.mem.eql(u8, try deriveToolCallId(a, "call_abcdefghijklmnop", 0), try deriveToolCallId(a, "call_abcdefghijklmnop", 1)));
    // A map without the requested level falls back to "high"; no map at all
    // reasons through `prompt_mode`.
    const mapped: Spec = .{ .id = "m", .reasoning = true, .levels = .{ .low = .{ .value = "low" } } };
    const mapped_fields = thinkingFields(&mapped, .{ .thinking = .budget, .thinking_budget = 10240 });
    try std.testing.expectEqualStrings("high", mapped_fields.effort.?);
    const unmapped: Spec = .{ .id = "m", .reasoning = true };
    const unmapped_fields = thinkingFields(&unmapped, .{ .thinking = .budget, .thinking_budget = 10240 });
    try std.testing.expectEqualStrings("reasoning", unmapped_fields.mode.?);
    // A model that does not reason asks for neither.
    const plain: Spec = .{ .id = "m" };
    const none = thinkingFields(&plain, .{ .thinking = .budget, .thinking_budget = 32768 });
    try std.testing.expect(none.effort == null and none.mode == null);
}
