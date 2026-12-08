//! pi-ai 1.4.0 `openai-completions` request, for a Pi profile run.
//!
//! A port of `dist/api/openai-completions.js` (`detectCompat`, `getCompat`, `buildParams`,
//! `convertMessages`, `convertTools`, `createClient`'s session-affinity block),
//! `dist/api/transform-messages.js`, `dist/api/simple-options.js` (`clampMaxTokensToContext`,
//! `thinkingBudgetForLevel`), `dist/utils/estimate.js`, `dist/utils/text.js` and `clampThinkingLevel`
//! of `dist/models.js`, over pz's provider `Request`.
//!
//! pz stores one assistant turn as many messages: one per streamed text chunk, one per tool call, with
//! each tool result right after its call. pi-ai has one assistant message per turn with every tool call
//! in it, and the results after it. `group` rebuilds the pi-ai messages from the turn numbers the loop
//! writes (`Msg.turn`), and from adjacency when a message carries none.
//!
//! The model-visible bytes follow pi-ai: user text as `[{type:"text"}]` parts, `JSON.stringify` tool-call
//! arguments (`pi_args.echo`), `store: false`, `developer` for a reasoning model, the reply length
//! clamped to the context room. Key order of the body follows pi-ai too, though it is not model-visible.
//! pi 1.4.0 writes `strict` on a tool only when the model declares
//! `compat.supportsStrictMode` (the detected default is false for every provider), and keeps a later
//! system message in place as an update when the model declares
//! `compat.supportsMidConvoSystemMessages`. A tool that declares `constrainedSampling` (Pi's
//! `read`, `bash`, `powershell`, `edit` and `write`) sends the strict JSON schema and
//! `strict: true` when that compat flag is on (`constrained_sampling.zig`).
//!
//! Not modelled (see the CORE A2 report): response-only compat (`supportsFinishReason`), mid-conversation
//! tool additions (`compat.supportsMidConvoToolAdditions: true` is refused), tool-call id normalisation and
//! grammar tools. A compat value whose request shape pz cannot write is
//! `error.UnknownCompat`; a compat key pi-ai itself does not read is ignored, as pi-ai ignores it.
const std = @import("std");
const providers = @import("api.zig");
const models_json = @import("models_json.zig");
const identity_mod = @import("identity.zig");
const hc = @import("http_client.zig");
const envz = @import("../../env.zig");
const jstext = @import("../jstext.zig");
const laguna_sampling = @import("laguna_sampling.zig");
const pi_args = @import("../tools/pi_args.zig");
const cs = @import("constrained_sampling.zig");
const pj = @import("../pi_stream_json.zig");
const pi_text = @import("text.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Error = error{ UnknownCompat, UnknownSamplingParam, InvalidImagePart, InvalidLagunaTemperature, LagunaTraceFailed } || pj.StringifyError;

/// What the internal writers can return: an allocating writer fails with `WriteFailed` when it runs out
/// of memory, and the public functions report that as `OutOfMemory`.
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

/// pi's `contextWindow ?? 128000` and `maxTokens ?? 16384` for a model models.json does not size.
pub const default_context_window: u64 = 128000;
pub const default_max_tokens: u64 = 16384;

/// Tokens pi-ai always leaves free beyond its estimate (`CONTEXT_SAFETY_TOKENS`).
const context_safety_tokens: i64 = 4096;
/// pi-ai counts an image as this many characters (`ESTIMATED_IMAGE_CHARS`).
const image_chars: usize = 4800;
/// Tokens kept for the answer when a thinking budget shares the reply ceiling (`MIN_ANSWER_TOKENS`).
const min_answer_tokens: u64 = 1024;

const non_vision_user_placeholder = "(image omitted: model does not support images)";

// ---- model ---------------------------------------------------------------------------------------

/// What the app knows about the selected model. Everything is borrowed.
pub const Spec = struct {
    /// pi `model.api`; part of thinking replay identity, not the display API name.
    api: []const u8 = "openai-completions",
    /// pi `model.id`.
    id: []const u8 = "",
    /// pi `model.provider`: the models.json provider key.
    provider: []const u8 = "",
    /// pi `model.baseUrl`.
    base_url: []const u8 = "",
    reasoning: bool = false,
    image_input: bool = false,
    context_window: u64 = default_context_window,
    /// 0 sends no reply-length field.
    max_tokens: u64 = default_max_tokens,
    thinking_level_map: ?models_json.ThinkingLevelMap = null,
    /// The explicit `compat` settings of the model, provider and model merged (pi `mergeCompat`).
    compat: models_json.Compat = .{},
    /// pi `model.samplingParams`: assigned to the body last.
    sampling_params: []const models_json.SamplingParam = &.{},
    /// pi 1.4.0 `model.samplingParamsByThinkingLevel`: merged over `sampling_params` at the
    /// request's clamped level (`resolveSamplingParams`).
    sampling_by_level: []const models_json.LevelSamplingParams = &.{},
};

/// The `Spec` of a models.json target, with pi's defaults for what the file does not size
/// (`provider-composer.js` `modelFromJson`: `contextWindow ?? 128000`, `maxTokens ?? 16384`,
/// `input ?? ["text"]`). pz reads an absent size as 0, so 0 is the absent value here.
/// pi-ai 1.4.0 `PI_AI_VERSION` (`utils/version.js`).
pub const pi_version = identity_mod.pi_version;

/// pi-ai 1.4.0's client identity (`utils/identity.js`): the `User-Agent`
/// modes, the attribution headers, and the identity a Pi profile sends.
/// `identity.zig` is the module; it is re-exported here because the
/// chat-completions writer is the first place pz needed it.
pub const identity = identity_mod;
pub const Identity = identity_mod.Identity;
pub const UserAgentMode = identity_mod.UserAgentMode;
pub const Attribution = identity_mod.Attribution;

/// pi-ai 1.4.0 `formatUserAgent` for this build's identity: the detailed
/// `pi/<version> (<process.platform>; <runtime>; <process.arch>)` by default,
/// bare `pi` in short mode, and the caller's own string in custom mode.
pub fn userAgent(alloc: Allocator) Allocator.Error![]u8 {
    return identity_mod.formatUserAgent(alloc, .{});
}

pub fn userAgentFor(alloc: Allocator, ident: Identity) Allocator.Error![]u8 {
    return identity_mod.formatUserAgent(alloc, ident);
}

pub fn specFromTarget(provider_name: []const u8, model_id: []const u8, target: models_json.ModelTarget) Spec {
    var spec: Spec = .{
        .api = target.api.dialectId(),
        .id = model_id,
        .provider = provider_name,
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

// ---- session affinity ---------------------------------------------------------------------------

/// One request header pi's client adds for a session.
pub const SessionHeader = struct { name: []const u8, value: []const u8 };

/// pi 1.4.0 `createClient`'s session-affinity block: at most three headers, all carrying the
/// session id. Empty unless `compat.sendSessionAffinityHeaders` is set and a session exists.
pub const Affinity = struct {
    items: [3]SessionHeader = undefined,
    len: usize = 0,

    pub fn slice(self: *const Affinity) []const SessionHeader {
        return self.items[0..self.len];
    }
};

/// The affinity headers of `session_id`, in pi's order: `x-session-id` for the OpenRouter
/// format, else `session_id` (openai format only), `x-client-request-id`, `x-session-affinity`.
pub fn sessionAffinity(compat: Compat, session_id: ?[]const u8) Affinity {
    return affinityHeaders(compat.send_session_affinity_headers, compat.session_affinity_format, session_id);
}

/// The same block for a writer that holds the dial rather than a whole `Compat`: the native
/// writer's request takes its affinity facts from `cacheFacts`.
pub fn affinityHeaders(send: bool, format: AffinityFormat, session_id: ?[]const u8) Affinity {
    var out: Affinity = .{};
    const sid = session_id orelse return out;
    if (!send) return out;
    if (format == .openrouter) {
        out.items[0] = .{ .name = "x-session-id", .value = sid };
        out.len = 1;
        return out;
    }
    out.items[0] = .{ .name = "session_id", .value = sid };
    out.items[1] = .{ .name = "x-client-request-id", .value = sid };
    out.items[2] = .{ .name = "x-session-affinity", .value = sid };
    out.len = 3;
    return out;
}

/// Adds the affinity headers to a request's header list, replacing a declared header of the same
/// name: pi merges `model.headers` first and the affinity block after them.
pub fn applySessionAffinity(compat: Compat, session_id: ?[]const u8, hdrs: *std.ArrayListUnmanaged(std.http.Header), a: Allocator) Allocator.Error!void {
    return applyAffinity(compat.send_session_affinity_headers, compat.session_affinity_format, session_id, hdrs, a);
}

/// `applySessionAffinity` for a writer that holds the dial rather than a whole `Compat`.
pub fn applyAffinity(send: bool, format: AffinityFormat, session_id: ?[]const u8, hdrs: *std.ArrayListUnmanaged(std.http.Header), a: Allocator) Allocator.Error!void {
    const affinity = affinityHeaders(send, format, session_id);
    for (affinity.slice()) |h| {
        for (hdrs.items) |*existing| {
            if (!std.ascii.eqlIgnoreCase(existing.name, h.name)) continue;
            existing.value = h.value;
            break;
        } else {
            try hdrs.append(a, .{ .name = h.name, .value = h.value });
        }
    }
}

pub const Format = enum { openai, openrouter, deepseek, together, baseten, zai, qwen, chat_template, qwen_chat_template, string_thinking, ant_ling };

const format_names = std.StaticStringMap(Format).initComptime(.{
    .{ "openai", Format.openai },
    .{ "openrouter", Format.openrouter },
    .{ "deepseek", Format.deepseek },
    .{ "together", Format.together },
    .{ "baseten", Format.baseten },
    .{ "zai", Format.zai },
    .{ "qwen", Format.qwen },
    .{ "chat-template", Format.chat_template },
    .{ "qwen-chat-template", Format.qwen_chat_template },
    .{ "string-thinking", Format.string_thinking },
    .{ "ant-ling", Format.ant_ling },
});

/// One `chatTemplateKwargs` / `chatTemplateArgs` entry (pi `resolveChatTemplateKwargValue`).
const Template = struct {
    key: []const u8,
    kind: enum { literal, enabled, budget, effort },
    /// A literal entry: the JSON text of the value.
    literal: []const u8 = "",
    omit_when_off: bool = false,

    fn deinit(self: Template, a: Allocator) void {
        a.free(self.key);
        a.free(self.literal);
    }
};

/// pi's resolved `OpenAICompletionsCompat`, as far as pz writes it.
pub const Compat = struct {
    supports_store: bool,
    supports_developer_role: bool,
    supports_reasoning_effort: bool,
    supports_usage_in_streaming: bool,
    max_tokens_field: enum { max_tokens, max_completion_tokens },
    requires_tool_result_name: bool,
    requires_assistant_after_tool_result: bool,
    requires_thinking_as_text: bool,
    requires_reasoning_content: bool,
    format: Format,
    kwargs: []const Template,
    targs: []const Template,
    /// `compat.openRouterRouting` as JSON, when the model writes one.
    routing: ?[]const u8,
    /// pi 1.4.0 `compat.vercelGatewayRouting`: the `providerOptions` object the body carries
    /// (`{"gateway":{"only":[...],"order":[...]}}`), or null when pi writes none.
    provider_options: ?[]const u8,
    zai_tool_stream: bool,
    budget_field: ?[]const u8,
    supports_strict_mode: bool,
    cache_anthropic: bool,
    /// `compat.vllmPriority` as JSON.
    priority: ?[]const u8,
    /// pi 1.4.0 `sendSessionAffinityHeaders`: the request carries the session id in the
    /// affinity headers of `session_affinity_format`.
    send_session_affinity_headers: bool,
    /// pi 1.4.0 `sessionAffinityFormat`: `x-session-id`, or the OpenAI trio.
    session_affinity_format: AffinityFormat,
    /// pi 1.4.0 `supportsMidConvoSystemMessages`: later system messages stay in place.
    supports_mid_convo_system_messages: bool,
    /// pi 1.4.0 `supportsMidConvoToolAdditions`: pz cannot write it, so a model that asks
    /// for it is refused (`error.UnknownCompat`) instead of being sent a different request.
    supports_mid_convo_tool_additions: bool,
};

/// pi 1.4.0 `compat.sessionAffinityFormat`.
pub const AffinityFormat = enum { openrouter, openai };

/// The pi compat facts that decide caching and routing affinity, as pi's
/// `detectCompat` (plus the model's declared `compat`) resolves them.
///
/// A native run writes its own request for everything else, so these are the
/// fields where it takes pi's answer: the writer sends them only when pi would,
/// and the same value.
pub const CacheFacts = struct {
    /// pi `compat.supportsStore`: the body carries `"store": false`.
    store: bool,
    /// pi `compat.supportsUsageInStreaming`: the body carries
    /// `"stream_options": {"include_usage": true}`, which is how a streaming
    /// server reports a cache hit at all.
    usage_in_streaming: bool,
    /// pi `compat.sendSessionAffinityHeaders`: the request carries the session
    /// id in the affinity headers of `affinity`.
    send_affinity: bool,
    /// pi `compat.sessionAffinityFormat`.
    affinity: AffinityFormat,
    /// `model.baseUrl.includes("api.openai.com")`: the body carries
    /// `prompt_cache_key` with the clamped session id.
    prompt_cache_key: bool,
};

/// `detectCompat` over the model's declared `compat`, for the facts above.
///
/// Nothing is allocated: the answer is five booleans and a dial, copied into
/// the caller's config.
pub fn cacheFacts(spec: Spec) Error!CacheFacts {
    var compat = detect(spec);
    const c = spec.compat;
    if (try optBool(c, "supportsStore")) |v| compat.supports_store = v;
    if (try optBool(c, "supportsUsageInStreaming")) |v| compat.supports_usage_in_streaming = v;
    if (try optBool(c, "sendSessionAffinityHeaders")) |v| compat.send_session_affinity_headers = v;
    if (try optString(c, "sessionAffinityFormat")) |s| {
        compat.session_affinity_format = if (eq(s, "openrouter"))
            .openrouter
        else if (eq(s, "openai"))
            .openai
        else
            return error.UnknownCompat;
    }
    return .{
        .store = compat.supports_store,
        .usage_in_streaming = compat.supports_usage_in_streaming,
        .send_affinity = compat.send_session_affinity_headers,
        .affinity = compat.session_affinity_format,
        .prompt_cache_key = contains(spec.base_url, "api.openai.com"),
    };
}

/// The owned, resolved form of a `Spec`: compat merged over the detected defaults.
/// All allocations use resolve's supplied allocator. General-allocator owners
/// call deinit with that same allocator; arena owners may release their arena
/// instead. Shallow copies borrow the original owner's storage.
pub const Wire = struct {
    /// Owned target identity. Comparing just the model name can replay foreign signatures.
    api: []const u8,
    provider: []const u8,
    id: []const u8,
    reasoning: bool,
    image_input: bool,
    context_window: u64,
    max_tokens: u64,
    levels: ?models_json.ThinkingLevelMap,
    compat: Compat,
    /// `model.baseUrl.includes("api.openai.com")`: the request carries `prompt_cache_key`.
    openai_cache_key: bool,
    /// `samplingParams`: key and JSON value.
    sampling: []const Sampling,
    /// `samplingParamsByThinkingLevel`, flattened: level index into `level_names`, key and value.
    sampling_levels: []const LevelSampling,

    pub fn deinit(self: *Wire, a: Allocator) void {
        for (self.sampling_levels) |sample| sample.s.deinit(a);
        a.free(self.sampling_levels);
        a.free(self.api);
        a.free(self.provider);
        a.free(self.id);
        if (self.levels) |levels| freeLevels(a, levels);
        freeCompat(a, self.compat);
        for (self.sampling) |sample| sample.deinit(a);
        a.free(self.sampling);
        self.* = undefined;
    }
};

/// One `samplingParamsByThinkingLevel` entry: the level it applies at (an index
/// into `level_names`) and its key/value.
pub const LevelSampling = struct { level: usize, s: Sampling };

/// One resolved `samplingParams` entry: the key and its JSON text.
pub const Sampling = struct {
    key: []const u8,
    raw: []const u8,

    pub fn deinit(self: Sampling, a: Allocator) void {
        a.free(self.key);
        a.free(self.raw);
    }
};

/// A spec's resolved sampling params: pi `resolveSamplingParams` reads both lists
/// and assigns them to the body last.
pub const SamplingSet = struct {
    /// pi `model.samplingParams`, in file order.
    params: []const Sampling = &.{},
    /// pi `model.samplingParamsByThinkingLevel`, flattened.
    levels: []const LevelSampling = &.{},

    pub fn deinit(self: *SamplingSet, a: Allocator) void {
        for (self.levels) |sample| sample.s.deinit(a);
        a.free(self.levels);
        for (self.params) |sample| sample.deinit(a);
        a.free(self.params);
        self.* = undefined;
    }
};

/// pi `resolveSamplingParams`' inputs, resolved to JSON text: the model's
/// `samplingParams` and its `samplingParamsByThinkingLevel`, per clamped level.
///
/// A value whose shape pz cannot write is `error.UnknownSamplingParam`, never a
/// silently dropped setting.
pub fn resolveSampling(a: Allocator, spec: Spec) Error!SamplingSet {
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
        slot.raw = compatJson(a, p.value) catch |err| switch (err) {
            error.UnknownCompat => return error.UnknownSamplingParam,
            else => |e| return e,
        };
    }
    var level_count: usize = 0;
    for (spec.sampling_by_level) |l| level_count += l.params.len;
    const sampling_levels = try a.alloc(LevelSampling, level_count);
    var level_init: usize = 0;
    errdefer {
        for (sampling_levels[0..level_init]) |sample| sample.s.deinit(a);
        a.free(sampling_levels);
    }
    for (spec.sampling_by_level) |l| {
        const idx = levelIndex(l.level);
        for (l.params) |p| {
            const slot = &sampling_levels[level_init];
            slot.* = .{ .level = idx, .s = .{ .key = try a.dupe(u8, p.key), .raw = "" } };
            level_init += 1;
            slot.s.raw = compatJson(a, p.value) catch |err| switch (err) {
                error.UnknownCompat => return error.UnknownSamplingParam,
                else => |e| return e,
            };
        }
    }
    return .{ .params = sampling, .levels = sampling_levels };
}

fn freeTemplates(a: Allocator, list: []const Template) void {
    for (list) |template| template.deinit(a);
    a.free(list);
}

fn freeCompat(a: Allocator, compat: Compat) void {
    freeTemplates(a, compat.kwargs);
    freeTemplates(a, compat.targs);
    if (compat.routing) |s| a.free(s);
    if (compat.provider_options) |s| a.free(s);
    if (compat.budget_field) |s| a.free(s);
    if (compat.priority) |s| a.free(s);
}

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
            // Dupe before building the union literal. The literal is written
            // straight into the field and its tag lands before the payload
            // expression is finished, so a dupe that fails inside the
            // literal would leave the field tagged .value with an undefined
            // payload, and the rollback above would free that garbage slice.
            .value => |s| blk: {
                const owned = try a.dupe(u8, s);
                break :blk .{ .value = owned };
            },
            .unset => .unset,
            .unsupported => .unsupported,
        };
    }
    return out;
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// pi `detectCompat`: the compat a provider name and base URL imply.
fn detect(spec: Spec) Compat {
    const provider = spec.provider;
    const base = spec.base_url;
    const is_zai = eq(provider, "zai") or eq(provider, "zai-coding-cn") or contains(base, "api.z.ai") or contains(base, "open.bigmodel.cn");
    const is_together = eq(provider, "together") or contains(base, "api.together.ai") or contains(base, "api.together.xyz");
    const is_moonshot = eq(provider, "moonshotai") or eq(provider, "moonshotai-cn") or contains(base, "api.moonshot.");
    const is_openrouter = eq(provider, "openrouter") or contains(base, "openrouter.ai");
    const is_cf_workers = eq(provider, "cloudflare-workers-ai") or contains(base, "api.cloudflare.com");
    const is_cf_gateway = eq(provider, "cloudflare-ai-gateway") or contains(base, "gateway.ai.cloudflare.com");
    const is_nvidia = eq(provider, "nvidia") or contains(base, "integrate.api.nvidia.com");
    const is_ant_ling = eq(provider, "ant-ling") or contains(base, "api.ant-ling.com");
    const is_deepseek = eq(provider, "deepseek") or std.ascii.findIgnoreCase(base, "deepseek.com") != null;
    const is_grok = eq(provider, "xai") or contains(base, "api.x.ai");
    const non_standard = is_nvidia or eq(provider, "cerebras") or contains(base, "cerebras.ai") or is_grok or is_together or
        contains(base, "chutes.ai") or is_deepseek or is_zai or is_moonshot or eq(provider, "opencode") or contains(base, "opencode.ai") or
        is_cf_workers or is_cf_gateway or is_ant_ling;
    const use_max_tokens = contains(base, "chutes.ai") or is_deepseek or is_moonshot or is_cf_gateway or is_together or is_nvidia or is_ant_ling or is_zai;
    const or_developer_model = is_openrouter and (std.mem.startsWith(u8, spec.id, "anthropic/") or std.mem.startsWith(u8, spec.id, "openai/"));
    return .{
        .supports_store = !non_standard,
        .supports_developer_role = or_developer_model or (!non_standard and !is_openrouter),
        .supports_reasoning_effort = !is_grok and !is_zai and !is_moonshot and !is_together and !is_cf_gateway and !is_nvidia and !is_ant_ling,
        .supports_usage_in_streaming = true,
        .max_tokens_field = if (use_max_tokens) .max_tokens else .max_completion_tokens,
        .requires_tool_result_name = false,
        .requires_assistant_after_tool_result = false,
        .requires_thinking_as_text = false,
        .requires_reasoning_content = is_deepseek,
        .format = if (is_deepseek) .deepseek else if (is_zai) .zai else if (is_together) .together else if (is_ant_ling) .ant_ling else if (is_openrouter) .openrouter else .openai,
        .kwargs = &.{},
        .targs = &.{},
        .routing = null,
        .provider_options = null,
        .zai_tool_stream = false,
        .budget_field = null,
        // pi 1.4.0 `detectCompat`: strict JSON-schema tool support is not implied by the
        // OpenAI dialect; only an explicit `compat.supportsStrictMode` turns it on.
        .supports_strict_mode = false,
        .cache_anthropic = eq(provider, "openrouter") and std.mem.startsWith(u8, spec.id, "anthropic/"),
        .priority = null,
        .send_session_affinity_headers = is_openrouter,
        .session_affinity_format = if (is_openrouter) .openrouter else .openai,
        .supports_mid_convo_system_messages = false,
        .supports_mid_convo_tool_additions = false,
    };
}

