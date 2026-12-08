//! pi-ai 1.4.0 `azure-openai-responses` request, for a Pi-profile run.
//!
//! A port of `dist/api/azure-openai-responses.js` (`buildParams`) over pz's provider
//! `Request`, with the config module (`azure-openai-config.js`) and the Responses message
//! and tool conversion (`openai-responses-shared.js`: `convertResponsesMessages`,
//! `convertResponsesTools`, `getResponsesToolSupport`) it calls.
//!
//! The provider id is `azure` (pi's `providers/azure.js`): 1.4.0 renamed the provider from
//! `azure-openai-responses` while the *api* id stayed `azure-openai-responses`. The same
//! provider also serves Foundry Chat Completions (`openai-completions`), which pz writes
//! with the chat-completions writer - `servesDialect` names both.
//!
//! The body is pi's, field for field and in pi's key order: `model` is the Azure deployment
//! name, `max_output_tokens` is clamped to the context room and floored at
//! `min_output_tokens` (16), `prompt_cache_key` is the session id in its first 64 code
//! points, `store` is `false`, and the reasoning rule is
//! `reasoningEffort ?? (reasoningSummary ? "medium" : undefined)` with
//! `summary: reasoningSummary || "auto"`. `azure_reference.json` is the byte-for-byte
//! oracle: 15 bodies written by the real 1.4.0 modules (`tools/azure_oracle`).
//!
//! Not modelled (each is a named gap, not a silent guess):
//! * Reasoning-replay items. pi replays a `reasoning` item parsed from a thinking block's
//!   signature; pz's signatures name the stream field, not a pi reasoning item, so no item
//!   is replayed - which is exactly what a pz-written history contains.
//! * Foreign-turn detection (`transformMessages`). Every replayed turn is treated as this
//!   model's: pz's history is written by the session's own model. A replayed `function_call`
//!   therefore carries no `id` (pi drops it when the id does not start with `fc_`).
//! * Tool history changes (`additional_tools`, `tool_search_call`, `configuration_update`).
//!   They need mid-conversation system messages that add or remove tools; pz's loop declares
//!   its tools once, on the leading system message, so the request is identical whether the
//!   compat flags are on or off.
//! * Grammar tools (`supportsOpenAIGrammarTools`): pz tools declare no constrained sampling,
//!   so every tool is a plain `function`.
//! * The `Azure OpenAI API error: ` prefix of pi's error text (the status body itself is the
//!   shared Pi-profile one).
const std = @import("std");
const providers = @import("api.zig");
const models_json = @import("models_json.zig");
const azure_config = @import("azure_openai_config.zig");
const transcript = @import("transcript.zig");
const text = @import("text.zig");
const pi_wire = @import("pi_wire.zig");
const cs = @import("constrained_sampling.zig");
const hc = @import("http_client.zig");
const pi_args = @import("../tools/pi_args.zig");
const pj = @import("../pi_stream_json.zig");
const jstext = @import("../jstext.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// pi's provider id. Not the api id.
pub const provider_id = "azure";
pub const provider_name = "Azure";
/// The credential pi's `envApiKeyAuth("Azure OpenAI API key", ["AZURE_OPENAI_API_KEY"])` reads.
pub const api_key_env = "AZURE_OPENAI_API_KEY";

/// The dialect this module writes.
pub const responses_api = "azure-openai-responses";
/// The Foundry Chat Completions dialect the same provider serves.
pub const completions_api = "openai-completions";

/// Whether pi's `azure` provider serves `id` (`providers/azure.js` `api` map).
pub fn servesDialect(id: []const u8) bool {
    return eq(id, responses_api) or eq(id, completions_api);
}

/// The Responses API's output floor: `max_output_tokens` below it is rejected
/// (https://github.com/earendil-works/pi/issues/6265).
pub const min_output_tokens: u64 = 16;

/// Tokens pi-ai always leaves free beyond its estimate (`CONTEXT_SAFETY_TOKENS`).
const context_safety_tokens: i64 = 4096;

pub const Error = error{ UnknownCompat, UnknownSamplingParam, InvalidImagePart, InvalidLagunaTemperature, LagunaTraceFailed } || pj.StringifyError;

/// A resolve also carries the config module's refusals (no endpoint, an unmodelled api
/// version, an unparsable base URL).
pub const ResolveError = Error || azure_config.Error;

/// What the internal writers can return: an allocating writer fails with `WriteFailed` when
/// it runs out of memory, and the public functions report that as `OutOfMemory`.
const IError = Error || Writer.Error;

fn narrow(err: IError) Error {
    return switch (err) {
        error.WriteFailed, error.OutOfMemory => error.OutOfMemory,
        error.UnknownCompat => error.UnknownCompat,
        error.UnknownSamplingParam => error.UnknownSamplingParam,
        error.InvalidImagePart => error.InvalidImagePart,
        error.InvalidLagunaTemperature => error.InvalidLagunaTemperature,
        error.LagunaTraceFailed => error.LagunaTraceFailed,
        error.InvalidUtf8, error.LimitExceeded, error.InvalidValue, error.OutputLimit => |e| e,
    };
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// ---- model ---------------------------------------------------------------------------------------

/// What the app knows about the selected model. Everything is borrowed.
pub const Spec = struct {
    /// `model.id`: the catalog id, not the wire model (that is the deployment name).
    id: []const u8 = "",
    /// `model.provider`: the models.json provider key.
    provider: []const u8 = "",
    /// `model.baseUrl`; empty when the file names none.
    base_url: []const u8 = "",
    reasoning: bool = false,
    image_input: bool = false,
    /// `contextWindow ?? 128000` (`pi_wire.default_context_window`).
    context_window: u64 = pi_wire.default_context_window,
    /// `maxTokens ?? 16384` (`pi_wire.default_max_tokens`).
    max_tokens: u64 = pi_wire.default_max_tokens,
    thinking_level_map: ?models_json.ThinkingLevelMap = null,
    /// The explicit `compat` settings of the model, provider and model merged (pi `mergeCompat`).
    compat: models_json.Compat = .{},
    /// `model.samplingParams`: assigned to the body last.
    sampling_params: []const models_json.SamplingParam = &.{},
    /// `model.samplingParamsByThinkingLevel`.
    sampling_by_level: []const models_json.LevelSamplingParams = &.{},
};

/// The `Spec` of a models.json target, with pi's defaults for what the file does not size.
pub fn specFromTarget(provider_name_: []const u8, model_id: []const u8, target: models_json.ModelTarget) Spec {
    var spec: Spec = .{
        .id = model_id,
        .provider = provider_name_,
        .base_url = target.base_url,
        .compat = target.compat,
    };
    if (target.model) |m| {
        spec.reasoning = m.reasoning;
        spec.image_input = m.modelSupports("image");
        if (m.context_window != 0) spec.context_window = m.context_window;
        if (m.max_tokens != 0) spec.max_tokens = m.max_tokens;
        spec.thinking_level_map = m.thinking_level_map;
        spec.sampling_params = m.sampling_params;
        spec.sampling_by_level = m.sampling_params_by_level;
    }
    return spec;
}

/// pi's request options, and the `AZURE_OPENAI_*` values the caller read for them.
pub const Options = struct {
    env: azure_config.Env = .{},
    /// `options.azureBaseUrl`.
    base_url: ?[]const u8 = null,
    /// `options.azureResourceName`.
    resource_name: ?[]const u8 = null,
    /// `options.azureApiVersion`.
    api_version: ?[]const u8 = null,
    /// `options.azureDeploymentName`.
    deployment_name: ?[]const u8 = null,
    /// `options.reasoningSummary`, which also supplies `effort: "medium"` when no level is set.
    reasoning_summary: ?[]const u8 = null,
    /// `options.toolChoice`, as JSON text.
    tool_choice: ?[]const u8 = null,

    fn configOptions(self: Options, spec: Spec) azure_config.Options {
        return .{
            .env = self.env,
            .base_url = self.base_url,
            .resource_name = self.resource_name,
            .api_version = self.api_version,
            .deployment_name = self.deployment_name,
            .model_base_url = if (spec.base_url.len == 0) null else spec.base_url,
        };
    }
};

/// pi's `OpenAIResponsesCompat` settings that this writer reads.
pub const Compat = struct {
    /// `supportsStrictMode` (pi's default for this api is `true`): every tool carries `strict`.
    supports_strict_mode: bool = true,
    /// `supportsDeveloperRole` (default `true`): a reasoning model's prompt travels as a
    /// `developer` message.
    supports_developer_role: bool = true,
    /// `supportsMidConvoSystemMessages` (default `false`): without it every later system
    /// message is collapsed into the leading prompt.
    supports_mid_convo_system_messages: bool = false,
};

/// The owned, resolved form of a `Spec`: pi's config, compat, levels and sampling params.
/// All allocations use resolve's supplied allocator. General-allocator owners call
/// `deinit`; arena owners may release their arena instead.
pub const Wire = struct {
    /// Owned target identity. Comparing just the model name can replay foreign signatures.
    api: []const u8,
    provider: []const u8,
    id: []const u8,
    /// The wire model: the Azure deployment name.
    model: []const u8,
    /// `resolveAzureConfig().baseUrl`: the `/openai/v1` surface, no trailing slash.
    base_url: []const u8,
    /// `resolveAzureConfig().apiVersion`: `v1`, the only surface pz writes.
    api_version: []const u8,
    reasoning: bool,
    image_input: bool,
    context_window: u64,
    max_tokens: u64,
    levels: ?models_json.ThinkingLevelMap,
    compat: Compat,
    /// `reasoningSummary`.
    reasoning_summary: ?[]const u8,
    /// `toolChoice`, JSON text.
    tool_choice: ?[]const u8,
    /// `samplingParams`: key and JSON value.
    sampling: []const Sampling,
    /// `samplingParamsByThinkingLevel`, flattened: level index into `level_names`, key and value.
    sampling_levels: []const LevelSampling,

    pub fn deinit(self: *Wire, a: Allocator) void {
        a.free(self.model);
        a.free(self.base_url);
        a.free(self.api);
        a.free(self.provider);
        a.free(self.id);
        if (self.reasoning_summary) |s| a.free(s);
        if (self.tool_choice) |s| a.free(s);
        if (self.levels) |levels| freeLevels(a, levels);
        for (self.sampling) |sample| sample.deinit(a);
        a.free(self.sampling);
        for (self.sampling_levels) |sample| sample.deinit(a);
        a.free(self.sampling_levels);
        self.* = undefined;
    }
};

const LevelSampling = struct {
    level: usize,
    s: Sampling,

    fn deinit(self: LevelSampling, a: Allocator) void {
        self.s.deinit(a);
    }
};

const Sampling = struct {
    key: []const u8,
    raw: []const u8,

    fn deinit(self: Sampling, a: Allocator) void {
        a.free(self.key);
        a.free(self.raw);
    }
};

fn freeLevels(a: Allocator, levels: models_json.ThinkingLevelMap) void {
    inline for (@typeInfo(models_json.ThinkingLevelMap).@"struct".field_names) |name| {
        switch (@field(levels, name)) {
            .value => |s| a.free(s),
            else => {},
        }
    }
}

fn copyLevels(a: Allocator, levels: models_json.ThinkingLevelMap) Allocator.Error!models_json.ThinkingLevelMap {
    var out: models_json.ThinkingLevelMap = .{};
    errdefer freeLevels(a, out);
    inline for (@typeInfo(models_json.ThinkingLevelMap).@"struct".field_names) |name| {
        @field(out, name) = switch (@field(levels, name)) {
            .value => |s| blk: {
                // Dupe before the literal lands: a failed dupe must not leave the field
                // tagged `.value` with an undefined payload.
                const owned = try a.dupe(u8, s);
                break :blk .{ .value = owned };
            },
            .unset => .unset,
            .unsupported => .unsupported,
        };
    }
    return out;
}

fn compatBool(c: models_json.Compat, key: []const u8) error{UnknownCompat}!?bool {
    const v = c.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => error.UnknownCompat,
    };
}

fn compatJson(a: Allocator, v: models_json.CompatValue) Error![]const u8 {
    var out: Writer.Allocating = .init(a);
    errdefer out.deinit();
    writeCompatJson(&out.writer, v) catch |err| return narrow(err);
    return out.toOwnedSlice();
}

fn writeCompatJson(w: *Writer, v: models_json.CompatValue) IError!void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| jstext.writeNumber(w, f) catch |err| switch (err) {
            error.InvalidValue, error.OutputLimit => return error.UnknownSamplingParam,
            error.WriteFailed => return error.WriteFailed,
        },
        .string => |s| try pi_args.writeJsonString(w, s),
        .object => |entries| {
            try w.writeByte('{');
            for (entries, 0..) |e, i| {
                if (i != 0) try w.writeByte(',');
                try pi_args.writeJsonString(w, e.key);
                try w.writeByte(':');
                try writeCompatJson(w, e.value);
            }
            try w.writeByte('}');
        },
        .array => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, i| {
                if (i != 0) try w.writeByte(',');
                try writeCompatJson(w, item);
            }
            try w.writeByte(']');
        },
        .other => return error.UnknownSamplingParam,
    }
}

