//! Row P05 (`P05-MEMORY`): the owner's Pi extension tool `memory`, native.
//!
//! The extension is the captured `tools/mstore_oracle/src/memory.ts` (575
//! lines, sha256 `6423ab48185d99415f2cae7cc4363439071fe3b626a56ba9d4dd137322ddfa11`).
//! It registers one tool, `memory`, whose discriminated `action` parameter
//! wraps the `mstore` CLI, and it switches to a "shared" mode when
//! `MSTORE_REMOTE_CONFIG` (or the default `~/.config/mstore/remote.json`) exists,
//! running `python ~/.config/mstore/mstore_remote.py --config … --cli …` instead
//! of the local binary.
//!
//! What the port is exact about, and where that exactness comes from:
//!
//! * The parameter schema is the captured `plugin:memory.ts:MemoryParams`
//!   bytes (`src/core/tools/pi_args_reference.json`, schema `plugin-memory`);
//!   the oracle's M1 group records the same 4325 bytes and their sha256, so the
//!   constant below is checked against that digest.
//! * The name, label and description are the extension's own words; the
//!   oracle's M1 group records both description variants (the extension
//!   chooses one when the module is loaded, from whether the remote config
//!   exists).
//! * Every action's argv is the extension's own `buildArgs` order; the oracle's
//!   M2 group records the argv of 170 parameter sets in both modes (340 cases).
//! * The required-argument refusals are the extension's own messages, with its
//!   truthiness tests (`query: 0` and `from: 0` are different questions); the
//!   oracle's M4 group records all 35.
//! * The result shaping (summary text and `details`) is the extension's own:
//!   trimmed stdout, JSON parse, the `results` / `walk` summaries, and the
//!   `{raw}` fallback. The oracle's M6 group records 170 payloads.
//! * The process runs with no shell, through `Ctx.proc` (the same plumbing the
//!   `sleep_time` port uses), and a cancelled call kills the child.
//!
//! What is pz's own:
//! * The extension resolves `MSTORE_BIN`/`python` through Node's spawn. Zig's
//!   spawn does not search PATH, so the command is resolved to a real file the
//!   way `sleep_time` resolves `mstore` (`mstore.resolveBin`); a failure names
//!   the command the caller asked for.
//! * The extension's abort sends `SIGTERM` to the child; pz's cancellation
//!   kills it, so a cancelled run reports the exit code `1` that the
//!   extension's `code ?? 1` reports when the signal ends the child.
//! * A failed shared connection is reported, never retried against the local
//!   binary: the mode check is the argv's own `--dir` test.
const std = @import("std");
const hubnames = @import("../../names.zig");
const iog = @import("iog");
const jsjson = @import("../../jsjson.zig");
const jstext = @import("../../jstext.zig");
const plugin = @import("../plugin.zig");
/// P13's port: reused for the `mstore` binary environment, the PATH lookup and
/// nothing else (the process itself runs through `Ctx.proc`).
const mstore = @import("mstore.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The tool's public name (the captured oracle, M1).
pub const name: []const u8 = "memory";

/// The label the extension registers the tool with (the captured oracle, M1).
pub const label: []const u8 = "Memory";

/// The extension file that registers the tool. The captured inventory and the
/// oracle name the file; pz matches it by name, the way `sleep_time.ts` is
/// matched (`plugin.Spec.Ext.unpinned`).
pub const extension_file: []const u8 = "memory.ts";

/// The description the extension publishes when there is no shared service
/// (`SHARED_MEMORY` false): the captured oracle's `local` variant (M1).
pub const description_local: []const u8 =
    "Persistent semantic + graph + temporal memory across pi sessions. " ++
    "Uses the local Mstore binary. " ++
    "Use action=index to browse existing memories without a model call; use recall for semantic retrieval. " ++
    "USE THIS at the end with action=store to persist key findings (kind=fact|decision|rationale). " ++
    "Prefer standard recall; hybrid, PPR, HyDE and reranking are experimental and can add cost or reduce quality. " ++
    "For knowledge that supersedes prior facts, use singleton:true on store. " ++
    "Shared service operations include index, recall, store, link, walk, stats, dump and set_status. Other local maintenance actions require an explicit dir. " ++
    "Edge kinds: related, caused, refines, contradicts, follows, answers, justifies, supports, supersedes, derived-from, similar (auto), cooccurred (auto). " ++
    "Node kinds: observation, fact, event, summary, entity, decision, question, rationale.";

/// The description the extension publishes when the shared service exists
/// (`SHARED_MEMORY` true): the captured oracle's `shared` variant (M1).
pub const description_shared: []const u8 =
    "Persistent semantic + graph + temporal memory across pi sessions. " ++
    "Uses the AI Stack shared Mstore service across computers. An explicit dir selects a local store. " ++
    "Use action=index to browse existing memories without a model call; use recall for semantic retrieval. " ++
    "USE THIS at the end with action=store to persist key findings (kind=fact|decision|rationale). " ++
    "Prefer standard recall; hybrid, PPR, HyDE and reranking are experimental and can add cost or reduce quality. " ++
    "For knowledge that supersedes prior facts, use singleton:true on store. " ++
    "Shared service operations include index, recall, store, link, walk, stats, dump and set_status. Other local maintenance actions require an explicit dir. " ++
    "Edge kinds: related, caused, refines, contradicts, follows, answers, justifies, supports, supersedes, derived-from, similar (auto), cooccurred (auto). " ++
    "Node kinds: observation, fact, event, summary, entity, decision, question, rationale.";

/// The description published when the run has no shared service (the local
/// environment is the extension's default).
pub const description: []const u8 = description_local;

/// The two description variants: the extension freezes `SHARED_MEMORY` when Pi
/// loads it, so the variant is a function of the load-time environment.
pub fn descriptionFor(shared: bool) []const u8 {
    return if (shared) description_shared else description_local;
}

/// The parameter schema: the captured `plugin:memory.ts:MemoryParams` bytes
/// (`src/core/tools/pi_args_reference.json`, schema `plugin-memory`), in the
/// capture's key order.
pub const schema_json: []const u8 =
    \\{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["recall","index","store","link","walk","stats","dump","invalidate","set_status","reflect","consolidate","alias_add","alias_find","alias_list"],"description":"Memory operation. recall=top-k semantic search; store=embed+append; link=add edge; walk=BFS; consolidate=cluster+summarize via LLM; alias_*=manage entity intern map."},"silo":{"type":"string","description":"Project silo; shared reads default to all projects."},"topic_prefix":{"type":"string","description":"Topic prefix for the memory index."},"limit":{"type":"number","description":"Maximum memory index rows."},"query":{"type":"string","description":"Query text (recall)."},"k":{"type":"number","description":"Top-k for recall (default 8)."},"lambda":{"type":"number","description":"Per-second time decay (recall)."},"boost":{"type":"number","description":"Reinforcement boost (recall)."},"importance_weight":{"type":"number","description":"Importance multiplier (recall, default 0.1)."},"include_deprecated":{"type":"boolean","description":"Include deprecated nodes in recall."},"hybrid":{"type":"boolean","description":"Use BM25+dense RRF hybrid retrieval. Best for queries with proper nouns / IDs."},"hyde":{"type":"boolean","description":"Generate a hypothetical answer first, embed THAT. Best for short/vague queries."},"rerank":{"type":"boolean","description":"LLM-pointwise rerank top-K (slow but accurate)."},"rerank_k":{"type":"number","description":"How many candidates to rerank. Default 10."},"ppr":{"type":"boolean","description":"Graph-RAG-style Personalized PageRank graph recall. Best for multi-hop queries."},"ppr_seeds":{"type":"number","description":"How many dense top-K matches to use as PPR seeds (default 5)."},"ppr_damping":{"type":"number","description":"PPR damping (0.5 query-local, 0.85 global). Default 0.5."},"edge_layers":{"type":"string","description":"Comma-separated edge layers (0=explicit, 1=similar, 2=cooccurred, 3=hierarchical)."},"singleton":{"type":"boolean","description":"On store: auto-supersede any prior open node with same kind+topic."},"supersede":{"type":"number","description":"On store: explicitly mark a node id as superseded by the new one."},"canonical":{"type":"string","description":"Canonical name (for alias_add)."},"alias":{"type":"string","description":"Alias to register (for alias_add)."},"context":{"type":"string","description":"Recent conversation context. Prepended to query for active retrieval (MIRIX pattern)."},"auto_context":{"type":"boolean","description":"Pull last N user+assistant turns from session history and prepend as context (MIRIX pattern). Default false."},"auto_context_n":{"type":"number","description":"Number of recent turns to pull for auto_context. Default 5."},"fast":{"type":"boolean","description":"Use SQ8 quantized vectors for ~4x faster dense scan."},"ttl_seconds":{"type":"number","description":"On store: auto-deprecate after this many seconds via sweep."},"topic":{"type":"string","description":"Topic label (store)."},"content":{"type":"string","description":"Body text (store)."},"kind":{"type":"string","enum":["observation","fact","event","summary","entity","decision","question","rationale"],"description":"Node kind. Default observation."},"importance":{"type":"number","description":"0..10, default 1.0 (store)."},"link_to":{"type":"string","description":"ID:EDGE_KIND to link new node to (store)."},"from":{"type":"number","description":"Source node id."},"to":{"type":"number","description":"Target node id."},"edge_kind":{"type":"string","enum":["related","caused","is-a","refines","contradicts","mentions","follows","answers","justifies","supports","supersedes","derived-from"],"description":"Typed edge kind for link/walk/invalidate."},"weight":{"type":"number","description":"Edge weight (link)."},"decay":{"type":"number","description":"Edge per-second decay (link)."},"depth":{"type":"number","description":"Walk depth (default 2)."},"include_invalid":{"type":"boolean","description":"Include invalidated edges in walk."},"id":{"type":"number","description":"Node id (set_status / dump)."},"status":{"type":"string","enum":["open","resolved","deprecated"],"description":"Node lifecycle status."},"dir":{"type":"string","description":"Override storage directory."}}}
