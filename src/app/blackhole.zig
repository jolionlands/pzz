//! The owner's `pi-blackhole` 0.5.3 package (row P17), native.
//!
//! Pi loads the package's extension (`package.json`: `pi.extensions =
//! ["./index.ts"]`), and `index.ts:1-72` registers:
//!
//!   * four slash commands — `blackhole` (`src/commands/pi-vcc.ts:28`),
//!     `blackhole-memory` (`src/commands/memory.ts:115`), `blackhole-recall`
//!     (`src/commands/vcc-recall.ts:50`) and `blackhole-export`
//!     (`src/commands/blackhole-export.ts:18`);
//!   * the `recall` tool (`src/tools/recall.ts:414`, ported in
//!     `core/tools/plugins/blackhole.zig`);
//!   * the hooks `session_start` (`index.ts:50`), `session_shutdown`
//!     (`src/om/consolidation.ts:426`), `session_before_compact`
//!     (`src/hooks/before-compact.ts:300`), `session_compact` (`:799`) and
//!     `context` (`src/hooks/compaction-context.ts:13`).
//!
//! pz cannot run a TypeScript extension, so the commands, the hooks and the
//! package's storage are native here:
//!
//!   * the ledger is the package's own storage format — `custom` session entries
//!     with the `om.observations.recorded` / `om.reflections.recorded` /
//!     `om.observations.dropped` custom types (`src/om/ledger/types.ts:7-10`) —
//!     folded by `core/tools/plugins/blackhole.zig`'s `fold`, so a ledger Pi
//!     wrote is read by pz and the other way round;
//!   * the pending buffers are the package's per-session files,
//!     `<agent dir>/pi-blackhole/<sessionId>-pending.json` with the previous
//!     write kept as `<sessionId>-pending.stale.json` (`src/om/pending.ts:86-99`,
//!     `:160-186`);
//!   * the config file is `<agent dir>/pi-blackhole/pi-blackhole-config.json`
//!     with the package's `DEFAULTS` (`src/core/unified-config.ts:35`,
//!     `:257-306`).
//!
//! ## What pz does not run
//!
//! The observer/reflector/dropper **worker agents** are model calls
//! (`src/om/agents/observer/agent.ts`, `src/om/consolidation.ts:560-620`); pz
//! implements their *policy* — the model candidate chain, the session fallback
//! and the token budgets (`src/om/runtime.ts:336-505`,
//! `src/om/model-budget.ts:115-175`) — and reads the ledger Pi's workers wrote,
//! but it does not run a background model loop of its own. `/blackhole` and the
//! automatic compaction still produce the package's deterministic summary,
//! because pi-vcc's compile is deterministic (`src/core/summarize.ts:1-40`): the
//! package hands its own summary to Pi through `session_before_compact`
//! (`src/hooks/before-compact.ts:690-760`) instead of asking the model.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const envz = @import("../env.zig");
const pi = @import("../core/session/pi_format.zig");
const document = @import("../core/session/document.zig");
const recall = @import("../core/tools/plugins/blackhole.zig");
const export_rank = @import("../core/tools/plugins/blackhole_export.zig");
const export_corpus = @import("blackhole_corpus.zig");
const changelog_view = @import("../modes/tui/blackhole_changelog.zig");
const clipboard = @import("../core/clipboard.zig");

pub const loop = @import("blackhole_loop.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The installed package's name (`package.json`), and the row's package.
pub const package_name = "pi-blackhole";

// ---------------------------------------------------------------------------
// Publication: which runs have the commands at all.
// ---------------------------------------------------------------------------

/// The four commands the extension registers, in the order `index.ts:61-64`
/// registers them.
pub const Command = enum { blackhole, memory, recall, export_md };

pub const command = struct {
    pub const blackhole = "blackhole";
    pub const memory = "blackhole-memory";
    pub const recall = "blackhole-recall";
    pub const export_cmd = "blackhole-export";
};

/// `blackhole`'s description (`src/commands/pi-vcc.ts:29-32`).
pub const blackhole_description =
    "Manual compact with structural summary. Subcommands: [settings] config overlay, " ++
    "[changelog] display changelog, [cleanup] remove orphaned files, [om-off]/[om-on] disable/enable observational memory.";

/// `blackhole-memory`'s description (`src/commands/memory.ts:116-118`).
pub const memory_description =
    "Show memory pipeline status & token counters. /blackhole-memory [view] visible observations & reflections, [full] complete recorded memory (copies to clipboard).";

/// `blackhole-recall`'s description (`src/commands/vcc-recall.ts:51-52`).
pub const recall_description =
    "Search session history. Defaults to active lineage. Usage: /blackhole-recall <query> [page:N] [scope:all] [mode:file|touched]";

/// `blackhole-export`'s description (`src/commands/blackhole-export.ts:19-20`).
pub const export_description =
    "Export distilled project memory (observations/reflections from past sessions) to markdown. Usage: /blackhole-export [out:<path>]. If no out: is provided, writes to the project local cwd.";

/// The command a slash line names, or null.
pub fn parseCommand(name: []const u8) ?Command {
    if (std.mem.eql(u8, name, command.blackhole)) return .blackhole;
    if (std.mem.eql(u8, name, command.memory)) return .memory;
    if (std.mem.eql(u8, name, command.recall)) return .recall;
    if (std.mem.eql(u8, name, command.export_cmd)) return .export_md;
    return null;
}

/// The description Pi shows for the command in its slash menu.
pub fn description(cmd: Command) []const u8 {
    return switch (cmd) {
        .blackhole => blackhole_description,
        .memory => memory_description,
        .recall => recall_description,
        .export_md => export_description,
    };
}

/// A Pi-profile run whose profile loads `pi-blackhole` publishes the four
/// commands and the tool. The dispatcher sets this once per run, the way
/// `pi-simplify`'s `/simplify` gate is set (`app/simplify_cmd.zig`).
var enabled_state: bool = false;

pub fn setEnabled(on: bool) void {
    enabled_state = on;
}

pub fn enabled() bool {
    return enabled_state;
}

/// The profile's agent directory (`getAgentDir()`), which the package's config
/// and pending files live under. The runtime sets it once per run; the value is
/// borrowed from the run's profile.
var agent_dir_state: ?[]const u8 = null;

pub fn setAgentDir(dir: ?[]const u8) void {
    agent_dir_state = dir;
}

pub fn agentDir() ?[]const u8 {
    return agent_dir_state;
}

/// The package's config file, as the run reads it: `<agent dir>/pi-blackhole/
/// pi-blackhole-config.json`, with the defaults when the file is absent
/// (`src/core/unified-config.ts:692-780`). The caller keeps the `ParsedConfig`
/// alive while it reads the strings it carries.
pub fn loadConfig(alloc: Allocator, agent_dir: ?[]const u8) !ParsedConfig {
    const agent = agent_dir orelse return parseConfig(alloc, "{}");
    const path = try configPathAlloc(alloc, agent);
    defer alloc.free(path);
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return parseConfig(alloc, "{}"),
        else => return err,
    };
    defer iog.close(file);
    const raw = try iog.readFileAllocHandle(alloc, file, 4 * 1024 * 1024);
    defer alloc.free(raw);
    return parseConfig(alloc, raw);
}

// ---------------------------------------------------------------------------
// The package's config file and defaults (`src/core/unified-config.ts`).
// ---------------------------------------------------------------------------

/// `CONFIG_DIR` (`src/core/unified-config.ts:34`).
pub const config_dir = "pi-blackhole";
/// `CONFIG_FILE` (`src/core/unified-config.ts:35`).
pub const config_file = "pi-blackhole-config.json";
/// The legacy global file (`src/core/unified-config.ts:707`).
pub const legacy_config_file = "pi-vcc-config.json";

/// The unified config's defaults the port reads (`src/core/unified-config.ts:257-306`).
pub const Config = struct {
    /// `compaction: "auto"` (`:262`).
    compaction: []const u8 = "auto",
    /// `compactionEngine: "blackhole"` (`:263`).
    compaction_engine: []const u8 = "blackhole",
    /// `tailBehavior: "minimal"` (`:268`).
    tail_behavior: []const u8 = "minimal",
    /// `recallResponseMaxChars: 48_000` (`:270`).
    recall_response_max_chars: usize = 48_000,
    /// `observeAfterTokens: 15_000` (`:273`).
    observe_after_tokens: u64 = 15_000,
    /// `reflectAfterTokens: 25_000` (`:274`).
    reflect_after_tokens: u64 = 25_000,
    /// `compactAfterPreset: "default"` (`:287`).
    compact_after_preset: []const u8 = "default",
    /// `compactAfterTokens`; 0 = unset, legacy 81_000 dropped
    /// (`normalizeThresholdKnobs`, `:478-499`).
    compact_after_tokens: u64 = 0,
    /// `compactAfterRatio` in (0, 1]; 0 = unset.
    compact_after_ratio: f64 = 0,
    /// `compactReserveTokens`; 0 = unset.
    compact_reserve_tokens: u64 = 0,
    /// User `compactAfterPresets` (`parsePresetDefinitions`, `:429-470`),
    /// overlaid on `builtin_presets`.
    compact_after_presets: []const Preset = &.{},
    /// `observationsPoolMaxTokens: 20_000` (`:288`).
    observations_pool_max_tokens: u64 = 20_000,
    /// `reflectionsPoolMaxTokens: 8_000` (`:289`).
    reflections_pool_max_tokens: u64 = 8_000,
    /// `fullFoldAlways: true` (`:290`).
    full_fold_always: bool = true,
    /// `dropperPoolFullnessThreshold: 0.1` (`:295`).
    dropper_pool_fullness_threshold: f64 = 0.1,
    /// `observationsPoolTargetTokens: 10_000` (`:292`).
    observations_pool_target_tokens: u64 = 10_000,
    /// `reflectorInputMaxTokens: 80_000` (`:293`).
    reflector_input_max_tokens: u64 = 80_000,
    /// `dropperInputMaxTokens: 80_000` (`:294`).
    dropper_input_max_tokens: u64 = 80_000,
    /// `dropperPressureThreshold: 0.7`, valid in (0, 1] (`:295`, `:571-578`).
    dropper_pressure_threshold: f64 = 0.7,
    /// `observerChunkMaxTokens: 40_000` (`:297`).
    observer_chunk_max_tokens: u64 = 40_000,
    /// `observerPreambleMaxTokens: 0` (`:298`).
    observer_preamble_max_tokens: u64 = 0,
    /// `agentMaxTurns: 16` (`:299`).
    agent_max_turns: u32 = 16,
    /// `sessionFallback: true` (`:259`).
    session_fallback: bool = true,
    /// `memory: true` (`:303`).
    memory: bool = true,
    /// `debugLog: false` (`:304`).
    debug_log: bool = false,
    /// `providerIdleTimeoutMs` (pi-blackhole PR #48): body-idle cap for
    /// background worker streams. Null = unset (inherit pi's
    /// `httpIdleTimeoutMs` default); 0 = disabled; > 0 = milliseconds of
    /// silence allowed between stream events before the read is interrupted.
    provider_idle_timeout_ms: ?u64 = null,
    /// A worker model override slot (`model`, `observerModel`, …).
    model: ?WorkerModel = null,
    observer_model: ?WorkerModel = null,
    reflector_model: ?WorkerModel = null,
    dropper_model: ?WorkerModel = null,
    observer_fallback_models: []WorkerModel = &.{},
    reflector_fallback_models: []WorkerModel = &.{},
    dropper_fallback_models: []WorkerModel = &.{},
};

/// `getAgentDir()/pi-blackhole/pi-blackhole-config.json` (`src/core/unified-config.ts:45-50`).
pub fn configPathAlloc(alloc: Allocator, agent_dir: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(alloc, &.{ agent_dir, config_dir, config_file });
}

/// `getAgentDir()/pi-blackhole/` (`src/om/pending.ts:85`).
pub fn pendingDirAlloc(alloc: Allocator, agent_dir: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(alloc, &.{ agent_dir, config_dir });
}

/// `<agent dir>/pi-blackhole/<sessionId>-pending.json`
/// (`src/om/pending.ts:87-99`).
pub fn pendingPathAlloc(alloc: Allocator, agent_dir: []const u8, session_id: []const u8) Allocator.Error![]u8 {
    const name = try std.fmt.allocPrint(alloc, "{s}-pending.json", .{session_id});
    defer alloc.free(name);
    return std.fs.path.join(alloc, &.{ agent_dir, config_dir, name });
}

/// `<agent dir>/pi-blackhole/<sessionId>-pending.stale.json`
/// (`src/om/pending.ts:96-99`).
pub fn stalePendingPathAlloc(alloc: Allocator, agent_dir: []const u8, session_id: []const u8) Allocator.Error![]u8 {
    const name = try std.fmt.allocPrint(alloc, "{s}-pending.stale.json", .{session_id});
    defer alloc.free(name);
    return std.fs.path.join(alloc, &.{ agent_dir, config_dir, name });
}

/// `PENDING_SUFFIX` / `STALE_SUFFIX` (`src/om/pending.ts:82-83`).
pub const pending_suffix = "-pending.json";
pub const stale_suffix = "-pending.stale.json";

/// `parseModel` (`src/core/unified-config.ts:407-420`): a worker model is a
/// provider/id pair with an optional thinking level and cooldown.
pub const WorkerModel = struct {
    provider: []const u8,
    id: []const u8,
    thinking: ?[]const u8 = null,
    cooldown_hours: ?u32 = null,
    context_window: ?u64 = null,

    pub fn key(self: WorkerModel, alloc: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ self.provider, self.id });
    }
};

/// `parseConfig`'s type-checked fields (`src/core/unified-config.ts:500-660`).
/// Unknown keys and invalid values keep the default, as the package's parser
/// does. The strings a `Config` carries live in `arena`, so the caller keeps
/// the `ParsedConfig` alive for as long as it reads them.
pub const ParsedConfig = struct {
    cfg: Config = .{},
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *ParsedConfig) void {
        self.arena.deinit();
    }
};