/// A present, non-null compat value (pi `??` treats null like absent).
fn present(c: models_json.Compat, key: []const u8) ?models_json.CompatValue {
    const v = c.get(key) orelse return null;
    return if (v == .null) null else v;
}

fn optBool(c: models_json.Compat, key: []const u8) error{UnknownCompat}!?bool {
    const v = present(c, key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => error.UnknownCompat,
    };
}

fn optString(c: models_json.Compat, key: []const u8) error{UnknownCompat}!?[]const u8 {
    const v = present(c, key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => error.UnknownCompat,
    };
}

/// JSON text of a compat value pi honours, in pi's own spelling.
fn compatJson(a: Allocator, v: models_json.CompatValue) Error![]const u8 {
    var out: Writer.Allocating = .init(a);
    errdefer out.deinit();
    writeCompatJson(&out.writer, v) catch |err| return narrow(err);
    return out.toOwnedSlice();
}

/// pi 1.4.0 `buildParams`: `providerOptions` for `compat.vercelGatewayRouting`,
/// `{"gateway":{"only":[...],"order":[...]}}` with only the keys pi writes.
fn gatewayOptions(a: Allocator, only: ?models_json.CompatValue, order: ?models_json.CompatValue) Error![]const u8 {
    var out: Writer.Allocating = .init(a);
    errdefer out.deinit();
    gatewayOptionsInto(&out.writer, only, order) catch |err| return narrow(err);
    return out.toOwnedSlice();
}