;

/// The sha256 of `schema_json`, as the captured oracle records it (M1).
pub const schema_sha256: []const u8 = "62870720b9416c7e7f9fae7e48fd57eb3b7976f1d4078afb0f09dea1ffba0645";

/// The environment variable that names the shared service's configuration. An
/// empty value is the extension's `||` fallback: the default path is used.
pub var remote_config_env: []const u8 = "MSTORE_REMOTE_CONFIG";

/// The environment variable that names the interpreter the extension uses for
/// the shared client (`process.env.MSTORE_REMOTE_PYTHON || "python"`).
pub var remote_python_env: []const u8 = "MSTORE_REMOTE_PYTHON";

/// The interpreter when the variable is unset or empty.
pub const default_remote_python: []const u8 = "python";

/// The shared client's path, relative to the run's home: the extension's
/// `REMOTE_CLIENT`, which is always under `os.homedir()`.
pub var remote_client_path = [_][]const u8{ ".config", "mstore", "mstore_remote.py" };

/// The default remote configuration, relative to the run's home: the
/// extension's `REMOTE_CONFIG` when `MSTORE_REMOTE_CONFIG` is unset or empty.
pub var default_remote_config_path = [_][]const u8{ ".config", "mstore", "remote.json" };

/// The extension's `STDOUT_CAP`: stdout is kept up to this many bytes.
pub const stdout_cap: usize = 1024 * 1024;