/// What a `thinkingLevelMap` says about a level: absent, null (not supported) or a string.
const Mapped = union(enum) { unset, null_, str: []const u8 };

fn mappedOf(map: ?models_json.ThinkingLevelMap, level: []const u8) Mapped {
    const m = map orelse return .unset;
    if (m.unsupported(level)) return .null_;
    if (m.wire(level)) |s| return .{ .str = s };
    return .unset;
}

/// pi `map?.[level] ?? level`.
fn mappedOrLevel(map: ?models_json.ThinkingLevelMap, level: []const u8) []const u8 {
    return switch (mappedOf(map, level)) {
        .str => |s| s,
        else => level,
    };
}

/// pi `resolveAzureConfig` and the compat/level/sampling resolution of a `Spec`.
pub fn resolve(a: Allocator, spec: Spec, options: Options) ResolveError!Wire {
    const cfg = try azure_config.resolveConfig(a, options.configOptions(spec));
    errdefer a.free(cfg.base_url);
    const model = try azure_config.resolveDeploymentName(a, spec.id, options.configOptions(spec));
    errdefer a.free(model);

    // pi's defaults for this api, then the model's explicit settings.
    var compat: Compat = .{};
    if (try compatBool(spec.compat, "supportsStrictMode")) |v| compat.supports_strict_mode = v;
    if (try compatBool(spec.compat, "supportsDeveloperRole")) |v| compat.supports_developer_role = v;
    if (try compatBool(spec.compat, "supportsMidConvoSystemMessages")) |v| compat.supports_mid_convo_system_messages = v;
    // The tool-history flags are read by pi's planner, not by a request pz can produce: pz
    // declares its tools once, on the leading system message (see the module note). A
    // non-boolean value is still a file pz cannot honour.
    if (try compatBool(spec.compat, "supportsAdditionalTools")) |_| {}
    if (try compatBool(spec.compat, "supportsToolSearch")) |_| {}
    if (try compatBool(spec.compat, "supportsOpenAIGrammarTools")) |_| {}

    const sampling = try a.alloc(Sampling, spec.sampling_params.len);
    var initialized: usize = 0;
    errdefer {
        for (sampling[0..initialized]) |sample| sample.deinit(a);
        a.free(sampling);
    }
    for (spec.sampling_params, sampling) |p, *slot| {
        // Publish the key before serializing: a value failure must reclaim it.
        slot.* = .{ .key = try a.dupe(u8, p.key), .raw = "" };
        initialized += 1;
        slot.raw = try compatJson(a, p.value);
    }

    var level_count: usize = 0;
    for (spec.sampling_by_level) |l| level_count += l.params.len;
    const sampling_levels = try a.alloc(LevelSampling, level_count);
    var level_init: usize = 0;
    errdefer {
        for (sampling_levels[0..level_init]) |sample| sample.deinit(a);
        a.free(sampling_levels);
    }
    for (spec.sampling_by_level) |l| {
        const idx = levelIndex(l.level);
        for (l.params) |p| {
            const slot = &sampling_levels[level_init];
            slot.* = .{ .level = idx, .s = .{ .key = try a.dupe(u8, p.key), .raw = "" } };
            level_init += 1;
            slot.s.raw = try compatJson(a, p.value);
        }
    }

    const api = try a.dupe(u8, responses_api);
    errdefer a.free(api);
    const provider = try a.dupe(u8, spec.provider);
    errdefer a.free(provider);
    const id = try a.dupe(u8, spec.id);
    errdefer a.free(id);
    const levels: ?models_json.ThinkingLevelMap = if (spec.thinking_level_map) |m| try copyLevels(a, m) else null;
    errdefer if (levels) |l| freeLevels(a, l);
    // `options?.reasoningSummary ? ...`: an empty summary is JavaScript-falsy, so it means "none".
    const reasoning_summary: ?[]const u8 = if (options.reasoning_summary) |s|
        (if (s.len == 0) null else try a.dupe(u8, s))
    else
        null;
    errdefer if (reasoning_summary) |s| a.free(s);
    const api_version = try a.dupe(u8, cfg.api_version);
    errdefer a.free(api_version);
    const tool_choice: ?[]const u8 = if (options.tool_choice) |s| try a.dupe(u8, s) else null;

    return .{
        .api = api,
        .provider = provider,
        .id = id,
        .model = model,
        .base_url = cfg.base_url,
        .api_version = api_version,
        .reasoning = spec.reasoning,
        .image_input = spec.image_input,
        .context_window = spec.context_window,
        .max_tokens = spec.max_tokens,
        .levels = levels,
        .compat = compat,
        .reasoning_summary = reasoning_summary,
        .tool_choice = tool_choice,
        .sampling = sampling,
        .sampling_levels = sampling_levels,
    };
}