pub fn parseConfig(alloc: Allocator, raw: []const u8) !ParsedConfig {
    const arena = std.heap.ArenaAllocator.init(alloc);
    var out: ParsedConfig = .{ .arena = arena };
    errdefer out.deinit();
    const parsed = try std.json.parseFromSliceLeaky(Value, out.arena.allocator(), raw, .{ .allocate = .alloc_always });
    const obj = switch (parsed) {
        .object => |o| o,
        else => return error.InvalidBlackholeConfig,
    };
    // `migrateOldKnobs` (`src/core/unified-config.ts:637-666`), on the
    // in-memory copy only, when neither new key is present.
    const migrate = obj.get("compaction") == null and obj.get("compactionEngine") == null;
    const passive = migrate and boolValue(obj.get("passive")) == true;
    if (migrate) {
        if (passive) {
            out.cfg.compaction = "off";
        } else if (boolValue(obj.get("noAutoCompact")) == true) {
            out.cfg.compaction = "manual";
        }
        if (boolValue(obj.get("overrideDefaultCompaction"))) |o| {
            out.cfg.compaction_engine = if (o) "blackhole" else "pi-default";
        }
    }
    // `normalizeThresholdKnobs` (`:478-499`).
    if (positiveInt(obj.get("compactAfterTokens"))) |v| {
        if (v != legacy_scaffold_compact_after_tokens) out.cfg.compact_after_tokens = @intCast(v);
    }
    if (finiteNumber(obj.get("compactAfterRatio"))) |r| {
        if (r > 0 and r <= 1) out.cfg.compact_after_ratio = r;
    }
    if (positiveInt(obj.get("compactReserveTokens"))) |v| out.cfg.compact_reserve_tokens = @intCast(v);
    if (obj.get("compactAfterPreset")) |v| {
        if (v == .string and v.string.len > 0) out.cfg.compact_after_preset = v.string;
    }
    out.cfg.compact_after_presets = try parsePresetDefinitions(out.arena.allocator(), obj.get("compactAfterPresets"));
    if (obj.get("compaction")) |value| {
        if (value == .string) out.cfg.compaction = value.string;
    }
    if (obj.get("compactionEngine")) |value| {
        if (value == .string) out.cfg.compaction_engine = value.string;
    }
    if (obj.get("tailBehavior")) |value| {
        if (value == .string) out.cfg.tail_behavior = value.string;
    }
    if (positiveInt(obj.get("recallResponseMaxChars"))) |value| out.cfg.recall_response_max_chars = @intCast(value);
    if (positiveInt(obj.get("observeAfterTokens"))) |value| out.cfg.observe_after_tokens = @intCast(value);
    if (positiveInt(obj.get("reflectAfterTokens"))) |value| out.cfg.reflect_after_tokens = @intCast(value);
    if (positiveInt(obj.get("observationsPoolMaxTokens"))) |value| out.cfg.observations_pool_max_tokens = @intCast(value);
    if (positiveInt(obj.get("reflectionsPoolMaxTokens"))) |value| out.cfg.reflections_pool_max_tokens = @intCast(value);
    if (positiveInt(obj.get("observationsPoolTargetTokens"))) |value| out.cfg.observations_pool_target_tokens = @intCast(value);
    if (positiveInt(obj.get("reflectorInputMaxTokens"))) |value| out.cfg.reflector_input_max_tokens = @intCast(value);
    if (positiveInt(obj.get("dropperInputMaxTokens"))) |value| out.cfg.dropper_input_max_tokens = @intCast(value);
    if (obj.get("dropperPressureThreshold")) |v| switch (v) {
        .float => |f| if (f > 0 and f <= 1) {
            out.cfg.dropper_pressure_threshold = f;
        },
        .integer => |i| if (i == 1) {
            out.cfg.dropper_pressure_threshold = 1.0;
        },
        else => {},
    };
    if (positiveInt(obj.get("observerChunkMaxTokens"))) |value| out.cfg.observer_chunk_max_tokens = @intCast(value);
    if (positiveInt(obj.get("observerPreambleMaxTokens"))) |value| out.cfg.observer_preamble_max_tokens = @intCast(value);
    if (positiveInt(obj.get("agentMaxTurns"))) |value| out.cfg.agent_max_turns = @intCast(value);
    if (boolValue(obj.get("sessionFallback"))) |value| out.cfg.session_fallback = value;
    if (boolValue(obj.get("memory"))) |value| out.cfg.memory = value;
    // `parsed.memory = false` overwrites any explicit `memory` (`:645-648`).
    if (passive) out.cfg.memory = false;
    if (boolValue(obj.get("debugLog"))) |value| out.cfg.debug_log = value;
    if (nonNegativeInt(obj.get("providerIdleTimeoutMs"))) |value| out.cfg.provider_idle_timeout_ms = value;
    if (obj.get("model")) |value| out.cfg.model = parseWorkerModel(value);
    if (obj.get("observerModel")) |value| out.cfg.observer_model = parseWorkerModel(value);
    if (obj.get("reflectorModel")) |value| out.cfg.reflector_model = parseWorkerModel(value);
    if (obj.get("dropperModel")) |value| out.cfg.dropper_model = parseWorkerModel(value);
    out.cfg.observer_fallback_models = try parseWorkerModels(out.arena.allocator(), obj.get("observerFallbackModels"));
    out.cfg.reflector_fallback_models = try parseWorkerModels(out.arena.allocator(), obj.get("reflectorFallbackModels"));
    out.cfg.dropper_fallback_models = try parseWorkerModels(out.arena.allocator(), obj.get("dropperFallbackModels"));
    return out;
}

fn parseWorkerModels(a: Allocator, value: ?Value) ![]WorkerModel {
    const raw = value orelse return &.{};
    if (raw != .array) return &.{};
    var models: std.ArrayList(WorkerModel) = .empty;
    for (raw.array.items) |item| {
        if (parseWorkerModel(item)) |model| try models.append(a, model);
    }
    return models.toOwnedSlice(a);
}

fn boolValue(value: ?Value) ?bool {
    const v = value orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn positiveInt(value: ?Value) ?i64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| if (i > 0) i else null,
        else => null,
    };
}

/// `nonNegativeInt` (`src/core/unified-config.ts:520-530`): a finite integer
/// >= 0 as u64; 0 is a real value (disabled), not "unset".
fn nonNegativeInt(value: ?Value) ?u64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .float => |f| if (std.math.isFinite(f) and f >= 0 and @floor(f) == f and
            f <= @as(f64, @floatFromInt(std.math.maxInt(u64))))
            @intFromFloat(f)
        else
            null,
        else => null,
    };
}

/// Pi's default `httpIdleTimeoutMs` (300 s), inherited when
/// `providerIdleTimeoutMs` is unset (`plugin_http.zig:30`).
pub const default_http_idle_timeout_ms: u64 = 300_000;

/// The body-idle cap a worker stream runs under: the explicit
/// `providerIdleTimeoutMs` when set (0 = disabled), else pi's
/// `httpIdleTimeoutMs` default. The result 0 always means disabled.
pub fn resolvedIdleTimeoutMs(cfg: Config) u64 {
    return cfg.provider_idle_timeout_ms orelse default_http_idle_timeout_ms;
}

/// `LEGACY_SCAFFOLD_COMPACT_AFTER_TOKENS` (`src/core/unified-config.ts:315`).
pub const legacy_scaffold_compact_after_tokens: i64 = 81_000;

pub const PresetAnchor = struct { window: u64, ratio: f64 };
pub const Preset = struct { name: []const u8, anchors: []const PresetAnchor };

/// `BUILTIN_PRESETS` (`src/om/model-budget.ts:32-39`).
pub const builtin_default_anchors = [_]PresetAnchor{
    .{ .window = 32_768, .ratio = 0.9 },
    .{ .window = 131_072, .ratio = 0.8 },
    .{ .window = 262_144, .ratio = 0.7 },
    .{ .window = 1_048_576, .ratio = 0.4 },
};

fn finiteNumber(value: ?Value) ?f64 {
    const v = value orelse return null;
    return switch (v) {
        .float => |f| if (std.math.isFinite(f)) f else null,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

/// `parsePresetAnchor` (`src/core/unified-config.ts:417-426`).
fn parsePresetAnchor(value: Value) ?PresetAnchor {
    if (value != .object) return null;
    const w = positiveInt(value.object.get("window")) orelse return null;
    const r = finiteNumber(value.object.get("ratio")) orelse return null;
    if (r <= 0 or r > 1) return null;
    return .{ .window = @intCast(w), .ratio = r };
}

/// `parsePresetDefinitions` (`src/core/unified-config.ts:429-470`): valid
/// anchors only, sorted by window, duplicate windows keep the last, empty
/// presets dropped.
fn parsePresetDefinitions(a: Allocator, value: ?Value) Allocator.Error![]const Preset {
    const v = value orelse return &.{};
    if (v != .object) return &.{};
    var out: std.ArrayList(Preset) = .empty;
    var it = v.object.iterator();
    while (it.next()) |kv| {
        if (kv.key_ptr.len == 0) continue;
        if (kv.value_ptr.* != .array) continue;
        var anchors: std.ArrayList(PresetAnchor) = .empty;
        for (kv.value_ptr.array.items) |item| {
            if (parsePresetAnchor(item)) |p| try anchors.append(a, p);
        }
        if (anchors.items.len == 0) continue;
        // Stable sort (Array.prototype.sort is stable) so "keep the last" holds.
        std.sort.insertion(PresetAnchor, anchors.items, {}, struct {
            fn lt(_: void, x: PresetAnchor, y: PresetAnchor) bool {
                return x.window < y.window;
            }
        }.lt);
        var deduped: std.ArrayList(PresetAnchor) = .empty;
        for (anchors.items) |p| {
            if (deduped.items.len > 0 and deduped.items[deduped.items.len - 1].window == p.window) {
                deduped.items[deduped.items.len - 1] = p;
            } else try deduped.append(a, p);
        }
        try out.append(a, .{ .name = kv.key_ptr.*, .anchors = try deduped.toOwnedSlice(a) });
    }
    return out.toOwnedSlice(a);
}

fn parseWorkerModel(value: Value) ?WorkerModel {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const provider = switch (obj.get("provider") orelse return null) {
        .string => |s| s,
        else => return null,
    };
    const id = switch (obj.get("id") orelse return null) {
        .string => |s| s,
        else => return null,
    };
    if (provider.len == 0 or id.len == 0) return null;
    var model: WorkerModel = .{ .provider = provider, .id = id };
    if (obj.get("cooldownHours")) |hours| {
        if (hours == .integer and hours.integer >= 0 and hours.integer <= std.math.maxInt(u32))
            model.cooldown_hours = @intCast(hours.integer);
    }
    if (obj.get("thinking")) |thinking| {
        if (thinking == .string) model.thinking = thinking.string;
    }
    if (obj.get("contextWindow")) |window| {
        if (switch (window) {
            .integer => |i| if (i > 0) @as(u64, @intCast(i)) else null,
            else => null,
        }) |context_window| model.context_window = context_window;
    }
    return model;
}

// ---------------------------------------------------------------------------
// Worker-model and cost policy (`src/om/runtime.ts:336-505`).
// ---------------------------------------------------------------------------

/// The stage a consolidation worker runs for; the config slot and the notices
/// are keyed by it.
pub const Stage = enum { observer, reflector, dropper };

pub fn stageName(stage: Stage) []const u8 {
    return @tagName(stage);
}

/// `buildCandidateList` (`src/om/runtime.ts:347-356`): the stage's own model,
/// then its fallbacks, then the shared `model` slot. The session model is the
/// last resort and only while `sessionFallback` is on.
pub fn candidateList(cfg: *const Config, stage: Stage) [3]?WorkerModel {
    return switch (stage) {
        .observer => .{ cfg.observer_model, null, cfg.model },
        .reflector => .{ cfg.reflector_model, null, cfg.model },
        .dropper => .{ cfg.dropper_model, null, cfg.model },
    };
}

/// `resolveModel`'s in-memory skip (`src/om/runtime.ts:383-387`).
pub fn failedThisCycleNotice(alloc: Allocator, stage: Stage, model: WorkerModel) Allocator.Error![]u8 {
    const key = try model.key(alloc);
    defer alloc.free(key);
    return std.fmt.allocPrint(alloc, "Observational memory: {s} skipping {s} (failed this cycle, cooldown disabled)", .{ stageName(stage), key });
}

/// `resolveModel`'s cooldown skip (`src/om/runtime.ts:389-397`).
pub fn cooldownNotice(alloc: Allocator, stage: Stage, model: WorkerModel) Allocator.Error![]u8 {
    const key = try model.key(alloc);
    defer alloc.free(key);
    return std.fmt.allocPrint(alloc, "Observational memory: {s} skipping {s} (cooldown — details in cooldown log)", .{ stageName(stage), key });
}

/// `resolveModel`'s unknown-model warning (`src/om/runtime.ts:400-407`).
pub fn modelNotFoundNotice(alloc: Allocator, stage: Stage, model: WorkerModel) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "Observational memory: {s} model {s}/{s} not found", .{ stageName(stage), model.provider, model.id });
}

/// `resolveModel`'s missing-auth warning (`src/om/runtime.ts:417-423`).
pub fn noAuthNotice(alloc: Allocator, stage: Stage, model: WorkerModel) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "Observational memory: {s} no auth for {s}", .{ stageName(stage), model.provider });
}

/// `resolveModel`'s session-fallback disabled notice (`src/om/runtime.ts:490-500`).
pub fn stageSkippedNotice(alloc: Allocator, stage: Stage) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "Observational memory: {s} skipped — all candidates failed (sessionFallback disabled, won't use main model)", .{stageName(stage)});
}

/// The reason `resolveModel` returns with `ok: false` when the session fallback
/// is off (`src/om/runtime.ts:502`).
pub fn stageSkippedReason(alloc: Allocator, stage: Stage) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "no model available for {s} (all candidates exhausted, sessionFallback disabled)", .{stageName(stage)});
}

/// `AGENT_LOOP_MAX_TOKENS` (`src/om/model-budget.ts:9`): the per-response token
/// cap every worker asks for.
pub const agent_loop_max_tokens: u64 = 32_000;

/// `boundedMaxTokens` (`src/om/model-budget.ts:190-196`): the smaller of the
/// model's own `maxTokens` and the loop cap.
pub fn boundedMaxTokens(model_max_tokens: ?u64, requested: u64) u64 {
    if (model_max_tokens) |max| if (max > 0) return @min(max, requested);
    return requested;
}

/// The observer's preamble budget: the configured cap, else 30% of the chunk
/// (`src/core/unified-config.ts:296-298`, `src/commands/memory.ts:311-314`).
pub fn observerPreambleCap(cfg: *const Config) u64 {
    if (cfg.observer_preamble_max_tokens > 0) return cfg.observer_preamble_max_tokens;
    return cfg.observer_chunk_max_tokens * 3 / 10;
}

// ---------------------------------------------------------------------------
// Pending state (`src/om/pending.ts`).
// ---------------------------------------------------------------------------

/// The per-session pending file's JSON, as the package writes it.
pub const Pending = struct {
    raw: []u8,
    has_observation: bool = false,
    has_reflection: bool = false,
    has_dropped: bool = false,
    has_cursors: bool = false,

    pub fn deinit(self: Pending, alloc: Allocator) void {
        alloc.free(self.raw);
    }

    /// `isEmptyState` (`src/om/pending.ts:119-133`): a cursor-only file is not
    /// empty.
    pub fn isEmpty(self: *const Pending) bool {
        return !self.has_observation and !self.has_reflection and !self.has_dropped and !self.has_cursors;
    }
};

/// A missing file is null; corrupt JSON or a rejected shape is the empty state
/// (`pending.ts:123-134`). Malformed rows inside an accepted shape and
/// filesystem failures propagate.
pub fn readPending(alloc: Allocator, agent_dir: []const u8, session_id: []const u8) !?Pending {
    try @import("../core/session/path.zig").validateSid(session_id);
    const path = try pendingPathAlloc(alloc, agent_dir, session_id);
    defer alloc.free(path);
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer iog.close(file);
    const raw = try iog.readFileAllocHandle(alloc, file, 16 * 1024 * 1024);
    errdefer alloc.free(raw);
    var parsed = std.json.parseFromSlice(Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // `readSessionState` (`src/om/pending.ts:127-133`): corrupt JSON is
        // the default (empty) state.
        else => return try emptyPending(alloc, raw),
    };
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return try emptyPending(alloc, raw),
    };
    // `isPendingOMState` (`src/om/pending.ts:180-206`) rejects the shape:
    // default state. Accepted shapes keep the strict row validation.
    if (!isPendingShape(obj)) return try emptyPending(alloc, raw);
    var pending: Pending = .{ .raw = raw };
    try validatePendingObject(obj);
    pending.has_observation = hasBatch(obj.get("observation")) or hasBatches(obj.get("observationBatches"));
    pending.has_reflection = hasBatch(obj.get("reflection")) or hasBatches(obj.get("reflectionBatches"));
    pending.has_dropped = hasBatch(obj.get("dropped")) or hasBatches(obj.get("droppedBatches"));
    pending.has_cursors = if (obj.get("cursors")) |cursors| switch (cursors) {
        .object => |o| o.count() > 0,
        else => false,
    } else false;
    return pending;
}