fn gatewayOptionsInto(w: *Writer, only: ?models_json.CompatValue, order: ?models_json.CompatValue) IError!void {
    try w.writeAll("{\"gateway\":{");
    var first = true;
    if (only) |value| {
        try w.writeAll("\"only\":");
        try writeCompatJson(w, value);
        first = false;
    }
    if (order) |value| {
        if (!first) try w.writeByte(',');
        try w.writeAll("\"order\":");
        try writeCompatJson(w, value);
    }
    try w.writeAll("}}");
}

fn writeCompatJson(w: *Writer, v: models_json.CompatValue) IError!void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| jstext.writeNumber(w, f) catch |err| switch (err) {
            error.InvalidValue, error.OutputLimit => return error.UnknownCompat,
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
        .other => return error.UnknownCompat,
    }
}

/// `if (value)` in pi's language: an array is truthy even when empty, and only
/// `null`, `false`, `0` and `""` are falsy.
fn truthy(v: ?models_json.CompatValue) bool {
    const value = v orelse return false;
    return switch (value) {
        .null => false,
        .bool => |b| b,
        .integer => |i| i != 0,
        .float => |f| f != 0 and !std.math.isNan(f),
        .string => |s| s.len != 0,
        .object, .array, .other => true,
    };
}

fn templates(a: Allocator, c: models_json.Compat, key: []const u8) Error![]const Template {
    const v = present(c, key) orelse return &.{};
    const entries = models_json.compatObject(v) orelse return error.UnknownCompat;
    const out = try a.alloc(Template, entries.len);
    var initialized: usize = 0;
    errdefer {
        for (out[0..initialized]) |template| template.deinit(a);
        a.free(out);
    }
    for (entries, out) |e, *slot| {
        slot.* = .{ .key = try a.dupe(u8, e.key), .kind = .literal };
        initialized += 1;
        switch (e.value) {
            .object => |inner| {
                slot.omit_when_off = truthy(models_json.compatEntry(inner, "omitWhenOff"));
                slot.kind = .effort;
                if (models_json.compatEntry(inner, "$var")) |var_value| switch (var_value) {
                    .string => |name| {
                        if (eq(name, "thinking.enabled")) slot.kind = .enabled;
                        if (eq(name, "thinking.budget")) slot.kind = .budget;
                    },
                    else => {},
                };
            },
            .other => return error.UnknownCompat,
            // pi's `ChatTemplateKwargValueSchema` is a string, number, bool, null or a
            // `$var` object; a list is not one, so a file that names one is not a file pi
            // would load.
            .array => return error.UnknownCompat,
            else => slot.literal = try compatJson(a, e.value),
        }
    }
    return out;
}

/// pi `getCompat`: the detected compat with the model's explicit `compat` keys over it.
pub fn resolve(a: Allocator, spec: Spec) Error!Wire {
    var compat = detect(spec);
    errdefer freeCompat(a, compat);
    const c = spec.compat;
    if (try optBool(c, "supportsStore")) |v| compat.supports_store = v;
    if (try optBool(c, "supportsDeveloperRole")) |v| compat.supports_developer_role = v;
    if (try optBool(c, "supportsReasoningEffort")) |v| compat.supports_reasoning_effort = v;
    if (try optBool(c, "supportsUsageInStreaming")) |v| compat.supports_usage_in_streaming = v;
    if (try optString(c, "maxTokensField")) |s| {
        compat.max_tokens_field = if (eq(s, "max_tokens")) .max_tokens else if (eq(s, "max_completion_tokens")) .max_completion_tokens else return error.UnknownCompat;
    }
    if (try optBool(c, "requiresToolResultName")) |v| compat.requires_tool_result_name = v;
    if (try optBool(c, "requiresAssistantAfterToolResult")) |v| compat.requires_assistant_after_tool_result = v;
    if (try optBool(c, "requiresThinkingAsText")) |v| compat.requires_thinking_as_text = v;
    if (try optBool(c, "requiresReasoningContentOnAssistantMessages")) |v| compat.requires_reasoning_content = v;
    if (try optString(c, "thinkingFormat")) |s| compat.format = format_names.get(s) orelse return error.UnknownCompat;
    compat.kwargs = try templates(a, c, "chatTemplateKwargs");
    compat.targs = try templates(a, c, "chatTemplateArgs");
    if (try optBool(c, "zaiToolStream")) |v| compat.zai_tool_stream = v;
    if (try optBool(c, "supportsStrictMode")) |v| compat.supports_strict_mode = v;
    if (try optBool(c, "sendSessionAffinityHeaders")) |v| compat.send_session_affinity_headers = v;
    if (try optString(c, "sessionAffinityFormat")) |s| {
        compat.session_affinity_format = if (eq(s, "openrouter"))
            .openrouter
        else if (eq(s, "openai"))
            .openai
        else
            return error.UnknownCompat;
    }
    if (try optBool(c, "supportsMidConvoSystemMessages")) |v| compat.supports_mid_convo_system_messages = v;
    if (try optBool(c, "supportsMidConvoToolAdditions")) |v| {
        // pi writes those as `{role:"system", tools:[...]}` messages and moves the request's
        // tool list into the transcript. pz's request carries the current tools separately,
        // so a model that asks for them is refused rather than sent a different request.
        if (v) return error.UnknownCompat;
        compat.supports_mid_convo_tool_additions = v;
    }
    if (try optString(c, "cacheControlFormat")) |s| {
        if (!eq(s, "anthropic")) return error.UnknownCompat;
        compat.cache_anthropic = true;
    }
    // pi 1.4.0 removed `deferredToolsMode`: the key is not read, so it is ignored like any unknown key.
    // pi 1.4.0 `buildParams`: `vercelGatewayRouting` writes `providerOptions.gateway` from its
    // `only`/`order` lists, and only those two keys. Written only when one of them is truthy;
    // an empty list is truthy in pi's language, so it is written too.
    if (present(c, "vercelGatewayRouting")) |v| {
        const entries = models_json.compatObject(v) orelse return error.UnknownCompat;
        const only = models_json.compatEntry(entries, "only");
        const order = models_json.compatEntry(entries, "order");
        if (truthy(only) or truthy(order)) {
            compat.provider_options = try gatewayOptions(a, only, order);
        }
    }
    if (present(c, "openRouterRouting")) |v| switch (v) {
        .bool => |b| if (b) return error.UnknownCompat,
        .object => compat.routing = try compatJson(a, v),
        else => return error.UnknownCompat,
    };
    if (try optString(c, "thinkingTokenBudgetField")) |s| {
        if (s.len != 0) compat.budget_field = try a.dupe(u8, s);
    }
    if (compat.budget_field == null) {
        if (try optBool(c, "supportsThinkingTokenBudget")) |v| {
            if (v) compat.budget_field = try a.dupe(u8, "thinking_token_budget");
        }
    }
    if (c.get("vllmPriority")) |v| switch (v) {
        .null, .integer, .float => compat.priority = try compatJson(a, v),
        else => return error.UnknownCompat,
    };

    var sampling_set = try resolveSampling(a, spec);
    errdefer sampling_set.deinit(a);
    const api = try a.dupe(u8, spec.api);
    errdefer a.free(api);
    const provider = try a.dupe(u8, spec.provider);
    errdefer a.free(provider);
    const id = try a.dupe(u8, spec.id);
    errdefer a.free(id);
    const levels: ?models_json.ThinkingLevelMap = if (spec.thinking_level_map) |m| try copyLevels(a, m) else null;
    return .{
        .api = api,
        .provider = provider,
        .id = id,
        .reasoning = spec.reasoning,
        .image_input = spec.image_input,
        .context_window = spec.context_window,
        .max_tokens = spec.max_tokens,
        .levels = levels,
        .compat = compat,
        .openai_cache_key = contains(spec.base_url, "api.openai.com"),
        .sampling = sampling_set.params,
        .sampling_levels = sampling_set.levels,
    };
}

// ---- thinking level -------------------------------------------------------------------------------

pub const level_names = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };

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

/// pi `getSupportedThinkingLevels(model).includes(level)`.
pub fn levelSupportedBy(reasoning: bool, levels: ?models_json.ThinkingLevelMap, idx: usize) bool {
    if (!reasoning) return idx == 0;
    const m = mappedOf(levels, level_names[idx]);
    if (m == .null_) return false;
    if (idx >= 5) return m == .str;
    return true;
}