pub const spec: plugin.Spec = .{
    .name = name,
    .label = label,
    .description = description,
    // The extension's description is chosen when Pi loads it, from
    // `SHARED_MEMORY`; the run publishes the variant its environment selects.
    .description_fn = publishedDescription,
    .schema_json = schema_json,
    .ext = .{ .unpinned = .{ .name = extension_file } },
    // Pi's Plan mode calls `setActiveTools(["read","bash","grep","find","ls"])`,
    // which deactivates every extension tool.
    .plan = false,
    // The tool starts `mstore` / `python` itself; it opens no connection of its
    // own, so `--offline` keeps it (the shared service is reached by the child).
    .network = false,
    .handler = execute,
};

/// The description the run publishes: the extension's load-time choice, from
/// whether the remote configuration exists.
pub fn publishedDescription(env: plugin.Env, home: ?[]const u8) []const u8 {
    return descriptionFor(sharedMode(env, home));
}

/// Whether the remote configuration exists: `existsSync(REMOTE_CONFIG)` in the
/// extension. A directory counts as existing, exactly as `existsSync` says.
pub fn sharedMode(env: plugin.Env, home: ?[]const u8) bool {
    const raw = env.get(remote_config_env);
    if (raw) |value| if (value.len > 0) return pathExists(value);
    const home_dir = home orelse return false;
    var buffer: [4096]u8 = undefined;
    const path = joinRelative(&buffer, home_dir, &default_remote_config_path) catch return false;
    return pathExists(path);
}

fn pathExists(path: []const u8) bool {
    _ = iog.statFile(iog.cwd(), path) catch return false;
    return true;
}

fn joinRelative(buffer: []u8, root: []const u8, parts: []const []const u8) error{Overflow}![]const u8 {
    var at: usize = 0;
    if (root.len > buffer.len) return error.Overflow;
    @memcpy(buffer[0..root.len], root);
    at = root.len;
    for (parts) |part| {
        if (at == buffer.len) return error.Overflow;
        buffer[at] = std.fs.path.sep;
        at += 1;
        if (part.len > buffer.len - at) return error.Overflow;
        @memcpy(buffer[at..][0..part.len], part);
        at += part.len;
    }
    return buffer[0..at];
}

/// The shared-mode configuration the extension's module-level constants
/// describe. pz reads the same inputs when the tool runs (its environment and
/// home do not change during a run), so the local-vs-shared choice is the
/// extension's.
pub const Config = struct {
    alloc: Allocator,
    /// `existsSync(REMOTE_CONFIG)`.
    shared: bool = false,
    /// The `REMOTE_CONFIG` path the client is told about; null when the run
    /// has no home and the variable names no path.
    remote_config: ?[]u8 = null,
    /// The `REMOTE_CLIENT` path; null when the run has no home.
    remote_client: ?[]u8 = null,

    pub fn deinit(self: *Config) void {
        if (self.remote_config) |path| self.alloc.free(path);
        if (self.remote_client) |path| self.alloc.free(path);
        self.* = undefined;
    }
};