fn emptyPending(alloc: Allocator, raw: []u8) Allocator.Error!Pending {
    const empty = try alloc.dupe(u8, "{}");
    alloc.free(raw);
    return .{ .raw = empty };
}

/// `isPendingOMState` (`src/om/pending.ts:180-206`).
fn isPendingShape(obj: std.json.ObjectMap) bool {
    if (hasBatch(obj.get("observation")) or hasBatch(obj.get("reflection")) or hasBatch(obj.get("dropped"))) return true;
    // Only `Array.isArray` batch keys count, so `{"observationBatches":42}`
    // is the empty state (lesser2 red4; `p17_loop_test.zig` updated to match).
    for ([_][]const u8{ "observationBatches", "reflectionBatches", "droppedBatches" }) |name| {
        if (obj.get(name)) |v| if (v == .array) return true;
    }
    if (obj.get("cursors")) |v| if (v == .object) return true;
    return false;
}

fn validatePendingBatch(value: Value) !void {
    if (value != .object) return error.InvalidPendingFile;
    const covers = value.object.get("coversUpToId") orelse return error.InvalidPendingFile;
    if (covers != .string or covers.string.len == 0) return error.InvalidPendingFile;
    const data = value.object.get("data") orelse return error.InvalidPendingFile;
    if (data != .object) return error.InvalidPendingFile;
}

fn validatePendingObject(obj: std.json.ObjectMap) !void {
    for ([_][]const u8{ "observation", "reflection", "dropped" }) |name| {
        if (obj.get(name)) |value| try validatePendingBatch(value);
    }
    for ([_][]const u8{ "observationBatches", "reflectionBatches", "droppedBatches" }) |name| {
        if (obj.get(name)) |value| {
            if (value != .array) return error.InvalidPendingFile;
            for (value.array.items) |row| try validatePendingBatch(row);
        }
    }
    if (obj.get("cursors")) |value| {
        if (value != .object) return error.InvalidPendingFile;
    }
}

fn hasBatch(value: ?Value) bool {
    const v = value orelse return false;
    const obj = switch (v) {
        .object => |o| o,
        else => return false,
    };
    return if (obj.get("coversUpToId")) |covers| switch (covers) {
        .string => true,
        else => false,
    } else false;
}

fn hasBatches(value: ?Value) bool {
    const v = value orelse return false;
    return switch (v) {
        .array => |a| a.items.len > 0,
        else => false,
    };
}

/// `savePendingObservation` (`src/om/pending.ts:281-296`): the latest run
/// replaces `observation` and is appended to `observationBatches`.
pub fn writePendingObservation(alloc: Allocator, agent_dir: []const u8, session_id: []const u8, covers_up_to: []const u8, data_json: []const u8) !void {
    return writePendingBatch(alloc, agent_dir, session_id, "observation", "observationBatches", covers_up_to, data_json);
}

pub fn writePendingReflection(alloc: Allocator, agent_dir: []const u8, session_id: []const u8, covers_up_to: []const u8, data_json: []const u8) !void {
    return writePendingBatch(alloc, agent_dir, session_id, "reflection", "reflectionBatches", covers_up_to, data_json);
}

pub fn writePendingDropped(alloc: Allocator, agent_dir: []const u8, session_id: []const u8, covers_up_to: []const u8, data_json: []const u8) !void {
    return writePendingBatch(alloc, agent_dir, session_id, "dropped", "droppedBatches", covers_up_to, data_json);
}

fn savePendingAtomic(alloc: Allocator, agent_dir: []const u8, session_id: []const u8, prior: ?[]const u8, raw: []const u8) !void {
    const secure = @import("../core/fs_secure.zig");
    try @import("../core/session/path.zig").validateSid(session_id);
    const dir_path = try pendingDirAlloc(alloc, agent_dir);
    defer alloc.free(dir_path);
    try secure.ensureDirPath(dir_path);
    var dir = try iog.cwd().openDir(iog.get(), dir_path, .{});
    defer dir.close(iog.get());
    const path = try pendingPathAlloc(alloc, agent_dir, session_id);
    defer alloc.free(path);
    const stale = try stalePendingPathAlloc(alloc, agent_dir, session_id);
    defer alloc.free(stale);
    if (prior) |previous| try secure.atomicWriteAt(dir, std.fs.path.basename(stale), previous);
    try secure.atomicWriteAt(dir, std.fs.path.basename(path), raw);
}

fn writePendingBatch(alloc: Allocator, agent_dir: []const u8, session_id: []const u8, key: []const u8, batches_key: []const u8, covers_up_to: []const u8, data_json: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const prior = try readPending(alloc, agent_dir, session_id);
    defer if (prior) |p| p.deinit(alloc);
    var root: Value = if (prior) |p|
        try std.json.parseFromSliceLeaky(Value, a, p.raw, .{ .allocate = .alloc_always })
    else
        .{ .object = .empty };
    if (root != .object) return error.InvalidPendingFile;
    var batches: std.json.Array = .init(a);
    if (root.object.get(batches_key)) |existing| {
        if (existing != .array) return error.InvalidPendingBatch;
        for (existing.array.items) |item| {
            if (item != .object) return error.InvalidPendingBatch;
            try batches.append(item);
        }
    } else if (root.object.get(key)) |single| {
        if (single != .object) return error.InvalidPendingBatch;
        try batches.append(single);
    }
    var batch: std.json.ObjectMap = .empty;
    try batch.put(a, "coversUpToId", .{ .string = try a.dupe(u8, covers_up_to) });
    try batch.put(a, "data", try std.json.parseFromSliceLeaky(Value, a, data_json, .{ .allocate = .alloc_always }));
    const row: Value = .{ .object = batch };
    try batches.append(row);
    try root.object.put(a, key, row);
    try root.object.put(a, batches_key, .{ .array = batches });
    const raw = try std.json.Stringify.valueAlloc(a, root, .{});
    try savePendingAtomic(alloc, agent_dir, session_id, if (prior) |p| p.raw else null, raw);
}

