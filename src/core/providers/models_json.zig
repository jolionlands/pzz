//! models.json parsing: user-defined providers, models, headers, and api keys.
//!
//! Pure stdlib, no iog, no process spawning. This module turns the bytes of a
//! pi-compatible ~/.pz/models.json into a validated `Config`. `apiKey`
//! resolution is a pure function over an injected env lookup; when a key spec
//! names a command the caller receives the command string to execute itself.
//!
//! What this file implements (Wave 1 slice w1-models):
//!   - `loadFromPath`: reads the user-level registry file. A missing file is
//!     `null`, not a failure; a file that exists but is unreadable or does not
//!     describe a valid registry is an error, never a silent empty registry.
//!   - `buildRegistry`/`Registry`: the provider and model lists `--provider`
//!     and `--model` resolve against, built-ins first and the file's entries
//!     after, including the `provider/id:thinking` spelling of `--model`.
//!   - `Registry.providerKey`: the apiKey forms pi reads - a literal, a
//!     `$VAR`/`${VAR}` environment reference, and `!command`. The command
//!     form is split into argv and handed to the caller's `CommandRunner`
//!     (the app's process helper); this module never spawns and never builds
//!     a shell string from config data.
//!
//! What it deliberately does not implement: endpoint routing (which client
//! talks to which baseUrl), `--list-models` rendering (see app/list_models.zig,
//! which consumes `ModelEntry` as it stands), `auth print-api-key`, and any
//! merge with project-level registry files.
const std = @import("std");
const builtin_models = @import("models.zig");
const no_grow = @import("../no_grow.zig");

const Allocator = std.mem.Allocator;

/// Errors raised while interpreting models.json. `error.OutOfMemory` and the
/// `std.json.ParseError` family (SyntaxError, UnexpectedToken, ...) are also
/// part of every fallible entry point.
pub const Error = error{
    /// `api` was not one of the supported wire protocols.
    UnknownApi,
    /// A provider entry omitted `baseUrl`.
    MissingBaseUrl,
    /// Two provider entries shared a name.
    DuplicateProvider,
    /// A model entry was not an object or was missing a usable `id`.
    BadModel,
    /// `apiKey` was present but was not a string.
    BadApiKey,
    /// `headers` was present but was not an object of string values.
    BadHeaders,
    /// Top-level JSON was not an object of providers.
    BadConfig,
    /// An `apiKey` environment reference was unset or empty.
    KeyUnset,
    /// An `apiKey` of `!` alone (or only whitespace after it): no command to run.
    CommandEmpty,
    /// A provider declared `oauth` but no `baseUrl` came with it.
    MissingBaseUrlForOauth,
    /// A provider declared an `oauth` flow pz does not implement.
    UnsupportedOauth,
    /// A `cost` block was not an object of numbers.
    BadCost,
    /// A `samplingParams` block was not an object.
    BadSamplingParams,
    /// A `thinkingLevelMap` block was not an object of level names.
    BadThinkingLevelMap,
    /// An `inputLimits` block was not the shape pi reads.
    BadInputLimits,
};

const LoadError = Error || Allocator.Error || std.json.ParseError(std.json.Scanner);

// ── Wire protocol kinds ────────────────────────────────────────────────

/// The dialects pi 1.4.0 speaks.
///
/// The nine chat dialects are the ones a model can be served by; the
/// decision and classifier dialects are the ones pi's newer providers add,
/// and pi answers those with `classify`, never with a chat stream. Every id
/// pi names is known here, so a file that names one pz cannot use is refused
/// by name, not by an unknown-api error.
pub const Api = enum {
    openai_completions,
    openai_responses,
    anthropic_messages,
    google_generative_ai,
    mistral_conversations,
    bedrock_converse_stream,
    openai_codex_responses,
    azure,
    pi_messages,
    openai_decisions,
    llama_cpp_classify,
    /// pi's typesafe system-one dialect. The cloudflare one is
    /// `cloudflare_system_one`; the two share one writer module
    /// (`system_one.zig`).
    system_one,
    cloudflare_system_one,

    pub fn name(self: Api) []const u8 {
        return @tagName(self);
    }

    /// The dialect id pi 1.4.0 uses: the string a models.json `api` field
    /// names.
    pub fn dialectId(self: Api) []const u8 {
        for (dialects) |dialect| {
            if (dialect.api == self) return dialect.id;
        }
        // Every dialect has a row in the registry; the registry test says
        // so, and the tag name is only the answer for a dialect the
        // registry does not know.
        return @tagName(self);
    }

    /// Whether pz has a Pi-shaped request writer for the dialect.
    ///
    /// This is about the writer, not about chat: a classifier dialect has one
    /// too, and it builds the classifier's body rather than a chat request.
    /// Use `streamsPiChat` for the chat gate.
    pub fn hasPiWriter(self: Api) bool {
        for (dialects) |dialect| {
            if (dialect.api == self) return dialect.writer != null;
        }
        return false;
    }

    /// Whether pi's chat path streams the dialect.
    ///
    /// Pi resolves a chat model's `api` through its api registry
    /// (`pi-ai/dist/compat.js` `BUILTIN_APIS`, read back by
    /// `getApiProvider`), which holds the chat dialects only; a classifier
    /// dialect is reached through pi's classifier registry
    /// (`classifiers.<api>.classify`). So a dialect is a chat dialect when
    /// pz has its writer and pi runs `stream` for it (`Dialect.kind`).
    pub fn streamsPiChat(self: Api) bool {
        for (dialects) |dialect| {
            if (dialect.api == self) return dialect.writer != null and dialect.kind == .chat;
        }
        return false;
    }

    /// Admit only dialects pi's chat path can stream. Native callers do not use this.
    ///
    /// A classifier dialect is refused here even though its writer landed:
    /// pi has no chat implementation for it (see `dialects`). The refusal
    /// names the dialect: `lastRefusedDialect` keeps it for the report that
    /// prints it, and `piRefusalMessage` is the text.
    pub fn requirePi(self: Api) error{PiDialectNotPorted}!void {
        if (self.streamsPiChat()) return;
        refused_dialect = self.dialectId();
        return error.PiDialectNotPorted;
    }
};

/// One row per dialect: the id pi 1.4.0 names, the dialect it selects, the
/// provider module that writes the dialect's requests, and whether pi runs
/// it as a chat dialect or as a classifier.
///
/// `writer` is the gate. It is null until the writer package lands, so
/// opening a dialect is one line: the writer's package flips its row and
/// adds the module to the provider registry.
pub const Dialect = struct {
    /// The dialect id: the string a models.json `api` field names.
    id: []const u8,
    /// The dialect the id selects.
    api: Api,
    /// The provider module that writes the dialect's requests, or null when
    /// pz has no Pi-shaped writer for it yet.
    writer: ?[]const u8,
    /// What pi does with the dialect: `chat` streams a reply
    /// (`api.<id>.stream`), `classifier` answers typed questions
    /// (`classifiers.<id>.classify`).
    kind: Kind = .chat,

    pub const Kind = enum {
        chat,
        classifier,
    };
};

/// Every dialect pi 1.4.0 speaks.
///
/// The nine chat dialects come first, then the classifier dialects pi's newer
/// providers add. The writer of a dialect is null until its writer package
/// lands: the gate opens one dialect at a time, as each Pi-shaped writer
/// lands. Every row has its writer now, so what the chat gate still decides
/// is `kind`.
///
/// The decision on the classifier dialects, and the Pi line that decides it:
///
///   * Pi's chat path resolves a model's `api` through the api registry in
///     `pi-ai/dist/compat.js:109-120` (`BUILTIN_APIS`), read back by
///     `getApiProvider` (`:76`). That registry lists the chat dialects only -
///     `anthropic-messages`, `openai-completions`, `openai-responses`,
///     `openai-codex-responses`, `azure-openai-responses`,
///     `google-generative-ai`, `google-vertex`, `mistral-conversations`,
///     `bedrock-converse-stream`, `pi-messages`. (`google-vertex` is the one
///     chat dialect of pi's ten that pz has no client for, so it has no row
///     here; a models.json `api` naming it is an unknown api, not a refused
///     one.) The classifier dialects are not in that registry: they appear
///     only in the `classifiers` maps, as `{ classify }` and with no `stream`
///     (`pi-ai/dist/api/openai-decisions.lazy.js`,
///     `llama-cpp-classify.lazy.js`, `typesafe-system-one.lazy.js`,
///     `cloudflare-workers-ai-system-one.lazy.js`).
///   * So a models.json *chat* model that names one of them - models.json
///     definitions are chat models, `pi-coding-agent/dist/core/provider-composer.js`
///     `modelFromJson` sets no `type` and `applyModelsJson` matches chat only -
///     reaches `composeModelProvider`'s `streamWith`, which asks
///     `getApiProvider(model.api)` and, finding nothing, throws
///     `No API provider registered for api: ${model.api}`
///     (`pi-coding-agent/dist/core/provider-composer.js:377-388`, the same
///     line as `pi-ai/dist/compat.js:166`). `lazyStream` turns that failing
///     setup into the stream's `error` event, so the prompt fails with that
///     message and an empty assistant turn. Pi's docs put the same rule the
///     other way round: "Classifier models do not appear in `/model`"
///     (`pi-coding-agent/docs/models.md`).
///
/// Pi therefore refuses to stream these four dialects, and pz's chat path
/// refuses them the same way, with pi's own text (`piRefusalMessage`): the
/// four rows are the refusal fixtures - ported, but not chat. P-30a's
/// writers stay reachable through their own entry points (`decisions.zig`,
/// `classifier.zig`, `system_one.zig`), which is what a classifier provider
/// calls.
pub const dialects = [_]Dialect{
    // The four dialects pz has a client for. All four have a Pi-shaped writer
    // today: `pi_wire` (openai-completions), `openai.zig` P-20's
    // `openai-responses` builder, `anthropic_pi`, and `google`.
    .{ .id = "openai-completions", .api = .openai_completions, .writer = "pi_wire" },
    .{ .id = "openai-responses", .api = .openai_responses, .writer = "openai_responses" },
    .{ .id = "anthropic-messages", .api = .anthropic_messages, .writer = "anthropic_pi" },
    .{ .id = "google-generative-ai", .api = .google_generative_ai, .writer = "google" },
    // The five chat dialects 1.4.0 added. Their writers landed one at a time
    // (codex, azure, mistral, bedrock, pi_messages), each package flipping
    // its own row here and adding its module to the provider registry.
    .{ .id = "openai-codex-responses", .api = .openai_codex_responses, .writer = "codex" },
    .{ .id = "azure-openai-responses", .api = .azure, .writer = "azure" },
    .{ .id = "mistral-conversations", .api = .mistral_conversations, .writer = "mistral" },
    .{ .id = "bedrock-converse-stream", .api = .bedrock_converse_stream, .writer = "bedrock" },
    .{ .id = "pi-messages", .api = .pi_messages, .writer = "pi_messages" },
    // The classifier dialects 1.4.0 added (decisions, classifier,
    // system_one). They are not chat dialects: a model speaking one of them
    // is classified, never streamed, and the writer named here builds the
    // classifier's bodies and decodes its answers.
    .{ .id = "openai-decisions", .api = .openai_decisions, .writer = "decisions", .kind = .classifier },
    .{ .id = "llama-cpp-classify", .api = .llama_cpp_classify, .writer = "classifier", .kind = .classifier },
    .{ .id = "typesafe-system-one", .api = .system_one, .writer = "system_one", .kind = .classifier },
    .{ .id = "cloudflare-workers-ai-system-one", .api = .cloudflare_system_one, .writer = "system_one", .kind = .classifier },
};

/// The dialect an id names, or null when the id is not one pz knows.
///
/// The registry is the one place the ids live: a dialect that is not in it
/// is kept by name in the parsed file and refused when it is used.
pub fn dialectForId(id: []const u8) ?Api {
    for (dialects) |dialect| {
        if (std.mem.eql(u8, dialect.id, id)) return dialect.api;
    }
    return null;
}

/// The dialect the Pi gate refused last, by id.
///
/// A Zig error cannot carry the dialect, and the error code alone does not
/// say which dialect was refused, so the gate leaves the name here for the
/// report that prints it.
pub threadlocal var refused_dialect: ?[]const u8 = null;

/// The dialect the Pi gate refused last, or null when it refused none.
pub fn lastRefusedDialect() ?[]const u8 {
    return refused_dialect;
}

/// The refusal a Pi-profile run shows for a dialect pi cannot stream: pi's
/// own wording, `No API provider registered for api: <id>`
/// (`pi-ai/dist/compat.js:166`, and the same line in
/// `pi-coding-agent/dist/core/provider-composer.js`'s `streamWith` at `:388`,
/// which is the path a models.json provider takes).
///
/// The caller owns the memory.
pub fn piRefusalMessage(alloc: std.mem.Allocator, id: []const u8) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "No API provider registered for api: {s}", .{id});
}

// ── apiKey spec ────────────────────────────────────────────────────────

/// How a provider's apiKey string should be interpreted.
pub const KeyKind = enum {
    /// The spec is the key itself.
    literal,
    /// The spec interpolates environment variables (`$NAME`, `${NAME}`).
    template,
    /// The spec is a `!command` the caller must run to obtain the key.
    command,
};

/// The outcome of resolving a key spec. A `command` variant carries the
/// command line for the caller to execute; this module never spawns.
///
/// Both variants own their memory, and both carry secret-adjacent bytes (a
/// key, or the command that prints one): the caller releases one with
/// `freeResolvedKey`, never a bare `free`, so the bytes are wiped before the
/// allocator can hand them to the next request.
pub const ResolvedKey = union(enum) {
    literal: []u8,
    command: []u8,
};

/// Injected environment lookup: given a variable name, return its value or
/// null when unset. The returned slice only needs to outlive the resolve
/// call: `resolveKey` copies what it needs before the next lookup.
pub const EnvLookup = *const fn (name: []const u8) ?[]const u8;

/// The provider-scoped environment values (pi's `auth.json` `env` block).
///
/// They are used before the process environment: a provider can carry its
/// own values without the user exporting them.
pub const EnvScope = struct {
    values: []const EnvValue = &.{},

    pub const EnvValue = struct {
        name: []const u8,
        value: []const u8,
    };

    /// The value of `name` in this scope, or null when the scope does not
    /// name it.
    pub fn get(self: EnvScope, name: []const u8) ?[]const u8 {
        for (self.values) |v| {
            if (std.mem.eql(u8, v.name, name)) return v.value;
        }
        return null;
    }
};

/// Classify an apiKey spec string without consulting the environment.
///
/// A leading `!` marks a command. A spec containing `$` is a template that
/// interpolates environment variables (`$NAME`, `${NAME}`; `$$` and `$!` are
/// literal `$` and `!`). Everything else is the key itself: a bare word is a
/// literal, exactly as pi reads it, so `sk123` is the key `sk123` and not the
/// name of an environment variable.
pub fn keyKind(spec: []const u8) KeyKind {
    if (spec.len > 0 and spec[0] == '!') return .command;
    if (std.mem.indexOfScalar(u8, spec, '$') != null) return .template;
    return .literal;
}