/// `POST <baseUrl>/responses`: the v1 surface's Responses route. pi's SDK appends the same
/// route to the same base URL.
pub fn endpoint(a: Allocator, wire: *const Wire) Allocator.Error![]u8 {
    return std.fmt.allocPrint(a, "{s}/responses", .{wire.base_url});
}

// ---- thinking level -------------------------------------------------------------------------------

const level_names = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };

fn levelIndex(level: []const u8) usize {
    for (level_names, 0..) |name, i| {
        if (eq(name, level)) return i;
    }
    return 0;
}

/// The level a request asks for, in pi's vocabulary. pi's `streamSimple` clamps the *level*
/// (not its absence), so `off` is requested like every other level; pz's `adaptive` is
/// pi-coding-agent's default level, `medium`.
fn requestedLevel(opts: providers.Opts) []const u8 {
    return switch (opts.thinking) {
        .off => "off",
        .adaptive => "medium",
        .budget => switch (opts.thinking_budget) {
            1024 => "minimal",
            4096 => "low",
            10240 => "medium",
            32768 => "high",
            65536 => "xhigh",
            131072 => "max",
            else => |budget| if (budget <= 1024) "minimal" else if (budget <= 4096) "low" else if (budget <= 16384) "medium" else "high",
        },
    };
}