/// The level name a request asks for: pz's budget back to the level, in pi's vocabulary. A level nobody
/// set (pz's `adaptive`) is Pi's default level, `medium` (`DEFAULT_THINKING_LEVEL` of pi-coding-agent);
/// the clamp then gives a model the nearest level it supports, or none.
pub fn requestedLevel(opts: providers.Opts) ?[]const u8 {
    return switch (opts.thinking) {
        .off => null,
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

/// pi `clampThinkingLevel`, then `off` becomes no level.
fn effectiveLevel(wire: *const Wire, opts: providers.Opts) ?[]const u8 {
    return clampLevel(wire.reasoning, wire.levels, opts);
}

/// pi `clampThinkingLevel`, then `off` becomes no level, over the model facts alone.
///
/// The chat-completions writer reads the level off its resolved wire; the
/// `openai-responses` writer (P-20) reads `model.reasoning` and
/// `model.thinkingLevelMap` directly, so the clamp is shared here instead of
/// duplicated per dialect.
pub fn clampLevel(reasoning: bool, levels: ?models_json.ThinkingLevelMap, opts: providers.Opts) ?[]const u8 {
    const requested = requestedLevel(opts) orelse return null;
    const chosen = clampLevelName(reasoning, levels, requested);
    return if (eq(chosen, "off")) null else chosen;
}

/// pi `clampThinkingLevel(model, level)` for a level name: the requested level
/// when the model supports it, else the nearest one it does, `off` included.
///
/// `resolveSamplingParams` looks its per-level sampling params up through this
/// clamp, with `off` as the floor, so the lookup and the request's level agree.
pub fn clampLevelName(reasoning: bool, levels: ?models_json.ThinkingLevelMap, requested: []const u8) []const u8 {
    const want = levelIndex(requested);
    var chosen: usize = 0;
    if (levelSupportedBy(reasoning, levels, want)) {
        chosen = want;
    } else {
        var found = false;
        var i = want;
        while (i < level_names.len) : (i += 1) {
            if (levelSupportedBy(reasoning, levels, i)) {
                chosen = i;
                found = true;
                break;
            }
        }
        if (!found) {
            i = want;
            while (i > 0) {
                i -= 1;
                if (levelSupportedBy(reasoning, levels, i)) {
                    chosen = i;
                    found = true;
                    break;
                }
            }
        }
        if (!found) {
            for (level_names, 0..) |_, k| {
                if (levelSupportedBy(reasoning, levels, k)) {
                    chosen = k;
                    break;
                }
            }
        }
    }
    return level_names[chosen];
}

/// Where `name` sits in `level_names`; a name pi does not know reads as `off`, as
/// pi's own `EXTENDED_THINKING_LEVELS.indexOf` miss does.
pub fn levelIndex(name: []const u8) usize {
    for (level_names, 0..) |level, i| {
        if (eq(level, name)) return i;
    }
    return 0;
}

/// pi `thinkingBudgetForLevel`: the default budgets, `xhigh` and `max` as `high`.
fn budgetForLevel(level: []const u8) u64 {
    if (eq(level, "minimal")) return 1024;
    if (eq(level, "low")) return 2048;
    if (eq(level, "medium")) return 8192;
    return 16384;
}

// ---- pi messages -------------------------------------------------------------------------------------

/// pi-ai `ToolCallContent` as the writer sees it.
pub const Call = struct {
    id: []const u8,
    name: []const u8,
    args: []const u8,
    live_args: ?pj.Value = null,
    thought_signature: ?[]const u8 = null,
};

/// pi-ai `ThinkingContent` as the writer sees it.
pub const Thinking = struct {
    text: []const u8,
    signature: ?[]const u8 = null,
    redacted: ?bool = null,
    /// Only old direct fixtures supply this flag; snapshots use their full identity.
    foreign: bool = false,
};

/// One block of a Pi assistant turn, in the order pi created it.
pub const Block = union(enum) {
    text: []const u8,
    thinking: Thinking,
    call: Call,
};

/// One part of a Pi user turn.
pub const UPart = union(enum) { text: []const u8, image: providers.ImagePart };

/// One Pi assistant turn: the blocks it streamed, in order.
pub const Assistant = struct {
    blocks: std.ArrayList(Block) = .empty,
    /// The streamed chunks of the text block being read; `closeText` makes them one block.
    open: std.ArrayList([]const u8) = .empty,
    usage: ?u64 = null,
    turn: u32 = 0,
    failed: bool = false,
    snapshot: ?*const providers.PiAssistant = null,

    /// A streamed text arrives as many pz messages; they are one pi text block.
    fn closeText(self: *Assistant, a: Allocator) Allocator.Error!void {
        if (self.open.items.len == 0) return;
        const text = if (self.open.items.len == 1) self.open.items[0] else try std.mem.concat(a, u8, self.open.items);
        try self.blocks.append(a, .{ .text = text });
        self.open.clearRetainingCapacity();
    }
};

/// One Pi tool result.
pub const ToolMsg = struct { id: []const u8, text: []const u8 };

/// One Pi message of a request, with the executor-only fields dropped.
pub const PMsg = union(enum) {
    /// A mid-conversation system message, already rendered as pi's update
    /// (`renderSystemMessageUpdate`); only a model with
    /// `supportsMidConvoSystemMessages` keeps them in place.
    system: []const u8,
    user: []const UPart,
    assistant: Assistant,
    tool: ToolMsg,
};

/// A request as Pi's writers see it: the joined system prompt and the messages.
pub const Grouped = struct {
    /// The leading system message (`getSystemMessageText`), or the replayed one when the
    /// provider does not accept mid-conversation system messages.
    system: ?[]const u8,
    items: []PMsg,
    /// Aligned with the grouped Pi messages, never serialized.
    at_ms: []?i64,
};

/// The assistant message a message with this turn number belongs to, if it continues one.
fn findTurn(items: []const PMsg, turn: u32) ?usize {
    var i = items.len;
    while (i > 0) {
        i -= 1;
        switch (items[i]) {
            .system, .tool => continue,
            .user => return null,
            .assistant => |as| {
                if (turn != 0) return if (as.turn == turn) i else null;
                return if (as.turn == 0 and i == items.len - 1) i else null;
            },
        }
    }
    return null;
}

fn addCount(comptime T: type, left: T, right: T) Error!T {
    return std.math.add(T, left, right) catch return error.LimitExceeded;
}

fn usageTokens(usage: providers.Usage) Error!u64 {
    // Pi calculateContextTokens prefers a nonzero native total. Components
    // are a fallback only, so their unused sum must not overflow first.
    if (usage.tot_tok != 0) return usage.tot_tok;
    return addCount(u64, try addCount(u64, try addCount(u64, usage.in_tok, usage.out_tok), usage.cache_read), usage.cache_write);
}

/// pi `convertMessages`: `resolveTranscript` first, then the first system message renders as
/// the whole prompt (`getSystemMessageText`) and every later one as an update
/// (`renderSystemMessageUpdate`). `mid_convo` selects the provider's transcript shape.
fn group(a: Allocator, req: providers.Request) Error!Grouped {
    return groupMode(a, req, false);
}

fn groupMode(a: Allocator, req: providers.Request, mid_convo: bool) Error!Grouped {
    var items: std.ArrayList(PMsg) = .empty;
    var times: std.ArrayList(?i64) = .empty;
    var system: ?[]const u8 = null;
    // pi `collapseSystemMessages`: without mid-conversation support every system message is
    // replayed into one leading message, and the later ones never reach the request.
    if (!mid_convo) system = try replayedSystemText(a, req.msgs);
    for (req.msgs, 0..) |msg, idx| switch (msg.role) {
        .system => {
            if (!mid_convo) continue;
            if (idx == 0) {
                system = try leadingSystemText(a, msg);
            } else {
                const update = try pi_text.renderSystemMessageUpdate(a, msg);
                if (update.len > 0) {
                    try items.append(a, .{ .system = update });
                    try times.append(a, msg.at_ms);
                }
            }
        },
        .user => {
            var parts: std.ArrayList(UPart) = .empty;
            for (msg.parts) |part| switch (part) {
                .text => |t| try parts.append(a, .{ .text = t }),
                .image => |img| {
                    if (img.data.len == 0) return error.InvalidImagePart;
                    try parts.append(a, .{ .image = img });
                },
                else => {},
            };
            try items.append(a, .{ .user = try parts.toOwnedSlice(a) });
            try times.append(a, msg.at_ms);
        },
        .assistant => {
            const at = findTurn(items.items, msg.turn) orelse blk: {
                try items.append(a, .{ .assistant = .{ .turn = msg.turn } });
                try times.append(a, msg.at_ms);
                break :blk items.items.len - 1;
            };
            const as = &items.items[at].assistant;
            if (msg.pi_assistant) |snapshot| {
                times.items[at] = msg.at_ms;
                // A whole-turn carrier replaces every legacy chunk of this turn, including chunks
                // encountered before it. Later legacy chunks must not duplicate the snapshot.
                as.snapshot = snapshot;
                as.blocks.clearRetainingCapacity();
                as.open.clearRetainingCapacity();
                as.failed = snapshot.stop_reason == .err or snapshot.stop_reason == .canceled;
                // Failed usage is not an anchor at all; do not evaluate even
                // its fallback arithmetic while retaining content for estimates.
                as.usage = if (as.failed) null else if (snapshot.usage) |u| try usageTokens(u) else null;
                for (snapshot.content) |block| try as.blocks.append(a, switch (block) {
                    .text => |t| .{ .text = t },
                    .thinking => |t| .{ .thinking = .{ .text = t.text, .signature = t.signature, .redacted = t.redacted } },
                    .tool_call => |t| .{ .call = .{
                        .id = t.call.id,
                        .name = t.call.name,
                        .args = t.call.args,
                        .live_args = t.call.pi_args,
                        .thought_signature = t.thought_signature,
                    } },
                });
            } else if (as.snapshot == null) {
                as.failed = as.failed or msg.failed;
                if (msg.usage_tokens) |u| as.usage = u;
                if (msg.thinking.len > 0) try as.closeText(a);
                for (msg.thinking) |t| try as.blocks.append(a, .{ .thinking = .{
                    .text = t.text, .signature = t.signature, .foreign = t.foreign,
                } });
                // Separate text parts are separate Pi blocks; successive streamed chunks are one.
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
                        try as.blocks.append(a, .{ .call = .{
                            .id = tc.id, .name = tc.name, .args = tc.args, .live_args = tc.pi_args,
                        } });
                    },
                    else => {},
                };
            }
        },
        .tool => for (msg.parts) |part| switch (part) {
            .tool_result => |r| {
                try items.append(a, .{ .tool = .{ .id = r.id, .text = r.output } });
                try times.append(a, msg.at_ms);
            },
            else => {},
        },
    };
    for (items.items) |*item| switch (item.*) {
        .assistant => |*as| try as.closeText(a),
        else => {},
    };
    return .{
        .system = system,
        .items = try items.toOwnedSlice(a),
        .at_ms = try times.toOwnedSlice(a),
    };
}