fn isEnvName(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// True when `s` is a portable environment variable name.
fn isEnvVarName(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_') return false;
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// Resolve an apiKey spec against an injected env lookup.
/// - literal: the spec is the key, returned verbatim.
/// - template: `$NAME` / `${NAME}` are substituted from the environment;
///   `$$` is a literal `$` and `$!` a literal `!`. A missing or empty
///   variable is `error.KeyUnset`.
/// - command (`!cmd`): returned as the command variant for the caller to run.
pub fn resolveKey(alloc: std.mem.Allocator, spec: []const u8, env: EnvLookup, scope: ?EnvScope) (Error || std.mem.Allocator.Error)!ResolvedKey {
    if (spec.len == 0) return error.KeyUnset;
    return switch (keyKind(spec)) {
        .literal => .{ .literal = try alloc.dupe(u8, spec) },
        .command => blk: {
            const cmd = spec[1..];
            if (cmd.len == 0) return error.CommandEmpty;
            break :blk .{ .command = try alloc.dupe(u8, cmd) };
        },
        .template => .{ .literal = try resolveTemplate(alloc, spec, env, scope) },
    };
}

/// Expand a `$NAME` / `${NAME}` template. The result is owned by the caller.
///
/// A name in the provider's own scope wins over the process environment.
fn resolveTemplate(alloc: std.mem.Allocator, spec: []const u8, env: EnvLookup, scope: ?EnvScope) (Error || std.mem.Allocator.Error)![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < spec.len) {
        const c = spec[i];
        if (c != '$') {
            try out.append(alloc, c);
            i += 1;
            continue;
        }
        // '$' at the end, or '$' followed by a non-name character, is literal.
        if (i + 1 >= spec.len) {
            try out.append(alloc, '$');
            i += 1;
            continue;
        }
        if (spec[i + 1] == '$') {
            try out.append(alloc, '$');
            i += 2;
            continue;
        }
        if (spec[i + 1] == '!') {
            try out.append(alloc, '!');
            i += 2;
            continue;
        }
        var name: []const u8 = undefined;
        const start = i;
        if (spec[i + 1] == '{') {
            const close = std.mem.indexOfScalarPos(u8, spec, i + 2, '}') orelse {
                // Unterminated '${' is literal text, not a silent empty value.
                try out.append(alloc, '$');
                i += 1;
                continue;
            };
            name = spec[i + 2 .. close];
            i = close + 1;
        } else {
            var j = i + 1;
            while (j < spec.len and (std.ascii.isAlphanumeric(spec[j]) or spec[j] == '_')) j += 1;
            name = spec[i + 1 .. j];
            i = j;
        }
        if (!isEnvVarName(name)) {
            // Not a variable reference: keep the text as written.
            try out.appendSlice(alloc, spec[start..i]);
            continue;
        }
        const scoped: ?[]const u8 = if (scope) |s| s.get(name) else null;
        const val = scoped orelse env(name) orelse return error.KeyUnset;
        if (val.len == 0) return error.KeyUnset;
        // The lookup's buffer is only valid until the next lookup, so the
        // value is copied out before the loop asks for another one.
        try out.appendSlice(alloc, val);
    }
    return out.toOwnedSlice(alloc);
}

/// Wipe a key in place: after this the slice holds zeros, not the secret.
///
/// `std.crypto.secureZero` is the codebase's way of clearing a secret in place
/// (`mcp/http_client.zig`'s auth header, `providers/hub.zig`'s
/// `Secret.deinit`), and a key that came out of `resolveKey` is wiped with it
/// before the copy goes back to its allocator.
fn wipeKey(key: []u8) void {
    std.crypto.secureZero(u8, key);
}

/// Release a slice `resolveKey` returned: wipe it, then free it.
///
/// A resolved key is a secret, and so is the command text that prints one.
/// Freeing without wiping leaves the bytes in the heap for whatever allocation
/// lands there next to read, so this - not a bare `free` - is how a resolved
/// key is released.
pub fn freeResolvedKey(alloc: Allocator, key: []u8) void {
    wipeKey(key);
    alloc.free(key);
}

// ── Compat (opaque subset) ─────────────────────────────────────────────

/// A raw compat value, preserved verbatim. Compat is an opaque subset here:
/// pz stores what the file declared and leaves interpretation to the caller.
pub const CompatValue = union(enum) {
    null,
    bool: bool,
    integer: i64,
    float: f64,
    string: []const u8,
    /// An object, kept as its own entries, so a caller can read a nested
    /// setting (pi's `compat.chatTemplateKwargs`).
    object: []const CompatEntry,
    /// An array, kept as its own items. pi's `samplingParams` is
    /// `Record(String, Unknown)` and its routing settings carry lists
    /// (`openRouterRouting.order`, `vercelGatewayRouting.only`), so a list is
    /// a value pi honours and sends, not a setting to refuse.
    array: []const CompatValue,
    /// A JSON shape pz keeps only as "present": nothing pi reads is written
    /// from it.
    other,
};

pub const CompatEntry = struct {
    key: []const u8,
    value: CompatValue,
};

pub const Compat = struct {
    entries: []const CompatEntry = &.{},

    pub fn get(self: Compat, key: []const u8) ?CompatValue {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }
};

/// The value of `key` in a list of compat entries.
pub fn compatEntry(entries: []const CompatEntry, key: []const u8) ?CompatValue {
    for (entries) |e| {
        if (std.mem.eql(u8, e.key, key)) return e.value;
    }
    return null;
}

/// The entries of an object-shaped compat value, or null when the value is
/// not an object.
pub fn compatObject(value: CompatValue) ?[]const CompatEntry {
    return switch (value) {
        .object => |entries| entries,
        else => null,
    };
}

// ── OAuth ───────────────────────────────────────────────────────────────

/// pi's provider-level `oauth`. Only the Radius flow exists today.
pub const OAuth = enum {
    radius,

    pub fn name(self: OAuth) []const u8 {
        return @tagName(self);
    }
};

const oauth_map = std.StaticStringMap(OAuth).initComptime(.{
    .{ "radius", .radius },
});

// ── Thinking levels ────────────────────────────────────────────────────

/// What a `thinkingLevelMap` says about one thinking level.
///
/// `unset` means the level is not in the map, so pz's own spelling stands.
/// `unsupported` means the map named the level with a null: the model does
/// not offer that level, and pz leaves it out of the request.
pub const LevelValue = union(enum) {
    unset,
    unsupported,
    value: []const u8,
};

/// pi's `thinkingLevelMap`: the wire value each thinking level takes for one
/// model. A level that is absent keeps pz's own spelling; a level that maps
/// to `null` is not supported by that model and is left out of the request.
pub const ThinkingLevelMap = struct {
    off: LevelValue = .unset,
    minimal: LevelValue = .unset,
    low: LevelValue = .unset,
    medium: LevelValue = .unset,
    high: LevelValue = .unset,
    xhigh: LevelValue = .unset,
    max: LevelValue = .unset,

    /// The wire value for `level`, or null when the level is not mapped or
    /// is not supported.
    pub fn wire(self: ThinkingLevelMap, level: []const u8) ?[]const u8 {
        return switch (self.forLevel(level)) {
            .value => |v| v,
            else => null,
        };
    }

    /// True when the map says the model does not support `level`.
    pub fn unsupported(self: ThinkingLevelMap, level: []const u8) bool {
        return switch (self.forLevel(level)) {
            .unsupported => true,
            else => false,
        };
    }

    /// The value of `level`, set by name.
    pub fn setLevel(self: *ThinkingLevelMap, level: []const u8, value: LevelValue) void {
        if (std.mem.eql(u8, level, "off")) {
            self.off = value;
        } else if (std.mem.eql(u8, level, "minimal")) {
            self.minimal = value;
        } else if (std.mem.eql(u8, level, "low")) {
            self.low = value;
        } else if (std.mem.eql(u8, level, "medium")) {
            self.medium = value;
        } else if (std.mem.eql(u8, level, "high")) {
            self.high = value;
        } else if (std.mem.eql(u8, level, "xhigh")) {
            self.xhigh = value;
        } else if (std.mem.eql(u8, level, "max")) {
            self.max = value;
        }
    }

    fn forLevel(self: ThinkingLevelMap, level: []const u8) LevelValue {
        if (std.mem.eql(u8, level, "off")) return self.off;
        if (std.mem.eql(u8, level, "minimal")) return self.minimal;
        if (std.mem.eql(u8, level, "low")) return self.low;
        if (std.mem.eql(u8, level, "medium")) return self.medium;
        if (std.mem.eql(u8, level, "high")) return self.high;
        if (std.mem.eql(u8, level, "xhigh")) return self.xhigh;
        if (std.mem.eql(u8, level, "max")) return self.max;
        return .unset;
    }
};

// ── Cost ────────────────────────────────────────────────────────────────

/// The price of a million tokens, in the unit pi's models.json uses: US
/// dollars. pz's own table (`models.zig`) counts micents, so `micents`
/// converts.
pub const CostRates = struct {
    input: f64 = 0,
    output: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,

    /// The same rates in pz's own unit: micents per million tokens.
    pub fn micents(self: CostRates) builtin_models.CostRates {
        return .{
            .in = micentsPerMillion(self.input),
            .out = micentsPerMillion(self.output),
            .cr = micentsPerMillion(self.cache_read),
            .cw = micentsPerMillion(self.cache_write),
        };
    }
};

/// Dollars per million tokens, in pz's own unit.
pub fn micentsPerMillion(dollars: f64) u64 {
    if (!(dollars > 0)) return 0;
    const scaled = dollars * 100;
    if (scaled >= @as(f64, @floatFromInt(std.math.maxInt(u64)))) return std.math.maxInt(u64);
    return @intFromFloat(@round(scaled));
}

/// A tier of pricing that applies once a request's input tokens are above
/// `input_tokens_above`.
pub const CostTier = struct {
    input_tokens_above: u64,
    rates: CostRates,
};

/// A model's pricing: the base rates and the tiers above them.
pub const Cost = struct {
    rates: CostRates = .{},
    tiers: []const CostTier = &.{},

    /// The rates that apply to a request with `input_tokens` input tokens:
    /// the last tier whose threshold the request passes, or the base rates.
    pub fn ratesFor(self: Cost, input_tokens: u64) CostRates {
        var out = self.rates;
        for (self.tiers) |t| {
            if (input_tokens > t.input_tokens_above) out = t.rates;
        }
        return out;
    }
};

/// One `samplingParams` entry: a name and the value every request to that
/// model starts from. The value is kept verbatim; pz does not second-guess
/// what a model asks for.
pub const SamplingParam = struct {
    key: []const u8,
    value: CompatValue,
};

/// pi 1.4.0 `samplingParamsByThinkingLevel`: the `samplingParams` of one
/// thinking level, merged over the model's `samplingParams` for a request
/// at that level (`resolveSamplingParams`).
pub const LevelSamplingParams = struct {
    level: []const u8,
    params: []const SamplingParam,
};

// ── Model ──────────────────────────────────────────────────────────────

/// pi 1.4.0 `inputLimits.images.resize` (`model-schema.js`
/// `modelImageResizeOptions`): the limits a picture has to fit before it
/// enters a request. A field the model does not name keeps pi's default.
pub const ImageResize = struct {
    max_width: ?u32 = null,
    max_height: ?u32 = null,
    /// The size of the base64 payload, in bytes.
    max_bytes: ?u32 = null,
    jpeg_quality: ?u32 = null,
};

/// pi 1.4.0 `inputLimits.images`. The hard request limits pi keeps for later
/// (`maxPerMessage`, `maxPerRequest`) are not read: pi does not rewrite or
/// reject history on them either.
pub const ImageLimits = struct {
    resize: ?ImageResize = null,
};

/// pi 1.4.0 `inputLimits`: the limits of what a model takes. Only the image
/// resize profile is read; `maxRequestBytes` is not.
pub const InputLimits = struct {
    images: ?ImageLimits = null,
};

pub const Model = struct {
    /// pi 1.4.0 `samplingParamsByThinkingLevel`.
    sampling_params_by_level: []const LevelSamplingParams = &.{},
    id: []const u8,
    name: []const u8,
    reasoning: bool,
    input: []const []const u8,
    context_window: u32,
    max_tokens: u32,
    compat: Compat,
    /// The dialect this model speaks, when it differs from the provider's.
    api: ?Api,
    /// The dialect as the file wrote it, kept when pz does not know it, so
    /// the refusal can name it instead of falling back to the provider's.
    api_name: ?[]const u8 = null,
    /// The endpoint this model lives on, when it differs from the provider's.
    base_url: ?[]const u8,
    /// The headers this model adds on top of the provider's.
    headers: []const Header,
    /// This model's pricing, when the file states it.
    cost: ?Cost,
    /// The sampling defaults every request to this model starts from.
    sampling_params: []const SamplingParam,
    /// The thinking vocabulary this model expects.
    thinking_level_map: ?ThinkingLevelMap,
    /// pi 1.4.0 `inputLimits`: the limits of what the model takes.
    input_limits: ?InputLimits = null,

    pub fn modelSupports(self: Model, modality: []const u8) bool {
        for (self.input) |m| {
            if (std.mem.eql(u8, m, modality)) return true;
        }
        return false;
    }
};

// ── Provider ───────────────────────────────────────────────────────────

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// pi's `modelOverrides`: a per-model patch for a provider pz does not
/// host. The ids are kept so an entry can be recognised as a
/// declaration-only provider, which owns no endpoint of its own.
///
/// Every field is optional: an override names only what it changes, and
/// the rest of the model stands.
pub const ModelOverride = struct {
    sampling_params_by_level: []const LevelSamplingParams = &.{},
    id: []const u8,
    name: ?[]const u8 = null,
    reasoning: ?bool = null,
    input: ?[]const []const u8 = null,
    context_window: ?u32 = null,
    max_tokens: ?u32 = null,
    cost: ?CostPatch = null,
    sampling_params: []const SamplingParam = &.{},
    headers: []const Header = &.{},
    compat: Compat = .{},
    thinking_level_map: ?ThinkingLevelMap = null,
    input_limits: ?InputLimits = null,
};

pub const Provider = struct {
    name: []const u8,
    /// The endpoint. Null for a declaration-only entry (pi's
    /// `modelOverrides` with no `baseUrl`): such an entry patches a
    /// provider pz does not host and can never be called, so the client
    /// builder refuses it instead of guessing a host.
    base_url: ?[]const u8,
    /// The wire protocol. Null only for a declaration-only entry, or for a
    /// dialect pz does not know.
    api: ?Api,
    /// The dialect as the file wrote it, kept when pz does not know it, so
    /// the refusal can name it instead of falling back to another dialect.
    api_name: ?[]const u8 = null,
    /// Raw apiKey spec (literal, `$VAR` template, or `!command`), null when
    /// unset.
    api_key: ?[]const u8,
    headers: []const Header,
    /// pi's `authHeader`: present the key as `Authorization: Bearer`
    /// instead of the dialect's own header.
    auth_header: bool,
    /// pi's provider-level `compat` object.
    compat: Compat,
    /// pi's `oauth` flow. Only `radius` exists; a provider that names one
    /// must also name a `baseUrl`, and pz refuses a flow it cannot run.
    oauth: ?OAuth = null,
    model_overrides: []const ModelOverride,
    models: []const Model,
};

// ── Config ─────────────────────────────────────────────────────────────

/// An owned, fully-parsed models.json. Free with `deinit`; every slice it
/// exposes is owned by the config's arena.
pub const Config = struct {
    arena: no_grow.Arena,
    providers: []const Provider,

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Look up a provider by its declared name.
    pub fn get(self: Config, name: []const u8) ?Provider {
        for (self.providers) |p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }

    /// Look up a model as `provider/id`.
    pub fn findModel(self: Config, provider: []const u8, id: []const u8) ?Model {
        const p = self.get(provider) orelse return null;
        for (p.models) |m| {
            if (std.mem.eql(u8, m.id, id)) return m;
        }
        return null;
    }
};

// ── Parsing helpers ────────────────────────────────────────────────────

fn objOf(v: std.json.Value) ?std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}

fn strOf(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn boolOf(obj: std.json.ObjectMap, key: []const u8, default: bool) bool {
    const v = obj.get(key) orelse return default;
    return switch (v) {
        .bool => |b| b,
        else => default,
    };
}

/// Read an optional non-negative integer field. Accepts an integer or a
/// float (truncated); returns null when absent, negative, or not numeric.
fn optU32Of(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(@min(i, @as(i64, std.math.maxInt(u32)))) else null,
        .float => |f| if (f >= 0) @intFromFloat(@min(f, @as(f64, std.math.maxInt(u32)))) else null,
        else => null,
    };
}

fn parseInput(alloc: Allocator, v: std.json.Value) Allocator.Error![]const []const u8 {
    const arr = switch (v) {
        .array => |a| a,
        else => return &.{},
    };
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer list.deinit(alloc);
    for (arr.items) |item| {
        const s = switch (item) {
            .string => |x| x,
            else => continue,
        };
        try list.append(alloc, s);
    }
    return list.toOwnedSlice(alloc);
}

fn parseCompat(alloc: Allocator, v: std.json.Value) Allocator.Error!Compat {
    const obj = objOf(v) orelse return .{};
    return .{ .entries = try parseCompatEntries(alloc, obj) };
}

fn parseCompatEntries(alloc: Allocator, obj: std.json.ObjectMap) Allocator.Error![]const CompatEntry {
    var list: std.ArrayListUnmanaged(CompatEntry) = .empty;
    errdefer list.deinit(alloc);
    for (obj.keys()) |k| {
        const entry_v = obj.get(k).?;
        try list.append(alloc, .{ .key = k, .value = try parseCompatValue(alloc, entry_v) });
    }
    return list.toOwnedSlice(alloc);
}

/// One opaque JSON value, kept verbatim. A nested object keeps its own
/// entries, so a caller can read a nested setting (pi's
/// `compat.chatTemplateKwargs`).
fn parseCompatValue(alloc: Allocator, v: std.json.Value) Allocator.Error!CompatValue {
    return switch (v) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
        .object => |o| .{ .object = try parseCompatEntries(alloc, o) },
        .array => |items| .{ .array = try parseCompatList(alloc, items.items) },
        else => .other,
    };
}

/// One JSON array as compat values, in order.
fn parseCompatList(alloc: Allocator, items: []const std.json.Value) Allocator.Error![]const CompatValue {
    const out = try alloc.alloc(CompatValue, items.len);
    for (items, out) |item, *slot| slot.* = try parseCompatValue(alloc, item);
    return out;
}

/// pi 1.4.0 `inputLimits` (`model-schema.js` `ModelInputLimitsSchema`). Only
/// the image resize profile is read: the request limits pi keeps for later are
/// not part of what pz sends.
fn parseInputLimits(v: std.json.Value) Error!InputLimits {
    const obj = objOf(v) orelse return error.BadInputLimits;
    var limits: InputLimits = .{};
    if (obj.get("images")) |iv| {
        const images_obj = objOf(iv) orelse return error.BadInputLimits;
        var images: ImageLimits = .{};
        if (images_obj.get("resize")) |rv| {
            const resize_obj = objOf(rv) orelse return error.BadInputLimits;
            images.resize = .{
                .max_width = optU32Of(resize_obj, "maxWidth"),
                .max_height = optU32Of(resize_obj, "maxHeight"),
                .max_bytes = optU32Of(resize_obj, "maxBytes"),
                .jpeg_quality = optU32Of(resize_obj, "jpegQuality"),
            };
        }
        limits.images = images;
    }
    return limits;
}

/// pi's `mergeInputLimits` (`provider-composer.js:26-42`): the override names
/// only what it changes, and the rest of the model stands.
fn mergeInputLimits(base: ?InputLimits, over: ?InputLimits) ?InputLimits {
    const o = over orelse return base;
    var limits: InputLimits = base orelse .{};
    if (o.images) |over_images| {
        var images: ImageLimits = if (limits.images) |i| i else .{};
        if (over_images.resize) |over_resize| {
            var resize: ImageResize = if (images.resize) |r| r else .{};
            if (over_resize.max_width) |v| resize.max_width = v;
            if (over_resize.max_height) |v| resize.max_height = v;
            if (over_resize.max_bytes) |v| resize.max_bytes = v;
            if (over_resize.jpeg_quality) |v| resize.jpeg_quality = v;
            images.resize = resize;
        }
        limits.images = images;
    }
    return limits;
}

fn parseModel(alloc: Allocator, v: std.json.Value) LoadError!Model {
    const obj = objOf(v) orelse return error.BadModel;
    const id = strOf(obj, "id") orelse return error.BadModel;
    if (id.len == 0) return error.BadModel;

    var compat: Compat = .{};
    if (obj.get("compat")) |cv| compat = try parseCompat(alloc, cv);

    var input: []const []const u8 = &.{};
    if (obj.get("input")) |iv| input = try parseInput(alloc, iv);

    // A model may speak a different dialect than its provider, and live on
    // a different host: one provider can host models that differ in both.
    var api: ?Api = null;
    var api_name: ?[]const u8 = null;
    if (obj.get("api")) |av| {
        const s = switch (av) {
            .string => |x| x,
            else => return error.UnknownApi,
        };
        api_name = s;
        api = dialectForId(s);
    }

    var base_url: ?[]const u8 = null;
    if (obj.get("baseUrl")) |bv| {
        const s = switch (bv) {
            .string => |x| x,
            else => return error.MissingBaseUrl,
        };
        if (s.len == 0) return error.MissingBaseUrl;
        base_url = s;
    }

    var headers: []const Header = &.{};
    if (obj.get("headers")) |hv| headers = try parseHeaders(alloc, hv);

    var cost: ?Cost = null;
    if (obj.get("cost")) |cv| cost = try parseCost(alloc, cv);

    var sampling_params: []const SamplingParam = &.{};
    if (obj.get("samplingParams")) |sv| sampling_params = try parseSamplingParams(alloc, sv);

    var thinking_level_map: ?ThinkingLevelMap = null;
    if (obj.get("thinkingLevelMap")) |tv| thinking_level_map = try parseThinkingLevelMap(tv);

    var by_level: []const LevelSamplingParams = &.{};
    if (obj.get("samplingParamsByThinkingLevel")) |sv| by_level = try parseSamplingParamsByLevel(alloc, sv);

    var input_limits: ?InputLimits = null;
    if (obj.get("inputLimits")) |lv| input_limits = try parseInputLimits(lv);

    return .{
        .sampling_params_by_level = by_level,
        .id = id,
        .name = strOf(obj, "name") orelse id,
        .reasoning = boolOf(obj, "reasoning", false),
        .input = input,
        .context_window = optU32Of(obj, "contextWindow") orelse 0,
        .max_tokens = optU32Of(obj, "maxTokens") orelse 0,
        .compat = compat,
        .api = api,
        .api_name = api_name,
        .base_url = base_url,
        .headers = headers,
        .cost = cost,
        .sampling_params = sampling_params,
        .thinking_level_map = thinking_level_map,
        .input_limits = input_limits,
    };
}

/// A number in a cost block. A value that is not a number, or is negative,
/// is a typo: it is refused rather than read as zero.
fn costNumber(v: std.json.Value) Error!f64 {
    const n: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.BadCost,
    };
    if (n < 0) return error.BadCost;
    return n;
}

/// pi's `cost`: the base rates of a model.
fn parseCost(alloc: Allocator, v: std.json.Value) (Allocator.Error || Error)!Cost {
    const obj = objOf(v) orelse return error.BadCost;
    var rates: CostRates = .{};
    if (obj.get("input")) |x| rates.input = try costNumber(x);
    if (obj.get("output")) |x| rates.output = try costNumber(x);
    if (obj.get("cacheRead")) |x| rates.cache_read = try costNumber(x);
    if (obj.get("cacheWrite")) |x| rates.cache_write = try costNumber(x);

    var tiers: std.ArrayListUnmanaged(CostTier) = .empty;
    errdefer tiers.deinit(alloc);
    if (obj.get("tiers")) |tv| {
        const arr = switch (tv) {
            .array => |a| a,
            else => return error.BadCost,
        };
        for (arr.items) |item| {
            const tobj = objOf(item) orelse return error.BadCost;
            const above = tobj.get("inputTokensAbove") orelse return error.BadCost;
            var tier: CostTier = .{ .input_tokens_above = @intFromFloat(@round(try costNumber(above))), .rates = .{} };
            if (tobj.get("input")) |x| tier.rates.input = try costNumber(x);
            if (tobj.get("output")) |x| tier.rates.output = try costNumber(x);
            if (tobj.get("cacheRead")) |x| tier.rates.cache_read = try costNumber(x);
            if (tobj.get("cacheWrite")) |x| tier.rates.cache_write = try costNumber(x);
            try tiers.append(alloc, tier);
        }
    }
    return .{ .rates = rates, .tiers = try tiers.toOwnedSlice(alloc) };
}