/// pi `getSupportedThinkingLevels(model).includes(level)`.
fn levelSupported(reasoning: bool, levels: ?models_json.ThinkingLevelMap, idx: usize) bool {
    if (!reasoning) return idx == 0;
    const m = mappedOf(levels, level_names[idx]);
    if (m == .null_) return false;
    if (idx >= 5) return m == .str;
    return true;
}

/// pi `clampThinkingLevel(model, level)`.
fn clampLevel(wire: *const Wire, requested: []const u8) []const u8 {
    const want = levelIndex(requested);
    if (levelSupported(wire.reasoning, wire.levels, want)) return level_names[want];
    var i = want;
    while (i < level_names.len) : (i += 1) {
        if (levelSupported(wire.reasoning, wire.levels, i)) return level_names[i];
    }
    i = want;
    while (i > 0) {
        i -= 1;
        if (levelSupported(wire.reasoning, wire.levels, i)) return level_names[i];
    }
    return "off";
}

/// pi's `streamSimple` and `buildParams` reasoning rule.
const Effort = struct {
    /// `options.reasoningEffort`: null when thinking is off after the clamp.
    level: ?[]const u8,
    /// `reasoningEffort ?? (reasoningSummary ? "medium" : undefined)`.
    body: ?[]const u8,
};