/// The mode the extension's module-level constants describe.
pub fn sharedConfig(alloc: Allocator, env: plugin.Env, home: ?[]const u8) Allocator.Error!Config {
    var config: Config = .{ .alloc = alloc };
    errdefer config.deinit();
    const raw = env.get(remote_config_env);
    if (raw) |value| {
        if (value.len > 0) config.remote_config = try alloc.dupe(u8, value);
    }
    if (config.remote_config == null) {
        if (home) |home_dir| {
            config.remote_config = try std.fs.path.join(alloc, &.{
                home_dir,
                default_remote_config_path[0],
                default_remote_config_path[1],
                default_remote_config_path[2],
            });
        }
    }
    config.shared = if (config.remote_config) |path| pathExists(path) else false;
    if (home) |home_dir| {
        config.remote_client = try std.fs.path.join(alloc, &.{ home_dir, remote_client_path[0], remote_client_path[1], remote_client_path[2] });
    }
    return config;
}

/// The interpreter for the shared client: `MSTORE_REMOTE_PYTHON` when set and
/// not empty, else `python` (the extension's `||`).
///
/// Borrowed from `env.get`, like `mstore.mstoreBin`: the caller copies it before
/// the next read.
pub fn remotePython(env: plugin.Env) []const u8 {
    const raw = env.get(remote_python_env) orelse return default_remote_python;
    if (raw.len == 0) return default_remote_python;
    return raw;
}

// ---------------------------------------------------------------------------
// The action's argv
// ---------------------------------------------------------------------------

/// The argv the extension's `buildArgs` produces: the action and its options,
/// without the executable and without the shared-mode prefix.
pub const Built = struct {
    alloc: Allocator,
    items: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *Built) void {
        for (self.items.items) |item| self.alloc.free(@constCast(item));
        self.items.deinit(self.alloc);
        self.* = undefined;
    }

    /// `args.includes("--dir")`: the extension keeps an explicit `--dir` on the
    /// local binary even when the shared service exists.
    pub fn has(self: *const Built, text: []const u8) bool {
        for (self.items.items) |item| if (std.mem.eql(u8, item, text)) return true;
        return false;
    }
};

/// One call's argv, or the extension's own refusal message (without the
/// `memory: ` prefix the tool result carries).
pub const BuildOutcome = union(enum) {
    ok: Built,
    failed: []u8,

    pub fn deinit(self: *BuildOutcome, alloc: Allocator) void {
        switch (self.*) {
            .ok => |*built| built.deinit(),
            .failed => |message| alloc.free(message),
        }
    }
};

/// The extension's truthiness for the schema's values: null/undefined, false,
/// ±0, NaN and the empty string are falsy.
fn truthy(value: ?Value) bool {
    const v = value orelse return false;
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .integer => |n| n != 0,
        .float => |n| n != 0 and !std.math.isNan(n),
        .number_string => |s| blk: {
            const n = std.fmt.parseFloat(f64, s) catch break :blk true;
            break :blk n != 0 and !std.math.isNan(n);
        },
        .string => |s| s.len != 0,
        .array, .object => true,
    };
}

/// `value === undefined || value === null`: what `pushOpt` skips.
fn nullish(value: ?Value) bool {
    const v = value orelse return true;
    return v == .null;
}

fn field(args: Value, key: []const u8) ?Value {
    return switch (args) {
        .object => |object| object.get(key),
        else => null,
    };
}

const StringError = error{ OutOfMemory, CannotConvert };

/// `String(value)` over a live JSON value.
fn stringValue(alloc: Allocator, value: Value) StringError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    jstext.toStringValue(&out.writer, value) catch |err| switch (err) {
        // The allocating writer reports allocation failure as `WriteFailed`.
        error.WriteFailed => return error.OutOfMemory,
        else => return error.CannotConvert,
    };
    return try alloc.dupe(u8, out.written());
}

fn append(built: *Built, text: []const u8) Allocator.Error!void {
    try built.items.append(built.alloc, try built.alloc.dupe(u8, text));
}

fn appendOwned(built: *Built, text: []u8) Allocator.Error!void {
    errdefer built.alloc.free(text);
    try built.items.append(built.alloc, text);
}

fn pushOpt(built: *Built, flag: []const u8, value: ?Value) StringError!void {
    const v = value orelse return;
    if (v == .null) return;
    try append(built, flag);
    try appendOwned(built, try stringValue(built.alloc, v));
}

const BuildError = error{ OutOfMemory, Failed };

fn refuse(alloc: Allocator, message: *?[]u8, text: []const u8) BuildError!void {
    message.* = try alloc.dupe(u8, text);
    return error.Failed;
}

fn failFormat(alloc: Allocator, message: *?[]u8, comptime fmt: []const u8, args: anytype) BuildError!void {
    message.* = try std.fmt.allocPrint(alloc, fmt, args);
    return error.Failed;
}

fn stringValueOrFail(built: *Built, message: *?[]u8, value: Value) BuildError![]u8 {
    return stringValue(built.alloc, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // String() of an object with an own non-callable `toString` throws a
        // TypeError in the extension: `buildArgs` propagates it and `execute`
        // reports it as a returned error with this V8 wording.
        error.CannotConvert => {
            try refuse(built.alloc, message, "Cannot convert object to primitive value");
            unreachable;
        },
    };
}