/// The leading system message's text. pz's Pi-profile message carries the sectioned prompt in
/// `sections` and a flat copy of it in `parts`: pi renders one prompt, so the flat mirror is
/// used only when there are no sections (`getSystemMessageText` otherwise).
fn leadingSystemText(a: Allocator, msg: providers.Msg) Error![]const u8 {
    if (msg.sections.len == 0) return pi_text.contentText(a, msg.parts, "\n");
    var out: std.ArrayList(u8) = .empty;
    for (msg.sections) |s| {
        const t = s.text orelse continue;
        if (t.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(a, "\n\n");
        try out.appendSlice(a, t);
    }
    return out.toOwnedSlice(a);
}

/// pi `collapseSystemMessages` + `getSystemMessageText`: replay every system message into one
/// message (later content appended, sections patched by name, `null` removing a section) and
/// render it. The leading message's flat mirror is not rendered twice.
fn replayedSystemText(a: Allocator, msgs: []const providers.Msg) Error!?[]const u8 {
    var contents: std.ArrayList([]const u8) = .empty;
    var sections: std.ArrayList(providers.Section) = .empty;
    var found = false;
    for (msgs, 0..) |m, idx| {
        if (m.role != .system) continue;
        found = true;
        const mirror = idx == 0 and m.sections.len > 0;
        if (!mirror) {
            const t = try pi_text.contentText(a, m.parts, "\n");
            if (t.len > 0) try contents.append(a, t);
        }
        for (m.sections) |s| {
            var at: ?usize = null;
            for (sections.items, 0..) |e, i| if (eq(e.name, s.name)) {
                at = i;
                break;
            };
            if (s.text == null) {
                if (at) |i| _ = sections.orderedRemove(i);
            } else if (at) |i| {
                sections.items[i] = s;
            } else try sections.append(a, s);
        }
    }
    if (!found) return null;
    var out: std.ArrayList(u8) = .empty;
    const content = try std.mem.join(a, "\n\n", contents.items);
    try appendSectionPart(a, &out, content);
    for (sections.items) |s| try appendSectionPart(a, &out, s.text.?);
    const owned = try out.toOwnedSlice(a);
    return owned;
}

fn appendSectionPart(a: Allocator, out: *std.ArrayList(u8), part: []const u8) Allocator.Error!void {
    if (part.len == 0) return;
    if (out.items.len > 0) try out.appendSlice(a, "\n\n");
    try out.appendSlice(a, part);
}

/// pi keeps `JSON.parse`d arguments and echoes `JSON.stringify(arguments)`. Text that is not JSON has
/// no pi equivalent (pi repairs partial JSON) and is sent as it is.
fn echoArgs(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (jstext.trim(raw).len == 0) return "{}";
    return pi_args.echo(a, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return raw,
    };
}

/// Keep the live graph until a JSON request/estimate actually needs its projection.
fn callArgs(a: Allocator, call: Call) Error![]const u8 {
    if (call.live_args) |value| return pj.stringify(a, value, .{ .max_depth = 128 });
    return echoArgs(a, call.args);
}

/// The Pi-shaped transcript of a request, for the writers that serialize a
/// transcript rather than a chat body: the Responses-family dialects, `codex.zig`.
/// Exactly `group`, without pz's reply-sizing fields.
pub fn transcript(a: Allocator, req: providers.Request) Error!Grouped {
    return group(a, req);
}

// ---- estimate ------------------------------------------------------------------------------------------

/// String.prototype.length of the original WTF-8 text. At most s.len units,
/// so the per-string counter cannot overflow even before aggregate checks.
fn utf16Len(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            n += 1;
            i += 1;
            continue;
        }
        if (surrogateUnit(s[i..]) != null) {
            n += 1;
            i += 3;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch {
            n += 1;
            i += 1;
            continue;
        };
        if (len > s.len - i) {
            n += 1;
            i += 1;
            continue;
        }
        _ = std.unicode.utf8Decode(s[i..][0..len]) catch {
            n += 1;
            i += 1;
            continue;
        };
        n += if (len == 4) 2 else 1;
        i += len;
    }
    return n;
}

fn tokensOfChars(chars: usize) u64 {
    return chars / 4 + @as(u64, @intFromBool(chars % 4 != 0));
}

fn estimateItem(a: Allocator, item: PMsg) Error!u64 {
    var chars: usize = 0;
    switch (item) {
        // pi counts a later system message's `getSystemMessageText`; the request carries its
        // update rendering. The difference is the wrapper text only, on an already approximate
        // count (pi 1.4.0 divides by 3.5, pz keeps 0.85.1's 4).
        .system => |t| chars = try addCount(usize, chars, utf16Len(t)),
        .user => |parts| for (parts) |p| switch (p) {
            .text => |t| chars = try addCount(usize, chars, utf16Len(t)),
            .image => chars = try addCount(usize, chars, image_chars),
        },
        .tool => |t| chars = try addCount(usize, chars, utf16Len(t.text)),
        .assistant => |as| for (as.blocks.items) |b| switch (b) {
            .text => |t| chars = try addCount(usize, chars, utf16Len(t)),
            .thinking => |t| chars = try addCount(usize, chars, utf16Len(t.text)),
            .call => |c| chars = try addCount(usize, chars, try addCount(usize, utf16Len(c.name), utf16Len(try callArgs(a, c)))),
        },
    }
    return tokensOfChars(chars);
}

/// `estimateTextTokens(JSON.stringify(tools))` for pi `Tool` objects.
fn estimateTools(a: Allocator, tools: []const providers.Tool) Error!u64 {
    if (tools.len == 0) return 0;
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    writeToolDefs(&out.writer, a, tools) catch |err| return narrow(err);
    return tokensOfChars(utf16Len(out.written()));
}

fn estimate(a: Allocator, req: providers.Request, g: Grouped) Error!u64 {
    var last_usage: ?usize = null;
    var prefix_at_ms: ?i64 = null;
    for (g.items, g.at_ms, 0..) |item, at_ms, i| {
        // Pi getLastAssistantUsageInfo ignores usage from an assistant older
        // than any preceding message. Compaction can put a new prefix before
        // retained older messages; their content and recorded usage stay intact.
        const fresh = if (at_ms) |at| if (prefix_at_ms) |prefix| at >= prefix else true else true;
        switch (item) {
            .assistant => |as| if (as.usage) |u| {
                if (fresh and !as.failed and u > 0) last_usage = i;
            },
            else => {},
        }
        if (at_ms) |at| prefix_at_ms = if (prefix_at_ms) |prefix| @max(prefix, at) else at;
    }
    if (last_usage) |idx| {
        var tokens: u64 = g.items[idx].assistant.usage.?;
        for (g.items[idx + 1 ..]) |item| tokens = try addCount(u64, tokens, try estimateItem(a, item));
        return tokens;
    }
    var tokens: u64 = 0;
    for (g.items) |item| tokens = try addCount(u64, tokens, try estimateItem(a, item));
    if (g.system) |s| {
        if (s.len > 0) tokens = try addCount(u64, tokens, tokensOfChars(utf16Len(s)));
    }
    return addCount(u64, tokens, try estimateTools(a, req.tools));
}

/// pi `estimateContextTokens(context).tokens`.
pub fn estimateContextTokens(a: Allocator, req: providers.Request) Error!u64 {
    return estimate(a, req, try group(a, req));
}

fn limitFor(a: Allocator, req: providers.Request, wire: *const Wire, g: Grouped) Error!u64 {
    const base: u64 = req.opts.max_out orelse wire.max_tokens;
    if (wire.context_window == 0) return @max(1, base);
    const used = try estimate(a, req, g);
    const room: i128 = @as(i128, wire.context_window) - @as(i128, used) - context_safety_tokens;
    const clamped: i128 = @max(1, room);
    return @intCast(@min(@as(i128, base), clamped));
}

/// pi `clampMaxTokensToContext(model, context, options.maxTokens ?? model.maxTokens)`. 0 sends no
/// reply-length field.
pub fn replyLimit(a: Allocator, req: providers.Request, wire: *const Wire) Error!u64 {
    return limitFor(a, req, wire, try group(a, req));
}

// ---- conversion ----------------------------------------------------------------------------------------

const ORole = enum { system, developer, user, assistant, tool };

const OPart = struct {
    /// An `image_url` part; `text` is then the data URL.
    image: bool = false,
    text: []const u8 = "",
    cache: bool = false,
};

const OContent = union(enum) { none, str: []const u8, parts: []OPart };

const OMsg = struct {
    role: ORole,
    content: OContent,
    calls: []const Call = &.{},
    tool_call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    reasoning_field: ?[]const u8 = null,
    reasoning_text: []const u8 = "",
    /// Validated JSON.stringify projection, preserving opaque detail fields and UTF-16 units.
    reasoning_details: ?[]const u8 = null,
    reasoning_content_empty: bool = false,
};

/// An assistant message after pi's `transformMessages`.
const TAssistant = struct {
    /// Logical creation order, including signed empty/redacted same-model blocks.
    blocks: []const Block,
};

const TItem = union(enum) {
    /// A mid-conversation system message's update text, kept in place.
    system: []const u8,
    user: []const UPart,
    assistant: TAssistant,
    tool: struct { id: []const u8, name: []const u8, text: []const u8 },
};

fn isBlank(s: []const u8) bool {
    return jstext.trim(s).len == 0;
}

fn surrogateUnit(s: []const u8) ?u16 {
    if (s.len < 3 or s[0] != 0xed or s[1] < 0xa0 or s[1] > 0xbf or s[2] < 0x80 or s[2] > 0xbf) return null;
    return 0xd000 | (@as(u16, s[1] & 63) << 6) | (s[2] & 63);
}