fn effortOf(wire: *const Wire, opts: providers.Opts) Effort {
    const clamped = clampLevel(wire, requestedLevel(opts));
    const level: ?[]const u8 = if (eq(clamped, "off")) null else clamped;
    const body: ?[]const u8 = if (level) |l|
        l
    else if (wire.reasoning_summary != null)
        "medium"
    else
        null;
    return .{ .level = level, .body = body };
}

/// pi `model.thinkingLevelMap?.off !== null`: a map that names `off` as unsupported turns the
/// off branch off entirely.
fn offUnsupported(levels: ?models_json.ThinkingLevelMap) bool {
    return switch (mappedOf(levels, "off")) {
        .null_ => true,
        else => false,
    };
}

// ---- pi messages ---------------------------------------------------------------------------------

const Block = union(enum) {
    text: []const u8,
    call: providers.ToolCall,
};

const Assistant = struct {
    blocks: std.ArrayListUnmanaged(Block) = .empty,
    /// The streamed chunks of the text block being read; `closeText` makes them one block.
    open: std.ArrayListUnmanaged([]const u8) = .empty,
    turn: u32 = 0,

    /// A streamed text arrives as many pz messages; they are one pi text block.
    fn closeText(self: *Assistant, a: Allocator) Allocator.Error!void {
        if (self.open.items.len == 0) return;
        const joined = if (self.open.items.len == 1) self.open.items[0] else try std.mem.concat(a, u8, self.open.items);
        try self.blocks.append(a, .{ .text = joined });
        self.open.clearRetainingCapacity();
    }
};

const Item = union(enum) {
    system: providers.Msg,
    user: providers.Msg,
    assistant: Assistant,
    tool: providers.ToolResult,
};

/// The assistant item a message with this turn number continues, if any: the last assistant
/// item, looking back over the tool results of the same turn and never past a user turn.
fn findTurn(items: []const Item, turn: u32) ?usize {
    var i = items.len;
    while (i > 0) {
        i -= 1;
        switch (items[i]) {
            .tool => continue,
            .user, .system => return null,
            .assistant => |as| {
                if (turn != 0) return if (as.turn == turn) i else null;
                return if (as.turn == 0 and i == items.len - 1) i else null;
            },
        }
    }
    return null;
}

/// pi `normalizeContext`: the system prompt and the tool set are the leading system message's.
///
/// pz's loop keeps the prompt in the leading `.system` message and the tools on the request,
/// so the tools the request declares are folded in here, the way pi's agent loop folds
/// `Context.tools` before the api writer runs.
fn normalizeContext(a: Allocator, req: providers.Request) Allocator.Error!transcript.Context {
    const msgs = try a.alloc(providers.Msg, req.msgs.len + 1);
    for (req.msgs, msgs[0..req.msgs.len]) |msg, *dst| dst.* = msg;
    var count = req.msgs.len;
    if (transcript.getInitialSystemMessage(req.msgs)) |lead| {
        if (lead.tools_added.len == 0 and req.tools.len > 0) {
            msgs[0] = lead;
            msgs[0].tools_added = req.tools;
        }
    } else if (req.tools.len > 0) {
        // pi `createInitialSystemMessage`: no prompt, only tools.
        var i = count;
        while (i > 0) : (i -= 1) msgs[i] = msgs[i - 1];
        msgs[0] = .{ .role = .system, .parts = &.{}, .tools_added = req.tools, .timestamp_ms = 0 };
        count += 1;
    }
    return .{ .msgs = msgs[0..count] };
}

/// Group pz's one-message-per-chunk history into the pi messages the Responses input needs.
fn group(a: Allocator, msgs: []const providers.Msg) Allocator.Error![]const Item {
    var items: std.ArrayListUnmanaged(Item) = .empty;
    for (msgs) |msg| switch (msg.role) {
        .system => try items.append(a, .{ .system = msg }),
        .user => try items.append(a, .{ .user = msg }),
        .assistant => {
            const at = findTurn(items.items, msg.turn) orelse blk: {
                try items.append(a, .{ .assistant = .{ .turn = msg.turn } });
                break :blk items.items.len - 1;
            };
            const as = &items.items[at].assistant;
            if (msg.pi_assistant) |snapshot| {
                try as.closeText(a);
                as.blocks.clearRetainingCapacity();
                for (snapshot.content) |block| try as.blocks.append(a, switch (block) {
                    .text => |t| .{ .text = t },
                    // A thinking block replays only as a pi reasoning item, which pz's
                    // signatures do not carry (see the module note).
                    .thinking => continue,
                    .tool_call => |t| .{ .call = t.call },
                });
            } else {
                // Separate text parts of one message are separate pi blocks; the chunks of one
                // streamed text are one.
                var text_in_msg = false;
                for (msg.parts) |part| switch (part) {
                    .text => |t| {
                        if (text_in_msg) try as.closeText(a);
                        text_in_msg = true;
                        try as.open.append(a, t);
                    },
                    .tool_call => |tc| {
                        try as.closeText(a);
                        text_in_msg = false;
                        try as.blocks.append(a, .{ .call = tc });
                    },
                    else => {},
                };
            }
        },
        .tool => for (msg.parts) |part| switch (part) {
            .tool_result => |r| try items.append(a, .{ .tool = r }),
            else => {},
        },
    };
    for (items.items) |*item| switch (item.*) {
        .assistant => |*as| try as.closeText(a),
        else => {},
    };
    return items.toOwnedSlice(a);
}