/// Removes the oldest batch with this `coversUpToId` from the kind's batch
/// array after its ledger append succeeded. The singular key follows the last
/// remaining batch (or goes). When nothing at all remains the file and its
/// stale copy are cleared. A missing file is a no-op; corrupt JSON is an error.
pub fn removePendingBatch(alloc: Allocator, agent_dir: []const u8, session_id: []const u8, custom_type: []const u8, covers_up_to: []const u8) !void {
    const names: [2][]const u8 = if (std.mem.eql(u8, custom_type, recall.om_observations_recorded))
        .{ "observation", "observationBatches" }
    else if (std.mem.eql(u8, custom_type, recall.om_reflections_recorded))
        .{ "reflection", "reflectionBatches" }
    else if (std.mem.eql(u8, custom_type, recall.om_observations_dropped))
        .{ "dropped", "droppedBatches" }
    else
        return error.UnknownPendingType;
    const pending = (try readPending(alloc, agent_dir, session_id)) orelse return;
    defer pending.deinit(alloc);
    var parsed = try std.json.parseFromSlice(Value, alloc, pending.raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.CorruptPending;
    var obj = &parsed.value.object;
    if (obj.getPtr(names[1])) |arr| if (arr.* == .array) {
        for (arr.array.items, 0..) |item, i| {
            if (item != .object) continue;
            const c = item.object.get("coversUpToId") orelse continue;
            if (c == .string and std.mem.eql(u8, c.string, covers_up_to)) {
                _ = arr.array.orderedRemove(i);
                break;
            }
        }
        if (arr.array.items.len > 0) {
            try obj.put(parsed.arena.allocator(), names[0], arr.array.items[arr.array.items.len - 1]);
        } else {
            _ = obj.orderedRemove(names[0]);
            _ = obj.orderedRemove(names[1]);
        }
    };
    const out = try std.json.Stringify.valueAlloc(alloc, parsed.value, .{});
    defer alloc.free(out);
    var left = (try readPendingFrom(alloc, out)) orelse return;
    defer left.deinit(alloc);
    if (left.isEmpty()) return clearPending(alloc, agent_dir, session_id);
    try savePendingAtomic(alloc, agent_dir, session_id, pending.raw, out);
}

fn readPendingFrom(alloc: Allocator, text: []const u8) !?Pending {
    const raw = try alloc.dupe(u8, text);
    errdefer alloc.free(raw);
    var p: Pending = .{ .raw = raw };
    var parsed = try std.json.parseFromSlice(Value, alloc, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidPendingFile;
    const obj = parsed.value.object;
    try validatePendingObject(obj);
    p.has_observation = hasBatch(obj.get("observation")) or hasBatches(obj.get("observationBatches"));
    p.has_reflection = hasBatch(obj.get("reflection")) or hasBatches(obj.get("reflectionBatches"));
    p.has_dropped = hasBatch(obj.get("dropped")) or hasBatches(obj.get("droppedBatches"));
    p.has_cursors = if (obj.get("cursors")) |cu| (cu == .object and cu.object.count() > 0) else false;
    return p;
}

fn jsonQuote(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    return try std.json.Stringify.valueAlloc(alloc, text, .{});
}

/// `clearPendingState` (`src/om/pending.ts:272-279`): both the file and its
/// stale backup go.
pub fn clearPending(alloc: Allocator, agent_dir: []const u8, session_id: []const u8) !void {
    try @import("../core/session/path.zig").validateSid(session_id);
    const path = try pendingPathAlloc(alloc, agent_dir, session_id);
    defer alloc.free(path);
    const stale = try stalePendingPathAlloc(alloc, agent_dir, session_id);
    defer alloc.free(stale);
    iog.deleteFileAbsolute(path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    iog.deleteFileAbsolute(stale) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// `listPendingSessions` (`src/om/pending.ts:340-368`): every session whose
/// pending file holds data.
pub fn listPendingSessions(alloc: Allocator, agent_dir: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| alloc.free(item);
        out.deinit(alloc);
    }
    const dir_path = try pendingDirAlloc(alloc, agent_dir);
    defer alloc.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(iog.get(), dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return out.toOwnedSlice(alloc),
        else => return err,
    };
    defer dir.close(iog.get());
    var it = dir.iterate();
    while (try it.next(iog.get())) |entry| {
        if (entry.kind == .directory) continue;
        if (!std.mem.endsWith(u8, entry.name, pending_suffix)) continue;
        const session_id = entry.name[0 .. entry.name.len - pending_suffix.len];
        if (session_id.len == 0) continue;
        const pending = (try readPending(alloc, agent_dir, session_id)) orelse continue;
        defer pending.deinit(alloc);
        if (pending.isEmpty()) continue;
        try out.append(alloc, try alloc.dupe(u8, session_id));
    }
    return out.toOwnedSlice(alloc);
}

/// `flushPending` (`src/commands/pi-vcc.ts:150-186`): every accumulated batch
/// becomes a ledger entry, in observation → reflection → dropped order, then
/// the file is cleared. Returns the number of entries appended.
pub fn flushPending(alloc: Allocator, session: *pi.Session, agent_dir: []const u8, session_id: []const u8, now_iso: []const u8) !usize {
    const pending = (try readPending(alloc, agent_dir, session_id)) orelse return 0;
    defer pending.deinit(alloc);
    var parsed = try std.json.parseFromSlice(Value, alloc, pending.raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidPendingFile;
    const obj = parsed.value.object;
    const arena = session.allocator();
    var appended: usize = 0;
    const kinds = [_]struct { singular: []const u8, plural: []const u8, custom_type: []const u8 }{
        .{ .singular = "observation", .plural = "observationBatches", .custom_type = recall.om_observations_recorded },
        .{ .singular = "reflection", .plural = "reflectionBatches", .custom_type = recall.om_reflections_recorded },
        .{ .singular = "dropped", .plural = "droppedBatches", .custom_type = recall.om_observations_dropped },
    };
    for (kinds) |kind| {
        var batches: std.ArrayList(Value) = .empty;
        defer batches.deinit(alloc);
        if (obj.get(kind.plural)) |value| switch (value) {
            .array => |a| for (a.items) |item| try batches.append(alloc, item),
            else => {},
        };
        if (batches.items.len == 0) {
            if (obj.get(kind.singular)) |value| try batches.append(alloc, value);
        }
        for (batches.items) |batch| {
            const batch_obj = switch (batch) {
                .object => |o| o,
                else => continue,
            };
            const data = batch_obj.get("data") orelse continue;
            const id = try pi.entryIdAlloc(arena, @intCast(appended + 1));
            const parent: ?[]const u8 = if (session.entries.items.len == 0) null else session.entries.items[session.entries.items.len - 1].id();
            const entry = try pi.newCustom(arena, id, if (parent) |p| try arena.dupe(u8, p) else null, try arena.dupe(u8, now_iso), try arena.dupe(u8, kind.custom_type), try cloneValue(arena, data));
            try pi.appendEntry(session, entry);
            appended += 1;
        }
    }
    try clearPending(alloc, agent_dir, session_id);
    return appended;
}

fn cloneValue(alloc: Allocator, value: Value) !Value {
    switch (value) {
        .object => |obj| {
            var out = try std.json.ObjectMap.init(alloc, &.{}, &.{});
            var it = obj.iterator();
            while (it.next()) |entry| try out.put(alloc, try alloc.dupe(u8, entry.key_ptr.*), try cloneValue(alloc, entry.value_ptr.*));
            return .{ .object = out };
        },
        .array => |array| {
            var out = std.json.Array.init(alloc);
            for (array.items) |item| try out.append(try cloneValue(alloc, item));
            return .{ .array = out };
        },
        .string => |s| return .{ .string = try alloc.dupe(u8, s) },
        .integer => |i| return .{ .integer = i },
        .float => |f| return .{ .float = f },
        .bool => |b| return .{ .bool = b },
        .null => return .null,
        .number_string => |s| return .{ .number_string = try alloc.dupe(u8, s) },
    }
}

// ---------------------------------------------------------------------------
// The deterministic compaction summary (`src/core/summarize.ts`).
// ---------------------------------------------------------------------------

/// `SEPARATOR` (`src/core/summarize.ts:24`).
pub const summary_separator = "\n\n---\n\n";

/// `RECALL_NOTE` (`src/core/format.ts:57-60`).
pub const recall_note =
    "The conversation before this point has been compacted into the summary above. " ++
    "Details not captured here — exact code, error messages, file paths — are only recoverable via `recall`. " ++
    "Use `recall` to search the session history. Do not redo work already completed.";

/// `HEADER_NAMES` (`src/core/summarize.ts:17-23`).
pub const header_names = [_][]const u8{ "Session Goal", "Files And Changes", "Commits", "Outstanding Context", "User Preferences" };

const Section = struct { title: []const u8, items: std.ArrayList([]const u8) = .empty };

/// `formatSummary`'s `section` (`src/core/format.ts:4-8`): a header and `- `
/// bullets, or nothing.
fn formatSection(alloc: Allocator, title: []const u8, items: []const []const u8) anyerror!?[]u8 {
    if (items.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try oom(out.writer.print("[{s}]\n", .{title}));
    for (items, 0..) |item, i| {
        if (i != 0) try oom(out.writer.writeByte('\n'));
        try oom(out.writer.print("- {s}", .{item}));
    }
    return try out.toOwnedSlice();
}

/// The sections the package's deterministic compile extracts
/// (`src/core/summarize.ts:105-190`, `src/core/build-sections.ts`): the user's
/// goals and preferences from their messages, the files each tool call touched,
/// and the commits the transcript names. Everything is taken from the
/// transcript's own text — no model runs.
pub const Compiled = struct {
    goal: []const []const u8 = &.{},
    files_modified: []const []const u8 = &.{},
    files_created: []const []const u8 = &.{},
    files_read: []const []const u8 = &.{},
    commits: []const []const u8 = &.{},
    preferences: []const []const u8 = &.{},
    compact_all: bool = false,
    source_entries: usize = 0,
    first_kept_entry_id: []const u8 = "",
    kept_user_turns: usize = 0,
    total_user_turns: usize = 0,

    pub fn deinit(self: *Compiled, alloc: Allocator) void {
        freeStrings(alloc, self.goal);
        freeStrings(alloc, self.files_modified);
        freeStrings(alloc, self.files_created);
        freeStrings(alloc, self.files_read);
        freeStrings(alloc, self.commits);
        freeStrings(alloc, self.preferences);
        self.* = undefined;
    }
};

fn freeStrings(alloc: Allocator, items: []const []const u8) void {
    for (items) |item| alloc.free(item);
    alloc.free(items);
}

/// The `summarized` message entries and the cut the package keeps
/// (`buildOwnCut` with `tailBehavior: "minimal"`, `src/hooks/before-compact.ts:180-290`):
/// the last live user message stays, everything before it is summarized; a
/// single live user message compacts everything.
pub fn planCut(alloc: Allocator, entries: []const pi.Entry) !struct { summarized: []const usize, first_kept: ?usize } {
    // One owner for `live`: a single `defer` (the former `errdefer` plus a
    // later `defer` freed it twice on OOM, p17-lesser2-actual-red4).
    var live: std.ArrayList(usize) = .empty;
    defer live.deinit(alloc);
    var last_compaction: ?usize = null;
    for (entries, 0..) |*entry, i| if (entry.kind == .compaction) {
        last_compaction = i;
    };
    var start: usize = 0;
    if (last_compaction) |at| {
        if (entries[at].compactionFirstKeptEntryId()) |kept| {
            if (kept.len > 0) {
                for (entries, 0..) |*entry, i| {
                    if (std.mem.eql(u8, entry.id() orelse "", kept)) {
                        start = i;
                        break;
                    }
                }
            } else {
                start = at + 1;
            }
        } else {
            start = at + 1;
        }
    }
    for (entries[start..], start..) |*entry, i| {
        if (entry.kind != .message or entry.messageObject() == null) continue;
        try live.append(alloc, i);
    }
    if (live.items.len == 0) return .{ .summarized = &.{}, .first_kept = null };
    if (live.items.len <= 2) return .{ .summarized = &.{}, .first_kept = null };
    var cut = live.items.len - 1;
    while (cut > 0 and !std.mem.eql(u8, entries[live.items[cut]].messageRole() orelse "", "user")) cut -= 1;
    if (cut <= 0) return .{ .summarized = try alloc.dupe(usize, live.items), .first_kept = null };
    return .{ .summarized = try alloc.dupe(usize, live.items[0..cut]), .first_kept = live.items[cut] };
}

/// The deterministic sections of the selected messages.
pub fn compile(alloc: Allocator, entries: []const pi.Entry, summarized: []const usize) !Compiled {
    // Each list owns its duped strings until moved into `result`
    // (lesser2 green2 compact leak).
    var goal: std.ArrayList([]const u8) = .empty;
    errdefer freeList(alloc, &goal);
    var modified: std.ArrayList([]const u8) = .empty;
    errdefer freeList(alloc, &modified);
    var created: std.ArrayList([]const u8) = .empty;
    errdefer freeList(alloc, &created);
    var read: std.ArrayList([]const u8) = .empty;
    errdefer freeList(alloc, &read);
    var commits: std.ArrayList([]const u8) = .empty;
    errdefer freeList(alloc, &commits);
    var preferences: std.ArrayList([]const u8) = .empty;
    errdefer freeList(alloc, &preferences);
    var result: Compiled = .{ .source_entries = summarized.len };
    // Slices already moved into `result` are freed if a later toOwnedSlice
    // fails; the emptied lists then free nothing.
    errdefer result.deinit(alloc);
    for (summarized) |index| {
        if (index >= entries.len) continue;
        const entry = &entries[index];
        const message = entry.messageObject() orelse continue;
        const role = entry.messageRole() orelse "";
        if (std.mem.eql(u8, role, "user")) {
            const text = try textOfEntry(alloc, entry);
            defer alloc.free(text);
            const first = firstLine(text);
            if (first.len > 0 and goal.items.len < 8) try appendUnique(alloc, &goal, first);
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t");
                if (trimmed.len == 0) continue;
                if (std.mem.indexOf(u8, trimmed, "prefer") != null or std.mem.indexOf(u8, trimmed, "always") != null or std.mem.indexOf(u8, trimmed, "never") != null or std.mem.indexOf(u8, trimmed, "must") != null) {
                    if (preferences.items.len < 15) try appendUnique(alloc, &preferences, trimmed);
                }
            }
            continue;
        }
        // Tool calls: `write` creates or modifies, `edit` modifies (an edit's
        // diff is not searchable, `src/core/search-entries.ts:41-47`), `read`
        // reads.
        const content = entry.messageContent() orelse continue;
        for (content.items) |part| {
            const obj = switch (part) {
                .object => |o| o,
                else => continue,
            };
            const kind = switch (obj.get("type") orelse continue) {
                .string => |s| s,
                else => continue,
            };
            if (std.mem.eql(u8, kind, "text")) {
                const text = switch (obj.get("text") orelse continue) {
                    .string => |s| s,
                    else => continue,
                };
                var lines = std.mem.splitScalar(u8, text, '\n');
                while (lines.next()) |line| {
                    const trimmed = std.mem.trim(u8, line, " \t");
                    if (std.mem.startsWith(u8, trimmed, "git commit") and commits.items.len < 8) try appendUnique(alloc, &commits, trimmed);
                }
                continue;
            }
            if (!std.mem.eql(u8, kind, "toolCall")) continue;
            const name = switch (obj.get("name") orelse continue) {
                .string => |s| s,
                else => continue,
            };
            const args = switch (obj.get("arguments") orelse continue) {
                .object => |o| o,
                else => continue,
            };
            var path: ?[]const u8 = null;
            for ([_][]const u8{ "path", "file_path", "filePath" }) |key| {
                if (args.get(key)) |value| if (value == .string and value.string.len > 0) {
                    path = value.string;
                };
            }
            const file_path = path orelse continue;
            if (std.mem.eql(u8, name, "write")) {
                if (args.get("content") != null) {
                    try appendUnique(alloc, &created, file_path);
                } else {
                    try appendUnique(alloc, &modified, file_path);
                }
            } else if (std.mem.eql(u8, name, "edit")) {
                try appendUnique(alloc, &modified, file_path);
            } else if (std.mem.eql(u8, name, "read")) {
                try appendUnique(alloc, &read, file_path);
            }
            _ = message;
        }
    }
    result.goal = try goal.toOwnedSlice(alloc);
    result.files_modified = try modified.toOwnedSlice(alloc);
    result.files_created = try created.toOwnedSlice(alloc);
    result.files_read = try read.toOwnedSlice(alloc);
    result.commits = try commits.toOwnedSlice(alloc);
    result.preferences = try preferences.toOwnedSlice(alloc);
    return result;
}

fn appendUnique(alloc: Allocator, list: *std.ArrayList([]const u8), item: []const u8) Allocator.Error!void {
    for (list.items) |existing| if (std.mem.eql(u8, existing, item)) return;
    const owned = try alloc.dupe(u8, item);
    errdefer alloc.free(owned);
    try list.append(alloc, owned);
}

fn freeList(alloc: Allocator, list: *std.ArrayList([]const u8)) void {
    for (list.items) |item| alloc.free(item);
    list.deinit(alloc);
}

/// Only allocation can fail, and it propagates (lesser2 red4). An
/// `Allocating` writer reports its allocation failure as `WriteFailed`, which
/// is mapped back to `OutOfMemory` (as `pi_args.projectedAlloc` does).
fn textOfEntry(alloc: Allocator, entry: *const pi.Entry) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try oom(writeEntryText(&out.writer, entry));
    return out.toOwnedSlice();
}

fn writeEntryText(w: *std.Io.Writer, entry: *const pi.Entry) std.Io.Writer.Error!void {
    const content = entry.messageContent() orelse return;
    var first = true;
    for (content.items) |part| {
        const obj = switch (part) {
            .object => |o| o,
            else => continue,
        };
        const kind = switch (obj.get("type") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        if (!std.mem.eql(u8, kind, "text")) continue;
        const text = switch (obj.get("text") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        if (!first) try w.writeByte('\n');
        try w.writeAll(text);
        first = false;
    }
}

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return std.mem.trim(u8, text[0..end], " \t");
}

/// `compile`'s output (`src/core/summarize.ts:300-360`): the sections in
/// `HEADER_NAMES` order, `\n\n---\n\n` between them and the brief transcript,
/// and the recall note in front.
pub fn formatCompiledSummary(alloc: Allocator, compiled: *const Compiled, om_content: []const u8) ![]u8 {
    var parts: std.ArrayList([]u8) = .empty;
    defer {
        for (parts.items) |part| alloc.free(part);
        parts.deinit(alloc);
    }
    // Every allocated section/line is freed if its append fails (lesser2
    // green4 compaction leak, fail_index 19/40), and each joined file list
    // is freed after formatting.
    if (try formatSection(alloc, "Session Goal", compiled.goal)) |section| try appendOwnedMut(alloc, &parts, section);
    var files: std.ArrayList([]const u8) = .empty;
    defer {
        for (files.items) |line| alloc.free(line);
        files.deinit(alloc);
    }
    if (compiled.files_modified.len > 0) try appendFileLine(alloc, &files, "Modified", compiled.files_modified);
    if (compiled.files_created.len > 0) try appendFileLine(alloc, &files, "Created", compiled.files_created);
    if (compiled.files_read.len > 0) try appendFileLine(alloc, &files, "Read", compiled.files_read);
    if (try formatSection(alloc, "Files And Changes", files.items)) |section| try appendOwnedMut(alloc, &parts, section);
    if (try formatSection(alloc, "Commits", compiled.commits)) |section| try appendOwnedMut(alloc, &parts, section);
    if (try formatSection(alloc, "User Preferences", compiled.preferences)) |section| try appendOwnedMut(alloc, &parts, section);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try oom(out.writer.writeAll(recall_note));
    for (parts.items) |part| try oom(out.writer.print("\n\n---\n\n{s}", .{part}));
    if (om_content.len > 0) try oom(out.writer.print("\n\n{s}", .{om_content}));
    return out.toOwnedSlice();
}

fn appendOwnedMut(alloc: Allocator, list: *std.ArrayList([]u8), item: []u8) !void {
    list.append(alloc, item) catch |err| {
        alloc.free(item);
        return err;
    };
}

fn appendFileLine(alloc: Allocator, list: *std.ArrayList([]const u8), label: []const u8, items: []const []const u8) !void {
    const joined = try joinLimited(alloc, items, 10);
    defer alloc.free(joined);
    const line = try std.fmt.allocPrint(alloc, "{s}: {s}", .{ label, joined });
    list.append(alloc, line) catch |err| {
        alloc.free(line);
        return err;
    };
}

fn joinLimited(alloc: Allocator, items: []const []const u8, limit: usize) anyerror![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const shown = @min(items.len, limit);
    for (items[0..shown], 0..) |item, i| {
        if (i != 0) try oom(out.writer.writeAll(", "));
        try oom(out.writer.writeAll(item));
    }
    if (items.len > shown) try oom(out.writer.print(" (+{d} more)", .{items.len - shown}));
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// The compaction the package hands Pi (`session_before_compact`).
// ---------------------------------------------------------------------------

/// `CompactionStats` (`src/hooks/before-compact.ts:63-75`).
pub const Stats = struct {
    summarized: usize = 0,
    kept: usize = 0,
    kept_tokens_est: u64 = 0,
    compact_all: bool = false,
    total_user_turns: usize = 0,
    kept_user_turns: usize = 0,
};

/// `formatTokens` (`src/hooks/before-compact.ts:57-60`): 1000+ prints as
/// `x.yk`.
pub fn formatTokens(alloc: Allocator, n: u64) Allocator.Error![]u8 {
    if (n >= 1000) return std.fmt.allocPrint(alloc, "{d}.{d}k", .{ n / 1000, (n % 1000) / 100 });
    return std.fmt.allocPrint(alloc, "{d}", .{n});
}

/// `formatCompactionStats` (`src/hooks/before-compact.ts:88-101`), the toast a
/// completed `/blackhole` shows:
/// `blackhole: 6 source entries processed; tail kept 1/4 user turns (~0.5k tok).`
pub fn formatCompactionStats(alloc: Allocator, stats: Stats) anyerror![]u8 {
    const tokens = try formatTokens(alloc, stats.kept_tokens_est);
    defer alloc.free(tokens);
    // Each part is freed if its append fails (lesser2 green5 compaction leak,
    // fail_index 38/40).
    var parts: std.ArrayList([]u8) = .empty;
    defer {
        for (parts.items) |part| alloc.free(part);
        parts.deinit(alloc);
    }
    try appendOwnedMut(alloc, &parts, try std.fmt.allocPrint(alloc, "{d} source entries processed", .{stats.summarized}));
    try appendOwnedMut(alloc, &parts, try std.fmt.allocPrint(alloc, "tail kept {d}/{d} user turns", .{ stats.kept_user_turns, stats.total_user_turns }));
    if (stats.compact_all) try appendOwnedMut(alloc, &parts, try alloc.dupe(u8, "compact-all"));
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try oom(out.writer.writeAll("blackhole: "));
    for (parts.items, 0..) |part, i| {
        if (i != 0) try oom(out.writer.writeAll("; "));
        try oom(out.writer.writeAll(part));
    }
    try oom(out.writer.print(" (~{s} tok).", .{tokens}));
    return out.toOwnedSlice();
}

/// The result of a compaction the package owns: the summary it hands Pi and the
/// ledger snapshot its `details` carry (`src/hooks/before-compact.ts:690-760`).
pub const Planned = struct {
    summary: []u8,
    details_json: []u8,
    first_kept_entry_id: []const u8,
    stats: Stats,
    sections: [][]u8 = &.{},

    pub fn deinit(self: *Planned, alloc: Allocator) void {
        alloc.free(self.summary);
        alloc.free(self.details_json);
        for (self.sections) |section| alloc.free(section);
        alloc.free(self.sections);
    }
};

/// `buildCompactionProjection`'s visible slice (`src/om/ledger/projection.ts:238-300`)
/// plus `renderSummary`: the observation/reflection lines the package appends to
/// its summary. `fullFoldAlways` folds the whole branch.
pub fn omContent(alloc: Allocator, cfg: *const Config, folded: *const recall.Folded) ![]u8 {
    var observations: std.ArrayList(recall.Observation) = .empty;
    defer observations.deinit(alloc);
    var reflections: std.ArrayList(recall.Reflection) = .empty;
    defer reflections.deinit(alloc);
    if (cfg.memory) {
        var used: u64 = 0;
        for (folded.active()) |observation| {
            if (used +| @as(u64, @intCast(observation.token_count)) > cfg.observations_pool_max_tokens) continue;
            used +|= @intCast(observation.token_count);
            try observations.append(alloc, observation);
        }
        used = 0;
        var i = folded.reflections.len;
        while (i > 0) {
            i -= 1;
            const reflection = folded.reflections[i];
            if (used +| @as(u64, @intCast(reflection.token_count)) > cfg.reflections_pool_max_tokens) continue;
            used +|= @intCast(reflection.token_count);
            try reflections.insert(alloc, 0, reflection);
        }
    }
    // `renderSummary` writes into a `std.Io.Writer.Allocating`, whose
    // `WriteFailed` is allocation failure (lesser2 green3 compaction stack).
    return recall.renderSummary(alloc, reflections.items, observations.items) catch |err| return recallErr(err);
}

/// `session_before_compact`'s return value: the deterministic summary, the
/// `om.folded` snapshot, the cut and the stats.
pub fn planCompaction(alloc: Allocator, cfg: *const Config, entries: []const pi.Entry) !?Planned {
    const cut = try planCut(alloc, entries);
    defer alloc.free(cut.summarized);
    if (cut.summarized.len == 0) return null;
    var compiled = try compile(alloc, entries, cut.summarized);
    defer compiled.deinit(alloc);
    const flat = entries;
    var folded = try recall.fold(alloc, flat);
    defer folded.deinit(alloc);
    const om_content = try omContent(alloc, cfg, &folded);
    defer alloc.free(om_content);
    const summary = try formatCompiledSummary(alloc, &compiled, om_content);
    errdefer alloc.free(summary);
    const first_kept = if (cut.first_kept) |at| (entries[at].id() orelse "") else "";
    var kept_user_turns: usize = 0;
    if (cut.first_kept) |at| {
        for (entries[at..]) |*entry| {
            if (entry.kind != .message) continue;
            if (!std.mem.eql(u8, entry.messageRole() orelse "", "user")) continue;
            kept_user_turns += 1;
        }
    }
    var total_user_turns: usize = 0;
    for (entries) |*entry| {
        if (entry.kind != .message) continue;
        if (std.mem.eql(u8, entry.messageRole() orelse "", "user")) total_user_turns += 1;
    }
    var kept_chars: usize = 0;
    if (cut.first_kept) |at| {
        for (entries[at..]) |*entry| {
            const text = try textOfEntry(alloc, entry);
            defer alloc.free(text);
            kept_chars += text.len;
        }
    }
    compiled.compact_all = cut.first_kept == null;
    const stats: Stats = .{
        .summarized = cut.summarized.len,
        .kept = if (cut.first_kept) |at| entries.len - at else 0,
        .kept_tokens_est = @intCast(kept_chars / 4),
        .compact_all = compiled.compact_all,
        .total_user_turns = total_user_turns,
        .kept_user_turns = kept_user_turns,
    };
    // `details: {...legacyDetails, "om.folded": omDetails}`
    // (`src/hooks/before-compact.ts:660-675`, `:755`).
    var details: std.Io.Writer.Allocating = .init(alloc);
    defer details.deinit();
    try oom(details.writer.print("{{\"compactor\":\"blackhole\",\"version\":1,\"sections\":[", .{}));
    var first = true;
    for (header_names) |name| {
        const present = std.mem.indexOf(u8, summary, name) != null;
        if (!present) continue;
        if (!first) try oom(details.writer.writeByte(','));
        try oom(details.writer.print("\"{s}\"", .{name}));
        first = false;
    }
    try oom(details.writer.print("],\"sourceMessageCount\":{d},\"previousSummaryUsed\":false,", .{cut.summarized.len}));
    // The projection snapshot: `{type:"om.folded",version:1,fullFold,observations,reflections}`
    // (`src/om/ledger/types.ts:64-70`).
    try oom(details.writer.print("\"om.folded\":{{\"type\":\"om.folded\",\"version\":1,\"fullFold\":{s},\"observations\":[", .{if (cfg.full_fold_always) "true" else "false"}));
    for (folded.active(), 0..) |observation, i| {
        if (i != 0) try oom(details.writer.writeByte(','));
        const content_json = try jsonQuote(alloc, observation.content);
        defer alloc.free(content_json);
        try oom(details.writer.print("{{\"id\":\"{s}\",\"content\":{s},\"timestamp\":\"{s}\",\"relevance\":\"{s}\",\"sourceEntryIds\":[", .{
            observation.id,
            content_json,
            observation.timestamp,
            @tagName(observation.relevance),
        }));
        for (observation.source_entry_ids, 0..) |source, j| {
            if (j != 0) try oom(details.writer.writeByte(','));
            try oom(details.writer.print("\"{s}\"", .{source}));
        }
        try oom(details.writer.print("],\"tokenCount\":", .{}));
        try oom(details.writer.print("{d}", .{observation.token_count}));
        try oom(details.writer.writeByte('}'));
    }
    try oom(details.writer.print("],\"reflections\":[", .{}));
    for (folded.reflections, 0..) |reflection, i| {
        if (i != 0) try oom(details.writer.writeByte(','));
        const content_json = try jsonQuote(alloc, reflection.content);
        defer alloc.free(content_json);
        try oom(details.writer.print("{{\"id\":\"{s}\",\"content\":{s},\"supportingObservationIds\":[", .{ reflection.id, content_json }));
        for (reflection.supporting_observation_ids, 0..) |supporting, j| {
            if (j != 0) try oom(details.writer.writeByte(','));
            try oom(details.writer.print("\"{s}\"", .{supporting}));
        }
        try oom(details.writer.print("],\"tokenCount\":", .{}));
        try oom(details.writer.print("{d}", .{reflection.token_count}));
        try oom(details.writer.writeByte('}'));
    }
    try oom(details.writer.writeAll("]}}"));
    const details_json = try details.toOwnedSlice();
    return .{
        .summary = summary,
        .details_json = details_json,
        .first_kept_entry_id = first_kept,
        .stats = stats,
    };
}

/// `pi.on("session_before_compact")` in a pz run: plan the package's
/// compaction, append the compaction entry (`fromHook` false, as Pi writes one
/// it owns itself, `src/core/session/pi_compaction.zig:1622-1661`) and write the
/// session. Returns the stats text the command shows.
pub fn compactSession(alloc: Allocator, dir: std.Io.Dir, session_id: []const u8, now_ms: i64, cfg: *const Config, agent_dir: ?[]const u8) !?[]u8 {
    var session = try document.load(alloc, dir, session_id);
    defer session.deinit();
    const now_iso_buf = pi.isoFromUnixMs(now_ms);
    const now_iso: []const u8 = &now_iso_buf;
    var planned = (try planCompaction(alloc, cfg, session.entries.items)) orelse return null;
    defer planned.deinit(alloc);
    const arena = session.allocator();
    if (agent_dir) |agent| _ = try flushPending(alloc, &session, agent, session_id, now_iso);
    const parent: ?[]const u8 = if (session.entries.items.len == 0) null else session.entries.items[session.entries.items.len - 1].id();
    const id = try pi.entryIdAlloc(arena, @intCast(now_ms));
    const first_kept = if (planned.first_kept_entry_id.len > 0) planned.first_kept_entry_id else id;
    var entry = try pi.newCompactionWithSystem(
        arena,
        id,
        if (parent) |p| try arena.dupe(u8, p) else null,
        try arena.dupe(u8, now_iso),
        try arena.dupe(u8, planned.summary),
        try arena.dupe(u8, first_kept),
        null,
        null,
    );
    // `details_json` is produced by `planCompaction` itself, so a parse error
    // is a bug and propagates, as does allocation failure (lesser2 red4).
    const details = try std.json.parseFromSliceLeaky(Value, arena, planned.details_json, .{ .allocate = .alloc_always });
    if (details == .object) try entry.obj.put(arena, "details", details);
    try entry.obj.put(arena, "fromHook", .{ .bool = false });
    try pi.appendEntry(&session, entry);
    try document.save(alloc, dir, session_id, &session);
    return try formatCompactionStats(alloc, planned.stats);
}

// ---------------------------------------------------------------------------
// Commands.
// ---------------------------------------------------------------------------

/// Everything a command reads from the run.
pub const Env = struct {
    alloc: Allocator,
    /// `ctx.cwd`.
    cwd: []const u8 = "",
    /// `getAgentDir()` — the profile's agent directory.
    agent_dir: ?[]const u8 = null,
    /// The directory the session file lives in.
    session_dir: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    /// The session file's bytes (`ctx.sessionManager.getSessionFile()`).
    session_bytes: ?[]const u8 = null,
    /// `Date.now()`.
    now_ms: i64 = 0,
    config: Config = .{},
    /// The clipboard writer (`src/om/clipboard.ts`). Null uses the platform's.
    clipboard: ?Clipboard = null,
    /// The local zone a zoneless timestamp is read in (`Date.parse`). Null
    /// uses the machine's.
    zone: ?export_rank.Zone = null,
    /// The project's root (the enclosing git worktree). Null looks for a
    /// `.git` above `cwd`.
    project_root: ?[]const u8 = null,
    /// The session model's window as `sessionContextWindow` resolves it
    /// (`src/om/model-budget.ts`: `contextWindowOverrides`, then
    /// `model.contextWindow`, then 128_000). Null means no model is known,
    /// so the pin's 128_000 fallback applies.
    context_window: ?u64 = null,
};

/// `sessionContextWindow`'s last fallback (`src/om/model-budget.ts`).
pub const default_context_window: u64 = 128_000;

// ---------------------------------------------------------------------------
// The clipboard: `src/om/clipboard.ts`.
// ---------------------------------------------------------------------------

/// The clipboard writer the package calls (`copyTextToClipboard`,
/// `src/om/clipboard.ts:29-38`). The runner is injected so a test can answer
/// without touching the machine's clipboard.
pub const Clipboard = struct {
    context: ?*const anyopaque = null,
    copy_fn: *const fn (context: ?*const anyopaque, alloc: Allocator, text: []const u8) bool,

    pub fn copy(self: Clipboard, alloc: Allocator, text: []const u8) bool {
        return self.copy_fn(self.context, alloc, text);
    }
};

/// One clipboard command (`ClipboardCommand`, `src/om/clipboard.ts:3-6`).
pub const ClipboardCommand = struct {
    command: []const u8,
    args: []const []const u8,
};

/// The platforms the package's command list distinguishes
/// (`getClipboardCommands`, `src/om/clipboard.ts:8-27`).
pub const ClipboardPlatform = enum { windows, macos, other };

/// The package's command list, in its order.
pub fn clipboardCommands(platform: ClipboardPlatform) []const ClipboardCommand {
    return switch (platform) {
        // `clip` is the Windows helper: it writes the text to the clipboard as
        // CF_UNICODETEXT through OpenClipboard/SetClipboardData.
        .windows => &.{.{ .command = "clip", .args = &.{} }},
        .macos => &.{.{ .command = "pbcopy", .args = &.{} }},
        .other => &.{
            .{ .command = "wl-copy", .args = &.{} },
            .{ .command = "xclip", .args = &.{ "-selection", "clipboard" } },
            .{ .command = "xsel", .args = &.{ "--clipboard", "--input" } },
            .{ .command = "termux-clipboard-set", .args = &.{} },
        },
    };
}

/// The platform this build runs on.
pub const native_clipboard_platform: ClipboardPlatform =
    if (builtin.os.tag == .windows) .windows else if (builtin.os.tag == .macos) .macos else .other;

/// The platform's own writer.
///
/// Windows: the Win32 clipboard API (`src/core/clipboard.zig`):
/// OpenClipboard, EmptyClipboard, SetClipboardData with CF_UNICODETEXT. That is
/// what the package's `clip` helper does, without the helper process.
/// Elsewhere: the package's own command list, with the text on stdin.
fn platformCopy(context: ?*const anyopaque, alloc: Allocator, text: []const u8) bool {
    _ = context;
    if (builtin.os.tag == .windows) {
        clipboard.writeText(alloc, text) catch return false;
        return true;
    }
    for (clipboardCommands(native_clipboard_platform)) |cmd| {
        if (runClipboardCommand(alloc, cmd, text)) return true;
    }
    return false;
}

/// The clipboard a run uses when nothing else is injected.
pub const platform_clipboard: Clipboard = .{ .copy_fn = platformCopy };

/// `runClipboardCommand` (`src/om/clipboard.ts:40-66`): the text goes to the
/// command's stdin and the command has to exit with 0.
fn runClipboardCommand(alloc: Allocator, cmd: ClipboardCommand, text: []const u8) bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    argv.append(alloc, cmd.command) catch return false;
    for (cmd.args) |arg| argv.append(alloc, arg) catch return false;
    var child = std.process.spawn(iog.get(), .{
        .argv = argv.items,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    // The text goes in whole, then the pipe closes so the command sees end of input.
    const wrote = if (child.stdin) |pipe| blk: {
        pipe.writeStreamingAll(iog.get(), text) catch break :blk false;
        break :blk true;
    } else false;
    if (child.stdin) |pipe| pipe.close(iog.get());
    child.stdin = null;
    const term = child.wait(iog.get()) catch return false;
    if (!wrote) return false;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// `run` answers one of the package's four commands with the text Pi would show.
pub fn run(env: Env, name: []const u8, arg: []const u8) ![]u8 {
    const cmd = parseCommand(name) orelse return env.alloc.dupe(u8, "");
    return switch (cmd) {
        .blackhole => blackholeCommand(env, arg),
        .memory => memoryCommand(env, arg),
        .recall => recallCommand(env, arg),
        .export_md => exportCommand(env, arg),
    };
}

/// Local boundary for a write into a `std.Io.Writer.Allocating`: its only
/// failure is allocation, reported as `WriteFailed`, so it is mapped back to
/// `OutOfMemory` (as `pi_args.projectedAlloc` does). Only ever wrapped around
/// writes whose writer is an `Allocating` (`out`/`full`/`details`); real file
/// writes (`writeStreamingAll`) keep their own I/O errors.
/// Plugin recall errors: an Allocating writer's `WriteFailed` is OOM; any
/// other error propagates unchanged.
fn recallErr(err: anyerror) anyerror {
    return if (err == error.WriteFailed) error.OutOfMemory else err;
}

fn oom(result: std.Io.Writer.Error!void) Allocator.Error!void {
    result catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
}

/// The four subcommands of `/blackhole` (`src/commands/pi-vcc.ts:34-39`).
pub const subcommands = [_][]const u8{ "settings", "changelog", "cleanup", "om-off", "om-on" };

/// The near-miss warning (`src/commands/pi-vcc.ts:126-138`).
pub fn nearMissText(alloc: Allocator, trimmed: []const u8) Allocator.Error![]u8 {
    for ([_][]const u8{ "configure", "settings", "changelog", "cleanup", "om-off", "om-on" }) |name| {
        if (trimmed.len <= name.len) continue;
        if (!std.ascii.startsWithIgnoreCase(trimmed, name)) continue;
        return std.fmt.allocPrint(alloc, "/blackhole {s} accepts no arguments. Did you mean \"/blackhole {s}\"?", .{ name, name });
    }
    return alloc.dupe(u8, "");
}

/// `om-off` / `om-on`'s notices (`src/commands/pi-vcc.ts:92-96`, `:112-116`).
pub const om_off_text = "Observational memory disabled. Use /blackhole om-on to re-enable.";
pub const om_on_text = "Observational memory enabled.";
pub const config_save_failed_text =
    "Failed to save config — the config file may be read-only (e.g., managed by Nix). " ++
    "Runtime state updated for this session only.";

/// The flush notice (`src/commands/pi-vcc.ts:185`).
pub const pending_flushed_text = "Observational memory: pending entries flushed";

/// The package's texts for a failed or empty `/blackhole`
/// (`src/commands/pi-vcc.ts:205-214`).
pub const nothing_to_compact_text = "Nothing to compact";

fn blackholeCommand(env: Env, arg: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, arg, " \t");
    if (std.mem.eql(u8, trimmed, "configure") or std.mem.eql(u8, trimmed, "settings")) {
        // `openBlackholeSettings` (`src/pi-base/blackhole-settings.ts:518-538`)
        // opens a TUI overlay; a run with no TUI names the file the overlay edits.
        const agent = env.agent_dir orelse return env.alloc.dupe(u8, config_save_failed_text);
        const path = try configPathAlloc(env.alloc, agent);
        defer env.alloc.free(path);
        return std.fmt.allocPrint(env.alloc, "blackhole: configuration file {s} (the settings overlay needs the interactive TUI)", .{path});
    }
    if (std.mem.eql(u8, trimmed, "changelog")) {
        // The package opens a viewer (`src/changelog/changelog.ts:495-503`); a
        // run with no TUI prints the viewer's lines.
        var arena_state = std.heap.ArenaAllocator.init(env.alloc);
        defer arena_state.deinit();
        return env.alloc.dupe(u8, try changelog_view.plainText(arena_state.allocator()));
    }
    if (std.mem.eql(u8, trimmed, "cleanup")) {
        return cleanupCommand(env);
    }
    if (std.mem.eql(u8, trimmed, "om-off")) {
        return env.alloc.dupe(u8, om_off_text);
    }
    if (std.mem.eql(u8, trimmed, "om-on")) {
        return env.alloc.dupe(u8, om_on_text);
    }
    const near = try nearMissText(env.alloc, trimmed);
    if (near.len > 0) return near;
    // A `/blackhole` with no subcommand: flush the pending ledger into the
    // branch and compact.
    const dir_path = env.session_dir orelse return env.alloc.dupe(u8, nothing_to_compact_text);
    var dir = std.Io.Dir.cwd().openDir(iog.get(), dir_path, .{}) catch return env.alloc.dupe(u8, nothing_to_compact_text);
    defer dir.close(iog.get());
    const sid = env.session_id orelse return env.alloc.dupe(u8, nothing_to_compact_text);
    const text = (try compactSession(env.alloc, dir, sid, env.now_ms, &env.config, env.agent_dir)) orelse
        return env.alloc.dupe(u8, nothing_to_compact_text);
    return text;
}

/// `handleCleanup` (`src/commands/cleanup.ts`): remove the pending files of
/// sessions that no longer exist.
/// Without a TUI only the list is returned and nothing is deleted
/// (`src/commands/cleanup.ts:267-288`).
fn cleanupCommand(env: Env) ![]u8 {
    const a = env.alloc;
    const no_orphans = "pi-blackhole: No orphaned pending files found.";
    const agent = env.agent_dir orelse return a.dupe(u8, no_orphans);
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pending = try scanPendingFiles(arena, agent);
    if (pending.len == 0) return a.dupe(u8, no_orphans);
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    // `findSessionDirs` (`src/om/cleanup.ts:180-191`): the default directory,
    // plus `settings.json` `sessionDir` when it differs.
    const sessions_dir = try std.fs.path.join(arena, &.{ agent, "sessions" });
    try scanSessionDir(arena, sessions_dir, &ids);
    if (try readSettingsSessionDir(arena, agent)) |custom| {
        if (!std.mem.eql(u8, custom, sessions_dir)) try scanSessionDir(arena, custom, &ids);
    }
    var total: u64 = 0;
    var orphaned: std.ArrayList(PendingFile) = .empty;
    for (pending) |pf| if (!ids.contains(pf.session_id)) {
        try orphaned.append(arena, pf);
        total += pf.size;
    };
    if (orphaned.items.len == 0) return a.dupe(u8, no_orphans);
    const now_ms = if (env.now_ms != 0) env.now_ms else iog.unixMilli();
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try oom(out.writer.print("Orphaned pending files: {d} ({d:.1} KB)\n\n", .{ orphaned.items.len, @as(f64, @floatFromInt(total)) / 1024.0 }));
    for (orphaned.items) |pf| {
        try oom(out.writer.writeAll("  "));
        try oom(describeFile(&out.writer, pf, now_ms));
        try oom(out.writer.writeByte('\n'));
    }
    try oom(out.writer.writeAll("\nUse /blackhole cleanup in TUI mode to delete these files."));
    return out.toOwnedSlice();
}

/// `PendingFile` (`src/om/cleanup.ts:20-30`).
const PendingFile = struct { session_id: []const u8, size: u64, mtime_ms: i64, is_stale: bool = false };

/// `readSettingsSessionDir` (`src/om/cleanup.ts:154-172`). The pin treats a
/// missing or unreadable/corrupt `settings.json` as "no override"; that skip is
/// ported (corruption the pin ignores), only allocation failure propagates.
fn readSettingsSessionDir(arena: Allocator, agent_dir: []const u8) !?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ agent_dir, "settings.json" });
    const file = iog.openFileAbsolute(path, .{}) catch return null;
    defer iog.close(file);
    const raw = iog.readFileAllocHandle(arena, file, 16 * 1024 * 1024) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const parsed = std.json.parseFromSliceLeaky(Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    const dir = parsed.object.get("sessionDir") orelse return null;
    if (dir != .string or std.mem.trim(u8, dir.string, " \t\r\n").len == 0) return null;
    const expanded = try expandSessionDir(arena, dir.string, envz.getenv("HOME"));
    // `resolve(expanded)`: relative paths resolve against the process cwd.
    return try std.fs.path.resolve(arena, &.{expanded});
}

/// The `~` expansion of `sessionDir` (`src/om/cleanup.ts:165`:
/// `join(process.env.HOME ?? "/home", dir.slice(2))`), ported exactly: HOME
/// only (no `os.homedir()`, no USERPROFILE), `/home` when unset. Public for
/// the characterization test.
pub fn expandSessionDir(arena: Allocator, dir: []const u8, home_env: ?[]const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, dir, "~")) return dir;
    const home = home_env orelse "/home";
    return std.fs.path.join(arena, &.{ home, dir[@min(2, dir.len)..] });
}

/// `scanPendingFiles` (`src/om/cleanup.ts:62-101`), newest first, with
/// `extractSessionId` (`:48-56`): stale backups first, then pending files.
fn scanPendingFiles(arena: Allocator, agent_dir: []const u8) ![]PendingFile {
    var out: std.ArrayList(PendingFile) = .empty;
    const dir_path = try pendingDirAlloc(arena, agent_dir);
    var dir = std.Io.Dir.cwd().openDir(iog.get(), dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return out.toOwnedSlice(arena),
        else => return err,
    };
    defer dir.close(iog.get());
    var it = dir.iterate();
    while (try it.next(iog.get())) |entry| {
        const is_stale = std.mem.endsWith(u8, entry.name, stale_suffix);
        const suffix_len = if (is_stale) stale_suffix.len else if (std.mem.endsWith(u8, entry.name, pending_suffix)) pending_suffix.len else continue;
        const sid = entry.name[0 .. entry.name.len - suffix_len];
        if (sid.len == 0) continue;
        // `statSync` failure: the file disappeared between readdir and stat (`:84-89`).
        const st = iog.statFile(dir, entry.name) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        try out.append(arena, .{
            .session_id = try arena.dupe(u8, sid),
            .size = st.size,
            .mtime_ms = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_ms)),
            .is_stale = is_stale,
        });
    }
    std.sort.insertion(PendingFile, out.items, {}, struct {
        fn gt(_: void, x: PendingFile, y: PendingFile) bool {
            return x.mtime_ms > y.mtime_ms;
        }
    }.gt);
    return out.toOwnedSlice(arena);
}