/// The rates an override names. A rate it does not name keeps the model's.
pub const CostPatch = struct {
    input: ?f64 = null,
    output: ?f64 = null,
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
    tiers: ?[]const CostTier = null,
};

/// pi's `cost` in a `modelOverrides` entry: every rate is optional.
fn parseCostPatch(alloc: Allocator, v: std.json.Value) (Allocator.Error || Error)!CostPatch {
    const obj = objOf(v) orelse return error.BadCost;
    var patch: CostPatch = .{};
    if (obj.get("input")) |x| patch.input = try costNumber(x);
    if (obj.get("output")) |x| patch.output = try costNumber(x);
    if (obj.get("cacheRead")) |x| patch.cache_read = try costNumber(x);
    if (obj.get("cacheWrite")) |x| patch.cache_write = try costNumber(x);
    if (obj.get("tiers")) |tv| {
        const arr = switch (tv) {
            .array => |a| a,
            else => return error.BadCost,
        };
        var tiers: std.ArrayListUnmanaged(CostTier) = .empty;
        errdefer tiers.deinit(alloc);
        for (arr.items) |item| {
            const tobj = objOf(item) orelse return error.BadCost;
            const above = tobj.get("inputTokensAbove") orelse return error.BadCost;
            var tier: CostTier = .{ .input_tokens_above = @intFromFloat(@round(try costNumber(above))), .rates = .{} };
            if (tobj.get("input")) |x| tier.rates.input = try costNumber(x);
            if (tobj.get("output")) |x| tier.rates.output = try costNumber(x);
            if (tobj.get("cacheRead")) |x| tier.rates.cache_read = try costNumber(x);
            if (tobj.get("cacheWrite")) |x| tier.rates.cache_write = try costNumber(x);
            try tiers.append(alloc, tier);
        }
        patch.tiers = try tiers.toOwnedSlice(alloc);
    }
    return patch;
}

/// pi's `samplingParams`: an object of arbitrary values. The values are
/// kept verbatim, so a model can ask for a setting pz does not model.
fn parseSamplingParams(alloc: Allocator, v: std.json.Value) (Allocator.Error || Error)![]const SamplingParam {
    const obj = objOf(v) orelse return error.BadSamplingParams;
    var list: std.ArrayListUnmanaged(SamplingParam) = .empty;
    errdefer list.deinit(alloc);
    for (obj.keys()) |k| {
        const entry_v = obj.get(k).?;
        try list.append(alloc, .{ .key = k, .value = try parseCompatValue(alloc, entry_v) });
    }
    return list.toOwnedSlice(alloc);
}

/// pi 1.4.0 `samplingParamsByThinkingLevel`: an object whose level keys each
/// hold a `samplingParams` object. Keys that are not levels are not part of
/// the schema and are not read.
fn parseSamplingParamsByLevel(alloc: Allocator, v: std.json.Value) (Allocator.Error || Error)![]const LevelSamplingParams {
    const obj = objOf(v) orelse return error.BadSamplingParams;
    var list: std.ArrayListUnmanaged(LevelSamplingParams) = .empty;
    errdefer list.deinit(alloc);
    for (obj.keys()) |k| {
        if (!isThinkingLevelName(k)) continue;
        try list.append(alloc, .{ .level = k, .params = try parseSamplingParams(alloc, obj.get(k).?) });
    }
    return list.toOwnedSlice(alloc);
}

/// pi 1.4.0 `mergeSamplingParamsByThinkingLevel`: per level, the override's
/// keys over the base's.
pub fn mergeSamplingParamsByLevel(
    alloc: Allocator,
    base: []const LevelSamplingParams,
    over: []const LevelSamplingParams,
) Allocator.Error![]const LevelSamplingParams {
    var merged: std.ArrayListUnmanaged(LevelSamplingParams) = .empty;
    errdefer merged.deinit(alloc);
    for (base) |p| try merged.append(alloc, p);
    for (over) |p| {
        var replaced = false;
        for (merged.items, 0..) |*m, i| {
            if (!std.mem.eql(u8, m.level, p.level)) continue;
            replaced = true;
            merged.items[i].params = try mergeSamplingParams(alloc, m.params, p.params);
        }
        if (!replaced) try merged.append(alloc, p);
    }
    return merged.toOwnedSlice(alloc);
}

/// The thinking levels pi's `thinkingLevelMap` may name.
const thinking_level_names = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };

fn isThinkingLevelName(name: []const u8) bool {
    for (thinking_level_names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

/// pi's `thinkingLevelMap`: the wire value for each thinking level. A level
/// named with a null is not supported by the model and is left out of the
/// request. A name pz does not know is refused: a typo would otherwise
/// leave the level unmapped.
fn parseThinkingLevelMap(v: std.json.Value) Error!ThinkingLevelMap {
    const obj = objOf(v) orelse return error.BadThinkingLevelMap;
    for (obj.keys()) |k| {
        if (!isThinkingLevelName(k)) return error.BadThinkingLevelMap;
    }
    var out: ThinkingLevelMap = .{};
    for (obj.keys()) |k| {
        const entry = obj.get(k).?;
        const value: LevelValue = switch (entry) {
            .null => .unsupported,
            .string => |s| .{ .value = s },
            else => return error.BadThinkingLevelMap,
        };
        out.setLevel(k, value);
    }
    return out;
}

fn parseModels(alloc: Allocator, v: std.json.Value) LoadError![]const Model {
    const arr = switch (v) {
        .array => |a| a,
        else => return &.{},
    };
    var list: std.ArrayListUnmanaged(Model) = .empty;
    errdefer list.deinit(alloc);
    for (arr.items) |item| {
        try list.append(alloc, try parseModel(alloc, item));
    }
    return list.toOwnedSlice(alloc);
}

fn parseHeaders(alloc: Allocator, v: std.json.Value) (Allocator.Error || Error)![]const Header {
    const obj = objOf(v) orelse return error.BadHeaders;
    var list: std.ArrayListUnmanaged(Header) = .empty;
    errdefer list.deinit(alloc);
    for (obj.keys()) |k| {
        const hv = obj.get(k).?;
        const val = switch (hv) {
            .string => |s| s,
            else => return error.BadHeaders,
        };
        try list.append(alloc, .{ .name = k, .value = val });
    }
    return list.toOwnedSlice(alloc);
}

/// pi's `modelOverrides`: a map of model id to a patch object. Every field
/// is optional: the patch names only what it changes.
fn parseModelOverrides(alloc: Allocator, v: std.json.Value) (Allocator.Error || Error)![]const ModelOverride {
    const obj = objOf(v) orelse return error.BadConfig;
    var list: std.ArrayListUnmanaged(ModelOverride) = .empty;
    errdefer list.deinit(alloc);
    for (obj.keys()) |k| {
        const entry_v = obj.get(k).?;
        const entry_obj = objOf(entry_v) orelse return error.BadConfig;
        var compat: Compat = .{};
        if (entry_obj.get("compat")) |cv| compat = try parseCompat(alloc, cv);

        var name: ?[]const u8 = null;
        if (entry_obj.get("name")) |nv| {
            const s = switch (nv) {
                .string => |x| x,
                else => return error.BadConfig,
            };
            if (s.len == 0) return error.BadConfig;
            name = s;
        }

        var reasoning: ?bool = null;
        if (entry_obj.get("reasoning")) |_| reasoning = boolOf(entry_obj, "reasoning", false);

        var input: ?[]const []const u8 = null;
        if (entry_obj.get("input")) |iv| input = try parseInput(alloc, iv);

        var cost: ?CostPatch = null;
        if (entry_obj.get("cost")) |cv| cost = try parseCostPatch(alloc, cv);

        var sampling_params: []const SamplingParam = &.{};
        if (entry_obj.get("samplingParams")) |sv| sampling_params = try parseSamplingParams(alloc, sv);

        var headers: []const Header = &.{};
        if (entry_obj.get("headers")) |hv| headers = try parseHeaders(alloc, hv);

        var thinking_level_map: ?ThinkingLevelMap = null;
        if (entry_obj.get("thinkingLevelMap")) |tv| thinking_level_map = try parseThinkingLevelMap(tv);

        var by_level: []const LevelSamplingParams = &.{};
        if (entry_obj.get("samplingParamsByThinkingLevel")) |sv| by_level = try parseSamplingParamsByLevel(alloc, sv);

        var input_limits: ?InputLimits = null;
        if (entry_obj.get("inputLimits")) |lv| input_limits = try parseInputLimits(lv);

        try list.append(alloc, .{
            .sampling_params_by_level = by_level,
            .id = k,
            .name = name,
            .reasoning = reasoning,
            .input = input,
            .context_window = optU32Of(entry_obj, "contextWindow"),
            .max_tokens = optU32Of(entry_obj, "maxTokens"),
            .cost = cost,
            .sampling_params = sampling_params,
            .headers = headers,
            .compat = compat,
            .thinking_level_map = thinking_level_map,
            .input_limits = input_limits,
        });
    }
    return list.toOwnedSlice(alloc);
}

/// Provider-level field names. A root key that carries one of these is a
/// provider's own field, not the name of a provider: that is how a provider
/// literally named "providers" is told apart from pi's `{"providers": {...}}`
/// wrapper.
const provider_field_names = [_][]const u8{
    "name",
    "baseUrl",
    "api",
    "apiKey",
    "headers",
    "authHeader",
    "compat",
    "models",
    "modelOverrides",
    "oauth",
};

fn isProviderFieldName(name: []const u8) bool {
    for (provider_field_names) |f| {
        if (std.mem.eql(u8, f, name)) return true;
    }
    return false;
}

/// One built-in provider: the id pi names, the dialects it speaks, and the
/// endpoint pi gives it.
///
/// A models.json entry that names a built-in provider keeps the built-in
/// endpoint when the file names none, the way pi keeps a base model's own
/// `baseUrl` when the file names none (`applyModelsJson`).
pub const BuiltinProvider = struct {
    /// pi's provider id.
    id: []const u8,
    /// The dialects the provider speaks, in pi's order. A provider that
    /// speaks several (pi's `api` map) has no default: the model names the
    /// dialect.
    apis: []const Api,
    /// pi's endpoint for the provider; empty when pi names none.
    base_url: []const u8 = "",
};

/// The built-in providers pz names.
///
/// The three native providers are pz's own clients, which carry their own
/// endpoints, so their rows name no URL. The Pi-profile providers name the
/// endpoint pi gives them. Pi's `azure` provider is not a row: its endpoint
/// is per deployment (`azure_openai_config.zig`), not one URL.
pub const builtin_providers = [_]BuiltinProvider{
    .{ .id = "anthropic", .apis = &.{.anthropic_messages} },
    .{ .id = "openai", .apis = &.{.openai_responses} },
    .{ .id = "google", .apis = &.{.google_generative_ai} },
    // pi 1.4.0 moved `kimi-coding` from `anthropic-messages`
    // (`https://api.kimi.com/coding`) to `openai-completions`
    // (`https://api.kimi.com/coding/v1`).
    .{ .id = "kimi-coding", .apis = &.{.openai_completions}, .base_url = "https://api.kimi.com/coding/v1" },
    .{ .id = "meta", .apis = &.{.openai_responses}, .base_url = "https://api.meta.ai/v1" },
    .{ .id = "typesafe", .apis = &.{.system_one} },
    .{ .id = "openrouter", .apis = &.{ .anthropic_messages, .openai_completions }, .base_url = "https://openrouter.ai/api/v1" },
    .{ .id = "opencode", .apis = &.{ .anthropic_messages, .google_generative_ai, .openai_completions, .openai_responses } },
};

/// The built-in provider named `id`, or null when pz ships no such one.
pub fn builtinProvider(id: []const u8) ?BuiltinProvider {
    for (builtin_providers) |provider| {
        if (std.mem.eql(u8, provider.id, id)) return provider;
    }
    return null;
}

/// The dialect a models.json entry inherits when it names the built-in
/// provider `id` and no dialect of its own: the provider's own, when it
/// speaks exactly one. A provider that speaks several has no default, and
/// the model names the dialect.
pub fn builtinDialect(id: []const u8) ?Api {
    const provider = builtinProvider(id) orelse return null;
    if (provider.apis.len != 1) return null;
    return provider.apis[0];
}

/// A provider pz ships natively: the endpoint, the dialect and the key the
/// provider uses.
///
/// The providers the owner's Pi gets from a TypeScript extension are the
/// ones pz cannot read the file of (`core/providers/pi_ext_providers.zig`).
/// Their models are the profile's own, so this carries no model list.
pub const NativeModel = struct {
    id: []const u8,
    name: []const u8 = "",
    reasoning: bool = false,
    images: bool = false,
    context_window: u32 = 0,
    max_tokens: u32 = 0,
};

pub const NativeProvider = struct {
    /// pi's provider id.
    name: []const u8,
    /// The endpoint the provider answers on.
    base_url: []const u8,
    /// The dialect the provider speaks.
    api: Api,
    /// The environment variable that holds the provider's key. It becomes the
    /// provider's `apiKey` as a `$VAR` spec, the way a models.json names one.
    /// Empty for an OAuth-only provider: its credential is the profile's
    /// `auth.json` entry, not an environment key.
    api_key_env: []const u8 = "",
    /// The provider's own model catalog. Empty for an extension-provided
    /// provider whose models are the profile's; the Cloud Code Assist
    /// providers ship pi-ai's built-in lists here.
    models: []const NativeModel = &.{},
    /// A profile that loads the extension (or stores the provider's
    /// credential) enables the provider even without an `apiKey`, the way
    /// pi's OAuth providers are available.
    auth_enables: bool = false,
};

/// A provider the file names that pz cannot speak.
pub const Refusal = struct {
    /// The provider's name, as the file spells it.
    provider: []const u8,
    /// Why pz cannot speak it.
    reason: []const u8,
};

const max_refusals = 16;
const refusal_text_len = 2048;

threadlocal var refusal_text: [refusal_text_len]u8 = undefined;
threadlocal var refusal_slots: [max_refusals]Refusal = undefined;
threadlocal var refusal_count: usize = 0;
threadlocal var refusal_filled: usize = 0;

/// The providers the last parse refused, with the reason each was refused.
///
/// A provider pz cannot speak is named, never dropped silently: the file
/// fails closed, and this says which providers stopped it and why. The
/// strings belong to this module and stay until the next parse.
pub fn lastRefusals() []const Refusal {
    return refusal_slots[0..refusal_count];
}

fn noteRefusal(provider: []const u8, reason: []const u8) void {
    if (refusal_count >= max_refusals) return;
    const name = copyRefusalText(provider) orelse return;
    const why = copyRefusalText(reason) orelse return;
    refusal_slots[refusal_count] = .{ .provider = name, .reason = why };
    refusal_count += 1;
}

fn copyRefusalText(text: []const u8) ?[]const u8 {
    if (refusal_filled + text.len > refusal_text_len) return null;
    @memcpy(refusal_text[refusal_filled .. refusal_filled + text.len], text);
    const out = refusal_text[refusal_filled .. refusal_filled + text.len];
    refusal_filled += text.len;
    return out;
}

/// Why pz cannot speak the provider the file names.
fn refusalReason(buf: []u8, pv: std.json.Value, err: anyerror) []const u8 {
    const api = apiNameOf(pv);
    return switch (err) {
        error.UnknownApi => if (api.len > 0)
            std.fmt.bufPrint(buf, "its api `{s}` is one pz does not speak", .{api}) catch
                "its api is one pz does not speak"
        else
            "it names no api and pz has none for it",
        error.MissingBaseUrl => "it names no endpoint and pz hosts none for it",
        error.UnsupportedOauth => "it asks for a login flow pz cannot run",
        error.MissingBaseUrlForOauth => "it asks for a login flow and names no endpoint",
        else => "pz cannot use it",
    };
}

/// The api the file names for the provider, or an empty string.
fn apiNameOf(pv: std.json.Value) []const u8 {
    const obj = objOf(pv) orelse return "";
    const av = obj.get("api") orelse return "";
    return switch (av) {
        .string => |s| s,
        else => "",
    };
}

/// The native entries a parsed profile file needs for the providers the
/// profile's extensions register.
///
/// The file keeps what it names, and the provider's own endpoint, dialect and
/// key stand where the file names none: pi's rule for a provider pz ships
/// (`model-config.js`: a provider's `baseUrl` "Also applies to the
/// provider's built-in models"), and the rule for the models a `models` entry
/// adds to an extension-provided provider.
///
/// A `modelOverrides` id names a model the provider already has, so it is a
/// model of the provider even when the file declares none: pz cannot read the
/// extension's own model list, and the override id is the one name of such a
/// model the profile has.
/// The providers pz ships natively that the file does not name.
///
/// A provider the profile's extension registers exists even when the file
/// says nothing about it: pi's provider list holds it and the file only
/// patches it. pz's entry carries the endpoint, the dialect and the key, and
/// no models: the models are the file's.
pub fn applyNativeProviders(cfg: *Config, natives: []const NativeProvider) Allocator.Error!void {
    for (natives) |native| {
        if (indexOfProvider(cfg.providers, native.name)) |idx| {
            // The profile's file may declare some of the provider's models.
            // pi's provider still owns its built-in catalog, so the native
            // models the file does not name are added beside them.
            if (native.models.len == 0) continue;
            try mergeNativeModels(cfg, idx, native.models);
            continue;
        }
        try appendNativeProvider(cfg, native);
    }
}

fn mergeNativeModels(cfg: *Config, idx: usize, models: []const NativeModel) Allocator.Error!void {
    const ar = cfg.arena.allocator();
    const provider = cfg.providers[idx];
    var missing: usize = 0;
    for (models) |native| {
        var found = false;
        for (provider.models) |existing| {
            if (std.mem.eql(u8, existing.id, native.id)) {
                found = true;
                break;
            }
        }
        if (!found) missing += 1;
    }
    if (missing == 0) return;
    const merged = try ar.alloc(Model, provider.models.len + missing);
    @memcpy(merged[0..provider.models.len], provider.models);
    var next = provider.models.len;
    for (models) |native| {
        var found = false;
        for (provider.models) |existing| {
            if (std.mem.eql(u8, existing.id, native.id)) {
                found = true;
                break;
            }
        }
        if (found) continue;
        merged[next] = nativeModel(native);
        next += 1;
    }
    const providers = try ar.alloc(Provider, cfg.providers.len);
    @memcpy(providers, cfg.providers);
    providers[idx].models = merged;
    cfg.providers = providers;
}

fn indexOfProvider(providers: []const Provider, name: []const u8) ?usize {
    for (providers, 0..) |provider, i| {
        if (std.mem.eql(u8, provider.name, name)) return i;
    }
    return null;
}

/// The provider entry a native provider needs when the file names none.
fn appendNativeProvider(cfg: *Config, native: NativeProvider) Allocator.Error!void {
    const ar = cfg.arena.allocator();
    const providers = try ar.alloc(Provider, cfg.providers.len + 1);
    @memcpy(providers[0..cfg.providers.len], cfg.providers);
    const models = try ar.alloc(Model, native.models.len);
    for (native.models, models) |src, *dst| dst.* = nativeModel(src);
    const api_key: ?[]const u8 = if (native.api_key_env.len == 0)
        null
    else
        try std.fmt.allocPrint(ar, "${s}", .{native.api_key_env});
    providers[cfg.providers.len] = .{
        .name = native.name,
        .base_url = native.base_url,
        .api = native.api,
        .api_name = null,
        .api_key = api_key,
        .headers = &.{},
        .auth_header = false,
        .compat = .{},
        .oauth = null,
        .model_overrides = &.{},
        .models = models,
    };
    cfg.providers = providers;
}

fn nativeModel(src: NativeModel) Model {
    const input: []const []const u8 = if (src.images)
        &.{ "text", "image" }
    else
        &.{"text"};
    return .{
        .sampling_params_by_level = &.{},
        .id = src.id,
        .name = src.name,
        .reasoning = src.reasoning,
        .input = input,
        .context_window = src.context_window,
        .max_tokens = src.max_tokens,
        .compat = .{},
        .api = null,
        .base_url = null,
        .headers = &.{},
        .cost = null,
        .sampling_params = &.{},
        .thinking_level_map = null,
    };
}

/// The provider's models with the ones its overrides name added: an override
/// id is a model the provider has, so a file that patches a model pz cannot
/// see still tells pz the model exists.
fn modelsWithOverrides(alloc: Allocator, provider: Provider) Allocator.Error![]const Model {
    if (provider.model_overrides.len == 0) return provider.models;
    var models: std.ArrayList(Model) = .empty;
    errdefer models.deinit(alloc);
    for (provider.models) |model| try models.append(alloc, model);
    for (provider.model_overrides) |override| {
        if (findProviderModel(provider, override.id) != null) continue;
        const base: Model = .{
            .id = override.id,
            .name = override.id,
            .reasoning = false,
            .input = &.{"text"},
            .context_window = 0,
            .max_tokens = 0,
            .compat = .{},
            .api = null,
            .api_name = null,
            .base_url = null,
            .headers = &.{},
            .cost = null,
            .sampling_params = &.{},
            .thinking_level_map = null,
            .input_limits = null,
        };
        try models.append(alloc, try applyOverride(alloc, base, override));
    }
    return models.toOwnedSlice(alloc);
}

fn parseProvider(alloc: Allocator, name: []const u8, v: std.json.Value, natives: []const NativeProvider) LoadError!Provider {
    const obj = objOf(v) orelse return error.BadConfig;

    // baseUrl is optional: pi allows a provider entry that only patches
    // models of a provider pz does not host ("modelOverrides"), and a
    // provider whose models each carry a baseUrl of their own.
    var base_url: ?[]const u8 = null;
    if (obj.get("baseUrl")) |bv| {
        const s = switch (bv) {
            .string => |x| x,
            else => return error.MissingBaseUrl,
        };
        if (s.len == 0) return error.MissingBaseUrl;
        base_url = s;
    }

    // api is optional too: it is inherited from the built-in dialect when
    // the entry names a provider pz ships. A dialect pz does not know is
    // kept by name: the provider loads, and it is refused when it is used,
    // so one unknown dialect does not take the whole file down.
    var api: ?Api = null;
    var api_name: ?[]const u8 = null;
    if (obj.get("api")) |av| {
        const s = switch (av) {
            .string => |x| x,
            else => return error.UnknownApi,
        };
        api_name = s;
        api = dialectForId(s);
    }

    // A provider pz ships natively for an extension the profile loads: the
    // file keeps what it names, and the provider's own endpoint, dialect and
    // key stand where the file names none. Pi's rule for a provider pz ships
    // (`model-config.js`: a provider's `baseUrl` "Also applies to the
    // provider's built-in models").
    const native = nativeFor(natives, name);
    if (native) |n| {
        if (base_url == null) base_url = n.base_url;
        if (api == null and api_name == null) api = n.api;
    }

    // A present-but-wrong-typed apiKey must not degrade into "no key" and
    // let the caller proceed unauthenticated; that is a config typo.
    var api_key: ?[]const u8 = null;
    if (obj.get("apiKey")) |kv| {
        api_key = switch (kv) {
            .string => |s| s,
            else => return error.BadApiKey,
        };
    }

    // pi's provider-level `oauth`. A provider that names a flow needs an
    // endpoint of its own, because the flow talks to the provider and not
    // to one of its models.
    var oauth: ?OAuth = null;
    if (obj.get("oauth")) |ov| {
        const s = switch (ov) {
            .string => |x| x,
            else => return error.UnsupportedOauth,
        };
        oauth = oauth_map.get(s) orelse return error.UnsupportedOauth;
    }
    if (oauth != null and base_url == null) return error.MissingBaseUrlForOauth;

    var headers: []const Header = &.{};
    if (obj.get("headers")) |hv| headers = try parseHeaders(alloc, hv);

    var models: []const Model = &.{};
    if (obj.get("models")) |mv| models = try parseModels(alloc, mv);

    var model_overrides: []const ModelOverride = &.{};
    if (obj.get("modelOverrides")) |mv| model_overrides = try parseModelOverrides(alloc, mv);

    var compat: Compat = .{};
    if (obj.get("compat")) |cv| compat = try parseCompat(alloc, cv);

    const auth_header = boolOf(obj, "authHeader", false);

    // pi's rule: a provider entry must say something. An entry that names
    // nothing is a typo, not an empty provider.
    if (base_url == null and headers.len == 0 and compat.entries.len == 0 and
        model_overrides.len == 0 and models.len == 0 and api_key == null and
        oauth == null and !auth_header)
    {
        return error.MissingBaseUrl;
    }

    // A built-in provider keeps pi's own endpoint when the file names none:
    // pi keeps a base model's own `baseUrl` when the file names none (pi's
    // `applyModelsJson`).
    if (base_url == null) {
        if (builtinProvider(name)) |builtin| {
            if (builtin.base_url.len > 0) base_url = builtin.base_url;
        }
    }

    // A provider with no endpoint of its own is legal when each of its
    // models carries one: one provider can host models on different hosts.
    //
    // A provider pz ships may also name no endpoint at all: it patches the
    // provider pz already has, and the built-in endpoint stands, the way pi
    // keeps a base model's own `baseUrl` when the file names none (pi's
    // `applyModelsJson`).
    if (base_url == null and builtinProvider(name) == null) {
        for (models) |m| {
            if (m.base_url == null) return error.MissingBaseUrl;
        }
    }

    // A provider that names no dialect inherits the built-in one, when it
    // names a provider pz ships. A provider pz does not ship, with an
    // endpoint and no dialect of its own, is a typo.
    if (api == null and api_name == null) {
        if (builtinDialect(name)) |a| {
            api = a;
        } else if (builtinProvider(name) != null) {
            // A built-in provider that speaks several dialects (pi's `api`
            // map) has no default: the model names the dialect, and a
            // provider that names none is refused when it is used.
        } else if (base_url != null or models.len > 0) {
            return error.UnknownApi;
        }
        // Otherwise it is a declaration-only entry that patches a provider
        // pz does not host: it owns no endpoint and no dialect.
    }

    // A provider pz ships natively for an extension the profile loads takes
    // its key from the environment variable the provider reads, unless the
    // file names one of its own.
    if (api_key == null) {
        if (nativeFor(natives, name)) |n| {
            api_key = try std.fmt.allocPrint(alloc, "${s}", .{n.api_key_env});
        }
    }

    const provider: Provider = .{
        .name = name,
        .base_url = base_url,
        .api = api,
        .api_name = api_name,
        .api_key = api_key,
        .headers = headers,
        .auth_header = auth_header,
        .compat = compat,
        .oauth = oauth,
        .model_overrides = model_overrides,
        .models = models,
    };
    const patched = try applyModelOverrides(alloc, provider);
    // A `modelOverrides` id names a model the provider already has, so a
    // file that patches a model pz cannot see still tells pz the model
    // exists. Pi keeps the model's own metadata for the fields the override
    // does not name; pz has none, so the override's own values stand.
    if (native != null) {
        var out = patched;
        out.models = try modelsWithOverrides(alloc, patched);
        return out;
    }
    return patched;
}

/// The native provider with this id, or null when pz ships none.
fn nativeFor(natives: []const NativeProvider, name: []const u8) ?NativeProvider {
    for (natives) |native| {
        if (std.mem.eql(u8, native.name, name)) return native;
    }
    return null;
}

// ── Applying the file ──────────────────────────────────────────────────

/// The compat settings pi merges key by key rather than replacing whole.
fn isNestedCompatKey(key: []const u8) bool {
    const keys = [_][]const u8{ "openRouterRouting", "vercelGatewayRouting", "chatTemplateKwargs", "chatTemplateArgs" };
    for (keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

/// Merge two object-shaped compat values key by key.
fn mergeNestedValues(alloc: Allocator, base: CompatValue, over: CompatValue) Allocator.Error!CompatValue {
    const b = compatObject(base) orelse return over;
    const o = compatObject(over) orelse return over;
    var merged: std.ArrayListUnmanaged(CompatEntry) = .empty;
    errdefer merged.deinit(alloc);
    for (b) |e| try merged.append(alloc, e);
    for (o) |e| {
        var replaced = false;
        for (merged.items, 0..) |*m, i| {
            if (!std.mem.eql(u8, m.key, e.key)) continue;
            replaced = true;
            merged.items[i] = e;
        }
        if (!replaced) try merged.append(alloc, e);
    }
    return .{ .object = try merged.toOwnedSlice(alloc) };
}

/// pi's `mergeCompat`: the override's settings win, and the nested objects
/// pi merges key by key are merged key by key.
pub fn mergeCompat(alloc: Allocator, base: Compat, override: Compat) Allocator.Error!Compat {
    var merged: std.ArrayListUnmanaged(CompatEntry) = .empty;
    errdefer merged.deinit(alloc);
    for (base.entries) |e| try merged.append(alloc, e);
    for (override.entries) |e| {
        var replaced = false;
        for (merged.items, 0..) |*m, i| {
            if (!std.mem.eql(u8, m.key, e.key)) continue;
            replaced = true;
            if (isNestedCompatKey(m.key)) {
                merged.items[i] = .{ .key = m.key, .value = try mergeNestedValues(alloc, m.value, e.value) };
            } else {
                merged.items[i] = .{ .key = m.key, .value = e.value };
            }
        }
        if (!replaced) try merged.append(alloc, e);
    }
    return .{ .entries = try merged.toOwnedSlice(alloc) };
}

/// The provider's headers with the model's own on top: a header of the same
/// name is replaced, not repeated.
pub fn mergeHeaders(alloc: Allocator, base: []const Header, over: []const Header) Allocator.Error![]const Header {
    var merged: std.ArrayListUnmanaged(Header) = .empty;
    errdefer merged.deinit(alloc);
    for (base) |h| try merged.append(alloc, h);
    for (over) |h| {
        var replaced = false;
        for (merged.items, 0..) |*m, i| {
            if (!std.mem.eql(u8, m.name, h.name)) continue;
            replaced = true;
            merged.items[i] = h;
        }
        if (!replaced) try merged.append(alloc, h);
    }
    return merged.toOwnedSlice(alloc);
}

/// The model's sampling defaults with the override's on top.
pub fn mergeSamplingParams(
    alloc: Allocator,
    base: []const SamplingParam,
    over: []const SamplingParam,
) Allocator.Error![]const SamplingParam {
    var merged: std.ArrayListUnmanaged(SamplingParam) = .empty;
    errdefer merged.deinit(alloc);
    for (base) |p| try merged.append(alloc, p);
    for (over) |p| {
        var replaced = false;
        for (merged.items, 0..) |*m, i| {
            if (!std.mem.eql(u8, m.key, p.key)) continue;
            replaced = true;
            merged.items[i] = p;
        }
        if (!replaced) try merged.append(alloc, p);
    }
    return merged.toOwnedSlice(alloc);
}

/// pi merges a thinking level map key by key: a level the override does not
/// name keeps the model's own.
pub fn mergeThinkingLevelMap(base: ThinkingLevelMap, over: ThinkingLevelMap) ThinkingLevelMap {
    var out = base;
    for (thinking_level_names) |level| {
        const v = over.forLevel(level);
        switch (v) {
            .unset => {},
            else => out.setLevel(level, v),
        }
    }
    return out;
}

/// pi's `applyModelOverride`: the override's fields win, and the fields it
/// does not name keep the model's own.
pub fn applyOverride(alloc: Allocator, model: Model, override: ModelOverride) Allocator.Error!Model {
    var out = model;
    if (override.name) |n| out.name = n;
    if (override.reasoning) |r| out.reasoning = r;
    if (override.input) |i| out.input = i;
    if (override.context_window) |c| out.context_window = c;
    if (override.max_tokens) |m| out.max_tokens = m;
    if (override.cost) |patch| {
        var cost: Cost = if (model.cost) |c| c else .{};
        if (patch.input) |v| cost.rates.input = v;
        if (patch.output) |v| cost.rates.output = v;
        if (patch.cache_read) |v| cost.rates.cache_read = v;
        if (patch.cache_write) |v| cost.rates.cache_write = v;
        if (patch.tiers) |t| cost.tiers = t;
        out.cost = cost;
    }
    if (override.sampling_params.len > 0) {
        out.sampling_params = try mergeSamplingParams(alloc, model.sampling_params, override.sampling_params);
    }
    if (override.sampling_params_by_level.len > 0) {
        out.sampling_params_by_level = try mergeSamplingParamsByLevel(alloc, model.sampling_params_by_level, override.sampling_params_by_level);
    }
    if (override.headers.len > 0) {
        out.headers = try mergeHeaders(alloc, model.headers, override.headers);
    }
    if (override.thinking_level_map) |tlm| {
        out.thinking_level_map = if (model.thinking_level_map) |m| mergeThinkingLevelMap(m, tlm) else tlm;
    }
    out.input_limits = mergeInputLimits(model.input_limits, override.input_limits);
    out.compat = try mergeCompat(alloc, model.compat, override.compat);
    return out;
}

/// Apply a provider's `modelOverrides` to its own models, the way pi does:
/// the override is the topmost layer and names only what it changes.
fn applyModelOverrides(alloc: Allocator, provider: Provider) Allocator.Error!Provider {
    if (provider.model_overrides.len == 0) return provider;
    var out = provider;
    const models = try alloc.alloc(Model, provider.models.len);
    for (provider.models, 0..) |m, i| {
        var cur = m;
        for (provider.model_overrides) |ov| {
            if (!std.mem.eql(u8, ov.id, m.id)) continue;
            cur = try applyOverride(alloc, cur, ov);
        }
        models[i] = cur;
    }
    out.models = models;
    return out;
}

/// The model of a provider with `id`, or null.
pub fn findProviderModel(provider: Provider, id: []const u8) ?Model {
    for (provider.models) |m| {
        if (std.mem.eql(u8, m.id, id)) return m;
    }
    return null;
}

/// The settings one model of a provider uses: the provider's endpoint,
/// dialect, headers and `compat`, with the model's own values layered on
/// top the way pi layers them.
pub const ModelTarget = struct {
    /// The dialect the request speaks.
    api: Api,
    /// The endpoint the request goes to.
    base_url: []const u8,
    /// The headers the request carries. Owned by the target.
    headers: []const Header,
    /// The `compat` settings that shape the request. Owned by the target.
    compat: Compat,
    /// The model these settings belong to, when the provider named one.
    model: ?Model = null,

    /// Free what the target allocated. The strings inside it belong to the
    /// parsed file and stay.
    pub fn deinit(self: *ModelTarget, alloc: Allocator) void {
        alloc.free(self.headers);
        alloc.free(self.compat.entries);
    }
};

/// The settings of the provider itself, with no model of its own.
pub fn resolveProviderTarget(alloc: Allocator, provider: Provider) (Error || Allocator.Error)!ModelTarget {
    // A dialect pz does not know is refused by name. A provider that names no
    // dialect at all is a declaration-only entry: what it lacks is an
    // endpoint, and that is the refusal.
    if (provider.api == null and provider.api_name != null) return error.UnknownApi;
    const base_url = provider.base_url orelse return error.MissingBaseUrl;
    const api = provider.api orelse return error.UnknownApi;
    return .{
        .api = api,
        .base_url = base_url,
        .headers = try mergeHeaders(alloc, provider.headers, &.{}),
        .compat = try mergeCompat(alloc, provider.compat, .{}),
    };
}

/// The settings `model_id` of `provider` uses, or null when the provider
/// does not host that model.
///
/// A dialect pz does not know is an error, never a fallback to the
/// provider's dialect: a file that names one must not be called with
/// another.
pub fn resolveModelTarget(
    alloc: Allocator,
    provider: Provider,
    model_id: []const u8,
) (Error || Allocator.Error)!?ModelTarget {
    const model = findProviderModel(provider, model_id) orelse return null;

    // A dialect pz does not know is refused by name, whether the model or
    // the provider named it. When nobody named one, what the target lacks is
    // an endpoint.
    if (model.api == null and model.api_name != null) return error.UnknownApi;
    if (provider.api == null and provider.api_name != null) return error.UnknownApi;

    const base_url = model.base_url orelse provider.base_url orelse return error.MissingBaseUrl;

    const api: Api = model.api orelse provider.api orelse return error.UnknownApi;
    const headers = try mergeHeaders(alloc, provider.headers, model.headers);
    const compat = try mergeCompat(alloc, provider.compat, model.compat);
    return .{
        .api = api,
        .base_url = base_url,
        .headers = headers,
        .compat = compat,
        .model = model,
    };
}

/// Copy a thinking level map into `alloc`, so the copy does not depend on
/// the file that named it staying loaded.
pub fn dupeThinkingLevelMap(alloc: Allocator, map: ThinkingLevelMap) Allocator.Error!ThinkingLevelMap {
    var out: ThinkingLevelMap = .{};
    for (thinking_level_names) |level| {
        const v = map.forLevel(level);
        switch (v) {
            .unset => {},
            .unsupported => out.setLevel(level, .unsupported),
            .value => |s| out.setLevel(level, .{ .value = try alloc.dupe(u8, s) }),
        }
    }
    return out;
}

/// True when the root is pi's `{"providers": {...}}` wrapper rather than pz's
/// own bare map of provider names.
///
/// The two shapes are told apart by structure, not by a flag: pi's wrapper is
/// a root with exactly one key, "providers", whose value is an object whose
/// members are all provider objects. A provider literally named "providers"
/// (legal, absurd, and in pz's bare format) carries "baseUrl"/"api"/... as
/// direct members of that object, so it is read as the bare format.
fn isPiShape(root: std.json.ObjectMap) bool {
    if (root.count() != 1) return false;
    const inner_v = root.get("providers") orelse return false;
    const inner = objOf(inner_v) orelse return false;
    for (inner.keys()) |k| {
        if (isProviderFieldName(k)) return false;
        const entry = inner.get(k) orelse return false;
        if (objOf(entry) == null) return false;
    }
    return true;
}

/// Duplicate detection is case-insensitive: providers are looked up by name
/// downstream, so `Acme` and `acme` are the same provider to a user.
/// Byte-identical duplicate keys are caught earlier by the JSON scanner
/// (error.DuplicateField), so only case collisions reach this check.
fn seenBeforeFold(seen: []const []const u8, name: []const u8) bool {
    for (seen) |s| {
        if (std.ascii.eqlIgnoreCase(s, name)) return true;
    }
    return false;
}

/// Parse models.json bytes into an owned Config. `data` need not outlive the
/// result: strings and containers are copied/allocated into the config arena.
pub fn parse(alloc: Allocator, data: []const u8) LoadError!Config {
    return parseWithNatives(alloc, data, &.{});
}

/// `parse` over the providers pz ships natively for the extensions the
/// profile loads.
///
/// A native provider is one the owner's Pi gets from a TypeScript extension
/// (`core/providers/pi_ext_providers.zig`): the file may name it, and the
/// endpoint, the dialect and the key pz has for it stand where the file
/// names none.
pub fn parseWithNatives(alloc: Allocator, data: []const u8, natives: []const NativeProvider) LoadError!Config {
    // The arena never grows a block in place: whether an in-place growth
    // succeeds depends on the heap layout, so the number of allocations a
    // parse performs could differ between two identical runs, and an
    // allocation-failure sweep would then report NondeterministicMemoryUsage.
    var arena = try no_grow.Arena.init(alloc);
    errdefer arena.deinit();
    const ar = arena.allocator();

    // .alloc_always copies every string into the config arena, so the returned
    // Config never aliases `data` regardless of build mode (the default is
    // .alloc_if_needed outside tests, which can alias the input buffer).
    // Leaky parse: everything lives in `ar` and is released by Config.deinit,
    // so there is no second owner to free.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ar, data, .{
        .allocate = .alloc_always,
    });

    const root = objOf(parsed) orelse return error.BadConfig;

    // pi writes `{"providers": {...}}`; pz's own file is a bare map of
    // provider names. Both are accepted, and the shape decides which.
    const provider_map = if (isPiShape(root))
        objOf(root.get("providers").?).?
    else
        root;

    var list: std.ArrayListUnmanaged(Provider) = .empty;
    errdefer list.deinit(ar);

    const keys = provider_map.keys();
    // A provider pz cannot speak is named, never dropped silently: the file
    // fails closed, and every provider that stopped it is reported.
    refusal_count = 0;
    refusal_filled = 0;
    var first_error: ?LoadError = null;
    for (keys, 0..) |k, i| {
        // Byte-identical duplicate keys are rejected by the JSON scanner; this
        // catches the case-insensitive collisions that survive.
        if (seenBeforeFold(keys[0..i], k)) return error.DuplicateProvider;
        const pv = provider_map.get(k).?;
        const provider = parseProvider(ar, k, pv, natives) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.UnknownApi, error.MissingBaseUrl, error.UnsupportedOauth, error.MissingBaseUrlForOauth => {
                var buf: [256]u8 = undefined;
                noteRefusal(k, refusalReason(&buf, pv, err));
                if (first_error == null) first_error = err;
                continue;
            },
            else => return err,
        };
        try list.append(ar, provider);
    }
    if (first_error) |err| return err;

    // Take the final slice before moving the arena into the Config: the arena
    // struct is snapshotted by value, so no allocation may happen after that
    // snapshot or the returned Config would carry a stale end_index.
    const providers = try list.toOwnedSlice(ar);
    return .{ .arena = arena, .providers = providers };
}

// ── Loading the user registry ──────────────────────────────────────────

/// The registry file's name inside the pz home directory. The `.pz` half of
/// the path is `config.modelsFilePath`'s business; this module only names the
/// file and reads whatever path it is handed.
pub const file_name = "models.json";

/// Upper bound on the registry file, matching the other user-level config
/// files pz reads (settings.json, state.json).
pub const max_file_bytes = 1024 * 1024;

/// Read and parse the registry file at `path`.
///
/// `null` means "there is no such file": a user without a models.json is an
/// ordinary setup, not a failure. Everything else is an error, including a
/// file that exists but cannot be read or does not describe a valid registry.
/// Dropping a present-but-broken registry would silently send the user's
/// traffic to a different endpoint than the one they configured.
pub fn loadFromPath(io: std.Io, alloc: Allocator, path: []const u8) !?Config {
    return loadFromPathWithNatives(io, alloc, path, &.{});
}

/// `loadFromPath` over the providers pz ships natively for the extensions
/// the profile loads.
pub fn loadFromPathWithNatives(io: std.Io, alloc: Allocator, path: []const u8, natives: []const NativeProvider) !?Config {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);

    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    // The reader grows its buffer while it reads, and a growth that succeeds
    // in place asks for no block while a refused growth asks for one. The
    // number of blocks the read asks for would then follow the heap layout,
    // and an allocation-failure sweep over a body that reads the registry
    // would reach a different number of failure points each time. The read
    // grows through an allocator that never grows a block in place, so the
    // count follows from the bytes alone. The buffer belongs to `alloc` all
    // the same.
    var grow = no_grow.NoGrow.init(alloc);
    const raw = try reader.interface.allocRemaining(grow.allocator(), .limited(max_file_bytes));
    defer alloc.free(raw);

    return try parseWithNatives(alloc, raw, natives);
}