fn pushOptOrFail(built: *Built, message: *?[]u8, flag: []const u8, value: ?Value) BuildError!void {
    const v = value orelse return;
    if (v == .null) return;
    try append(built, flag);
    try appendOwned(built, try stringValueOrFail(built, message, v));
}

fn buildInto(built: *Built, args: Value, message: *?[]u8) BuildError!void {
    const action_value = field(args, "action");
    const action = action_value orelse return failFormat(built.alloc, message, "memory: unknown action {s}", .{"undefined"});
    if (action != .string) {
        const text = try stringValueOrFail(built, message, action);
        defer built.alloc.free(text);
        return failFormat(built.alloc, message, "memory: unknown action {s}", .{text});
    }
    const action_text = action.string;

    if (std.mem.eql(u8, action_text, "index")) {
        try append(built, "index");
        try pushOptOrFail(built, message, "--topic-prefix", field(args, "topic_prefix"));
        try pushOptOrFail(built, message, "--limit", field(args, "limit"));
    } else if (std.mem.eql(u8, action_text, "recall")) {
        try append(built, "recall");
        if (!truthy(field(args, "query"))) return refuse(built.alloc, message, "memory.recall: --query required");
        const query = (field(args, "query")).?;
        const query_text = try stringValueOrFail(built, message, query);
        defer built.alloc.free(query_text);
        const full_query = if (truthy(field(args, "context"))) blk: {
            const context = try stringValueOrFail(built, message, (field(args, "context")).?);
            defer built.alloc.free(context);
            break :blk try std.fmt.allocPrint(built.alloc, "{s}\n\n{s}", .{ context, query_text });
        } else try built.alloc.dupe(u8, query_text);
        defer built.alloc.free(full_query);
        try append(built, "--query");
        try appendOwned(built, try built.alloc.dupe(u8, full_query));
        if (truthy(field(args, "fast"))) try append(built, "--fast");
        try pushOptOrFail(built, message, "--k", field(args, "k"));
        try pushOptOrFail(built, message, "--topic", field(args, "topic"));
        try pushOptOrFail(built, message, "--kind", field(args, "kind"));
        try pushOptOrFail(built, message, "--lambda", field(args, "lambda"));
        try pushOptOrFail(built, message, "--boost", field(args, "boost"));
        try pushOptOrFail(built, message, "--importance-weight", field(args, "importance_weight"));
        if (truthy(field(args, "include_deprecated"))) try append(built, "--include-deprecated");
        if (truthy(field(args, "hybrid"))) try append(built, "--hybrid");
        if (truthy(field(args, "hyde"))) try append(built, "--hyde");
        if (truthy(field(args, "rerank"))) try append(built, "--rerank");
        if (truthy(field(args, "ppr"))) try append(built, "--ppr");
        try pushOptOrFail(built, message, "--rerank-k", field(args, "rerank_k"));
        try pushOptOrFail(built, message, "--ppr-seeds", field(args, "ppr_seeds"));
        try pushOptOrFail(built, message, "--ppr-damping", field(args, "ppr_damping"));
        try pushOptOrFail(built, message, "--edge-layers", field(args, "edge_layers"));
    } else if (std.mem.eql(u8, action_text, "store")) {
        try append(built, "store");
        if (!truthy(field(args, "topic")) or nullish(field(args, "content"))) {
            return refuse(built.alloc, message, "memory.store: topic and content required");
        }
        try append(built, "--topic");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "topic")).?));
        try append(built, "--content");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "content")).?));
        try pushOptOrFail(built, message, "--kind", field(args, "kind"));
        try pushOptOrFail(built, message, "--importance", field(args, "importance"));
        try pushOptOrFail(built, message, "--link-to", field(args, "link_to"));
        try pushOptOrFail(built, message, "--supersede", field(args, "supersede"));
        try pushOptOrFail(built, message, "--ttl-seconds", field(args, "ttl_seconds"));
        if (truthy(field(args, "singleton"))) try append(built, "--singleton");
    } else if (std.mem.eql(u8, action_text, "consolidate")) {
        try append(built, "consolidate");
        // These four are not in the schema; the extension reads them anyway
        // (`(p as any).min_cluster`), and the captured oracle's M2 group pins
        // their String() conversion.
        try pushOptOrFail(built, message, "--min-cluster", field(args, "min_cluster"));
        try pushOptOrFail(built, message, "--threshold", field(args, "threshold"));
        try pushOptOrFail(built, message, "--target-cluster", field(args, "target_cluster"));
        try pushOptOrFail(built, message, "--min-importance", field(args, "min_importance"));
    } else if (std.mem.eql(u8, action_text, "alias_add")) {
        if (!truthy(field(args, "canonical")) or !truthy(field(args, "alias"))) {
            return refuse(built.alloc, message, "memory.alias_add: canonical and alias required");
        }
        try append(built, "alias");
        try append(built, "--add");
        try append(built, "--canonical");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "canonical")).?));
        try append(built, "--alias");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "alias")).?));
    } else if (std.mem.eql(u8, action_text, "alias_find")) {
        if (!truthy(field(args, "topic"))) return refuse(built.alloc, message, "memory.alias_find: topic required");
        try append(built, "alias");
        try append(built, "--find");
        try append(built, "--topic");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "topic")).?));
    } else if (std.mem.eql(u8, action_text, "alias_list")) {
        try append(built, "alias");
        try append(built, "--list");
    } else if (std.mem.eql(u8, action_text, "link")) {
        if (nullish(field(args, "from")) or nullish(field(args, "to")) or !truthy(field(args, "edge_kind"))) {
            return refuse(built.alloc, message, "memory.link: from, to, edge_kind required");
        }
        try append(built, "link");
        try append(built, "--from");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "from")).?));
        try append(built, "--to");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "to")).?));
        try append(built, "--kind");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "edge_kind")).?));
        try pushOptOrFail(built, message, "--weight", field(args, "weight"));
        try pushOptOrFail(built, message, "--decay", field(args, "decay"));
    } else if (std.mem.eql(u8, action_text, "walk")) {
        if (nullish(field(args, "from"))) return refuse(built.alloc, message, "memory.walk: from required");
        try append(built, "walk");
        try append(built, "--from");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "from")).?));
        try pushOptOrFail(built, message, "--depth", field(args, "depth"));
        try pushOptOrFail(built, message, "--kind", field(args, "edge_kind"));
        if (truthy(field(args, "include_invalid"))) try append(built, "--include-invalid");
    } else if (std.mem.eql(u8, action_text, "stats")) {
        try append(built, "stats");
    } else if (std.mem.eql(u8, action_text, "dump")) {
        try append(built, "dump");
        try pushOptOrFail(built, message, "--id", field(args, "id"));
    } else if (std.mem.eql(u8, action_text, "invalidate")) {
        if (nullish(field(args, "from")) or nullish(field(args, "to"))) {
            return refuse(built.alloc, message, "memory.invalidate: from and to required");
        }
        try append(built, "invalidate");
        try append(built, "--from");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "from")).?));
        try append(built, "--to");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "to")).?));
        try pushOptOrFail(built, message, "--kind", field(args, "edge_kind"));
    } else if (std.mem.eql(u8, action_text, "set_status")) {
        if (nullish(field(args, "id")) or !truthy(field(args, "status"))) {
            return refuse(built.alloc, message, "memory.set_status: id and status required");
        }
        try append(built, "status");
        try append(built, "--id");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "id")).?));
        try append(built, "--to");
        try appendOwned(built, try stringValueOrFail(built, message, (field(args, "status")).?));
    } else if (std.mem.eql(u8, action_text, "reflect")) {
        try append(built, "reflect");
    } else {
        return failFormat(built.alloc, message, "memory: unknown action {s}", .{action_text});
    }

    try pushOptOrFail(built, message, "--dir", field(args, "dir"));
    if (!nullish(field(args, "silo"))) try pushOptOrFail(built, message, "--silo", field(args, "silo"));
}