/// `scanSessionDir` (`src/om/cleanup.ts:109-150`): recursive walk; a `.jsonl`
/// whose first line is a `session` header with a non-empty id contributes it.
/// The pin skips unreadable directories and corrupt files; that is ported
/// (only OOM propagates), as the pin wins over the no-fallback rule here.
fn scanSessionDir(arena: Allocator, root: []const u8, ids: *std.StringHashMapUnmanaged(void)) Allocator.Error!void {
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(arena, root);
    while (stack.pop()) |current| {
        var dir = std.Io.Dir.cwd().openDir(iog.get(), current, .{ .iterate = true }) catch continue;
        defer dir.close(iog.get());
        var it = dir.iterate();
        while (true) {
            const entry = (it.next(iog.get()) catch break) orelse break;
            const full = try std.fs.path.join(arena, &.{ current, entry.name });
            switch (entry.kind) {
                .directory => try stack.append(arena, full),
                .file => if (std.mem.endsWith(u8, entry.name, ".jsonl")) {
                    if (try sessionHeaderId(arena, full)) |id| try ids.put(arena, id, {});
                },
                else => {},
            }
        }
    }
}

fn sessionHeaderId(arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    const file = iog.openFileAbsolute(path, .{}) catch return null;
    defer iog.close(file);
    const raw = iog.readFileAllocHandle(arena, file, std.math.maxInt(usize)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const first = if (std.mem.indexOfScalar(u8, raw, '\n')) |i| raw[0..i] else raw;
    const header = std.json.parseFromSliceLeaky(Value, arena, first, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (header != .object) return null;
    const ty = header.object.get("type") orelse return null;
    if (ty != .string or !std.mem.eql(u8, ty.string, "session")) return null;
    const id = header.object.get("id") orelse return null;
    if (id != .string or id.string.len == 0) return null;
    return id.string;
}

/// `describeFile` (`src/om/cleanup.ts:336-361`). `slice(0, 8)` counts UTF-16
/// units; session ids are ASCII (`SAFE_SESSION_ID_RE`), so bytes match.
fn describeFile(w: *std.Io.Writer, pf: PendingFile, now_ms: i64) std.Io.Writer.Error!void {
    const id = pf.session_id[0..@min(8, pf.session_id.len)];
    try w.print("{s}… {s}  ", .{ id, if (pf.is_stale) "stale" else "pending" });
    if (pf.size < 1024) {
        try w.print("{d} B", .{pf.size});
    } else if (pf.size < 1024 * 1024) {
        try w.print("{d:.1} KB", .{@as(f64, @floatFromInt(pf.size)) / 1024.0});
    } else try w.print("{d:.1} MB", .{@as(f64, @floatFromInt(pf.size)) / (1024.0 * 1024.0)});
    const seconds = @divFloor(now_ms - pf.mtime_ms, 1000);
    if (seconds < 60) return w.print("  {d}s ago", .{seconds});
    const minutes = @divFloor(seconds, 60);
    if (minutes < 60) return w.print("  {d}m ago", .{minutes});
    const hours = @divFloor(minutes, 60);
    if (hours < 24) return w.print("  {d}h ago", .{hours});
    const days = @divFloor(hours, 24);
    if (days < 365) return w.print("  {d}d ago", .{days});
    return w.print("  {d}y ago", .{@divFloor(days, 365)});
}

/// `/blackhole-memory [status|view|full]` (`src/commands/memory.ts:115-370`).
fn memoryCommand(env: Env, arg: []const u8) ![]u8 {
    const mode = firstArg(arg);
    const bytes = env.session_bytes orelse return memoryStatus(env, null, &.{});
    // A session file pz cannot parse has no branch: the status shows the empty
    // ledger. Allocation failure is not a parse failure and propagates
    // (lesser2 red4).
    var session = pi.parseSession(env.alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return memoryStatus(env, null, &.{}),
    };
    defer session.deinit();
    var folded = try recall.fold(env.alloc, session.entries.items);
    defer folded.deinit(env.alloc);
    if (mode) |m| {
        if (std.mem.eql(u8, m, "view")) return renderMemory(env, &folded, true);
        if (std.mem.eql(u8, m, "full")) return renderMemory(env, &folded, false);
        if (!std.mem.eql(u8, m, "status")) return env.alloc.dupe(u8, "Usage: /blackhole-memory [status|view|full]");
    }
    // `ctx.sessionManager.getBranch()` (`src/commands/memory.ts:120`).
    const branch = try branchOf(env.alloc, &session, .lineage);
    defer {
        env.alloc.free(branch.entries);
        if (branch.lineage) |lineage| env.alloc.free(lineage);
    }
    return memoryStatus(env, &folded, branch.entries);
}

// ---------------------------------------------------------------------------
// Ledger progress (`src/om/ledger/progress.ts`, `src/om/tokens.ts`).
// ---------------------------------------------------------------------------

const pc = @import("../core/session/pi_compaction.zig");

/// `SOURCE_ENTRY_TYPES` (`progress.ts:14-18`).
fn isSourceEntry(entry: *const pi.Entry) bool {
    return entry.kind == .message or entry.kind == .custom_message or entry.kind == .branch_summary;
}

/// `estimateStringTokens` (`tokens.ts:15-17`): ceil(UTF-16 length / 4).
fn stringTokens(text: []const u8) u64 {
    return (@as(u64, pc.utf16Len(text)) + 3) / 4;
}

/// `estimateEntryTokens` (`tokens.ts:51-75`). A `message` entry uses Pi's
/// `estimateTokens`, ported in `pi_compaction.estimateTokens`; a message whose
/// shape Pi would throw on is an error here as well.
fn entryTokens(alloc: Allocator, entry: *const pi.Entry) !u64 {
    switch (entry.kind) {
        .message => {
            if (entry.field("message") == null) return 0;
            const message = (try pc.entryMessage(entry)) orelse return 0;
            return pc.estimateTokens(alloc, message);
        },
        .custom_message => {
            const content = entry.field("content") orelse return 0;
            switch (content) {
                .string => |s| return stringTokens(s),
                .array => |arr| {
                    var total: u64 = 0;
                    for (arr.items) |block| {
                        if (block != .object) continue;
                        const ty = block.object.get("type") orelse continue;
                        if (ty != .string or !std.mem.eql(u8, ty.string, "text")) continue;
                        const text = block.object.get("text") orelse continue;
                        if (text != .string) continue;
                        total += stringTokens(text.string);
                    }
                    return total;
                },
                else => return 0,
            }
        },
        .branch_summary => return stringTokens(entry.stringField("summary") orelse return 0),
        else => return 0,
    }
}

/// `rawTokensAfterIndex` (`progress.ts:129-135`); `after` null is index -1.
fn rawTokensAfter(alloc: Allocator, entries: []const *const pi.Entry, after: ?usize) !u64 {
    var total: u64 = 0;
    const start = if (after) |i| i + 1 else 0;
    for (entries[@min(start, entries.len)..]) |entry| {
        if (isSourceEntry(entry)) total +|= try entryTokens(alloc, entry);
    }
    return total;
}

fn indexOfId(entries: []const *const pi.Entry, id: []const u8) ?usize {
    for (entries, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.id() orelse continue, id)) return i;
    }
    return null;
}