// ---- request ---------------------------------------------------------------------------------------

/// The first 64 code points of the session id (pi `clampOpenAIPromptCacheKey`).
fn clampCacheKey(key: []const u8) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < key.len) {
        if (count == 64) return key[0..i];
        const len = std.unicode.utf8ByteSequenceLength(key[i]) catch 1;
        i += @min(len, key.len - i);
        count += 1;
    }
    return key;
}

/// pi `getJsonSchemaToolParameters(tool, false)`: the plain schema, with Pi's empty-schema
/// default. The strict rewrite is `constrained_sampling.parameters`, which this writer runs
/// per tool before calling here.
fn schemaText(tool: providers.Tool) []const u8 {
    if (jstext.trim(tool.schema).len == 0) return "{\"type\":\"object\",\"properties\":{}}";
    return tool.schema;
}

/// pi `JSON.stringify(toolCall.arguments)`: the parsed arguments echoed, not the raw text.
fn callArgs(a: Allocator, call: providers.ToolCall) Error![]const u8 {
    if (call.pi_args) |value| return pj.stringify(a, value, .{ .max_depth = 128 });
    if (jstext.trim(call.args).len == 0) return "{}";
    return pi_args.echo(a, call.args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return call.args,
    };
}

/// `toolCallId.split("|")[0]`: the api's call id, without a replayed Responses item id.
fn callId(id: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, id, '|')) |i| return id[0..i];
    return id;
}

/// pi `max(clampMaxTokensToContext(...), 16)`; the room left in the context bounds the reply.
fn outputTokens(a: Allocator, req: providers.Request, wire: *const Wire) Error!u64 {
    const base: u64 = req.opts.max_out orelse wire.max_tokens;
    var limit: u64 = undefined;
    if (wire.context_window == 0) {
        limit = @max(1, base);
    } else {
        const used = try pi_wire.estimateContextTokens(a, req);
        const room: i128 = @as(i128, wire.context_window) - @as(i128, used) - context_safety_tokens;
        limit = @intCast(@min(@as(i128, base), @max(1, room)));
    }
    return @max(limit, min_output_tokens);
}

const Field = struct { key: []const u8, raw: []const u8 };

/// An ordered object: pi's `params` keeps its insertion order and its `JSON.stringify` is the
/// body, so the keys are written in the order the port assigns them.
const Fields = struct {
    a: Allocator,
    list: std.ArrayListUnmanaged(Field) = .empty,

    /// `Object.assign(field, value)`: a repeated key replaces the value where it already sits,
    /// the way pi's sampling params override a named request field.
    fn put(self: *Fields, key: []const u8, raw: []const u8) IError!void {
        for (self.list.items) |*field| {
            if (eq(field.key, key)) {
                field.raw = raw;
                return;
            }
        }
        try self.list.append(self.a, .{ .key = key, .raw = raw });
    }

    fn putString(self: *Fields, key: []const u8, s: []const u8) IError!void {
        var out: Writer.Allocating = .init(self.a);
        try writeJsonString(&out.writer, self.a, s);
        try self.put(key, out.written());
    }

    fn putUnsigned(self: *Fields, key: []const u8, n: u64) IError!void {
        try self.put(key, try std.fmt.allocPrint(self.a, "{d}", .{n}));
    }

    /// A sampling option pz holds as f32 (`--temperature 0.6`): the JS number is the shortest
    /// decimal that reads back as that f32, not the f32's exact binary value.
    fn putSingle(self: *Fields, key: []const u8, f: f32) IError!void {
        var buf: [64]u8 = undefined;
        const text_value = std.fmt.bufPrint(&buf, "{d}", .{f}) catch return error.UnknownSamplingParam;
        const value = std.fmt.parseFloat(f64, text_value) catch return error.UnknownSamplingParam;
        var num_buf: [64]u8 = undefined;
        try self.put(key, try self.a.dupe(u8, jstext.numberText(&num_buf, value) catch return error.UnknownSamplingParam));
    }
};

/// A JSON string with pi's `sanitizeSurrogates` in front: a lone surrogate becomes U+FFFD
/// instead of an invalid byte on the wire.
fn writeJsonString(w: *Writer, a: Allocator, s: []const u8) IError!void {
    try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, s));
}

/// The request body pi-ai 1.4.0 writes for this request.
pub fn writeBody(alloc: Allocator, req: providers.Request, wire: *const Wire) Error![]u8 {
    return writeBodyInner(alloc, req, wire) catch |err| narrow(err);
}