/// Pi sanitizeSurrogates removes unpaired UTF-16 units, rather than replacing
/// each invalid UTF-8 byte. Concatenated unit pairs remain one Unicode scalar.
/// Ordinary text borrows its input; only surrogate-containing text allocates.
fn sanitizeText(a: Allocator, text: []const u8) Error![]const u8 {
    if (!std.unicode.wtf8ValidateSlice(text)) return error.InvalidUtf8;
    var i: usize = 0;
    while (i < text.len and surrogateUnit(text[i..]) == null) : (i += 1) {}
    if (i == text.len) return text;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, text[0..i]);
    while (i < text.len) {
        if (surrogateUnit(text[i..])) |high| {
            if (high <= 0xdbff) if (surrogateUnit(text[i + 3 ..])) |low| {
                if (low >= 0xdc00) {
                    const cp: u32 = 0x10000 + (@as(u32, high) - 0xd800) * 1024 + low - 0xdc00;
                    try out.appendSlice(a, &.{ @intCast(0xf0 | (cp >> 18)), @intCast(0x80 | ((cp >> 12) & 63)), @intCast(0x80 | ((cp >> 6) & 63)), @intCast(0x80 | (cp & 63)) });
                    i += 6;
                    continue;
                }
            };
            i += 3;
        } else {
            try out.append(a, text[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

fn downgradeImages(a: Allocator, parts: []const UPart) Allocator.Error![]const UPart {
    var out: std.ArrayList(UPart) = .empty;
    var previous_placeholder = false;
    for (parts) |p| switch (p) {
        .image => {
            if (!previous_placeholder) try out.append(a, .{ .text = non_vision_user_placeholder });
            previous_placeholder = true;
        },
        .text => |t| {
            try out.append(a, p);
            previous_placeholder = eq(t, non_vision_user_placeholder);
        },
    };
    return out.toOwnedSlice(a);
}

/// pi `transformMessages`: the images a model cannot see, foreign reasoning as text, and a synthetic
/// result for every tool call that never got one.
fn transform(a: Allocator, wire: *const Wire, items: []const PMsg) IError![]TItem {
    var out: std.ArrayList(TItem) = .empty;
    var pending: []const Call = &.{};
    var seen: std.ArrayList([]const u8) = .empty;
    for (items) |item| switch (item) {
        .system => |t| try out.append(a, .{ .system = t }),
        .assistant => |as| {
            try flushPending(a, &out, &pending, &seen);
            if (as.failed) continue;
            const foreign = if (as.snapshot) |s| !eq(s.api, wire.api) or !eq(s.provider, wire.provider) or !eq(s.model, wire.id) else false;
            var blocks: std.ArrayList(Block) = .empty;
            var calls: std.ArrayList(Call) = .empty;
            for (as.blocks.items) |b| switch (b) {
                .text => try blocks.append(a, b),
                .thinking => |t| {
                    const other = foreign or t.foreign;
                    if (t.redacted orelse false) {
                        if (!other) try blocks.append(a, b);
                    } else if (!other and t.signature != null and t.signature.?.len > 0) {
                        try blocks.append(a, b);
                    } else if (!isBlank(t.text)) {
                        try blocks.append(a, if (other) .{ .text = t.text } else b);
                    }
                },
                .call => |call| {
                    var c = call;
                    if (foreign) if (c.thought_signature) |s| {
                        if (s.len > 0) c.thought_signature = null;
                    };
                    try blocks.append(a, .{ .call = c });
                    try calls.append(a, c);
                },
            };
            const owned_calls = try calls.toOwnedSlice(a);
            if (owned_calls.len > 0) {
                pending = owned_calls;
                seen = .empty;
            }
            try out.append(a, .{ .assistant = .{ .blocks = try blocks.toOwnedSlice(a) } });
        },
        .tool => |t| {
            try seen.append(a, t.id);
            try out.append(a, .{ .tool = .{ .id = t.id, .name = callName(items, t.id), .text = t.text } });
        },
        .user => |parts| {
            try flushPending(a, &out, &pending, &seen);
            try out.append(a, .{ .user = if (wire.image_input) parts else try downgradeImages(a, parts) });
        },
    };
    try flushPending(a, &out, &pending, &seen);
    return out.toOwnedSlice(a);
}

fn callName(items: []const PMsg, id: []const u8) []const u8 {
    for (items) |item| switch (item) {
        .assistant => |as| for (as.blocks.items) |b| switch (b) {
            .call => |c| if (eq(c.id, id)) return c.name,
            else => {},
        },
        else => {},
    };
    return "";
}

fn flushPending(a: Allocator, out: *std.ArrayList(TItem), pending: *[]const Call, seen: *std.ArrayList([]const u8)) Allocator.Error!void {
    for (pending.*) |c| {
        var found = false;
        for (seen.items) |id| {
            if (eq(id, c.id)) found = true;
        }
        if (!found) try out.append(a, .{ .tool = .{ .id = c.id, .name = c.name, .text = "No result provided" } });
    }
    pending.* = &.{};
    seen.* = .empty;
}

const reasoning_fields = std.StaticStringMap(void).initComptime(.{
    .{ "reasoning", {} }, .{ "reasoning_content", {} }, .{ "reasoning_text", {} },
});

fn isReasoningField(name: []const u8) bool {
    return reasoning_fields.has(name);
}

fn joinStrings(a: Allocator, parts: []const []const u8, sep: []const u8) Allocator.Error![]const u8 {
    return std.mem.join(a, sep, parts);
}

const detail_types = std.StaticStringMap(enum { summary, encrypted, text }).initComptime(.{
    .{ "reasoning.summary", .summary },
    .{ "reasoning.encrypted", .encrypted },
    .{ "reasoning.text", .text },
});

fn validDetail(value: pj.Value) bool {
    if (value != .object) return false;
    const o = value.object;
    if (o.get("id")) |v| if (v != .null and v != .string) return false;
    if (o.get("format")) |v| if (v != .string) return false;
    if (o.get("index")) |v| if (v != .number) return false;
    const kind = o.get("type") orelse return false;
    if (kind != .string) return false;
    switch (detail_types.get(kind.string) orelse return false) {
        .summary => return if (o.get("summary")) |v| v == .string else false,
        .encrypted => return if (o.get("data")) |v| v == .string else false,
        .text => {
            const text = o.get("text") orelse return false;
            if (text != .string) return false;
            return if (o.get("signature")) |v| v == .null or v == .string else true;
        },
    }
}

/// JSON.parse syntax rejection means no replay signature in Pi. Host resource/encoding
/// failures are not syntax rejection and must reach the caller. Parsed storage never escapes.
fn reasoningSignature(a: Allocator, signature: ?[]const u8, legacy: bool) Error!?[]const u8 {
    const s = signature orelse return null;
    if (s.len == 0) return null;
    var parsed = pj.parseStrict(a, s, .{ .input_encoding = .wtf8, .max_depth = 128 }) catch |err| switch (err) {
        error.Syntax, error.UnexpectedEndOfInput => return null,
        else => |failure| return failure,
    };
    defer parsed.deinit();
    const value = parsed.value;
    if (legacy) {
        if (!validDetail(value)) return null;
        const o = value.object;
        if (!eq(o.get("type").?.string, "reasoning.encrypted")) return null;
        const id = o.get("id") orelse return null;
        if (id != .string or id.string.len == 0 or o.get("data").?.string.len == 0) return null;
    } else {
        if (value != .array or value.array.len == 0) return null;
        for (value.array) |detail| if (!validDetail(detail)) return null;
    }
    return try pj.stringify(a, value, .{ .max_depth = 128 });
}

fn preservedDetails(a: Allocator, thinking: []const Thinking, calls: []const Call) Error!?[]const u8 {
    // The first wholly valid nonempty array wins, even on an empty thinking block.
    for (thinking) |t| if (try reasoningSignature(a, t.signature, false)) |details| return details;
    var legacy: std.ArrayList([]const u8) = .empty;
    for (calls) |c| if (try reasoningSignature(a, c.thought_signature, true)) |detail| try legacy.append(a, detail);
    if (legacy.items.len == 0) return null;
    return try std.fmt.allocPrint(a, "[{s}]", .{try joinStrings(a, legacy.items, ",")});
}

fn convertAssistant(a: Allocator, wire: *const Wire, as: TAssistant) IError!?OMsg {
    const c = wire.compat;
    var msg: OMsg = .{ .role = .assistant, .content = if (c.requires_assistant_after_tool_result) .{ .str = "" } else .none };
    var texts: std.ArrayList([]const u8) = .empty;
    var thinking: std.ArrayList(Thinking) = .empty;
    var nonempty: std.ArrayList(Thinking) = .empty;
    var calls: std.ArrayList(Call) = .empty;
    for (as.blocks) |b| switch (b) {
        .text => |t| if (!isBlank(t)) {
            try texts.append(a, try sanitizeText(a, t));
        },
        .thinking => |t| {
            try thinking.append(a, t);
            if (!isBlank(t.text)) try nonempty.append(a, t);
        },
        .call => |call| try calls.append(a, call),
    };
    msg.reasoning_details = try preservedDetails(a, thinking.items, calls.items);
    const text_joined = try joinStrings(a, texts.items, "");
    if (nonempty.items.len > 0) {
        if (c.requires_thinking_as_text) {
            var parts: std.ArrayList(OPart) = .empty;
            var thoughts: std.ArrayList([]const u8) = .empty;
            for (nonempty.items) |t| try thoughts.append(a, try sanitizeText(a, t.text));
            try parts.append(a, .{ .text = try joinStrings(a, thoughts.items, "\n\n") });
            for (texts.items) |t| try parts.append(a, .{ .text = t });
            msg.content = .{ .parts = try parts.toOwnedSlice(a) };
        } else {
            if (text_joined.len > 0) msg.content = .{ .str = text_joined };
            if (msg.reasoning_details == null) {
                if (nonempty.items[0].signature) |raw_signature| {
                    const signature = if (eq(wire.provider, "opencode-go") and eq(raw_signature, "reasoning")) "reasoning_content" else raw_signature;
                    if (isReasoningField(signature)) {
                        var thoughts: std.ArrayList([]const u8) = .empty;
                        // Raw reasoning is deliberately NOT surrogate-sanitized (unlike text parts).
                        for (nonempty.items) |t| try thoughts.append(a, t.text);
                        msg.reasoning_field = signature;
                        msg.reasoning_text = try joinStrings(a, thoughts.items, "\n");
                    }
                }
            }
        }
    } else if (text_joined.len > 0) {
        msg.content = .{ .str = text_joined };
    }
    msg.calls = try calls.toOwnedSlice(a);
    if (c.requires_reasoning_content and wire.reasoning) {
        const have = if (msg.reasoning_field) |f| eq(f, "reasoning_content") else false;
        msg.reasoning_content_empty = !have;
    }
    const has_content = switch (msg.content) {
        .none => false,
        .str => |s| s.len > 0,
        .parts => |p| p.len > 0,
    };
    if (!has_content and msg.calls.len == 0) return null;
    return msg;
}

fn dataUrl(a: Allocator, img: providers.ImagePart) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ img.mime_type, img.data });
}

const LastRole = enum { none, system, user, assistant, tool_result };

/// pi `convertMessages`.
fn convert(a: Allocator, wire: *const Wire, g: Grouped) IError![]OMsg {
    const c = wire.compat;
    var out: std.ArrayList(OMsg) = .empty;
    if (g.system) |s| {
        if (s.len > 0) {
            const developer = wire.reasoning and c.supports_developer_role;
            try out.append(a, .{ .role = if (developer) .developer else .system, .content = .{ .str = try hc.sanitizeUtf8(a, s) } });
        }
    }
    const items = try transform(a, wire, g.items);
    var last: LastRole = .none;
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        const item = items[i];
        if (c.requires_assistant_after_tool_result and last == .tool_result and item == .user) {
            try out.append(a, .{ .role = .assistant, .content = .{ .str = "I have processed the tool results." } });
        }
        switch (item) {
            .system => |t| {
                if (t.len > 0) {
                    const developer = wire.reasoning and c.supports_developer_role;
                    try out.append(a, .{ .role = if (developer) .developer else .system, .content = .{ .str = try hc.sanitizeUtf8(a, t) } });
                }
                last = .system;
            },
            .user => |parts| {
                if (parts.len == 0) continue;
                const o = try a.alloc(OPart, parts.len);
                for (parts, o) |p, *slot| slot.* = switch (p) {
                    .text => |t| .{ .text = try sanitizeText(a, t) },
                    .image => |img| .{ .image = true, .text = try dataUrl(a, img) },
                };
                try out.append(a, .{ .role = .user, .content = .{ .parts = o } });
                last = .user;
            },
            .assistant => |as| {
                const msg = (try convertAssistant(a, wire, as)) orelse continue;
                try out.append(a, msg);
                last = .assistant;
            },
            .tool => {
                var j = i;
                while (j < items.len and items[j] == .tool) : (j += 1) {
                    const t = items[j].tool;
                    const text: []const u8 = if (t.text.len > 0) try sanitizeText(a, t.text) else "(no tool output)";
                    try out.append(a, .{
                        .role = .tool,
                        .content = .{ .str = text },
                        .tool_call_id = t.id,
                        .name = if (c.requires_tool_result_name and t.name.len > 0) t.name else null,
                    });
                }
                i = j - 1;
                last = .tool_result;
            },
        }
    }
    const msgs = try out.toOwnedSlice(a);
    return msgs;
}