/// The extension's `buildArgs`: the action's argv, or the extension's own
/// refusal message.
pub fn buildArgs(alloc: Allocator, args: Value) Allocator.Error!BuildOutcome {
    var built: Built = .{ .alloc = alloc };
    errdefer built.deinit();
    var message: ?[]u8 = null;
    errdefer if (message) |text| alloc.free(text);
    buildInto(&built, args, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Failed => {
            built.deinit();
            return .{ .failed = message.? };
        },
    };
    return .{ .ok = built };
}

// ---------------------------------------------------------------------------
// The result's text and details
// ---------------------------------------------------------------------------

pub const ShapeError = error{ OutOfMemory, Threw };

pub const Shaped = struct {
    /// The tool result's `content[0].text`.
    text: []u8,
    /// The tool result's `details` JSON, serialized the way the host's JSON
    /// writer would. Never null: the extension always carries a details value.
    details: []u8,

    pub fn deinit(self: Shaped, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.details);
    }
};

fn stringOf(alloc: Allocator, value: ?jsjson.Value) ShapeError![]u8 {
    return jsjson.toStr(alloc, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Threw,
    };
}

pub const Scored = struct { buffer: [128]u8, len: usize };

/// `r.score.toFixed(3)`; a missing or non-number score throws in the extension.
fn scoreOf(item: jsjson.Value) ShapeError!Scored {
    const score = jsjson.prop(item, "score") orelse return error.Threw;
    if (score != .number) return error.Threw;
    var out: Scored = .{ .buffer = undefined, .len = 0 };
    const text = jstext.toFixed(&out.buffer, score.number, 3) catch return error.Threw;
    out.len = text.len;
    return out;
}