/// `isValidCoverageEntry` + `latestCoverageIndex` (`progress.ts:55-80`): an
/// empty batch is not coverage.
fn latestCoverageIndex(entries: []const *const pi.Entry, custom_type: []const u8, array_key: []const u8) ?usize {
    var latest: ?usize = null;
    for (entries) |entry| {
        if (entry.kind != .custom) continue;
        if (!std.mem.eql(u8, entry.customType() orelse continue, custom_type)) continue;
        const data = entry.field("data") orelse continue;
        if (data != .object) continue;
        const covers = data.object.get("coversUpToId") orelse continue;
        if (covers != .string) continue;
        const list = data.object.get(array_key) orelse continue;
        if (list != .array or list.array.items.len == 0) continue;
        const idx = indexOfId(entries, covers.string) orelse continue;
        if (latest == null or idx > latest.?) latest = idx;
    }
    return latest;
}

/// `getUsageTokens` (`tokens.ts:34-49`) of a `message` entry.
fn entryUsageTokens(entry: *const pi.Entry) !?u64 {
    if (entry.kind != .message) return null;
    const msg = entry.messageObject() orelse return null;
    const role = msg.get("role") orelse return null;
    if (role != .string or !std.mem.eql(u8, role.string, "assistant")) return null;
    const usage = pc.assistantUsage(.{ .assistant = msg }) orelse return null;
    const tokens = pc.calculateContextTokens(usage);
    if (!std.math.isFinite(tokens) or tokens <= 0) return null;
    return @intFromFloat(@min(tokens, @as(f64, @floatFromInt(std.math.maxInt(u64)))));
}