/// Everything `loadFromPath` can raise beyond the parse errors: the file
/// system errors of opening and reading the registry.
pub const FileError = @typeInfo(@TypeOf(loadFromPath)).@"fn".return_type.?.error_union.error_set;

/// The `!command` form could not be run, ran and failed, or printed nothing.
/// Distinct from a key that is merely unset: the user's config named a program
/// and that program did not produce a credential.
pub const KeyCommandError = error{ CommandFailed, CommandNoOutput };

/// Runs a `!command` apiKey spec: argv in, trimmed stdout out, `null` when
/// the command could not be run, exited non-zero, or printed more than
/// `max_bytes` (a partial credential is never returned).
///
/// Injected rather than implemented here: this module never spawns a process
/// and never builds a shell string out of config data. The signature matches
/// the app's existing argv process helper, so that is the only thing a
/// `!command` key can be resolved through.
pub const CommandRunner = *const fn (
    alloc: Allocator,
    argv: []const []const u8,
    max_bytes: usize,
) anyerror!?[]u8;

/// Cap on the output of a `!command` key command. A credential is short, and
/// a runaway command must not be able to exhaust memory at startup.
pub const max_key_command_bytes = 4096;

/// Whitespace-split argv for a `!command` spec.
///
/// Deliberately not a shell: quoting, redirection and globbing are not
/// honoured, because the alternative is assembling a command string out of a
/// config file. A key command that needs those uses the literal or env form.
fn splitArgv(alloc: Allocator, cmd: []const u8) Allocator.Error![][]const u8 {
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer list.deinit(alloc);
    var it = std.mem.tokenizeAny(u8, cmd, " \t\r\n");
    while (it.next()) |word| try list.append(alloc, word);
    return list.toOwnedSlice(alloc);
}

// ── Provider and model lists for --provider / --model ─────────────────

/// The names pz knows before any user file is read. Supplied by the caller so
/// this module holds no opinion about which providers the app ships with.
pub const Builtins = struct {
    providers: []const []const u8 = &.{},
    models: []const []const u8 = &.{},
};

/// One row of the model list. `provider`/`id`/`name` line up with
/// `list_models.Entry`, so the `--list-models` renderer can take them as they
/// are.
pub const ModelEntry = struct {
    /// Provider serving this model; null for a built-in bare id.
    provider: ?[]const u8,
    id: []const u8,
    name: []const u8,
    /// The spelling a user types: `provider/id` for a custom entry, the bare
    /// id for a built-in one.
    ref: []const u8,
};

/// The entry `model` names by its reference, for a request on `provider`.
///
/// pz keeps a picked model as its `provider/id` reference. A provider whose
/// own entry carries `model` as its id serves it (an id may itself contain a
/// slash), and the result is null; otherwise it is the entry whose reference
/// is `model`, or null when no entry has that reference. A null `provider`
/// skips the first test.
pub fn refEntry(entries: []const ModelEntry, provider: ?[]const u8, model: []const u8) ?ModelEntry {
    var named: ?ModelEntry = null;
    for (entries) |e| {
        if (provider) |want| if (e.provider) |have| {
            if (std.mem.eql(u8, have, want) and std.mem.eql(u8, e.id, model)) return null;
        };
        if (named == null and std.mem.eql(u8, e.ref, model)) named = e;
    }
    return named;
}

/// A `--model` spec taken apart: `id`, `provider/id`, or either of those with
/// a `:thinking` suffix.
pub const ModelSpec = struct {
    provider: ?[]const u8,
    id: []const u8,
    thinking: ?[]const u8,
};

/// Thinking-level suffixes, mirroring `args.ThinkingLevel`. They are data
/// here because this module must not import the app's argument parser.
const thinking_suffixes = [_][]const u8{
    "off",     "none", "disabled",
    "minimal", "min",  "low",
    "medium",  "med",  "high",
    "xhigh",   "max",  "adaptive",
    "auto",
};

pub fn isThinkingSuffix(text: []const u8) bool {
    for (thinking_suffixes) |t| {
        if (std.mem.eql(u8, t, text)) return true;
    }
    return false;
}

/// Split a `--model` spec into provider, id and thinking level.
///
/// The `:thinking` suffix is only split off when it names a thinking level, so
/// a tag-style id that carries a colon (`ollama/llama3:8b`) stays one id
/// instead of losing its tag. A `provider/` with an empty half is not a
/// provider-qualified spec and is reported as a bare id, which then fails to
/// match anything rather than matching an arbitrary provider.
pub fn parseModelSpec(spec: []const u8) ModelSpec {
    var head = spec;
    var thinking: ?[]const u8 = null;

    if (std.mem.lastIndexOfScalar(u8, spec, ':')) |colon| {
        if (colon + 1 < spec.len and isThinkingSuffix(spec[colon + 1 ..])) {
            thinking = spec[colon + 1 ..];
            head = spec[0..colon];
        }
    }

    if (std.mem.indexOfScalar(u8, head, '/')) |slash| {
        if (slash > 0 and slash + 1 < head.len) {
            return .{ .provider = head[0..slash], .id = head[slash + 1 ..], .thinking = thinking };
        }
    }
    return .{ .provider = null, .id = head, .thinking = thinking };
}

/// A `--model` spec that named a list entry.
pub const Match = struct {
    entry: ModelEntry,
    thinking: ?[]const u8,
};

/// The registry `--provider` and `--model` resolve against: the built-ins
/// first, then every provider and model from the user models.json. Owns the
/// parsed file when it had one; free with `deinit`.
pub const Registry = struct {
    arena: no_grow.Arena,
    /// The user file, or null when there was none.
    config: ?Config,
    providers: []const []const u8,
    models: []const ModelEntry,
    /// The only way a `!command` apiKey may be run.
    runner: ?CommandRunner = null,

    // The launch credential can make an otherwise filtered provider available.
    // Retain only its name so a replacement registry can rebuild the same rows.
    keyed_provider: ?[]const u8 = null,

    pub fn deinit(self: *Registry) void {
        if (self.config) |*c| c.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Include a launch provider that has no stored key. Publish the provider
    /// and its rows together after all allocations succeed.
    pub fn includeKeyedProvider(self: *Registry, name: []const u8) Allocator.Error!void {
        const ar = self.arena.allocator();
        if (self.keyed_provider) |existing| if (std.mem.eql(u8, existing, name)) return;
        const provider = self.providerEntry(name) orelse {
            // Survive a reload that temporarily removes the definition. The
            // previous registry is released as soon as the swap completes.
            self.keyed_provider = try ar.dupe(u8, name);
            return;
        };
        for (self.models) |row| {
            if (row.provider) |present| if (std.mem.eql(u8, present, provider.name)) {
                self.keyed_provider = provider.name;
                return;
            };
        }

        const providers = if (self.hasProvider(provider.name)) self.providers else blk: {
            const next = try ar.alloc([]const u8, self.providers.len + 1);
            @memcpy(next[0..self.providers.len], self.providers);
            next[self.providers.len] = provider.name;
            break :blk next;
        };
        const rows = try ar.alloc(ModelEntry, self.models.len + provider.models.len);
        @memcpy(rows[0..self.models.len], self.models);
        for (provider.models, rows[self.models.len..]) |model, *row| {
            row.* = .{
                .provider = provider.name,
                .id = model.id,
                .name = model.name,
                .ref = try std.fmt.allocPrint(ar, "{s}/{s}", .{ provider.name, model.id }),
            };
        }
        self.providers = providers;
        self.models = rows;
        self.keyed_provider = provider.name;
    }

    /// True when `--provider <name>` names a known provider: a built-in or an
    /// entry from the user file.
    pub fn hasProvider(self: Registry, name: []const u8) bool {
        for (self.providers) |p| {
            if (std.mem.eql(u8, p, name)) return true;
        }
        return false;
    }

    /// The file's entry for `provider_name`, or null when the provider is
    /// built-in or unknown.
    pub fn providerEntry(self: Registry, provider_name: []const u8) ?Provider {
        const cfg = self.config orelse return null;
        return cfg.get(provider_name);
    }

    /// The list entry a `--model` spec names, thinking suffix included.
    ///
    /// `provider/id` matches only that provider's entry; a bare id matches the
    /// first entry carrying it, built-ins first. A spec that names nothing is
    /// null: this is a lookup, and the caller decides what an unknown model
    /// means for the command it is serving.
    pub fn resolveModel(self: Registry, spec: []const u8) ?Match {
        const parsed = parseModelSpec(spec);
        for (self.models) |e| {
            if (parsed.provider) |want| {
                const have = e.provider orelse continue;
                if (std.mem.eql(u8, have, want) and std.mem.eql(u8, e.id, parsed.id)) {
                    return .{ .entry = e, .thinking = parsed.thinking };
                }
            } else if (std.mem.eql(u8, e.id, parsed.id)) {
                return .{ .entry = e, .thinking = parsed.thinking };
            }
        }
        return null;
    }

    /// The provider a model reference names, when `provider` does not serve
    /// the model under that exact id.
    ///
    /// pz keeps a picked model as its `provider/id` reference. A provider
    /// whose own entry carries `model` as its id stands (an id may itself
    /// contain a slash); otherwise the entry whose reference is `model` names
    /// the provider that serves it. Null when `provider` stands, when the
    /// reference is `provider`'s own, or when no entry has that reference.
    pub fn refProvider(self: Registry, provider: []const u8, model: []const u8) ?[]const u8 {
        const entry = refEntry(self.models, provider, model) orelse return null;
        const name = entry.provider orelse return null;
        return if (std.mem.eql(u8, name, provider)) null else name;
    }

    /// Every model spelling `--model` accepts, in list order: built-in bare ids
    /// first, then each custom entry as `provider/id`. The slice is allocated
    /// from `alloc` and the caller frees it; the strings borrow from the registry.
    pub fn refList(self: Registry, alloc: Allocator) Allocator.Error![]const []const u8 {
        const refs = try alloc.alloc([]const u8, self.models.len);
        for (self.models, 0..) |m, i| refs[i] = m.ref;
        return refs;
    }

    /// The api key of `provider_name`, in the forms the file allows: a
    /// literal, the value of the environment variable it names, a `$VAR`
    /// template, or the output of the `!command` it names - run through
    /// `Registry.runner`, the app's process helper, and never through a
    /// shell.
    ///
    /// The caller owns the returned slice, and it is a key: wipe it when it is
    /// released (`freeResolvedKey`). `null` means the provider declares no key
    /// at all. Keys are not logged, printed or wrapped in errors here.
    pub fn providerKey(
        self: Registry,
        alloc: Allocator,
        provider_name: []const u8,
        env: EnvLookup,
    ) anyerror!?[]const u8 {
        const p = self.providerEntry(provider_name) orelse return null;
        const spec = p.api_key orelse return null;

        switch (try resolveKey(alloc, spec, env, null)) {
            .literal => |value| return value,
            .command => |cmd| {
                // The command text and the runner's output are both
                // secret-adjacent: wipe each before it goes back to `alloc`.
                defer freeResolvedKey(alloc, cmd);
                const run = self.runner orelse return error.CommandFailed;
                const argv = try splitArgv(alloc, cmd);
                defer alloc.free(argv);
                // A spec of only whitespace after `!` splits to no words: nothing to run.
                if (argv.len == 0) return error.CommandEmpty;
                const out = (try run(alloc, argv, max_key_command_bytes)) orelse
                    return error.CommandFailed;
                defer freeResolvedKey(alloc, out);
                if (out.len == 0) return error.CommandNoOutput;
                return try alloc.dupe(u8, out);
            },
        }
    }
};

/// How `buildRegistryOpts` decides which entries exist.
pub const BuildOpts = struct {
    /// Keep only the providers whose credentials are configured, which is
    /// pi's availability rule for the model selector and the model cycle
    /// (`ModelRuntime.getAvailableSnapshot`). The built-in bare ids are not
    /// configured providers, so they are dropped too.
    configured_only: bool = false,
    /// The environment a `$VAR` apiKey spec reads; null keeps every provider
    /// that declares a key.
    env: ?EnvLookup = null,
    /// Providers whose credential is held by the app, not by an `apiKey` in
    /// the file (the prepared Hub route authenticates by its own headers).
    /// Under `configured_only` they count as configured; the slice is
    /// borrowed and allocates nothing.
    credentialed: []const []const u8 = &.{},
};

/// pi's availability rule for one provider: an auth check must pass, which for
/// a `models.json` provider means a usable `apiKey`. A `$VAR` that is unset is
/// not configured; a `!command` is (pz does not run it to list models).
fn providerCredentialed(opts: BuildOpts, p: Provider) bool {
    for (opts.credentialed) |name| if (std.mem.eql(u8, name, p.name)) return true;
    return false;
}

/// Whether a provider has a nonempty literal, environment template, or
/// command source, without running a command. Invalid/unset sources are absent;
/// allocation failure remains an error rather than making a provider disappear.
pub fn providerHasCredentials(alloc: Allocator, p: Provider, env: ?EnvLookup) Allocator.Error!bool {
    const spec = p.api_key orelse return false;
    if (std.mem.trim(u8, spec, " \t").len == 0) return false;
    const lookup = env orelse return true;
    // `resolveKey` hands back an allocated copy and this check only asks a
    // yes/no question about it, so the copy is released here on every path -
    // wiped first, because it is the key itself (or the command that prints
    // it). A `!command` is not run: its presence is the credential.
    const resolved = resolveKey(alloc, spec, lookup, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return switch (resolved) {
        .literal => |value| blk: {
            defer freeResolvedKey(alloc, value);
            break :blk std.mem.trim(u8, value, " \t").len > 0;
        },
        .command => |cmd| blk: {
            defer freeResolvedKey(alloc, cmd);
            break :blk true;
        },
    };
}

/// Build the resolution lists from the built-ins and, when the user file
/// existed, its entries. Takes ownership of `cfg`; the built-ins are borrowed
/// and must outlive the registry.
pub fn buildRegistry(
    alloc: Allocator,
    builtins: Builtins,
    cfg: ?Config,
    runner: ?CommandRunner,
) Allocator.Error!Registry {
    return buildRegistryOpts(alloc, builtins, cfg, runner, .{});
}

/// `buildRegistry` with pi's availability rule: `configured_only` keeps only
/// the providers whose credentials are configured, which is what pi's model
/// selector and model cycle list (`ModelRuntime.getAvailableSnapshot`). The
/// built-in bare ids are not configured providers then, so they are dropped
/// too.
pub fn buildRegistryOpts(
    alloc: Allocator,
    builtins: Builtins,
    cfg: ?Config,
    runner: ?CommandRunner,
    opts: BuildOpts,
) Allocator.Error!Registry {
    var arena = try no_grow.Arena.init(alloc);
    errdefer arena.deinit();
    const ar = arena.allocator();

    var provider_list: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer provider_list.deinit(ar);
    try provider_list.appendSlice(ar, builtins.providers);

    var model_list: std.ArrayListUnmanaged(ModelEntry) = .empty;
    errdefer model_list.deinit(ar);
    if (!opts.configured_only) {
        for (builtins.models) |id| {
            try model_list.append(ar, .{ .provider = null, .id = id, .name = id, .ref = id });
        }
    }

    // Built-ins come first, so a user file that redeclares a built-in name
    // cannot make the built-in unreachable by shadowing it.
    if (cfg) |c| {
        for (c.providers) |p| {
            if (opts.configured_only and !providerCredentialed(opts, p) and !(try providerHasCredentials(ar, p, opts.env))) continue;
            try provider_list.append(ar, p.name);
            for (p.models) |m| {
                try model_list.append(ar, .{
                    .provider = p.name,
                    .id = m.id,
                    .name = m.name,
                    .ref = try std.fmt.allocPrint(ar, "{s}/{s}", .{ p.name, m.id }),
                });
            }
        }
    }

    // Final slices first: the arena is moved into the Registry by value, so
    // nothing may allocate after the snapshot (same rule as `parse`).
    const providers = try provider_list.toOwnedSlice(ar);
    const models = try model_list.toOwnedSlice(ar);
    return .{
        .arena = arena,
        .config = cfg,
        .providers = providers,
        .models = models,
        .runner = runner,
    };
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

fn testEnv(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "TEST_KEY")) return "secret-from-env";
    if (std.mem.eql(u8, name, "TEST_PREFIX")) return "pre";
    return null;
}

const valid_json =
    \\{
    \\  "acme": {
    \\    "baseUrl": "https://api.acme.test/v1",
    \\    "api": "openai-completions",
    \\    "apiKey": "literal-key",
    \\    "headers": { "X-Token": "abc", "X-Org": "acme" },
    \\    "models": [
    \\      {
    \\        "id": "acme-large",
    \\        "name": "Acme Large",
    \\        "reasoning": true,
    \\        "input": ["text", "image"],
    \\        "contextWindow": 200000,
    \\        "maxTokens": 8192,
    \\        "compat": { "supportsStore": true, "wire": "chat" }
    \\      }
    \\    ]
    \\  },
    \\  "anth": {
    \\    "baseUrl": "https://anth.test",
    \\    "api": "anthropic-messages",
    \\    "apiKey": "MY_ENV"
    \\  }
    \\}
;

test "parse: valid config with two providers" {
    var cfg = try parse(testing.allocator, valid_json);
    defer cfg.deinit();

    try testing.expectEqual(@as(usize, 2), cfg.providers.len);

    const acme = cfg.get("acme").?;
    try testing.expectEqual(Api.openai_completions, acme.api.?);
    try testing.expectEqualStrings("https://api.acme.test/v1", acme.base_url.?);
    try testing.expectEqualStrings("literal-key", acme.api_key.?);
    try testing.expectEqual(@as(usize, 2), acme.headers.len);
    try testing.expectEqualStrings("X-Token", acme.headers[0].name);
    try testing.expectEqualStrings("abc", acme.headers[0].value);

    const anth = cfg.get("anth").?;
    try testing.expectEqual(Api.anthropic_messages, anth.api.?);
    try testing.expectEqualStrings("MY_ENV", anth.api_key.?);
    try testing.expectEqual(@as(usize, 0), anth.models.len);
    try testing.expect(cfg.get("missing") == null);
}

// ── Root shape: pi's wrapper vs pz's bare map ──────────────────────────

test "parse: pi's {\"providers\": {...}} shape loads" {
    // pi writes the registry as {"providers": {"<name>": {...}}}. pz used to
    // read every root key as a provider name, so "providers" was taken for a
    // provider with no baseUrl and the whole file was refused.
    //
    // This test uses only the fields the base tree has too, so it compiles
    // there: there it fails, because the file is refused.
    var cfg = try parse(testing.allocator,
        \\{"providers":{
        \\  "acme":{
        \\    "baseUrl":"https://api.acme.test/v1",
        \\    "api":"openai-completions",
        \\    "apiKey":"literal-key",
        \\    "headers":{"X-Token":"abc"},
        \\    "models":[{"id":"acme-large","name":"Acme Large","contextWindow":200000,"maxTokens":8192}]
        \\  },
        \\  "anth":{"baseUrl":"https://anth.test","api":"anthropic-messages","apiKey":"MY_ENV"}
        \\}}
    );
    defer cfg.deinit();

    try testing.expectEqual(@as(usize, 2), cfg.providers.len);
    const acme = cfg.get("acme").?;
    try testing.expectEqualStrings("literal-key", acme.api_key.?);
    try testing.expectEqual(@as(usize, 1), acme.headers.len);
    try testing.expectEqualStrings("X-Token", acme.headers[0].name);
    try testing.expectEqualStrings("acme-large", acme.models[0].id);
    try testing.expectEqual(@as(u32, 200_000), acme.models[0].context_window);
    // A provider named "providers" must not exist: the wrapper is not a provider.
    try testing.expect(cfg.get("providers") == null);
}

test "parse: pi's shape keeps each provider's api and baseUrl" {
    var cfg = try parse(testing.allocator,
        \\{"providers":{
        \\  "acme":{"baseUrl":"https://api.acme.test/v1","api":"openai-completions"},
        \\  "anth":{"baseUrl":"https://anth.test","api":"anthropic-messages"}
        \\}}
    );
    defer cfg.deinit();

    const acme = cfg.get("acme").?;
    try testing.expectEqual(Api.openai_completions, acme.api.?);
    try testing.expectEqualStrings("https://api.acme.test/v1", acme.base_url.?);

    const anth = cfg.get("anth").?;
    try testing.expectEqual(Api.anthropic_messages, anth.api.?);
    try testing.expectEqualStrings("https://anth.test", anth.base_url.?);
}

test "parse: pz's own bare provider map still loads" {
    var cfg = try parse(testing.allocator,
        \\{"acme":{"baseUrl":"https://api.acme.test/v1","api":"openai-completions"}}
    );
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 1), cfg.providers.len);
    try testing.expect(cfg.get("acme") != null);
}