fn hasToolHistory(g: Grouped) bool {
    for (g.items) |item| switch (item) {
        .tool => return true,
        .assistant => |as| for (as.blocks.items) |b| {
            if (b == .call) return true;
        },
        else => {},
    };
    return false;
}

// ---- anthropic cache control ------------------------------------------------------------------------

fn cacheText(a: Allocator, msg: *OMsg) Allocator.Error!bool {
    switch (msg.content) {
        .none => return false,
        .str => |s| {
            if (s.len == 0) return false;
            const parts = try a.alloc(OPart, 1);
            parts[0] = .{ .text = s, .cache = true };
            msg.content = .{ .parts = parts };
            return true;
        },
        .parts => |parts| {
            var k = parts.len;
            while (k > 0) {
                k -= 1;
                if (!parts[k].image) {
                    parts[k].cache = true;
                    return true;
                }
            }
            return false;
        },
    }
}

fn applyCacheControl(a: Allocator, msgs: []OMsg) Allocator.Error!void {
    for (msgs) |*m| {
        if (m.role == .system or m.role == .developer) {
            _ = try cacheText(a, m);
            break;
        }
    }
    var i = msgs.len;
    while (i > 0) {
        i -= 1;
        const m = &msgs[i];
        if (m.role == .user or m.role == .assistant or m.role == .tool) {
            if (try cacheText(a, m)) break;
        }
    }
}

// ---- JSON out ---------------------------------------------------------------------------------------------

fn jsonString(js: *std.json.Stringify, a: Allocator, s: []const u8) !void {
    try hc.writeJsonLossy(a, js, s);
}

/// Write a JavaScript string without replacing isolated UTF-16 surrogate units.
fn rawString(js: *std.json.Stringify, s: []const u8) IError!void {
    if (!std.unicode.wtf8ValidateSlice(s)) return error.InvalidUtf8;
    try js.beginWriteRaw();
    try pi_args.writeJsonString(js.writer, s);
    js.endWriteRaw();
}

fn writeCacheControl(js: *std.json.Stringify) !void {
    try js.objectField("cache_control");
    try js.beginObject();
    try js.objectField("type");
    try js.write("ephemeral");
    try js.endObject();
}

fn writeMessages(a: Allocator, w: *Writer, msgs: []const OMsg) !void {
    var js: std.json.Stringify = .{ .writer = w, .options = .{} };
    try js.beginArray();
    for (msgs) |m| {
        try js.beginObject();
        try js.objectField("role");
        try js.write(@tagName(m.role));
        try js.objectField("content");
        switch (m.content) {
            .none => try js.write(@as(?[]const u8, null)),
            .str => |s| try jsonString(&js, a, s),
            .parts => |parts| {
                try js.beginArray();
                for (parts) |p| {
                    try js.beginObject();
                    try js.objectField("type");
                    if (p.image) {
                        try js.write("image_url");
                        try js.objectField("image_url");
                        try js.beginObject();
                        try js.objectField("url");
                        try js.write(p.text);
                        try js.endObject();
                    } else {
                        try js.write("text");
                        try js.objectField("text");
                        try jsonString(&js, a, p.text);
                        if (p.cache) try writeCacheControl(&js);
                    }
                    try js.endObject();
                }
                try js.endArray();
            },
        }
        if (m.reasoning_field) |field| {
            try js.objectField(field);
            try rawString(&js, m.reasoning_text);
        }
        if (m.calls.len > 0) {
            try js.objectField("tool_calls");
            try js.beginArray();
            for (m.calls) |call| {
                try js.beginObject();
                try js.objectField("id");
                try jsonString(&js, a, call.id);
                try js.objectField("type");
                try js.write("function");
                try js.objectField("function");
                try js.beginObject();
                try js.objectField("name");
                try jsonString(&js, a, call.name);
                try js.objectField("arguments");
                try rawString(&js, try callArgs(a, call));
                try js.endObject();
                try js.endObject();
            }
            try js.endArray();
        }
        if (m.reasoning_details) |details| {
            try js.objectField("reasoning_details");
            try js.beginWriteRaw();
            try js.writer.writeAll(details);
            js.endWriteRaw();
        }
        if (m.reasoning_content_empty) {
            try js.objectField("reasoning_content");
            try js.write("");
        }
        if (m.tool_call_id) |id| {
            try js.objectField("tool_call_id");
            try jsonString(&js, a, id);
        }
        if (m.name) |name| {
            try js.objectField("name");
            try jsonString(&js, a, name);
        }
        try js.endObject();
    }
    try js.endArray();
}

/// pi `toToolDeclaration` (`utils/transcript.js:107-114`) as `JSON.stringify` writes it: the
/// stored tool is `{name, description, parameters, constrainedSampling?}`, and the
/// reply-length estimate counts it.
fn writeToolDefs(w: *Writer, a: Allocator, tools: []const providers.Tool) IError!void {
    try w.writeByte('[');
    for (tools, 0..) |tool, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try pi_args.writeJsonString(w, tool.name);
        try w.writeAll(",\"description\":");
        try pi_args.writeJsonString(w, tool.desc);
        try w.writeAll(",\"parameters\":");
        try w.writeAll(try schemaText(a, tool));
        if (tool.constrained_sampling.jsonText()) |sampling| {
            try w.writeAll(",\"constrainedSampling\":");
            try w.writeAll(sampling);
        }
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

/// The tool's parameter schema as `JSON.stringify` writes it.
fn schemaText(a: Allocator, tool: providers.Tool) Allocator.Error![]const u8 {
    if (tool.schema.len == 0) return "{\"type\":\"object\",\"properties\":{}}";
    return echoArgs(a, tool.schema);
}

const Field = struct { key: []const u8, raw: []const u8 };

/// The request body's fields in pi-ai's assignment order; a later `put` of a key replaces its value.
const Fields = struct {
    a: Allocator,
    list: std.ArrayList(Field) = .empty,

    fn put(self: *Fields, key: []const u8, raw: []const u8) IError!void {
        for (self.list.items) |*f| {
            if (eq(f.key, key)) {
                f.raw = raw;
                return;
            }
        }
        try self.list.append(self.a, .{ .key = key, .raw = raw });
    }

    /// The value a key holds, or null when the body does not carry it.
    fn get(self: *const Fields, key: []const u8) ?[]const u8 {
        for (self.list.items) |f| {
            if (eq(f.key, key)) return f.raw;
        }
        return null;
    }

    fn putString(self: *Fields, key: []const u8, s: []const u8) IError!void {
        var out: Writer.Allocating = .init(self.a);
        var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try jsonString(&js, self.a, s);
        try self.put(key, out.written());
    }

    fn putUnsigned(self: *Fields, key: []const u8, n: u64) IError!void {
        try self.put(key, try std.fmt.allocPrint(self.a, "{d}", .{n}));
    }

    fn putNumber(self: *Fields, key: []const u8, f: f64) IError!void {
        var buf: [64]u8 = undefined;
        try self.put(key, try self.a.dupe(u8, jstext.numberText(&buf, f) catch return error.UnknownCompat));
    }

    /// A sampling option pz holds as f32 (`--temperature 0.6`): the JS number is the shortest decimal
    /// that reads back as that f32, not the f32's exact binary value.
    fn putSingle(self: *Fields, key: []const u8, f: f32) IError!void {
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{f}) catch return error.UnknownCompat;
        try self.putNumber(key, std.fmt.parseFloat(f64, text) catch return error.UnknownCompat);
    }
};

fn writeTemplates(f: *Fields, key: []const u8, list: []const Template, level: ?[]const u8, budget: ?u64, map: ?models_json.ThinkingLevelMap) IError!void {
    var out: Writer.Allocating = .init(f.a);
    var count: usize = 0;
    try out.writer.writeByte('{');
    for (list) |t| {
        // pi `resolveChatTemplateKwargValue`: undefined leaves the key out.
        var raw: ?[]const u8 = null;
        switch (t.kind) {
            .literal => raw = t.literal,
            .enabled, .budget, .effort => {
                if (level == null and t.omit_when_off) continue;
                switch (t.kind) {
                    .enabled => raw = if (level != null) "true" else "false",
                    .budget => if (budget) |b| {
                        raw = try std.fmt.allocPrint(f.a, "{d}", .{b});
                    },
                    else => {
                        const m = if (level) |l| mappedOf(map, l) else mappedOf(map, "off");
                        switch (m) {
                            .unset => if (level) |l| {
                                raw = try jsonText(f.a, l);
                            },
                            .str => |s| raw = try jsonText(f.a, s),
                            .null_ => {},
                        }
                    },
                }
            },
        }
        const value = raw orelse continue;
        if (count != 0) try out.writer.writeByte(',');
        count += 1;
        try pi_args.writeJsonString(&out.writer, t.key);
        try out.writer.writeByte(':');
        try out.writer.writeAll(value);
    }
    try out.writer.writeByte('}');
    if (count > 0) try f.put(key, out.written());
}

fn jsonText(a: Allocator, s: []const u8) IError![]const u8 {
    var out: Writer.Allocating = .init(a);
    try pi_args.writeJsonString(&out.writer, s);
    return out.written();
}