fn writeBodyInner(alloc: Allocator, req: providers.Request, wire: *const Wire) IError![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    // pi `resolveTranscript`: without mid-conversation system messages every later one is
    // folded into the leading prompt.
    const normalized = try normalizeContext(a, req);
    const ctx = try transcript.resolveTranscript(a, normalized, wire.compat.supports_mid_convo_system_messages);
    // pi `getResponsesToolSupport`: pz never emits a tool change, so the request's tool list
    // is the current tool set in pi's `"none"` mode.
    const tools = try transcript.resolveTranscriptTools(a, ctx.msgs, .none);
    var f: Fields = .{ .a = alloc };

    try f.putString("model", wire.model);

    var input: Writer.Allocating = .init(a);
    try writeInput(a, &input.writer, wire, ctx.msgs);
    try f.put("input", input.written());

    try f.put("stream", "true");
    if (req.session_id) |sid| try f.putString("prompt_cache_key", clampCacheKey(sid));
    try f.put("store", "false");
    try f.putUnsigned("max_output_tokens", try outputTokens(a, req, wire));
    if (req.opts.temp) |t| try f.putSingle("temperature", t);

    if (tools.request_tools.len > 0) {
        var list: Writer.Allocating = .init(a);
        try writeTools(&list.writer, a, tools.request_tools, wire);
        try f.put("tools", list.written());
    }
    if (wire.tool_choice) |choice| try f.put("tool_choice", choice);

    // pi: `reasoningEffort ?? (reasoningSummary ? "medium" : undefined)`, and the model's map is
    // only consulted for a level the request named itself.
    const effort = effortOf(wire, req.opts);
    if (wire.reasoning) {
        if (effort.body) |body| {
            var reasoning: Writer.Allocating = .init(a);
            try reasoning.writer.writeAll("{\"effort\":");
            const wire_effort = if (effort.level != null) mappedOrLevel(wire.levels, body) else body;
            try writeJsonString(&reasoning.writer, a, wire_effort);
            try reasoning.writer.writeAll(",\"summary\":");
            try writeJsonString(&reasoning.writer, a, wire.reasoning_summary orelse "auto");
            try reasoning.writer.writeByte('}');
            try f.put("reasoning", reasoning.written());
            try f.put("include", "[\"reasoning.encrypted_content\"]");
        } else if (!offUnsupported(wire.levels)) {
            const off_effort: []const u8 = switch (mappedOf(wire.levels, "off")) {
                .str => |s| s,
                else => "none",
            };
            var reasoning: Writer.Allocating = .init(a);
            try reasoning.writer.writeAll("{\"effort\":");
            try writeJsonString(&reasoning.writer, a, off_effort);
            try reasoning.writer.writeByte('}');
            try f.put("reasoning", reasoning.written());
        }
    }

    // pi `resolveSamplingParams(model, reasoningEffort ?? "off", options.samplingParams)`,
    // assigned last so the model's and the level's values override the named fields.
    for (wire.sampling) |sample| try f.put(sample.key, sample.raw);
    const level_name = effort.body orelse "off";
    const clamped_level = levelIndex(clampLevel(wire, level_name));
    for (wire.sampling_levels) |sample| {
        if (sample.level == clamped_level) try f.put(sample.s.key, sample.s.raw);
    }

    var body: Writer.Allocating = .init(alloc);
    errdefer body.deinit();
    try body.writer.writeByte('{');
    for (f.list.items, 0..) |field, i| {
        if (i != 0) try body.writer.writeByte(',');
        try writeJsonString(&body.writer, a, field.key);
        try body.writer.writeByte(':');
        try body.writer.writeAll(field.raw);
    }
    try body.writer.writeByte('}');
    return body.toOwnedSlice();
}

/// pi `convertResponsesMessages`: the `input` items, in transcript order.
fn writeInput(a: Allocator, w: *Writer, wire: *const Wire, msgs: []const providers.Msg) IError!void {
    const items = try group(a, msgs);
    // pi: a reasoning model with the developer role gets `developer`, everything else `system`.
    const instruction_role: []const u8 = if (wire.reasoning and wire.compat.supports_developer_role) "developer" else "system";

    try w.writeByte('[');
    var first = true;
    var msg_index: usize = 0;
    var leading = true;
    for (items) |item| {
        switch (item) {
            .system => |msg| {
                const body = if (leading)
                    try text.getSystemMessageText(a, msg)
                else
                    try text.renderSystemMessageUpdate(a, msg);
                if (body.len > 0) {
                    if (!first) try w.writeByte(',');
                    first = false;
                    try w.writeAll("{\"role\":");
                    try writeJsonString(w, a, instruction_role);
                    try w.writeAll(",\"content\":");
                    try writeJsonString(w, a, body);
                    try w.writeByte('}');
                }
            },
            .user => |msg| {
                var parts: usize = 0;
                for (msg.parts) |part| switch (part) {
                    .text, .image => parts += 1,
                    else => {},
                };
                if (parts > 0) {
                    if (!first) try w.writeByte(',');
                    first = false;
                    try writeUser(w, a, msg);
                }
            },
            .assistant => |as| {
                if (as.blocks.items.len > 0) {
                    try writeAssistant(w, a, as, msg_index, &first);
                }
            },
            .tool => |result| {
                if (!first) try w.writeByte(',');
                first = false;
                try writeToolResult(w, a, wire, result);
            },
        }
        if (!leading) msg_index += 1;
        leading = false;
    }
    try w.writeByte(']');
}