test "parse: a provider literally named providers is read as a provider" {
    // Legal, absurd, and the one case where the two root shapes collide:
    // the entry carries "baseUrl" directly, so it is a provider, not pi's
    // wrapper.
    var cfg = try parse(testing.allocator,
        \\{"providers":{"baseUrl":"https://named.test","api":"openai-completions"}}
    );
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 1), cfg.providers.len);
    try testing.expect(cfg.get("providers") != null);
    try testing.expectEqualStrings("https://named.test", cfg.get("providers").?.base_url.?);
    try testing.expectEqual(Api.openai_completions, cfg.get("providers").?.api.?);
}

test "parse: pi shape with a declaration-only provider keeps the rest usable" {
    // pi allows an entry that only patches models of a provider pz does not
    // host (no baseUrl). It owns no endpoint, so it can never be called -
    // but it must not take the whole file down with it.
    var cfg = try parse(testing.allocator,
        \\{"providers":{
        \\  "ollama-cloud":{"modelOverrides":{"deepseek-v4-flash:0731":{"compat":{"supportsStore":false}}}},
        \\  "acme":{"baseUrl":"https://api.acme.test/v1","api":"openai-completions"}
        \\}}
    );
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 2), cfg.providers.len);

    const patch = cfg.get("ollama-cloud").?;
    try testing.expect(patch.base_url == null);
    try testing.expect(patch.api == null);
    try testing.expectEqual(@as(usize, 1), patch.model_overrides.len);
    try testing.expectEqualStrings("deepseek-v4-flash:0731", patch.model_overrides[0].id);

    const acme = cfg.get("acme").?;
    try testing.expectEqualStrings("https://api.acme.test/v1", acme.base_url.?);
}

test "parse: a declaration-only provider that also declares models is refused" {
    // Models without an endpoint is a typo, not a patch: fail closed.
    try testing.expectError(error.MissingBaseUrl, parse(testing.allocator,
        \\{"providers":{"p":{"models":[{"id":"m"}]}}}
    ));
}

test "parse: malformed pi-shaped files fail closed" {
    // Missing baseUrl.
    try testing.expectError(error.MissingBaseUrl, parse(testing.allocator,
        \\{"providers":{"p":{"api":"openai-completions"}}}
    ));
    // A dialect pz does not know is not fatal: the provider loads and is
    // refused when it is used. See "parse: an unknown api is kept by name".
    // apiKey of the wrong type.
    try testing.expectError(error.BadApiKey, parse(testing.allocator,
        \\{"providers":{"p":{"baseUrl":"https://x.test","api":"openai-completions","apiKey":12345}}}
    ));
    // A header value of the wrong type.
    try testing.expectError(error.BadHeaders, parse(testing.allocator,
        \\{"providers":{"p":{"baseUrl":"https://x.test","api":"openai-completions","headers":{"X-N":5}}}}
    ));
}

test "parse: a real pi-shaped models.json loads without a missing baseUrl or an unknown api" {
    // The shape of the file pi writes: a "providers" wrapper, a provider
    // that only patches models of a provider pz does not host, and the three
    // api dialects pi names. Copying this file into place must load.
    var cfg = try parse(testing.allocator,
        \\{"providers":{
        \\ "ollama-cloud":{
        \\   "modelOverrides":{
        \\     "deepseek-v4-flash:0731":{"compat":{"supportsStore":false}}
        \\   }
        \\ },
        \\ "local-vllm":{
        \\   "baseUrl":"http://127.0.0.1:8000/v1",
        \\   "api":"openai-completions",
        \\   "apiKey":"vllm",
        \\   "models":[{"id":"qwen3-coder","name":"Qwen3 Coder","reasoning":true}]
        \\ },
        \\ "claude-proxy":{
        \\   "baseUrl":"https://proxy.example.com/v1",
        \\   "api":"anthropic-messages",
        \\   "apiKey":"sk-proxy"
        \\ },
        \\ "my-google":{
        \\   "baseUrl":"https://generativelanguage.googleapis.com/v1beta",
        \\   "api":"google-generative-ai",
        \\   "apiKey":"$GOOGLE_API_KEY"
        \\ }
        \\}}
    );
    defer cfg.deinit();

    try testing.expectEqual(@as(usize, 4), cfg.providers.len);
    // The patch-only provider loads and owns no endpoint.
    const patch = cfg.get("ollama-cloud").?;
    try testing.expect(patch.base_url == null);
    try testing.expectEqual(@as(usize, 1), patch.model_overrides.len);
    // The three api dialects pi names are all known.
    try testing.expectEqual(Api.openai_completions, cfg.get("local-vllm").?.api.?);
    try testing.expectEqual(Api.anthropic_messages, cfg.get("claude-proxy").?.api.?);
    try testing.expectEqual(Api.google_generative_ai, cfg.get("my-google").?.api.?);
    // A bare apiKey is a literal, so pi's own file needs no rewriting.
    try testing.expectEqualStrings("vllm", cfg.get("local-vllm").?.api_key.?);
}

test "parse: a malformed pi-shaped file does not silently load nothing" {
    // The failure must be an error, not an empty registry: an empty registry
    // would send the user's traffic to a built-in provider instead of the
    // endpoint they configured.
    try testing.expectError(error.MissingBaseUrl, parse(testing.allocator,
        \\{"providers":{"p":{"baseUrl":"https://ok.test","api":"openai-completions"},
        \\ "q":{"api":"openai-completions"}}}
    ));
}

test "parse: model fields" {
    var cfg = try parse(testing.allocator, valid_json);
    defer cfg.deinit();
    const m = cfg.findModel("acme", "acme-large").?;

    try testing.expectEqualStrings("acme-large", m.id);
    try testing.expectEqualStrings("Acme Large", m.name);
    try testing.expect(m.reasoning);
    try testing.expectEqual(@as(usize, 2), m.input.len);
    try testing.expectEqualStrings("text", m.input[0]);
    try testing.expectEqualStrings("image", m.input[1]);
    try testing.expectEqual(@as(u32, 200_000), m.context_window);
    try testing.expectEqual(@as(u32, 8192), m.max_tokens);
    try testing.expect(m.modelSupports("text"));
    try testing.expect(m.modelSupports("image"));
    try testing.expect(!m.modelSupports("audio"));
}

test "parse: model name defaults to id, numeric defaults are zero" {
    var cfg = try parse(testing.allocator,
        \\{"p":{"baseUrl":"https://x.test","api":"openai-responses","models":[{"id":"m1"}]}}
    );
    defer cfg.deinit();
    const m = cfg.findModel("p", "m1").?;
    try testing.expectEqualStrings("m1", m.name);
    try testing.expect(!m.reasoning);
    try testing.expectEqual(@as(u32, 0), m.context_window);
    try testing.expectEqual(@as(u32, 0), m.max_tokens);
}

test "parse: compat is an opaque subset" {
    var cfg = try parse(testing.allocator, valid_json);
    defer cfg.deinit();
    const m = cfg.findModel("acme", "acme-large").?;

    try testing.expectEqual(@as(usize, 2), m.compat.entries.len);
    const store = m.compat.get("supportsStore").?;
    try testing.expectEqual(true, store.bool);
    const wire = m.compat.get("wire").?;
    try testing.expectEqualStrings("chat", wire.string);
    try testing.expect(m.compat.get("absent") == null);
}

test "parse: an unknown api is kept by name, so the file still loads" {
    // pi accepts any dialect name and fails when the model is called. pz
    // does the same: one dialect pz does not know must not take the whole
    // registry down. The provider is refused when it is used.
    var cfg = try parse(testing.allocator,
        \\{"p":{"baseUrl":"https://x.test","api":"grpc"}}
    );
    defer cfg.deinit();
    const p = cfg.get("p").?;
    try testing.expect(p.api == null);
    try testing.expectEqualStrings("grpc", p.api_name.?);
}

test "parse: missing api field is unknown api" {
    try testing.expectError(error.UnknownApi, parse(testing.allocator,
        \\{"p":{"baseUrl":"https://x.test"}}
    ));
}

test "parse: missing baseUrl" {
    try testing.expectError(error.MissingBaseUrl, parse(testing.allocator,
        \\{"p":{"api":"openai-completions"}}
    ));
}

test "parse: empty baseUrl is missing baseUrl" {
    try testing.expectError(error.MissingBaseUrl, parse(testing.allocator,
        \\{"p":{"baseUrl":"","api":"openai-completions"}}
    ));
}

test "parse: bad model entry (not an object)" {
    try testing.expectError(error.BadModel, parse(testing.allocator,
        \\{"p":{"baseUrl":"https://x.test","api":"openai-completions","models":["oops"]}}
    ));
}

test "parse: bad model entry (missing id)" {
    try testing.expectError(error.BadModel, parse(testing.allocator,
        \\{"p":{"baseUrl":"https://x.test","api":"openai-completions","models":[{"name":"no id"}]}}
    ));
}

test "parse: bad model entry (empty id)" {
    try testing.expectError(error.BadModel, parse(testing.allocator,
        \\{"p":{"baseUrl":"https://x.test","api":"openai-completions","models":[{"id":""}]}}
    ));
}

test "parse: bad top-level config" {
    try testing.expectError(error.BadConfig, parse(testing.allocator, "[]"));
}

test "parse: malformed json propagates parse error" {
    // `{` starts an object, then `not` is scanned as a token and fails: the
    // Zig 0.17 std.json reports SyntaxError for this unexpected token.
    try testing.expectError(error.SyntaxError, parse(testing.allocator, "{ not json"));
}

test "parse: config does not alias the input buffer" {
    // .alloc_always must copy every string, so poisoning the source after the
    // parse cannot corrupt the Config. Without it a release build (which
    // defaults to .alloc_if_needed) would dangle.
    const buf = try testing.allocator.dupe(u8, valid_json);
    defer testing.allocator.free(buf);

    var cfg = try parse(testing.allocator, buf);
    defer cfg.deinit();

    @memset(buf, 'x');

    const acme = cfg.get("acme").?;
    try testing.expectEqualStrings("https://api.acme.test/v1", acme.base_url.?);
    try testing.expectEqualStrings("literal-key", acme.api_key.?);
    try testing.expectEqualStrings("X-Token", acme.headers[0].name);
    try testing.expectEqualStrings("acme-large", acme.models[0].id);
}

test "parse: compat keeps non-scalar variants readable" {
    var cfg = try parse(testing.allocator,
        \\{"p":{"baseUrl":"https://x.test","api":"openai-completions","models":[
        \\ {"id":"m","compat":{"nil":null,"n":42,"f":1.5,"obj":{"a":1},"arr":[1,2]}}]}}
    );
    defer cfg.deinit();
    const c = cfg.findModel("p", "m").?.compat;

    try testing.expectEqual(@as(usize, 5), c.entries.len);
    try testing.expect(std.meta.activeTag(c.get("nil").?) == .null);
    try testing.expectEqual(@as(i64, 42), c.get("n").?.integer);
    try testing.expectEqual(@as(f64, 1.5), c.get("f").?.float);
    // An object keeps its entries, so a nested setting (pi's
    // `compat.chatTemplateKwargs`) can be read; an array keeps its items, so
    // pi's `openRouterRouting.order` and `vercelGatewayRouting.only` lists reach
    // the request as pi sends them.
    const obj = compatObject(c.get("obj").?).?;
    try testing.expectEqual(@as(usize, 1), obj.len);
    try testing.expectEqual(@as(i64, 1), compatEntry(obj, "a").?.integer);
    const arr = c.get("arr").?.array;
    try testing.expectEqual(@as(usize, 2), arr.len);
    try testing.expectEqual(@as(i64, 1), arr[0].integer);
}

test "parse: non-string apiKey is rejected rather than silently dropped" {
    // A numeric apiKey must not become "no key" and proceed unauthenticated.
    try testing.expectError(error.BadApiKey, parse(testing.allocator,
        \\{"p":{"baseUrl":"https://x.test","api":"openai-completions","apiKey":12345}}
    ));
}

test "parse: non-string header value is rejected" {
    try testing.expectError(error.BadHeaders, parse(testing.allocator,
        \\{"p":{"baseUrl":"https://x.test","api":"openai-completions","headers":{"X-N":5}}}
    ));
}

test "parse: duplicate provider name is rejected" {
    // Byte-identical duplicate keys are rejected outright by the scanner.
    try testing.expectError(error.DuplicateField, parse(testing.allocator,
        \\{"p":{"baseUrl":"https://a.test","api":"openai-completions"},
        \\ "p":{"baseUrl":"https://b.test","api":"openai-completions"}}
    ));
}

test "parse: case-colliding provider names are rejected" {
    // The reachable duplicate: two distinct keys naming the same provider.
    try testing.expectError(error.DuplicateProvider, parse(testing.allocator,
        \\{"Acme":{"baseUrl":"https://a.test","api":"openai-completions"},
        \\ "acme":{"baseUrl":"https://b.test","api":"openai-completions"}}
    ));
}

test "seenBeforeFold is case-insensitive" {
    const names = [_][]const u8{ "Acme", "beta" };
    try testing.expect(seenBeforeFold(names[0..1], "acme"));
    try testing.expect(!seenBeforeFold(&.{}, "acme"));
    try testing.expect(!seenBeforeFold(names[0..2], "gamma"));
}

test "apiKey: literal classification and resolution" {
    try testing.expectEqual(KeyKind.literal, keyKind("sk-abc.123"));
    try testing.expectEqual(KeyKind.literal, keyKind("key with spaces"));
    const r = try resolveKey(testing.allocator, "sk-abc.123", testEnv, null);
    defer testing.allocator.free(r.literal);
    try testing.expectEqualStrings("sk-abc.123", r.literal);
}

test "apiKey: a bare word is a literal, as pi reads it" {
    // pi treats a plain string as the key itself; only "$NAME" is a
    // reference. pz used to read any all-alphanumeric spec as an
    // environment variable name, so a literal key could not be expressed.
    try testing.expectEqual(KeyKind.literal, keyKind("skabc123"));
    try testing.expectEqual(KeyKind.literal, keyKind("MY_ENV"));
    const r = try resolveKey(testing.allocator, "skabc123", testEnv, null);
    defer testing.allocator.free(r.literal);
    try testing.expectEqualStrings("skabc123", r.literal);
}

test "apiKey: an unset env var fails closed instead of yielding an empty key" {
    // A missing variable must not fall back to using the name as a key, and
    // must not resolve to an empty credential either.
    try testing.expectError(error.KeyUnset, resolveKey(testing.allocator, "$MISSING_KEY", testEnv, null));
    try testing.expectError(error.KeyUnset, resolveKey(testing.allocator, "${MISSING_KEY}", testEnv, null));
}