fn resultsSummary(alloc: Allocator, results: []const jsjson.Value) ShapeError![]u8 {
    if (results.len == 0) return try alloc.dupe(u8, "no matches");
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (results, 0..) |item, index| {
        if (index != 0) try writeAll(&out, "\n\n");
        const id = try stringOf(alloc, jsjson.prop(item, "id"));
        defer alloc.free(id);
        const score = try scoreOf(item);
        const topic = try stringOf(alloc, jsjson.prop(item, "topic"));
        defer alloc.free(topic);
        const content = try stringOf(alloc, jsjson.prop(item, "content"));
        defer alloc.free(content);
        try print(&out, "[{s}] ({s}) {s}\n{s}", .{ id, score.buffer[0..score.len], topic, content });
    }
    return try alloc.dupe(u8, out.written());
}

fn walkSummary(alloc: Allocator, walk: []const jsjson.Value) ShapeError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (walk, 0..) |item, index| {
        if (index != 0) try writeAll(&out, "\n");
        // `w.depth` on a null entry throws a TypeError; a string primitive's
        // missing properties are undefined.
        if (item == .null) return error.Threw;
        const depth = jsjson.toNumber(jsjson.prop(item, "depth")) catch return error.Threw;
        const truncated: f64 = if (std.math.isNan(depth)) 0 else if (!std.math.isFinite(depth)) return error.Threw else @trunc(depth);
        if (truncated < 0 or truncated > 1024 * 1024) return error.Threw;
        const spaces: usize = @intFromFloat(truncated);
        for (0..spaces) |_| try writeAll(&out, "  ");
        const id = try stringOf(alloc, jsjson.prop(item, "id"));
        defer alloc.free(id);
        const via = try stringOf(alloc, jsjson.prop(item, "via_kind"));
        defer alloc.free(via);
        const topic = try stringOf(alloc, jsjson.prop(item, "topic"));
        defer alloc.free(topic);
        try print(&out, "[{s}] ({s}) {s}", .{ id, via, topic });
    }
    return try alloc.dupe(u8, out.written());
}

/// The allocating writer reports allocation failure as `WriteFailed`; the
/// shaping failures that can be seen by the model are only OOM and Throw.
fn writeAll(out: *std.Io.Writer.Allocating, text: []const u8) ShapeError!void {
    out.writer.writeAll(text) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
}

fn print(out: *std.Io.Writer.Allocating, comptime fmt: []const u8, args: anytype) ShapeError!void {
    out.writer.print(fmt, args) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
}

/// The extension's `execute` shaping: `stdout.trim()`, JSON parse, the
/// `results`/`walk` summary, and `details: parsed ?? {raw: trimmed}`.
pub fn summarize(alloc: Allocator, stdout: []const u8) ShapeError!Shaped {
    const decoded = try jsjson.decodeText(alloc, stdout);
    defer alloc.free(decoded);
    const trimmed = jstext.trim(decoded);

    var parsed = jsjson.parse(alloc, trimmed) catch null;
    defer if (parsed) |*p| p.deinit();
    const parsed_value: ?jsjson.Value = if (parsed) |p| p.value else null;

    var text: ?[]u8 = null;
    if (parsed_value) |value| {
        if (jsjson.truthy(value)) {
            if (jsjson.prop(value, "results")) |results| {
                if (results == .array) text = try resultsSummary(alloc, results.array);
            }
            if (text == null) {
                if (jsjson.prop(value, "walk")) |walk| {
                    if (walk == .array) text = try walkSummary(alloc, walk.array);
                }
            }
        }
    }
    if (text == null) text = try alloc.dupe(u8, trimmed);
    errdefer alloc.free(text.?);

    var details: []u8 = undefined;
    if (parsed_value == null or parsed_value.? == .null) {
        var fields = try alloc.alloc(jsjson.Property, 1);
        defer alloc.free(fields);
        fields[0] = .{ .key = "raw", .value = .{ .string = trimmed } };
        details = jsjson.stringify(alloc, .{ .object = fields }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Threw,
        };
    } else {
        details = jsjson.stringify(alloc, parsed_value.?) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Threw,
        };
    }
    return .{ .text = text.?, .details = details };
}

// ---------------------------------------------------------------------------
// The tool
// ---------------------------------------------------------------------------