/// The reasoning fields of `buildParams`, one `else if` chain as in pi-ai.
fn writeThinking(f: *Fields, wire: *const Wire, level: ?[]const u8, budget: ?u64) IError!void {
    const c = wire.compat;
    const r = wire.reasoning;
    const map = wire.levels;
    const sre = c.supports_reasoning_effort;
    if (c.format == .zai and r) {
        try f.put("thinking", if (level != null) "{\"type\":\"enabled\",\"clear_thinking\":false}" else "{\"type\":\"disabled\"}");
        if (level) |l| if (sre) {
            switch (mappedOf(map, l)) {
                .unset => try f.putString("reasoning_effort", l),
                .str => |s| try f.putString("reasoning_effort", s),
                .null_ => {},
            }
        };
    } else if (c.format == .qwen and r) {
        try f.put("enable_thinking", if (level != null) "true" else "false");
        if (level) |l| if (sre) try f.putString("reasoning_effort", mappedOrLevel(map, l));
    } else if (c.format == .qwen_chat_template and r) {
        try f.put("chat_template_kwargs", if (level != null) "{\"enable_thinking\":true,\"preserve_thinking\":true}" else "{\"enable_thinking\":false,\"preserve_thinking\":true}");
    } else if (c.format == .chat_template and r) {
        try writeTemplates(f, "chat_template_kwargs", c.kwargs, level, budget, map);
    } else if (c.format == .baseten and r) {
        try writeTemplates(f, "chat_template_args", c.targs, level, budget, map);
        if (sre) {
            const m = if (level) |l| mappedOf(map, l) else mappedOf(map, "off");
            switch (m) {
                .unset => if (level) |l| try f.putString("reasoning_effort", l),
                .str => |s| try f.putString("reasoning_effort", s),
                .null_ => {},
            }
        }
    } else if (c.format == .deepseek and r) {
        if (level != null) {
            try f.put("thinking", "{\"type\":\"enabled\"}");
        } else if (mappedOf(map, "off") != .null_) {
            try f.put("thinking", "{\"type\":\"disabled\"}");
        }
        if (level) |l| if (sre) try f.putString("reasoning_effort", mappedOrLevel(map, l));
    } else if (c.format == .openrouter and r) {
        if (level) |l| {
            try f.put("reasoning", try std.fmt.allocPrint(f.a, "{{\"effort\":{s}}}", .{try jsonText(f.a, mappedOrLevel(map, l))}));
        } else {
            switch (mappedOf(map, "off")) {
                .null_ => {},
                .unset => try f.put("reasoning", "{\"effort\":\"none\"}"),
                .str => |s| try f.put("reasoning", try std.fmt.allocPrint(f.a, "{{\"effort\":{s}}}", .{try jsonText(f.a, s)})),
            }
        }
    } else if (c.format == .ant_ling and r and level != null) {
        switch (mappedOf(map, level.?)) {
            .str => |s| try f.put("reasoning", try std.fmt.allocPrint(f.a, "{{\"effort\":{s}}}", .{try jsonText(f.a, s)})),
            else => {},
        }
    } else if (c.format == .together and r) {
        try f.put("reasoning", if (level != null) "{\"enabled\":true}" else "{\"enabled\":false}");
        if (level) |l| if (sre) try f.putString("reasoning_effort", mappedOrLevel(map, l));
    } else if (c.format == .string_thinking and r) {
        if (level) |l| {
            try f.putString("thinking", mappedOrLevel(map, l));
        } else switch (mappedOf(map, "off")) {
            .null_ => {},
            .unset => try f.putString("thinking", "none"),
            .str => |s| try f.putString("thinking", s),
        }
    } else if (level != null and r and sre) {
        try f.putString("reasoning_effort", mappedOrLevel(map, level.?));
    } else if (level == null and r and sre) {
        switch (mappedOf(map, "off")) {
            .str => |s| try f.putString("reasoning_effort", s),
            else => {},
        }
    }
}

/// The first 64 code points of the session id (pi `clampOpenAIPromptCacheKey`).
pub fn clampCacheKey(key: []const u8) []const u8 {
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

/// The chat-completions request body pi-ai writes for this request.
pub fn writeBody(alloc: Allocator, req: providers.Request, wire: *const Wire) Error![]u8 {
    return writeBodyInner(alloc, req, wire) catch |err| narrow(err);
}

fn writeBodyInner(alloc: Allocator, req: providers.Request, wire: *const Wire) IError![]u8 {
    const c = wire.compat;
    const g = try groupMode(alloc, req, c.supports_mid_convo_system_messages);
    const level = effectiveLevel(wire, req.opts);
    const msgs = try convert(alloc, wire, g);

    var f: Fields = .{ .a = alloc };
    try f.putString("model", req.model);

    if (c.cache_anthropic and !req.cache_none) try applyCacheControl(alloc, msgs);
    var messages: Writer.Allocating = .init(alloc);
    try writeMessages(alloc, &messages.writer, msgs);
    try f.put("messages", messages.written());
    try f.put("stream", "true");
    if (wire.openai_cache_key and !req.cache_none) {
        if (req.session_id) |sid| try f.putString("prompt_cache_key", clampCacheKey(sid));
    }
    if (c.supports_usage_in_streaming) try f.put("stream_options", "{\"include_usage\":true}");
    if (c.supports_store) try f.put("store", "false");
    const limit = try limitFor(alloc, req, wire, g);
    if (limit > 0) try f.putUnsigned(@tagName(c.max_tokens_field), limit);
    if (req.opts.temp) |t| try f.putSingle("temperature", t);
    if (req.opts.top_p) |t| try f.putSingle("top_p", t);

    if (req.tools.len > 0) {
        var tools: Writer.Allocating = .init(alloc);
        try writeWireTools(alloc, &tools.writer, req.tools, c, !req.cache_none);
        try f.put("tools", tools.written());
        if (c.zai_tool_stream) try f.put("tool_stream", "true");
    } else if (hasToolHistory(g)) {
        try f.put("tools", "[]");
    }
    if (c.priority) |p| try f.put("priority", p);

    // pi `resolveClampedThinkingBudget`: the thinking budget shares the reply ceiling with the answer.
    var budget: ?u64 = null;
    if (wire.reasoning) {
        if (level) |l| {
            const ceiling: u64 = if (limit > 0) limit else wire.max_tokens;
            const room = if (ceiling > min_answer_tokens) ceiling - min_answer_tokens else 0;
            const b = @min(budgetForLevel(l), room);
            if (b > 0) budget = b;
        }
    }
    try writeThinking(&f, wire, level, budget);
    if (c.budget_field) |field| {
        if (budget) |b| try f.putUnsigned(field, b);
    }
    if (c.routing) |routing| try f.put("provider", routing);
    if (c.provider_options) |options| try f.put("providerOptions", options);
    for (wire.sampling) |s| try f.put(s.key, s.raw);
    // pi 1.4.0 `resolveSamplingParams`: the clamped level's params over `samplingParams`.
    // pi looks the level up through `clampThinkingLevel(model, reasoningEffort ?? "off")`,
    // with `off` as the floor, so a model that does not offer `off` looks up the level it
    // does instead (`models.js` `clampThinkingLevel`).
    const level_idx: usize = levelIndex(clampLevelName(wire.reasoning, wire.levels, level orelse "off"));
    for (wire.sampling_levels) |s| {
        if (s.level == level_idx) try f.put(s.s.key, s.s.raw);
    }

    // P04: the Laguna sampling rule. It applies only when this run's profile
    // loads the `laguna-sampling.ts` extension and the request is for the
    // Laguna model; the rule itself is the captured extension's own transform
    // (`laguna_sampling.zig`).
    if (laguna_sampling.active and laguna_sampling.matches(wire.provider, wire.id)) {
        try applyLaguna(alloc, &f, req.tools.len);
    }

    var body: Writer.Allocating = .init(alloc);
    try body.writer.writeByte('{');
    for (f.list.items, 0..) |field, i| {
        if (i != 0) try body.writer.writeByte(',');
        try pi_args.writeJsonString(&body.writer, field.key);
        try body.writer.writeByte(':');
        try body.writer.writeAll(field.raw);
    }
    try body.writer.writeByte('}');
    return body.toOwnedSlice();
}

/// P04: the Laguna sampling rule on the request's fields.
///
/// The rule is the captured extension's own transform (`laguna_sampling.zig`):
/// the request keeps its own fields and gains the Laguna ones — the
/// temperature (0.7, or `PI_LAGUNA_TEMPERATURE` when it names a number
/// between 0 and 2), `top_p` 0.95, `top_k` 20, `parallel_tool_calls` false,
/// the `chat_template_kwargs` with `enable_thinking` and
/// `preserve_thinking` true, and a reply ceiling of 8192 in the field the
/// request already had.
///
/// A temperature the environment names and that is not a number between 0 and
/// 2 fails the request: the extension throws with "PI_LAGUNA_TEMPERATURE must
/// be a number between 0 and 2", and pz keeps that wording in
/// `laguna_sampling.invalid_temperature_message`.
fn applyLaguna(alloc: Allocator, f: *Fields, tool_count: usize) IError!void {
    const configured = envz.getenv(laguna_sampling.temperature_env);
    const temperature = laguna_sampling.temperature(alloc, configured) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTemperature => return error.InvalidLagunaTemperature,
    };
    try f.putNumber("temperature", temperature);
    try f.putNumber("top_p", laguna_sampling.top_p);
    try f.putUnsigned("top_k", laguna_sampling.top_k);
    try f.put("parallel_tool_calls", "false");
    const kwargs = try laguna_sampling.chatTemplateKwargs(alloc, f.get("chat_template_kwargs"));
    try f.put("chat_template_kwargs", kwargs);
    // The reply ceiling: the field the request already carries, else
    // `max_tokens` (the captured rule).
    if (f.get("max_completion_tokens") != null) {
        try f.putUnsigned("max_completion_tokens", laguna_sampling.max_tokens);
    } else {
        try f.putUnsigned("max_tokens", laguna_sampling.max_tokens);
    }
    // The trace: one line per request, in the file the environment names.
    const trace_path = envz.getenv(laguna_sampling.trace_env);
    if (trace_path) |path| {
        if (path.len != 0) {
            const line = try laguna_sampling.traceLine(alloc, .{
                .model = f.get("model"),
                .temperature = f.get("temperature"),
                .top_p = f.get("top_p"),
                .top_k = f.get("top_k"),
                .max_tokens = f.get("max_tokens"),
                .max_completion_tokens = f.get("max_completion_tokens"),
                .parallel_tool_calls = f.get("parallel_tool_calls"),
                .chat_template_kwargs = f.get("chat_template_kwargs"),
                .tool_count = tool_count,
            });
            laguna_sampling.appendTrace(path, line) catch return error.LagunaTraceFailed;
        }
    }
}

fn writeWireTools(a: Allocator, w: *Writer, tools: []const providers.Tool, c: Compat, cache: bool) IError!void {
    try w.writeByte('[');
    for (tools, 0..) |tool, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
        try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, tool.name));
        try w.writeAll(",\"description\":");
        try pi_args.writeJsonString(w, try hc.sanitizeUtf8(a, tool.desc));
        try w.writeAll(",\"parameters\":");
        // `convertTools` (`openai-completions.js:1138-1170`): the strict schema and
        // `strict: true` for a tool that declares constrained sampling, the plain schema and
        // `strict: false` for every other tool — and no `strict` key at all for a model whose
        // compat says the endpoint rejects it.
        const resolved = try cs.parameters(a, tool.constrained_sampling, tool.schema, c.supports_strict_mode, null);
        if (resolved.strict) {
            try w.writeAll(resolved.parameters);
        } else {
            try w.writeAll(try schemaText(a, tool));
        }
        if (c.supports_strict_mode) try w.writeAll(if (resolved.strict) ",\"strict\":true" else ",\"strict\":false");
        try w.writeByte('}');
        if (c.cache_anthropic and cache and i == tools.len - 1) try w.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}");
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

test "H3 transform compares all24 actual oracle content rows without mutation" {
    try @import("c06_thinking_transform_test.zig").actualRows(struct {
        pub const groupMessages = group;
        pub const transformMessages = transform;
    });
}