fn writeUser(w: *Writer, a: Allocator, msg: providers.Msg) IError!void {
    try w.writeAll("{\"role\":\"user\",\"content\":[");
    var first = true;
    for (msg.parts) |part| switch (part) {
        .text => |t| {
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeAll("{\"type\":\"input_text\",\"text\":");
            try writeJsonString(w, a, t);
            try w.writeByte('}');
        },
        .image => |img| {
            if (img.data.len == 0) return error.InvalidImagePart;
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeAll("{\"type\":\"input_image\",\"detail\":\"auto\",\"image_url\":");
            var url: Writer.Allocating = .init(a);
            try url.writer.print("data:{s};base64,", .{img.mime_type});
            try url.writer.writeAll(img.data);
            try writeJsonString(w, a, url.written());
            try w.writeByte('}');
        },
        else => {},
    };
    try w.writeAll("]}");
}

/// One assistant turn becomes one `message` item per text block and one `function_call` item
/// per tool call, in creation order; `first` tracks the separator across all of them.
fn writeAssistant(w: *Writer, a: Allocator, as: Assistant, msg_index: usize, first: *bool) IError!void {
    var block_index: usize = 0;
    for (as.blocks.items) |block| switch (block) {
        .text => |t| {
            if (!first.*) try w.writeByte(',');
            first.* = false;
            try w.writeAll("{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":");
            try writeJsonString(w, a, t);
            try w.writeAll(",\"annotations\":[]}],\"status\":\"completed\",\"id\":");
            var buf: [64]u8 = undefined;
            const id = if (block_index == 0)
                std.fmt.bufPrint(&buf, "msg_pi_{d}", .{msg_index}) catch return error.OutOfMemory
            else
                std.fmt.bufPrint(&buf, "msg_pi_{d}_{d}", .{ msg_index, block_index }) catch return error.OutOfMemory;
            try writeJsonString(w, a, id);
            try w.writeByte('}');
            block_index += 1;
        },
        .call => |call| {
            if (!first.*) try w.writeByte(',');
            first.* = false;
            try w.writeAll("{\"type\":\"function_call\",\"call_id\":");
            try writeJsonString(w, a, callId(call.id));
            try w.writeAll(",\"name\":");
            try writeJsonString(w, a, call.name);
            try w.writeAll(",\"arguments\":");
            try writeJsonString(w, a, try callArgs(a, call));
            try w.writeByte('}');
        },
    };
}

/// pi `convertToolResultOutput`: the text, or `(see attached image)` / `(no tool output)`, or
/// a part list when the model takes images.
fn writeToolResult(w: *Writer, a: Allocator, wire: *const Wire, result: providers.ToolResult) IError!void {
    try w.writeAll("{\"type\":\"function_call_output\",\"call_id\":");
    try writeJsonString(w, a, callId(result.id));
    try w.writeAll(",\"output\":");
    const has_text = jstext.trim(result.output).len > 0;
    const images = result.images;
    if (images.len == 0 or !wire.image_input) {
        const out: []const u8 = if (has_text)
            result.output
        else if (images.len > 0)
            "(see attached image)"
        else
            "(no tool output)";
        try writeJsonString(w, a, out);
    } else {
        try w.writeByte('[');
        var first = true;
        if (has_text) {
            first = false;
            try w.writeAll("{\"type\":\"input_text\",\"text\":");
            try writeJsonString(w, a, result.output);
            try w.writeByte('}');
        }
        for (images) |img| {
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeAll("{\"type\":\"input_image\",\"detail\":\"auto\",\"image_url\":");
            var url: Writer.Allocating = .init(a);
            try url.writer.print("data:{s};base64,", .{img.mime_type});
            try url.writer.writeAll(img.data);
            try writeJsonString(w, a, url.written());
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }
    try w.writeByte('}');
}

/// pi `convertResponsesTools` (`openai-responses-shared.js:337-372`) as
/// `azure-openai-responses.js` calls it: `type`, `name`, `description`, `parameters`, and
/// `strict` when the endpoint supports it (Azure's default). A tool that declares
/// constrained sampling sends the strict schema and `strict: true`; every other tool keeps
/// its schema and sends `strict: false`.
fn writeTools(w: *Writer, a: Allocator, tools: []const providers.Tool, wire: *const Wire) IError!void {
    try w.writeByte('[');
    for (tools, 0..) |tool, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"type\":\"function\",\"name\":");
        try writeJsonString(w, a, tool.name);
        try w.writeAll(",\"description\":");
        try writeJsonString(w, a, tool.desc);
        try w.writeAll(",\"parameters\":");
        const resolved = try cs.parameters(a, tool.constrained_sampling, tool.schema, wire.compat.supports_strict_mode, null);
        if (resolved.strict) {
            try w.writeAll(resolved.parameters);
        } else {
            try w.writeAll(schemaText(tool));
        }
        if (wire.compat.supports_strict_mode) try w.writeAll(if (resolved.strict) ",\"strict\":true" else ",\"strict\":false");
        try w.writeByte('}');
    }
    try w.writeByte(']');
}