pub fn execute(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    var built = switch (try buildArgs(ctx.alloc, args)) {
        .failed => |message| {
            defer ctx.alloc.free(message);
            return .{
                .text = try std.fmt.allocPrint(ctx.alloc, "memory: {s}", .{message}),
                .is_err = true,
            };
        },
        .ok => |ok| ok,
    };
    defer built.deinit();

    var config = try sharedConfig(ctx.alloc, ctx.env, ctx.home);
    defer config.deinit();
    const remote = config.shared and (config.remote_client != null and config.remote_config != null) and !built.has("--dir");

    // The command is copied before the PATH is read, and the PATH is read as
    // owned bytes: on Windows the borrowed read hands out one buffer that the
    // next read overwrites, and a PATH of several kilobytes does not fit it.
    const command = try ctx.alloc.dupe(u8, if (remote) remotePython(ctx.env) else mstore.mstoreBin(ctx.env));
    defer ctx.alloc.free(command);
    const path_env = try ctx.env.getOwned(ctx.alloc, "PATH");
    defer if (path_env) |value| ctx.alloc.free(value);
    const resolved = try mstore.resolveBin(ctx.alloc, command, path_env);
    defer if (resolved) |path| ctx.alloc.free(path);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.alloc);
    try argv.append(ctx.alloc, resolved orelse command);
    if (remote) {
        try argv.append(ctx.alloc, config.remote_client.?);
        try argv.append(ctx.alloc, "--config");
        try argv.append(ctx.alloc, config.remote_config.?);
        try argv.append(ctx.alloc, "--cli");
    }
    for (built.items.items) |item| try argv.append(ctx.alloc, item);

    const result = ctx.proc.stream(ctx.alloc, argv.items, .{
        .on_data = keepAll,
        .cancel = ctx.cancel,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The extension reports a spawn that never started as exit 127 with
        // the error in stderr: `stderr + String(err)`.
        error.SpawnFailed => return spawnFailure(ctx, command),
        error.OutputTooLarge => return fail(ctx, "mstore wrote more output than pz holds", .{}),
    };
    defer result.run.deinit(ctx.alloc);

    const capped = result.run.stdout[0..@min(result.run.stdout.len, stdout_cap)];
    // A child the signal ended has no exit code of its own; the extension
    // reports 1 for it (`code ?? 1`).
    const code = result.run.code orelse 1;
    if (code != 0) return mstoreFailure(ctx, code, capped, result.run.stderr);

    const shaped = summarize(ctx.alloc, capped) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The extension's shaping code throws (a missing score, a negative
        // walk depth); the host reports the thrown result, not a returned one.
        error.Threw => return error.ShapeThrew,
    };
    return .{ .text = shaped.text, .details_json = shaped.details };
}

/// A failed `mstore` run: the extension's returned error, never a fallback to a
/// local store and never an empty success.
fn mstoreFailure(ctx: *const plugin.Ctx, code: i32, stdout: []const u8, stderr: []const u8) anyerror!plugin.Outcome {
    const out_text = try jsjson.decodeText(ctx.alloc, stdout);
    defer ctx.alloc.free(out_text);
    const err_text = try jsjson.decodeText(ctx.alloc, stderr);
    defer ctx.alloc.free(err_text);
    const shown_out: []const u8 = if (out_text.len == 0) "(empty)" else out_text;
    const shown_err: []const u8 = if (err_text.len == 0) "(empty)" else err_text;
    return .{
        .text = try std.fmt.allocPrint(ctx.alloc, "mstore exited {d}\nstdout: {s}\nstderr: {s}", .{ code, shown_out, shown_err }),
        .is_err = true,
    };
}

/// A child that could never be started: the extension's `proc.on("error")`
/// reports exit 127 with `stderr + String(err)`, and Node's own spawn error is
/// `Error: spawn <command> ENOENT` (the same shape P13's S6 records for the
/// local binary).
fn spawnFailure(ctx: *const plugin.Ctx, command: []const u8) plugin.Outcome {
    const text = std.fmt.allocPrint(ctx.alloc, "mstore exited 127\nstdout: (empty)\nstderr: Error: spawn {s} ENOENT", .{command}) catch return .{
        .text = @constCast("mstore exited 127"),
        .is_err = true,
    };
    return .{ .text = text, .is_err = true };
}

fn fail(ctx: *const plugin.Ctx, comptime fmt: []const u8, fmt_args: anytype) plugin.Outcome {
    const text = std.fmt.allocPrint(ctx.alloc, fmt, fmt_args) catch return .{
        .text = @constCast("memory failed"),
        .is_err = true,
    };
    return .{ .text = text, .is_err = true };
}

/// The stream handler: every byte is kept (the runner's own cap bounds it).
fn keepAll(_: ?*anyopaque, _: []const u8) bool {
    return false;
}

/// The environment key the extension reads for the local binary. The lookup
/// itself is P13's (`mstore.mstoreBin`), so the two Mstore tools agree on it.
pub var mstore_bin_env: []const u8 = "MSTORE_BIN";

/// The names of the shared memory store are the user's (`names.zig`): called once
/// after the `hub` block of the settings is read.
pub fn applyNames() void {
    mstore_bin_env = mstore.mstore_bin_env;
    remote_config_env = hubnames.real("MSTORE_REMOTE_CONFIG");
    remote_python_env = hubnames.real("MSTORE_REMOTE_PYTHON");
    remote_client_path[1] = hubnames.real("mstore");
    remote_client_path[2] = hubnames.real("mstore_remote.py");
    default_remote_config_path[1] = hubnames.real("mstore");
}