/// `rawTokensSinceLastCompaction` with `realContextTokens`
/// (`progress.ts:166-198`).
fn rawTokensSinceLastCompaction(alloc: Allocator, entries: []const *const pi.Entry) !u64 {
    var compaction: ?usize = null;
    var k = entries.len;
    while (k > 0) {
        k -= 1;
        if (entries[k].kind == .compaction) {
            compaction = k;
            break;
        }
    }
    const scan_start = if (compaction) |c| c + 1 else 0;
    var i = entries.len;
    while (i > scan_start) {
        i -= 1;
        if (try entryUsageTokens(entries[i])) |usage| return usage +| try rawTokensAfter(alloc, entries, i);
    }
    const c = compaction orelse return rawTokensAfter(alloc, entries, null);
    const kept_id = entries[c].compactionFirstKeptEntryId() orelse return rawTokensAfter(alloc, entries, c);
    const kept = indexOfId(entries, kept_id) orelse return rawTokensAfter(alloc, entries, c);
    return rawTokensAfter(alloc, entries, if (kept == 0) null else kept - 1);
}

/// `isManualMode` (`src/core/unified-config.ts:939-941`). `noAutoCompact`
/// becomes `compaction: "manual"` in `parseConfig`'s `migrateOldKnobs`.
pub fn isManualMode(cfg: *const Config) bool {
    return std.mem.eql(u8, cfg.compaction, "manual");
}

/// The pending batch's `coversUpToId` (`pending.observation?.coversUpToId`).
fn pendingCovers(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    if (v != .object) return null;
    const c = v.object.get("coversUpToId") orelse return null;
    return if (c == .string and c.string.len > 0) c.string else null;
}

fn firstArg(arg: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, arg, " \t");
    return it.next();
}

/// `renderContentOnlyProjection` (`src/commands/memory.ts:99-110`).
fn renderMemory(env: Env, folded: *const recall.Folded, visible: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(env.alloc);
    errdefer out.deinit();
    try oom(out.writer.writeAll("── Reflections ──\n"));
    const scope: []const u8 = if (visible) "visible" else "recorded";
    if (folded.reflections.len == 0) {
        try oom(out.writer.print("No {s} reflections.", .{scope}));
    } else {
        for (folded.reflections, 0..) |reflection, i| {
            if (i != 0) try oom(out.writer.writeByte('\n'));
            try oom(out.writer.print("[{s}] {s}", .{ reflection.id, reflection.content }));
        }
    }
    try oom(out.writer.writeAll("\n\n── Observations ──\n"));
    const observations = if (visible) folded.active() else folded.observations;
    if (observations.len == 0) {
        try oom(out.writer.print("No {s} observations.", .{scope}));
    } else {
        for (observations, 0..) |observation, i| {
            if (i != 0) try oom(out.writer.writeByte('\n'));
            try oom(out.writer.print("[{s}] {s} [{s}] {s}", .{ observation.id, observation.timestamp, @tagName(observation.relevance), observation.content }));
        }
    }
    // `src/commands/memory.ts:128-134`: the block goes to the clipboard and the
    // notice says whether it made it.
    const block = try out.toOwnedSlice();
    defer env.alloc.free(block);
    const writer = env.clipboard orelse platform_clipboard;
    const copied = writer.copy(env.alloc, block);
    var full: std.Io.Writer.Allocating = .init(env.alloc);
    errdefer full.deinit();
    try oom(full.writer.writeAll(block));
    try oom(full.writer.writeAll(if (copied) "\n\nCopied to clipboard." else "\n\nFailed to copy to clipboard."));
    return full.toOwnedSlice();
}

/// `/blackhole-memory`'s status block (`src/commands/memory.ts:205-245`).
fn memoryStatus(env: Env, folded_opt: ?*const recall.Folded, entries: []const *const pi.Entry) ![]u8 {
    const cfg = env.config;
    const manual = isManualMode(&cfg);
    var obs_progress = try rawTokensAfter(env.alloc, entries, latestCoverageIndex(entries, "om.observations.recorded", "observations"));
    var reflection_progress = try rawTokensAfter(env.alloc, entries, latestCoverageIndex(entries, "om.reflections.recorded", "reflections"));
    var drop_progress = try rawTokensAfter(env.alloc, entries, latestCoverageIndex(entries, "om.observations.dropped", "observationIds"));
    const compaction_progress = try rawTokensSinceLastCompaction(env.alloc, entries);
    // `readPendingState(sessionId)` in manual mode (`memory.ts:179-196`). No
    // agent dir or session id means there is no pending file to read.
    var pending_obs = false;
    var pending_ref = false;
    var pending_drop = false;
    if (manual) if (env.agent_dir) |agent| if (env.session_id) |sid| {
        if (try readPending(env.alloc, agent, sid)) |pending| {
            defer pending.deinit(env.alloc);
            var parsed = try std.json.parseFromSlice(Value, env.alloc, pending.raw, .{});
            defer parsed.deinit();
            if (parsed.value == .object) {
                const obj = parsed.value.object;
                // `!!pending.observation`; `readPending` already validated
                // any present batch.
                pending_obs = obj.get("observation") != null;
                pending_ref = obj.get("reflection") != null;
                pending_drop = obj.get("dropped") != null;
                if (pendingCovers(obj, "observation")) |id| if (indexOfId(entries, id)) |idx| {
                    obs_progress = try rawTokensAfter(env.alloc, entries, idx);
                };
                if (pendingCovers(obj, "reflection")) |id| if (indexOfId(entries, id)) |idx| {
                    reflection_progress = try rawTokensAfter(env.alloc, entries, idx);
                };
                if (pendingCovers(obj, "dropped")) |id| if (indexOfId(entries, id)) |idx| {
                    drop_progress = try rawTokensAfter(env.alloc, entries, idx);
                };
            }
        }
    };
    const status_window = env.context_window orelse default_context_window;
    const empty: recall.Folded = .{ .alloc = env.alloc };
    const folded: *const recall.Folded = folded_opt orelse &empty;
    var visible_tokens: u64 = 0;
    for (folded.active()) |observation| visible_tokens +|= @intCast(observation.token_count);
    var reflection_tokens: u64 = 0;
    for (folded.reflections) |reflection| reflection_tokens +|= @intCast(reflection.token_count);
    const pct: u64 = if (cfg.observations_pool_max_tokens > 0)
        @intFromFloat(@as(f64, @floatFromInt(visible_tokens)) / @as(f64, @floatFromInt(cfg.observations_pool_max_tokens)) * 100.0 + 0.5)
    else
        0;
    var out: std.Io.Writer.Allocating = .init(env.alloc);
    errdefer out.deinit();
    if (!cfg.memory) try oom(out.writer.writeAll("── Mode ──\nPassive: automatic memory workers and auto-compaction disabled\n\n"));
    try oom(out.writer.print(
        "── Memory ──\n" ++
            "Observations: {d} recorded / {d} dropped / {d} visible\n" ++
            "Reflections:  {d} recorded / {d} visible\n" ++
            "\n" ++
            "── Pipeline ──\n" ++
            "Transcript accumulated since last run. Triggers when exceeding threshold.\n" ++
            "Observer:       ~{f} tokens (triggers at {f})\n" ++
            "Reflector:      ~{f} tokens (triggers at {f})\n" ++
            "Dropper:        pool {d}% — prunes at ≥{d}% pool ({f}/{f} new tokens)\n" ++
            "Compaction:     ~{f} tokens",
        .{
            folded.observations.len,
            folded.dropped_ids.len,
            folded.active().len,
            folded.reflections.len,
            folded.reflections.len,
            Grouped{ .n = obs_progress },
            Grouped{ .n = cfg.observe_after_tokens },
            Grouped{ .n = reflection_progress },
            Grouped{ .n = cfg.reflect_after_tokens },
            pct,
            jsRound(cfg.dropper_pool_fullness_threshold * 100.0),
            Grouped{ .n = drop_progress },
            Grouped{ .n = cfg.reflect_after_tokens },
            Grouped{ .n = compaction_progress },
        },
    ));
    if (manual) {
        try oom(out.writer.writeAll(" [manual]"));
    } else {
        try oom(out.writer.print(" (triggers at {f}", .{Grouped{ .n = compactThresholdTokens(&cfg, status_window) }}));
        try oom(writeThresholdSuffix(&out.writer, &cfg, status_window));
        try oom(out.writer.writeByte(')'));
    }
    try oom(out.writer.print(
        "\n" ++
            "Obs pool:       ~{f} / {f} tokens ({d}%)\n" ++
            "Reflect pool:   ~{f} tokens",
        .{
            Grouped{ .n = visible_tokens },
            Grouped{ .n = cfg.observations_pool_max_tokens },
            pct,
            Grouped{ .n = reflection_tokens },
        },
    ));
    // The pending block (`memory.ts:221-245`).
    if (pending_obs or pending_ref or pending_drop) {
        try oom(out.writer.writeAll("\n\n── Pending (manual mode) ──"));
        if (pending_obs) try oom(out.writer.writeAll("\nObservation:  waiting in pending.json"));
        if (pending_ref) try oom(out.writer.writeAll("\nReflection:   waiting in pending.json"));
        if (pending_drop) try oom(out.writer.writeAll("\nDropper:      waiting in pending.json"));
        if (cfg.observer_preamble_max_tokens > 0) {
            try oom(out.writer.print("\nPreamble cap: {f} tokens for observations", .{Grouped{ .n = cfg.observer_preamble_max_tokens }}));
        } else {
            const cap = jsRound(@as(f64, @floatFromInt(cfg.observer_chunk_max_tokens)) * 0.3);
            try oom(out.writer.print("\nPreamble cap: {f} tokens for observations (30% of {f} chunk)", .{ Grouped{ .n = cap }, Grouped{ .n = cfg.observer_chunk_max_tokens } }));
        }
        try oom(out.writer.writeAll("\nRun /blackhole to flush and compact."));
    }
    return out.toOwnedSlice();
}

/// `compactThresholdTokens` (`src/om/model-budget.ts:95-120`) with the built-in
/// `default` preset curve (`:31-38`) when no fixed token threshold is set.
pub fn compactThresholdTokens(cfg: *const Config, context_window: u64) u64 {
    if (cfg.compact_after_tokens > 0) return cfg.compact_after_tokens;
    if (cfg.compact_after_ratio > 0 and cfg.compact_after_ratio <= 1) return floorTimes(context_window, cfg.compact_after_ratio);
    if (cfg.compact_reserve_tokens > 0) {
        // `Math.max(1, window - reserve)`; a negative difference clamps to 1.
        return if (context_window > cfg.compact_reserve_tokens) context_window - cfg.compact_reserve_tokens else 1;
    }
    // Unknown names fall back to the built-in default curve (`:110-118`).
    const anchors = effectivePreset(cfg, cfg.compact_after_preset) orelse &builtin_default_anchors;
    return floorTimes(context_window, anchorsRatio(anchors, context_window));
}

fn floorTimes(window: u64, ratio: f64) u64 {
    return @max(1, @as(u64, @intFromFloat(@floor(@as(f64, @floatFromInt(window)) * ratio))));
}

/// `effectivePresets(cfg)[name]` (`src/om/model-budget.ts:42-46`): user
/// definitions override same-named built-ins.
fn effectivePreset(cfg: *const Config, name: []const u8) ?[]const PresetAnchor {
    for (cfg.compact_after_presets) |p| if (std.mem.eql(u8, p.name, name)) return p.anchors;
    if (std.mem.eql(u8, name, "default")) return &builtin_default_anchors;
    return null;
}

/// `presetRatioForWindow` over the built-in `default` anchors
/// (`src/om/model-budget.ts:31-38`, `:62-74`).
pub fn presetRatioForWindow(window: u64) f64 {
    return anchorsRatio(&builtin_default_anchors, window);
}

/// `presetRatioForWindow(anchors, window)` (`src/om/model-budget.ts:55-71`).
/// Anchors are non-empty by construction (`parsePresetDefinitions`).
fn anchorsRatio(Anchors: []const PresetAnchor, window: u64) f64 {
    if (window <= Anchors[0].window) return Anchors[0].ratio;
    const last = Anchors[Anchors.len - 1];
    if (window >= last.window) return last.ratio;
    for (Anchors[0 .. Anchors.len - 1], Anchors[1..]) |a0, a1| {
        if (window < a0.window or window > a1.window) continue;
        const span = a1.window - a0.window;
        if (span == 0) return a1.ratio;
        const t = @as(f64, @floatFromInt(window - a0.window)) / @as(f64, @floatFromInt(span));
        return a0.ratio + t * (a1.ratio - a0.ratio);
    }
    return last.ratio;
}

/// `compactThresholdSuffix` (`src/commands/memory.ts:62-78`).
fn writeThresholdSuffix(w: *std.Io.Writer, cfg: *const Config, window: u64) std.Io.Writer.Error!void {
    if (cfg.compact_after_tokens > 0) return;
    if (cfg.compact_after_ratio > 0 and cfg.compact_after_ratio <= 1) {
        try w.print(" · {d}% of {f}-token window", .{ jsRound(cfg.compact_after_ratio * 100.0), Grouped{ .n = window } });
        return;
    }
    if (cfg.compact_reserve_tokens > 0) {
        try w.print(" · keeps {f} headroom in {f}-token window", .{ Grouped{ .n = cfg.compact_reserve_tokens }, Grouped{ .n = window } });
        return;
    }
    const name = cfg.compact_after_preset;
    const anchors = effectivePreset(cfg, name) orelse &builtin_default_anchors;
    try w.print(" · {d}% of {f}-token window (preset: {s})", .{ jsRound(anchorsRatio(anchors, window) * 100.0), Grouped{ .n = window }, name });
}

/// `Math.round` for non-negative values.
fn jsRound(x: f64) u64 {
    return @intFromFloat(@floor(x + 0.5));
}

/// `Number.prototype.toLocaleString()` in the en-US default: comma groups of three.
pub const Grouped = struct {
    n: u64,
    pub fn format(self: Grouped, w: *std.Io.Writer) std.Io.Writer.Error!void {
        // u64 has at most 20 decimal digits.
        var buf: [20]u8 = undefined;
        var i_rev: usize = buf.len;
        var v = self.n;
        while (true) {
            i_rev -= 1;
            buf[i_rev] = '0' + @as(u8, @intCast(v % 10));
            v /= 10;
            if (v == 0) break;
        }
        const digits = buf[i_rev..];
        for (digits, 0..) |c, i| {
            if (i > 0 and (digits.len - i) % 3 == 0) try w.writeByte(',');
            try w.writeByte(c);
        }
    }
};