test "apiKey: command classification returns command for caller" {
    try testing.expectEqual(KeyKind.command, keyKind("!op read op://secret/key"));
    const r = try resolveKey(testing.allocator, "!op read op://secret/key", testEnv, null);
    defer testing.allocator.free(r.command);
    try testing.expectEqualStrings("op read op://secret/key", r.command);
    try testing.expectError(error.CommandEmpty, resolveKey(testing.allocator, "!", testEnv, null));
}

test "apiKey: empty spec is rejected" {
    // An empty credential must never resolve as a valid literal key.
    try testing.expectError(error.KeyUnset, resolveKey(testing.allocator, "", testEnv, null));
}

test "apiKey: pi's $VAR template resolves from the environment" {
    // pi reads "$NAME" and "${NAME}" as environment references. pz used to
    // treat the whole spec as a literal, which would have sent the text
    // "$TEST_KEY" to the provider as a credential.
    try testing.expectEqual(KeyKind.template, keyKind("$TEST_KEY"));
    const r = try resolveKey(testing.allocator, "$TEST_KEY", testEnv, null);
    defer testing.allocator.free(r.literal);
    try testing.expectEqualStrings("secret-from-env", r.literal);

    const braced = try resolveKey(testing.allocator, "${TEST_KEY}", testEnv, null);
    defer testing.allocator.free(braced.literal);
    try testing.expectEqualStrings("secret-from-env", braced.literal);
}

test "apiKey: template escapes and missing variables" {
    // "$$" is a literal "$" and "$!" a literal "!".
    const escaped = try resolveKey(testing.allocator, "a$$b$!c", testEnv, null);
    defer testing.allocator.free(escaped.literal);
    try testing.expectEqualStrings("a$b!c", escaped.literal);

    // A missing variable fails closed.
    try testing.expectError(error.KeyUnset, resolveKey(testing.allocator, "$MISSING_KEY", testEnv, null));
    try testing.expectError(error.KeyUnset, resolveKey(testing.allocator, "${MISSING_KEY}", testEnv, null));
}

test "apiKey: resolved literal is provider-consumable" {
    var cfg = try parse(testing.allocator,
        \\{"p":{"baseUrl":"https://x.test","api":"openai-completions","apiKey":"$TEST_KEY"}}
    );
    defer cfg.deinit();
    const p = cfg.get("p").?;
    const r = try resolveKey(testing.allocator, p.api_key.?, testEnv, null);
    defer testing.allocator.free(r.literal);
    try testing.expectEqualStrings("secret-from-env", r.literal);
}

// ── Loading the user registry (tests) ──────────────────────────────────

const test_builtins = Builtins{
    .providers = &.{ "anthropic", "openai" },
    .models = &.{"claude-opus-4-6"},
};

const registry_json =
    \\{
    \\  "acme": {
    \\    "baseUrl": "https://api.acme.test/v1",
    \\    "api": "openai-completions",
    \\    "apiKey": "sk-literal-123",
    \\    "models": [
    \\      { "id": "acme-large", "name": "Acme Large", "contextWindow": 200000 },
    \\      { "id": "acme-small", "name": "Acme Small" }
    \\    ]
    \\  },
    \\  "anth": {
    \\    "baseUrl": "https://anth.test",
    \\    "api": "anthropic-messages",
    \\    "apiKey": "$TEST_KEY"
    \\  }
    \\}
;

test "refList gives built-in ids first, then provider/id for custom entries" {
    const cfg = try parse(testing.allocator, registry_json);
    var reg = try buildRegistry(testing.allocator, test_builtins, cfg, null);
    defer reg.deinit();
    const refs = try reg.refList(testing.allocator);
    defer testing.allocator.free(refs);
    try testing.expectEqual(@as(usize, 3), refs.len);
    try testing.expectEqualStrings("claude-opus-4-6", refs[0]);
    try testing.expectEqualStrings("acme/acme-large", refs[1]);
    try testing.expectEqualStrings("acme/acme-small", refs[2]);
}

/// The last argv a `command_runner` call was handed, so a test can prove the
/// command reached the process helper as argv rather than as a shell string.
///
/// The argv a runner is handed is borrowed for the duration of the call only:
/// the command string it points into is freed when the call returns. What is
/// kept here is therefore a copy.
var seen_argv: [4][]const u8 = undefined;
var seen_argv_len: usize = 0;
var seen_argv_storage: [4][64]u8 = undefined;

fn command_runner(alloc: Allocator, argv: []const []const u8, max_bytes: usize) error{OutOfMemory}!?[]u8 {
    seen_argv_len = @min(argv.len, seen_argv.len);
    for (argv[0..seen_argv_len], 0..) |arg, i| {
        const n = @min(arg.len, seen_argv_storage[i].len);
        @memcpy(seen_argv_storage[i][0..n], arg[0..n]);
        seen_argv[i] = seen_argv_storage[i][0..n];
    }
    if (max_bytes == 0) return null;
    return try alloc.dupe(u8, "secret-from-command");
}

fn failing_runner(_: Allocator, _: []const []const u8, _: usize) error{OutOfMemory}!?[]u8 {
    return null;
}

fn writeTempFile(tmp: std.testing.TmpDir, sub_path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(sub_path)) |dir| try tmp.dir.createDirPath(std.testing.io, dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = data });
}

/// A temp home laid out the way `config.modelsFilePath` lays out a real one:
/// `<home>/.pz/models.json`, absolute, because that is what the loader is
/// handed.
fn tempHomeWithRegistry(tmp: std.testing.TmpDir, data: []const u8) ![:0]u8 {
    try writeTempFile(tmp, "home/.pz/models.json", data);
    return tmp.dir.realPathFileAlloc(std.testing.io, "home", std.testing.allocator);
}

fn tempRegistryPath(alloc: Allocator, home: []const u8) ![]u8 {
    return std.fs.path.join(alloc, &.{ home, ".pz", file_name });
}

test "load: a missing registry file is not an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home");

    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const path = try tempRegistryPath(std.testing.allocator, home);
    defer std.testing.allocator.free(path);

    try testing.expect((try loadFromPath(std.testing.io, std.testing.allocator, path)) == null);
}

test "load: a temp models.json produces the expected provider and model lists" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try tempHomeWithRegistry(tmp, registry_json);
    defer std.testing.allocator.free(home);
    const path = try tempRegistryPath(std.testing.allocator, home);
    defer std.testing.allocator.free(path);

    const cfg = (try loadFromPath(std.testing.io, std.testing.allocator, path)).?;
    var reg = try buildRegistry(std.testing.allocator, test_builtins, cfg, null);
    defer reg.deinit();

    // Built-ins first, then the file, in file order.
    try testing.expectEqual(@as(usize, 4), reg.providers.len);
    try testing.expectEqualStrings("anthropic", reg.providers[0]);
    try testing.expectEqualStrings("openai", reg.providers[1]);
    try testing.expectEqualStrings("acme", reg.providers[2]);
    try testing.expectEqualStrings("anth", reg.providers[3]);
    try testing.expect(reg.hasProvider("anthropic"));
    try testing.expect(reg.hasProvider("acme"));
    try testing.expect(!reg.hasProvider("nope"));

    try testing.expectEqual(@as(usize, 3), reg.models.len);
    try testing.expect(reg.models[0].provider == null);
    try testing.expectEqualStrings("claude-opus-4-6", reg.models[0].ref);
    try testing.expectEqualStrings("acme", reg.models[1].provider.?);
    try testing.expectEqualStrings("acme-large", reg.models[1].id);
    try testing.expectEqualStrings("Acme Large", reg.models[1].name);
    try testing.expectEqualStrings("acme/acme-large", reg.models[1].ref);
    try testing.expectEqualStrings("acme/acme-small", reg.models[2].ref);
}

test "load: a provider with no models adds the provider and no model rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try tempHomeWithRegistry(tmp, registry_json);
    defer std.testing.allocator.free(home);
    const path = try tempRegistryPath(std.testing.allocator, home);
    defer std.testing.allocator.free(path);

    const cfg = (try loadFromPath(std.testing.io, std.testing.allocator, path)).?;
    var reg = try buildRegistry(std.testing.allocator, test_builtins, cfg, null);
    defer reg.deinit();

    try testing.expect(reg.hasProvider("anth"));
    const anth = reg.providerEntry("anth").?;
    try testing.expectEqual(@as(usize, 0), anth.models.len);
    for (reg.models) |e| try testing.expect(!std.mem.eql(u8, e.provider orelse "", "anth"));
}

test "load: invalid json is an explicit error, not an empty registry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Malformed bytes: the user asked for these providers, so a startup that
    // silently ignored the file would talk to the wrong endpoint.
    const broken = try tempHomeWithRegistry(tmp, "{ not json");
    defer std.testing.allocator.free(broken);
    const broken_path = try tempRegistryPath(std.testing.allocator, broken);
    defer std.testing.allocator.free(broken_path);
    try testing.expectError(error.SyntaxError, loadFromPath(std.testing.io, std.testing.allocator, broken_path));

    // A dialect pz does not know is not fatal, the way it is not in pi: the
    // provider loads and is refused when it is used.
    const bad_provider = try tempHomeWithRegistry(tmp,
        \\{"acme":{"baseUrl":"https://x.test","api":"grpc"}}
    );
    defer std.testing.allocator.free(bad_provider);
    const bad_path = try tempRegistryPath(std.testing.allocator, bad_provider);
    defer std.testing.allocator.free(bad_path);
    var cfg = (try loadFromPath(std.testing.io, std.testing.allocator, bad_path)).?;
    defer cfg.deinit();
    try testing.expect(cfg.get("acme").?.api == null);
    try testing.expectEqualStrings("grpc", cfg.get("acme").?.api_name.?);
}

test "registry: resolves provider/id and the provider/id:thinking form" {
    const cfg = try parse(std.testing.allocator, registry_json);
    var reg = try buildRegistry(std.testing.allocator, test_builtins, cfg, null);
    defer reg.deinit();

    const bare = reg.resolveModel("acme/acme-large").?;
    try testing.expectEqualStrings("acme-large", bare.entry.id);
    try testing.expect(bare.thinking == null);

    const thinking = reg.resolveModel("acme/acme-large:high").?;
    try testing.expectEqualStrings("acme-large", thinking.entry.id);
    try testing.expectEqualStrings("high", thinking.thinking.?);

    // A built-in bare id still resolves, and a provider qualifier only ever
    // matches its own entries.
    const builtin = reg.resolveModel("claude-opus-4-6").?;
    try testing.expect(builtin.entry.provider == null);
    try testing.expect(reg.resolveModel("acme/claude-opus-4-6") == null);
    try testing.expect(reg.resolveModel("anthropic/acme-large") == null);
    try testing.expect(reg.resolveModel("acme/missing") == null);
}

// A resumed session kept `ollama-cloud` beside a model picked from the hub
// (`hub/host/lane`): the picker changed the model and left the provider, and
// the turn asked Ollama Cloud for `host/lane`, which answered 404.
test "registry: a model reference names its provider unless the provider serves that id" {
    const cfg = try parse(std.testing.allocator,
        \\{
        \\  "router": { "baseUrl": "https://router.test/v1", "api": "openai-completions", "apiKey": "k",
        \\    "models": [ { "id": "lab/big" } ] },
        \\  "lab": { "baseUrl": "https://lab.test/v1", "api": "openai-completions", "apiKey": "k",
        \\    "models": [ { "id": "big" } ] },
        \\  "hub": { "baseUrl": "https://hub.test/v1", "api": "openai-completions", "apiKey": "k",
        \\    "models": [ { "id": "host/lane" } ] }
        \\}
    );
    var reg = try buildRegistry(std.testing.allocator, test_builtins, cfg, null);
    defer reg.deinit();

    // The reference of another provider's model names that provider.
    try testing.expectEqualStrings("hub", reg.refProvider("ollama-cloud", "hub/host/lane").?);
    try testing.expectEqualStrings("lab", reg.refProvider("ollama-cloud", "lab/big").?);
    try testing.expectEqualStrings("hub", reg.refProvider("", "hub/host/lane").?);
    // The provider's own reference, or its own id, changes nothing.
    try testing.expect(reg.refProvider("hub", "hub/host/lane") == null);
    try testing.expect(reg.refProvider("hub", "host/lane") == null);
    // An id with a slash that a provider serves stands, though it reads as
    // another provider's reference.
    try testing.expect(reg.refProvider("router", "lab/big") == null);
    // A name no entry carries is the provider's to refuse.
    try testing.expect(reg.refProvider("ollama-cloud", "host/lane") == null);
    try testing.expect(reg.refProvider("ollama-cloud", "nobody/none") == null);
    try testing.expect(reg.refProvider("ollama-cloud", "claude-opus-4-6") == null);
}

test "parseModelSpec: a colon that is not a thinking level stays in the id" {
    const tagged = parseModelSpec("ollama/llama3:8b");
    try testing.expectEqualStrings("ollama", tagged.provider.?);
    try testing.expectEqualStrings("llama3:8b", tagged.id);
    try testing.expect(tagged.thinking == null);

    const tagged_bare = parseModelSpec("llama3:8b");
    try testing.expect(tagged_bare.provider == null);
    try testing.expectEqualStrings("llama3:8b", tagged_bare.id);

    // An empty half is not a provider-qualified spec.
    const open = parseModelSpec("acme/:high");
    try testing.expect(open.provider == null);
    try testing.expectEqualStrings("high", open.thinking.?);

    const empty_provider = parseModelSpec("/acme-large");
    try testing.expect(empty_provider.provider == null);
    try testing.expectEqualStrings("/acme-large", empty_provider.id);
}

test "parseModelSpec: every args.ThinkingLevel spelling is a suffix" {
    const levels = [_][]const u8{
        "off", "none", "disabled", "minimal", "min",      "low",  "medium",
        "med", "high", "xhigh",    "max",     "adaptive", "auto",
    };
    for (levels) |level| {
        try testing.expect(isThinkingSuffix(level));
        const spec_text = try std.fmt.allocPrint(std.testing.allocator, "acme/m1:{s}", .{level});
        defer std.testing.allocator.free(spec_text);
        const spec = parseModelSpec(spec_text);
        try testing.expectEqualStrings("acme", spec.provider.?);
        try testing.expectEqualStrings("m1", spec.id);
        try testing.expectEqualStrings(level, spec.thinking.?);
    }
    try testing.expect(!isThinkingSuffix("turbo"));
}

test "providerKey: literal and env forms resolve without spawning anything" {
    const cfg = try parse(std.testing.allocator, registry_json);
    var reg = try buildRegistry(std.testing.allocator, test_builtins, cfg, null);
    defer reg.deinit();

    const literal = (try reg.providerKey(std.testing.allocator, "acme", testEnv)).?;
    defer std.testing.allocator.free(literal);
    try testing.expectEqualStrings("sk-literal-123", literal);

    const from_env = (try reg.providerKey(std.testing.allocator, "anth", testEnv)).?;
    defer std.testing.allocator.free(from_env);
    try testing.expectEqualStrings("secret-from-env", from_env);

    // A built-in has no file entry, so it has no key here.
    try testing.expect((try reg.providerKey(std.testing.allocator, "anthropic", testEnv)) == null);
}

test "providerKey: the apiKey forms work in a pi-shaped file too" {
    // pi writes the registry as {"providers": {...}}; every apiKey form has
    // to resolve the same way there.
    const cfg = try parse(std.testing.allocator,
        \\{"providers":{
        \\ "lit":{"baseUrl":"https://x.test","api":"openai-completions","apiKey":"sk-literal-123"},
        \\ "env":{"baseUrl":"https://x.test","api":"openai-completions","apiKey":"$TEST_KEY"},
        \\ "tpl":{"baseUrl":"https://x.test","api":"openai-completions","apiKey":"$TEST_KEY"},
        \\ "cmd":{"baseUrl":"https://x.test","api":"openai-completions","apiKey":"!op read op://k"}
        \\}}
    );
    var reg = try buildRegistry(std.testing.allocator, test_builtins, cfg, command_runner);
    defer reg.deinit();

    const literal = (try reg.providerKey(std.testing.allocator, "lit", testEnv)).?;
    defer std.testing.allocator.free(literal);
    try testing.expectEqualStrings("sk-literal-123", literal);

    const from_env = (try reg.providerKey(std.testing.allocator, "env", testEnv)).?;
    defer std.testing.allocator.free(from_env);
    try testing.expectEqualStrings("secret-from-env", from_env);

    const from_template = (try reg.providerKey(std.testing.allocator, "tpl", testEnv)).?;
    defer std.testing.allocator.free(from_template);
    try testing.expectEqualStrings("secret-from-env", from_template);

    const from_command = (try reg.providerKey(std.testing.allocator, "cmd", testEnv)).?;
    defer std.testing.allocator.free(from_command);
    try testing.expectEqualStrings("secret-from-command", from_command);
}

test "providerKey: the !command form runs only through the injected runner" {
    const cfg = try parse(std.testing.allocator,
        \\{"acme":{"baseUrl":"https://x.test","api":"openai-completions","apiKey":"!op read op://k"}}
    );
    var reg = try buildRegistry(std.testing.allocator, test_builtins, cfg, command_runner);
    defer reg.deinit();

    const key = (try reg.providerKey(std.testing.allocator, "acme", testEnv)).?;
    defer std.testing.allocator.free(key);
    try testing.expectEqualStrings("secret-from-command", key);

    // The command reached the runner as argv, not as a shell string.
    try testing.expectEqual(@as(usize, 3), seen_argv_len);
    try testing.expectEqualStrings("op", seen_argv[0]);
    try testing.expectEqualStrings("read", seen_argv[1]);
    try testing.expectEqualStrings("op://k", seen_argv[2]);
}

test "providerKey: a failing or missing runner is an error, never a fallback" {
    const command_json =
        \\{"acme":{"baseUrl":"https://x.test","api":"openai-completions","apiKey":"!op read op://k"}}
    ;

    // No runner at all: the command form cannot be resolved, so the caller is
    // told rather than left with an unauthenticated provider.
    var cfg = try parse(std.testing.allocator, command_json);
    var no_runner = try buildRegistry(std.testing.allocator, test_builtins, cfg, null);
    defer no_runner.deinit();
    try testing.expectError(
        error.CommandFailed,
        no_runner.providerKey(std.testing.allocator, "acme", testEnv),
    );

    // A runner that could not run the command reports the same failure.
    cfg = try parse(std.testing.allocator, command_json);
    var failing = try buildRegistry(std.testing.allocator, test_builtins, cfg, failing_runner);
    defer failing.deinit();
    try testing.expectError(
        error.CommandFailed,
        failing.providerKey(std.testing.allocator, "acme", testEnv),
    );
}

// ── KEYLEAK: who owns a resolved key ───────────────────────────────────
//
// `resolveKey` hands back an allocated copy, and that copy is a secret. Every
// caller releases it with `freeResolvedKey`, which wipes it first, so neither
// the key nor its command text is left for the next allocation to read.
//
// Only the release is asserted at the allocator boundary:
// `std.mem.Allocator.free` fills a block with `undefined` (0xaa here) *before*
// it reaches the allocator, so what a spy sees handed back is never the key -
// and never the zeros either. The wipe owns the bytes while the caller still
// has them, which is what the third test below checks.

/// A provider whose only interesting field is `api_key`, so a test can drive
/// resolution without a file.
fn keyLeakProvider(spec: []const u8) Provider {
    return .{
        .name = "acme",
        .base_url = "https://x.test",
        .api = .openai_completions,
        .api_key = spec,
        .headers = &.{},
        .auth_header = false,
        .compat = .{},
        .model_overrides = &.{},
        .models = &.{},
    };
}

fn allZeroBytes(bytes: []const u8) bool {
    for (bytes) |b| if (b != 0) return false;
    return true;
}

/// An allocator that counts what it hands out and what comes back, so a test
/// can say the resolved copy was released once, whole.
const KeyLeakSpy = struct {
    child: Allocator,
    allocs: usize = 0,
    frees: usize = 0,
    last_free_len: ?usize = null,

    fn allocator(self: *KeyLeakSpy) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *KeyLeakSpy = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *KeyLeakSpy = @ptrCast(@alignCast(ctx));
        self.frees += 1;
        self.last_free_len = memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "KEYLEAK providerConfigured frees the key it resolves, in every apiKey form" {
    // The check is std.testing.allocator's leak report: before the fix the
    // resolved copy was never released, so the literal and template forms
    // left the secret itself in the heap and the command form left its text
    // there. `providerConfigured` runs on the allocator its caller passes
    // (`buildRegistryOpts` passes its arena), so the copy has to go back
    // through that same allocator.
    const specs = [_][]const u8{
        "sk-literal-123", // literal
        "$TEST_KEY", // $VAR
        "${TEST_KEY}", // ${VAR}
        "!op read op://secret/key", // !command (present, not run)
    };
    for (specs) |spec| {
        try testing.expect(try providerHasCredentials(testing.allocator, keyLeakProvider(spec), testEnv));
    }

    // No environment at all resolves nothing (the provider is simply
    // present), and an unset variable is not configured: neither allocates a
    // copy that outlives the call.
    try testing.expect(try providerHasCredentials(testing.allocator, keyLeakProvider("$TEST_KEY"), null));
    try testing.expect(!try providerHasCredentials(testing.allocator, keyLeakProvider("$MISSING_KEY"), testEnv));
}

test "KEYLEAK providerConfigured hands the resolved copy back once, whole" {
    // A literal and a `!command` spec each resolve to exactly one allocated
    // copy, and this check only asks a yes/no question about it: one
    // allocation out, one free back, the same length.
    for ([_][]const u8{ "sk-wipe-me-4711", "!op read op://wipe-me-4711" }) |spec| {
        var spy = KeyLeakSpy{ .child = testing.allocator };
        try testing.expect(try providerHasCredentials(spy.allocator(), keyLeakProvider(spec), testEnv));
        try testing.expectEqual(@as(usize, 1), spy.allocs);
        try testing.expectEqual(@as(usize, 1), spy.frees);
        try testing.expectEqual(spec.len - @intFromBool(spec[0] == '!'), spy.last_free_len.?);
    }
}

test "KEYLEAK a key is wiped before it is released" {
    // `freeResolvedKey` wipes the slice with `wipeKey` and then frees it. The
    // wipe is what a test can see, on a slice it still owns.
    const key = try testing.allocator.dupe(u8, "sk-wipe-me-4711");
    defer testing.allocator.free(key);
    try testing.expect(!allZeroBytes(key));
    wipeKey(key);
    try testing.expect(allZeroBytes(key));
}

/// Resolve a key and release the copy the way the fixed callers do.
fn keyLeakResolveCase(backing: Allocator, spec: []const u8) !void {
    // no_grow declines in-place growth, so the number of allocations is a
    // function of the spec alone and the sweep below is deterministic.
    var plain = no_grow.NoGrow.init(backing);
    const alloc = plain.allocator();
    const resolved = try resolveKey(alloc, spec, testEnv, null);
    switch (resolved) {
        .literal => |value| freeResolvedKey(alloc, value),
        .command => |cmd| freeResolvedKey(alloc, cmd),
    }
}

test "KEYLEAK a resolved key survives every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, keyLeakResolveCase, .{"$TEST_KEY"});
    try testing.checkAllAllocationFailures(testing.allocator, keyLeakResolveCase, .{"!op read op://k"});
}

// ── The settings a model carries ───────────────────────────────────────

test "parse: a model may name its own api, baseUrl and headers" {
    var cfg = try parse(testing.allocator,
        \\{"providers":{
        \\  "acme":{
        \\    "baseUrl":"https://api.acme.test/v1",
        \\    "api":"openai-completions",
        \\    "headers":{"X-Org":"acme"},
        \\    "models":[
        \\      {"id":"small","api":"anthropic-messages","baseUrl":"https://other.test","headers":{"X-Org":"other","X-Extra":"1"}}
        \\    ]
        \\  }
        \\}}
    );
    defer cfg.deinit();
    const m = cfg.findModel("acme", "small").?;
    try testing.expectEqual(Api.anthropic_messages, m.api.?);
    try testing.expectEqualStrings("https://other.test", m.base_url.?);
    try testing.expectEqual(@as(usize, 2), m.headers.len);
}

// Exercise the chat gate after the same provider/model layering runtime
// selection uses: a classifier dialect is refused whether the provider or the
// model names it.
fn testPiDialectRefusal(api: []const u8) !void {
    const a = testing.allocator;
    const json = try std.fmt.allocPrint(
        a,
        "{{\"providers\":{{\"inherited\":{{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"{s}\",\"models\":[{{\"id\":\"m\"}}]}}," ++
            "\"overridden\":{{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"openai-completions\",\"models\":[{{\"id\":\"m\",\"api\":\"{s}\"}}]}}}}}}",
        .{ api, api },
    );
    defer a.free(json);
    var cfg = try parse(a, json);
    defer cfg.deinit();
    for ([_][]const u8{ "inherited", "overridden" }) |name| {
        const provider = cfg.get(name) orelse return error.TestUnexpectedResult;
        var target = (try resolveModelTarget(a, provider, "m")) orelse return error.TestUnexpectedResult;
        defer target.deinit(a);
        try testing.expectError(error.PiDialectNotPorted, target.api.requirePi());
    }
    const provider = cfg.get("inherited") orelse return error.TestUnexpectedResult;
    var target = try resolveProviderTarget(a, provider);
    defer target.deinit(a);
    try testing.expectError(error.PiDialectNotPorted, target.api.requirePi());
}

/// The same layering, for a dialect whose Pi-shaped writer has landed: the
/// gate admits it whether the dialect comes from the provider or the model.
fn testPiDialectAdmitted(api: []const u8) !void {
    const a = testing.allocator;
    const json = try std.fmt.allocPrint(
        a,
        "{{\"providers\":{{\"inherited\":{{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"{s}\",\"models\":[{{\"id\":\"m\"}}]}}," ++
            "\"overridden\":{{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"openai-completions\",\"models\":[{{\"id\":\"m\",\"api\":\"{s}\"}}]}}}}}}",
        .{ api, api },
    );
    defer a.free(json);
    var cfg = try parse(a, json);
    defer cfg.deinit();
    for ([_][]const u8{ "inherited", "overridden" }) |name| {
        const provider = cfg.get(name) orelse return error.TestUnexpectedResult;
        var target = (try resolveModelTarget(a, provider, "m")) orelse return error.TestUnexpectedResult;
        defer target.deinit(a);
        try target.api.requirePi();
    }
    const provider = cfg.get("inherited") orelse return error.TestUnexpectedResult;
    var target = try resolveProviderTarget(a, provider);
    defer target.deinit(a);
    try target.api.requirePi();
}

test "CD OD2 selected anthropic-messages is admitted: its Pi writer has landed" {
    try testPiDialectAdmitted("anthropic-messages");
}

test "CD OD2 gate: selected openai-responses is admitted now that its Pi writer has landed" {
    try testPiDialectAdmitted("openai-responses");
}

test "CD OD2 selected google-generative-ai is admitted: its Pi writer has landed" {
    try testPiDialectAdmitted("google-generative-ai");
}

/// The dialect the refusal tests name: a classifier dialect, which pi has a
/// writer for and does not stream (see the `dialects` doc comment). It no
/// longer goes stale: only a chat dialect can be opened, and these four rows
/// never become one.
const refused_for_chat_api = "openai-decisions";

test "CD OD2 selected openai-decisions is refused: pi has no chat provider for a classifier dialect" {
    defer refused_dialect = null;
    try testPiDialectRefusal(refused_for_chat_api);
    // The refusal is pi's own line, with this dialect's id in it.
    const message = try piRefusalMessage(testing.allocator, lastRefusedDialect().?);
    defer testing.allocator.free(message);
    try testing.expectEqualStrings("No API provider registered for api: openai-decisions", message);
}

test "CD OD2 every classifier dialect is refused for chat, and its writer still exists" {
    defer refused_dialect = null;
    for (dialects) |dialect| {
        if (dialect.kind != .classifier) continue;
        // The writer landed (P-30a): the row is not an unported one.
        try testing.expect(dialect.writer != null);
        try testing.expect(!dialect.api.streamsPiChat());
        try testing.expectError(error.PiDialectNotPorted, dialect.api.requirePi());
        try testing.expectEqualStrings(dialect.id, lastRefusedDialect().?);
    }
}

test "CD OD2 every chat dialect of the registry is admitted" {
    defer refused_dialect = null;
    var chat: usize = 0;
    for (dialects) |dialect| {
        switch (dialect.kind) {
            .chat => {
                // A chat row without a writer is a row the gate still
                // refuses; every chat row has one now.
                try testing.expect(dialect.writer != null);
                try dialect.api.requirePi();
                try testing.expect(dialect.api.streamsPiChat());
                chat += 1;
            },
            .classifier => {},
        }
    }
    // The nine chat dialects pi's api registry streams and pz has a writer
    // for: the four pz had, plus the five 1.4.0 added. (`google-vertex`, the
    // tenth, has no pz client and so no row: naming it is an unknown api, not
    // a refused dialect, and this test says so rather than letting the count
    // be read as pi's ten.)
    try testing.expectEqual(@as(usize, 9), chat);
    try testing.expect(dialectForId("google-vertex") == null);
    // No refusal was recorded: admission leaves the name alone.
    try testing.expect(lastRefusedDialect() == null);
}

test "CD OD2 selected bedrock-converse-stream is admitted: its Pi writer has landed" {
    try testPiDialectAdmitted("bedrock-converse-stream");
}

test "CD OD2 selected mistral-conversations is admitted: its Pi writer has landed" {
    try testPiDialectAdmitted("mistral-conversations");
}

test "CD OD2 selected openai-completions remains admitted including a model override" {
    var cfg = try parse(testing.allocator,
        \\{"providers":{"acme":{"baseUrl":"http://127.0.0.1:1/v1","api":"anthropic-messages",
        \\ "models":[{"id":"m","api":"openai-completions"}]}}}
    );
    defer cfg.deinit();
    const provider = cfg.get("acme") orelse return error.TestUnexpectedResult;
    var target = (try resolveModelTarget(testing.allocator, provider, "m")) orelse return error.TestUnexpectedResult;
    defer target.deinit(testing.allocator);
    try target.api.requirePi();
    try testing.expectEqual(Api.openai_completions, target.api);
}

test "resolveModelTarget: the model's own api, baseUrl and headers win" {
    var cfg = try parse(testing.allocator,
        \\{"providers":{
        \\  "acme":{
        \\    "baseUrl":"https://api.acme.test/v1",
        \\    "api":"openai-completions",
        \\    "headers":{"X-Org":"acme"},
        \\    "models":[
        \\      {"id":"small","api":"anthropic-messages","baseUrl":"https://other.test","headers":{"X-Org":"other","X-Extra":"1"}}
        \\    ]
        \\  }
        \\}}
    );
    defer cfg.deinit();
    const p = cfg.get("acme").?;
    var t = (try resolveModelTarget(testing.allocator, p, "small")).?;
    defer t.deinit(testing.allocator);
    try testing.expectEqual(Api.anthropic_messages, t.api);
    try testing.expectEqualStrings("https://other.test", t.base_url);
    // The provider's header is kept, and the model's own header of the same
    // name replaces it rather than being repeated.
    try testing.expectEqual(@as(usize, 2), t.headers.len);
    try testing.expectEqualStrings("X-Org", t.headers[0].name);
    try testing.expectEqualStrings("other", t.headers[0].value);
    try testing.expectEqualStrings("X-Extra", t.headers[1].name);
    // A model the provider does not host has no target.
    try testing.expect((try resolveModelTarget(testing.allocator, p, "nope")) == null);
}

test "resolveModelTarget: the model's compat is layered on the provider's" {
    var cfg = try parse(testing.allocator,
        \\{"providers":{"acme":{
        \\  "baseUrl":"https://api.acme.test/v1",
        \\  "api":"openai-completions",
        \\  "compat":{"maxTokensField":"max_tokens","supportsReasoningEffort":true},
        \\  "models":[{"id":"small","compat":{"maxTokensField":"max_completion_tokens","thinkingFormat":"qwen"}}]
        \\}}}
    );
    defer cfg.deinit();
    var t = (try resolveModelTarget(testing.allocator, cfg.get("acme").?, "small")).?;
    defer t.deinit(testing.allocator);
    // The model's own setting wins; the provider's other setting stands.
    try testing.expectEqualStrings("max_completion_tokens", t.compat.get("maxTokensField").?.string);
    try testing.expectEqual(true, t.compat.get("supportsReasoningEffort").?.bool);
    try testing.expectEqualStrings("qwen", t.compat.get("thinkingFormat").?.string);
}

test "parse: modelOverrides are applied to the provider's own models" {
    var cfg = try parse(testing.allocator,
        \\{"providers":{"acme":{
        \\  "baseUrl":"https://api.acme.test/v1",
        \\  "api":"openai-completions",
        \\  "models":[{"id":"m1","name":"M1","contextWindow":1000,"maxTokens":100,"reasoning":false}],
        \\  "modelOverrides":{"m1":{"name":"M1 patched","contextWindow":2000,"reasoning":true,
        \\     "compat":{"maxTokensField":"max_tokens"}}}
        \\}}}
    );
    defer cfg.deinit();
    const m = cfg.findModel("acme", "m1").?;
    try testing.expectEqualStrings("M1 patched", m.name);
    try testing.expectEqual(@as(u32, 2000), m.context_window);
    try testing.expectEqual(@as(u32, 100), m.max_tokens);
    try testing.expect(m.reasoning);
    try testing.expectEqualStrings("max_tokens", m.compat.get("maxTokensField").?.string);
}

test "parse: a radius oauth provider without a baseUrl is refused" {
    try testing.expectError(error.MissingBaseUrlForOauth, parse(testing.allocator,
        \\{"providers":{"acme":{"oauth":"radius","api":"openai-completions"}}}
    ));
    // With a baseUrl it loads, and the flow is remembered.
    var cfg = try parse(testing.allocator,
        \\{"providers":{"acme":{"oauth":"radius","baseUrl":"https://acme.test","api":"openai-completions"}}}
    );
    defer cfg.deinit();
    try testing.expectEqual(OAuth.radius, cfg.get("acme").?.oauth.?);
    // An oauth flow pz does not implement is refused, not ignored.
    try testing.expectError(error.UnsupportedOauth, parse(testing.allocator,
        \\{"providers":{"acme":{"oauth":"device-code","baseUrl":"https://acme.test","api":"openai-completions"}}}
    ));
}

test "parse: thinkingLevelMap is read, and a null level is unsupported" {
    var cfg = try parse(testing.allocator,
        \\{"providers":{"acme":{
        \\  "baseUrl":"https://api.acme.test/v1","api":"openai-completions",
        \\  "models":[{"id":"m1","thinkingLevelMap":{"low":"lo","high":null,"xhigh":"xh"}}]
        \\}}}
    );
    defer cfg.deinit();
    const m = cfg.findModel("acme", "m1").?;
    const tlm = m.thinking_level_map.?;
    try testing.expectEqualStrings("lo", tlm.wire("low").?);
    try testing.expect(tlm.unsupported("high"));
    try testing.expect(tlm.wire("high") == null);
    try testing.expectEqualStrings("xh", tlm.wire("xhigh").?);
    // A level the map does not name keeps pz's own spelling.
    try testing.expect(tlm.wire("medium") == null);
    // A level name pz does not know is refused, not ignored.
    try testing.expectError(error.BadThinkingLevelMap, parse(testing.allocator,
        \\{"providers":{"acme":{"baseUrl":"https://x.test","api":"openai-completions","models":[{"id":"m","thinkingLevelMap":{"turbo":"x"}}]}}}
    ));
}

test "parse: cost and cost.tiers are read, and the tier above the threshold wins" {
    var cfg = try parse(testing.allocator,
        \\{"providers":{"acme":{
        \\  "baseUrl":"https://api.acme.test/v1","api":"openai-completions",
        \\  "models":[{"id":"m1","cost":{"input":3,"output":15,"cacheRead":0.3,"cacheWrite":3.75,
        \\     "tiers":[{"inputTokensAbove":200000,"input":6,"output":22.5,"cacheRead":0.6,"cacheWrite":7.5}]}}]
        \\}}}
    );
    defer cfg.deinit();
    const m = cfg.findModel("acme", "m1").?;
    const cost = m.cost.?;
    try testing.expectEqual(@as(f64, 3), cost.rates.input);
    try testing.expectEqual(@as(usize, 1), cost.tiers.len);
    // Below the threshold the base rates apply.
    try testing.expectEqual(@as(f64, 3), cost.ratesFor(1000).input);
    // Above it the tier does.
    try testing.expectEqual(@as(f64, 6), cost.ratesFor(300000).input);
    // pz's own unit is micents per million tokens.
    try testing.expectEqual(@as(u64, 300), cost.rates.micents().in);
    try testing.expectEqual(@as(u64, 1500), cost.rates.micents().out);
}

test "parse: samplingParams are read" {
    var cfg = try parse(testing.allocator,
        \\{"providers":{"acme":{
        \\  "baseUrl":"https://api.acme.test/v1","api":"openai-completions",
        \\  "models":[{"id":"m1","samplingParams":{"top_p":0.9,"seed":7}}]
        \\}}}
    );
    defer cfg.deinit();
    const m = cfg.findModel("acme", "m1").?;
    try testing.expectEqual(@as(usize, 2), m.sampling_params.len);
}

test "parse: a provider whose models each carry a baseUrl needs no baseUrl of its own" {
    var cfg = try parse(testing.allocator,
        \\{"providers":{"acme":{
        \\  "api":"openai-completions",
        \\  "models":[{"id":"m1","baseUrl":"https://one.test"},{"id":"m2","baseUrl":"https://two.test"}]
        \\}}}
    );
    defer cfg.deinit();
    const p = cfg.get("acme").?;
    try testing.expect(p.base_url == null);
    var t = (try resolveModelTarget(testing.allocator, p, "m2")).?;
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("https://two.test", t.base_url);
    // A model with no endpoint of its own is still refused.
    try testing.expectError(error.MissingBaseUrl, parse(testing.allocator,
        \\{"providers":{"acme":{"api":"openai-completions","models":[{"id":"m1"},{"id":"m2","baseUrl":"https://two.test"}]}}}
    ));
}

fn modelAvailabilityEnv(name: []const u8) ?[]const u8 {
    return if (std.mem.eql(u8, name, "PUBLIC_MODEL_KEY")) "public-model-key" else null;
}

fn modelAvailabilityAllocation(backing: Allocator, spec: []const u8) !void {
    var stable = no_grow.NoGrow.init(backing);
    const present = try providerHasCredentials(stable.allocator(), keyLeakProvider(spec), modelAvailabilityEnv);
    try testing.expect(present);
}

test "MODEL-AVAIL nonresolving presence propagates allocation failure" {
    for ([_][]const u8{ "public-literal", "!public-command-must-not-run", "$PUBLIC_MODEL_KEY" }) |spec| {
        try testing.checkAllAllocationFailures(testing.allocator, modelAvailabilityAllocation, .{spec});
    }
}

test "MODEL-AVAIL nonresolving presence preserves empty and invalid controls" {
    for ([_][]const u8{ "", "   ", "!", "$PUBLIC_MODEL_UNSET" }) |spec| {
        try testing.expect(!try providerHasCredentials(testing.allocator, keyLeakProvider(spec), modelAvailabilityEnv));
    }
    var provider = keyLeakProvider("");
    provider.api_key = null;
    try testing.expect(!try providerHasCredentials(testing.allocator, provider, modelAvailabilityEnv));
}