/// `/blackhole-recall <query> [page:N] [scope:all] [mode:file|touched]`
/// (`src/commands/vcc-recall.ts:50-215`).
fn recallCommand(env: Env, arg: []const u8) ![]u8 {
    const bytes = env.session_bytes orelse return env.alloc.dupe(u8, "No session file available.");
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(env.alloc);
    var page: i64 = 1;
    var scope: recall.Scope = .lineage;
    var mode: recall.Mode = .hybrid;
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(env.alloc);
    var it = std.mem.tokenizeAny(u8, arg, " \t");
    while (it.next()) |token| {
        if (std.mem.startsWith(u8, token, "page:")) {
            page = std.fmt.parseInt(i64, token[5..], 10) catch 1;
            if (page < 1) page = 1;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(token, "scope:all")) {
            scope = .all;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(token, "scope:lineage")) {
            scope = .lineage;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(token, "mode:file")) {
            mode = .file;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(token, "mode:touched")) {
            mode = .touched;
            continue;
        }
        if (query.items.len != 0) try query.append(env.alloc, ' ');
        try query.appendSlice(env.alloc, token);
    }
    if (mode == .touched) {
        const session = recall.Session{ .bytes = bytes, .cwd = env.cwd, .recall_response_max_chars = env.config.recall_response_max_chars };
        return recallCommandText(env.alloc, session, null, page, scope, .touched);
    }
    if (query.items.len == 0) {
        const session = recall.Session{ .bytes = bytes, .cwd = env.cwd, .recall_response_max_chars = env.config.recall_response_max_chars };
        return recallCommandText(env.alloc, session, null, 1, scope, .hybrid);
    }
    // An unparsable session file has no searchable history; allocation
    // failure propagates (lesser2 red4).
    var session = pi.parseSession(env.alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return env.alloc.dupe(u8, "No session file available."),
    };
    defer session.deinit();
    const branch = try branchOf(env.alloc, &session, scope);
    defer {
        env.alloc.free(branch.entries);
        if (branch.lineage) |lineage| env.alloc.free(lineage);
    }
    // The plugin's renderers write into `std.Io.Writer.Allocating`, whose only
    // failure is allocation; map `WriteFailed` to OOM locally (lesser2 green2).
    var rendered = recall.renderSession(env.alloc, branch.entries, branch.lineage) catch |err| return recallErr(err);
    defer rendered.deinit();
    var hits = recall.search(env.alloc, rendered.items, query.items, mode) catch |err| return recallErr(err);
    defer hits.deinit();
    const total_pages = (hits.items.len + 4) / 5;
    if (hits.items.len > 0 and page > total_pages) {
        const scope_suffix: []const u8 = if (scope == .all) " (scope: all)" else "";
        const scope_arg: []const u8 = if (scope == .all) " scope:all" else "";
        return std.fmt.allocPrint(env.alloc, "Page {d} is outside the available range 1-{d} ({d} matches{s}). Use /blackhole-recall {s}{s} page:N with N between 1 and {d}, or refine your query.", .{ page, total_pages, hits.items.len, scope_suffix, query.items, scope_arg, total_pages });
    }
    const start: usize = @intCast((page - 1) * 5);
    const page_hits = hits.items[@min(start, hits.items.len)..@min(hits.items.len, start + 5)];
    const scope_suffix: []const u8 = if (scope == .all) " (scope: all)" else "";
    const header = if (total_pages > 1)
        try std.fmt.allocPrint(env.alloc, "Page {d}/{d} ({d} total matches{s})", .{ page, total_pages, hits.total_before_cap, scope_suffix })
    else
        try std.fmt.allocPrint(env.alloc, "{d} matches{s}", .{ hits.total_before_cap, scope_suffix });
    defer env.alloc.free(header);
    var out: std.Io.Writer.Allocating = .init(env.alloc);
    errdefer out.deinit();
    if (page_hits.len == 0) {
        try oom(out.writer.print("No matches for \"{s}\" in session history.", .{query.items}));
        return out.toOwnedSlice();
    }
    try oom(out.writer.print("{s} for \"{s}\":", .{ header, query.items }));
    for (page_hits) |hit| {
        // `formatRecallEntry` writes into an Allocating writer, whose
        // `WriteFailed` is allocation failure (lesser2 green5).
        const block = recall.formatRecallEntry(env.alloc, hit, query.items, env.cwd) catch |err| return recallErr(err);
        defer env.alloc.free(block);
        try oom(out.writer.print("\n\n{s}", .{block}));
    }
    if (page < total_pages) {
        const scope_arg: []const u8 = if (scope == .all) " scope:all" else "";
        try oom(out.writer.print("\n\n--- /blackhole-recall {s}{s} page:{d} ---", .{ query.items, scope_arg, page + 1 }));
    }
    return out.toOwnedSlice();
}

/// The recall command's recent-entries and touched modes (`:71-100`).
fn recallCommandText(alloc: Allocator, session: recall.Session, query: ?[]const u8, page: i64, scope: recall.Scope, mode: recall.Mode) ![]u8 {
    const params = recall.Params{ .query = query, .page = page, .scope = scope, .mode = mode };
    const raw = recall.recallText(alloc, &session, params) catch |err| return recallErr(err);
    if (query != null or mode == .touched) return raw;
    defer alloc.free(raw);
    // The command shows the recent entries without the tool's budget; with no
    // query the tool's text already is `Session history (N entries):` blocks.
    return alloc.dupe(u8, raw);
}

const Branch = struct { entries: []const *const pi.Entry, lineage: ?[]const []const u8 };

fn branchOf(alloc: Allocator, session: *const pi.Session, scope: recall.Scope) !Branch {
    var out: std.ArrayList(*const pi.Entry) = .empty;
    errdefer out.deinit(alloc);
    var lineage: ?[]const []const u8 = null;
    if (scope == .lineage) {
        const entries = session.entries.items;
        var chained = entries.len > 0;
        for (entries[@min(1, entries.len)..]) |*entry| {
            if (entry.parentId() == null) chained = false;
        }
        if (chained) {
            var ids: std.ArrayList([]const u8) = .empty;
            var cursor: ?[]const u8 = entries[entries.len - 1].id();
            while (cursor) |id| {
                const entry = session.findEntry(id) orelse break;
                try ids.append(alloc, id);
                cursor = entry.parentId();
            }
            lineage = try ids.toOwnedSlice(alloc);
        }
    }
    for (session.entries.items) |*entry| {
        if (lineage) |ids| {
            var found = false;
            for (ids) |allowed| if (std.mem.eql(u8, allowed, entry.id() orelse "")) {
                found = true;
            };
            if (!found) continue;
        }
        try out.append(alloc, entry);
    }
    return .{ .entries = try out.toOwnedSlice(alloc), .lineage = lineage };
}

/// The enclosing git worktree top-level (`findGitRoot`,
/// `src/project-recall/session-dir.ts:19-37`): the nearest ancestor holding a
/// `.git` entry. The package asks `git rev-parse --show-toplevel`; pz does not
/// start a process for it.
fn findGitRoot(arena: Allocator, cwd: []const u8) ?[]const u8 {
    var dir: []const u8 = cwd;
    while (true) {
        if (!std.fs.path.isAbsolute(dir)) return null;
        const marker = std.fs.path.join(arena, &.{ dir, ".git" }) catch return null;
        if (iog.pathExistsAbsolute(marker)) return dir;
        const parent = std.fs.path.dirname(dir) orelse return null;
        if (parent.len == 0 or std.mem.eql(u8, parent, dir)) return null;
        dir = parent;
    }
}

/// `/blackhole-export [out:<path>]` (`src/commands/blackhole-export.ts:18-190`).
fn exportCommand(env: Env, arg: []const u8) ![]u8 {
    var out_path: ?[]const u8 = null;
    var it = std.mem.tokenizeAny(u8, arg, " \t");
    while (it.next()) |token| {
        if (std.mem.startsWith(u8, token, "out:")) out_path = token[4..];
    }
    const default_name = try defaultExportName(env.alloc, env.now_ms);
    defer env.alloc.free(default_name);
    const dest = if (out_path) |given|
        if (std.fs.path.isAbsolute(given)) try env.alloc.dupe(u8, given) else try std.fs.path.join(env.alloc, &.{ env.cwd, given })
    else
        try std.fs.path.join(env.alloc, &.{ env.cwd, default_name });
    defer env.alloc.free(dest);
    if (out_path != null and !endsWithIgnoreCase(dest, ".md")) {
        return std.fmt.allocPrint(env.alloc, "Export path must be a markdown file: {s}. Use out:<path-to-file>.md", .{dest});
    }

    var arena_state = std.heap.ArenaAllocator.init(env.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zone = env.zone orelse export_rank.systemZone();
    const git_root = env.project_root orelse findGitRoot(arena, env.cwd);
    const project_root = git_root orelse env.cwd;
    const title = std.fs.path.basename(project_root);
    const corpus = try export_corpus.build(arena, .{
        .cwd = env.cwd,
        .git_root = git_root,
        .agent_dir = env.agent_dir,
        .session_dir = env.session_dir,
        .active_session_id = env.session_id,
    }, zone);
    if (corpus.observations.len == 0 and corpus.reflections.len == 0 and corpus.dropped_ids.len == 0) {
        return std.fmt.allocPrint(env.alloc, "No observational memory found for {s} ({d} sessions scanned).", .{ title, corpus.sessions_considered });
    }

    const result = try export_rank.buildExportMarkdown(env.alloc, &corpus, .{ .now_ms = env.now_ms, .title = title, .zone = zone });
    defer env.alloc.free(result.markdown);
    var file = iog.createFileAbsolute(dest, .{ .truncate = true }) catch {
        return std.fmt.allocPrint(env.alloc, "Export failed to write {s}: cannot create file", .{dest});
    };
    defer iog.close(file);
    try file.writeStreamingAll(iog.get(), result.markdown);

    // The summary the package sends (`blackhole-export.ts:130-154`). The array
    // holds `null` when no topic group was found, and `join("\n")` writes a
    // null as an empty line.
    const stats = result.stats;
    var out: std.Io.Writer.Allocating = .init(env.alloc);
    errdefer out.deinit();
    try oom(out.writer.print("Project memory exported to {s}\n\n", .{dest}));
    try oom(out.writer.print("- sessions scanned: {d} ({d} with memory entries)\n", .{ stats.sessions_considered, stats.files_with_markers }));
    try oom(out.writer.print("- observations: {d} → {d} rendered ({d} duplicates collapsed, {d} below viability gate", .{
        stats.observations_total,
        stats.observations_rendered,
        stats.duplicates_collapsed,
        stats.observations_filtered,
    }));
    if (stats.suppressed_by_reflections > 0) try oom(out.writer.print(", {d} covered by reflections", .{stats.suppressed_by_reflections}));
    try oom(out.writer.writeAll(")\n"));
    if (stats.topic_groups > 0) {
        try oom(out.writer.print("- {d} topic groups identified; each observation shows its **topic badge**\n", .{stats.topic_groups}));
    } else {
        try oom(out.writer.writeAll("\n"));
    }
    try oom(out.writer.print("- reflections: {d}", .{stats.reflections_total}));
    if (stats.orphaned_observations > 0 or stats.orphaned_reflections > 0) {
        try oom(out.writer.print("\n- unattributed pending memory: {d} obs / {d} reflections from {d} lost session(s)", .{ stats.orphaned_observations, stats.orphaned_reflections, stats.orphaned_sessions }));
    }
    if (stats.dropped_excluded > 0) try oom(out.writer.print("\n- dropper-pruned ids excluded: {d}", .{stats.dropped_excluded}));
    try oom(out.writer.writeAll("\n\nThe file is plain markdown — curate it, then import into any memory system."));
    return out.toOwnedSlice();
}

/// `defaultOutPath` (`src/commands/blackhole-export.ts:9-13`):
/// `memory-export-YYYYMMDDHHMM.md`.
fn defaultExportName(alloc: Allocator, now_ms: i64) Allocator.Error![]u8 {
    const iso = pi.isoFromUnixMs(now_ms);
    var stamp: [12]u8 = undefined;
    // `iso.slice(0, 13).replace(/[-T]/g, "") + iso.slice(14, 16)`
    var at: usize = 0;
    for (iso[0..13]) |c| {
        if (c == '-' or c == 'T') continue;
        stamp[at] = c;
        at += 1;
    }
    stamp[at] = iso[14];
    stamp[at + 1] = iso[15];
    return std.fmt.allocPrint(alloc, "memory-export-{s}.md", .{stamp[0 .. at + 2]});
}

fn endsWithIgnoreCase(text: []const u8, suffix: []const u8) bool {
    if (text.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(text[text.len - suffix.len ..], suffix);
}

// ---------------------------------------------------------------------------
// Hooks: session start, session end, session_compact.
// ---------------------------------------------------------------------------

/// `maybeNotifyThresholdMigration` (`src/changelog/migration-notice.ts`): the
/// 0.5.2 notice nudges a config still carrying the pinned threshold. The
/// package's text is `src/hooks/before-compact.ts:48`.
pub const migration_notice = "blackhole: Use `/blackhole configure` to save your updated configuration.";

/// The legacy keys that make the notice fire (`src/core/unified-config.ts:700-760`).
pub fn configNeedsMigration(raw: []const u8) bool {
    return std.mem.indexOf(u8, raw, "\"compactAfterTokens\"") != null or
        std.mem.indexOf(u8, raw, "\"noAutoCompact\"") != null or
        std.mem.indexOf(u8, raw, "\"overrideDefaultCompaction\"") != null or
        std.mem.indexOf(u8, raw, "\"passive\"") != null;
}

/// `index.ts:50-56`'s `session_start` handler: load the config (scaffolding the
/// file when it is absent, `src/core/unified-config.ts:876-895`) and answer the
/// migration notice when the file still carries a legacy key. The notice is at
/// most twice per session (`src/hooks/before-compact.ts:34-51`).
pub fn sessionStart(alloc: Allocator, agent_dir: ?[]const u8) !?[]u8 {
    const agent = agent_dir orelse return null;
    const path = try configPathAlloc(alloc, agent);
    defer alloc.free(path);
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer iog.close(file);
    const raw = try iog.readFileAllocHandle(alloc, file, 4 * 1024 * 1024);
    defer alloc.free(raw);
    if (!configNeedsMigration(raw)) return null;
    return try alloc.dupe(u8, migration_notice);
}

/// `pi.on("session_shutdown")` (`src/om/consolidation.ts:426-430`): the
/// consolidation pass is aborted and the pending state stays on disk so the
/// next run resumes it (`src/om/pending.ts:56-70`). pz keeps the pending file;
/// the hook has no text.
pub fn sessionShutdown(alloc: Allocator, agent_dir: ?[]const u8, session_id: ?[]const u8) !void {
    const agent = agent_dir orelse return;
    const sid = session_id orelse return;
    const pending = (try readPending(alloc, agent, sid)) orelse return;
    defer pending.deinit(alloc);
    // Nothing is deleted: the file is what the package resumes from.
}

/// `session_compact`'s toast for a `/compact` the package did not own
/// (`src/hooks/before-compact.ts:799-815`): the stats line, or nothing.
pub fn sessionCompactText(alloc: Allocator, stats: ?Stats) !?[]u8 {
    const value = stats orelse return null;
    return try formatCompactionStats(alloc, value);
}
