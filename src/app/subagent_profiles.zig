//! Row P20, part C (`P20-C`): the provider catalog, the generated profiles and
//! the live probe of the owner's `pi-subagents` 0.73.1 package
//! (`src/profiles/profiles.js`).
//!
//! `/subagents-refresh-provider-models` builds `<provider>.models.json`: the
//! models the run's registry offers for one provider, each probed with a real
//! (tiny) prompt and classified by cost, quality and latency
//! (`refreshProviderModelCatalog`, `profiles.js:394-470`).
//! `/subagents-generate-profiles` picks three models out of that catalog for a
//! `<provider>.quota` and a `<provider>.quality` profile
//! (`generateProfilesForProvider`, `profiles.js:471-493`).
//! `/subagents-check-profile` probes the models a saved profile names
//! (`checkSubagentProfile`, `profiles.js:494-519`).
//!
//! The probe runs the run's own executable in print mode, the way the package
//! runs `pi -p --model <id> --no-tools 'Reply with exactly "OK".'` through
//! `pi.exec` (`probeModel`, `profiles.js:221-236`), so it reaches the provider
//! the run is configured for.
const std = @import("std");
const model_tags = @import("../core/model_tags.zig");
const builtin = @import("builtin");
const iog = @import("iog");
const paths = @import("subagent_paths.zig");
const pi_exec = @import("../core/tools/pi_exec.zig");
const pi_format = @import("../core/session/pi_format.zig");

const Allocator = std.mem.Allocator;
const Json = std.json.Value;

pub const Error = Allocator.Error;

/// `DEFAULT_PROVIDER_MODELS_MAX_AGE_DAYS` (`profiles.js:7`).
pub const default_max_age_days: u32 = 7;

/// `THINKING_LEVELS` (`src/shared/model-info.js:1`).
pub const thinking_levels = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };

// ---------------------------------------------------------------------------
// The registry
// ---------------------------------------------------------------------------

/// What a `thinkingLevelMap` says about one level.
pub const Level = enum { unset, unsupported, supported };

/// A model's prices, per million tokens. A field the registry does not state is
/// null.
pub const Cost = struct {
    input: ?f64 = null,
    output: ?f64 = null,
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
};

/// One model of the run's registry (Pi's `ctx.modelRegistry.getAvailable()`):
/// the models of the providers the run has a credential for.
pub const RegistryModel = struct {
    provider: []const u8,
    id: []const u8,
    name: ?[]const u8 = null,
    reasoning: ?bool = null,
    context_window: ?f64 = null,
    max_tokens: ?f64 = null,
    cost: ?Cost = null,
    /// The `thinkingLevelMap`, one entry per `thinking_levels`; null when the
    /// model has none.
    thinking_map: ?[7]Level = null,

    pub fn fullId(self: RegistryModel, a: Allocator) Error![]u8 {
        return std.fmt.allocPrint(a, "{s}/{s}", .{ self.provider, self.id });
    }
};

/// `getSupportedThinkingLevels` (`model-info.js:73-91`).
pub fn supportedThinkingLevels(a: Allocator, model: RegistryModel) Error![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(a);
    if (model.reasoning != null and model.reasoning.? == false) {
        try out.append(a, "off");
        return out.toOwnedSlice(a);
    }
    for (thinking_levels, 0..) |level, index| {
        if (model.thinking_map) |map| {
            switch (map[index]) {
                .unsupported => continue,
                .unset => if (std.mem.eql(u8, level, "xhigh") or std.mem.eql(u8, level, "max")) continue,
                .supported => {},
            }
        } else if (std.mem.eql(u8, level, "max")) continue;
        try out.append(a, level);
    }
    return out.toOwnedSlice(a);
}

pub const Suffix = struct { base: []const u8, suffix: []const u8 };

/// `splitKnownThinkingSuffix` (`model-info.js:48-60`): `:high` and the other
/// known levels split off; any other `:` stays in the model.
pub fn splitThinkingSuffix(model: []const u8) Suffix {
    const colon = std.mem.lastIndexOfScalar(u8, model, ':') orelse return .{ .base = model, .suffix = "" };
    const tail = model[colon + 1 ..];
    for (thinking_levels) |level| {
        if (std.mem.eql(u8, level, tail)) return .{ .base = model[0..colon], .suffix = model[colon..] };
    }
    return .{ .base = model, .suffix = "" };
}

/// `findModelInfo` (`model-info.js:62-72`): an exact `provider/id`, else the one
/// model with this id.
pub fn findModel(a: Allocator, model: []const u8, registry: []const RegistryModel) Error!?RegistryModel {
    if (model.len == 0 or registry.len == 0) return null;
    const base = splitThinkingSuffix(model).base;
    var by_id: ?RegistryModel = null;
    var id_matches: usize = 0;
    for (registry) |entry| {
        const full = try entry.fullId(a);
        defer a.free(full);
        if (std.mem.eql(u8, full, base)) return entry;
        if (std.mem.eql(u8, entry.id, base)) {
            by_id = entry;
            id_matches += 1;
        }
    }
    return if (id_matches == 1) by_id else null;
}

// ---------------------------------------------------------------------------
// The classification (`profiles.js:77-209`)
// ---------------------------------------------------------------------------

const Stats = struct { min: f64, max: f64 };

fn collectStats(values: []const ?f64) ?Stats {
    var out: ?Stats = null;
    for (values) |maybe| {
        const v = maybe orelse continue;
        if (!std.math.isFinite(v)) continue;
        if (out) |*stats| {
            stats.min = @min(stats.min, v);
            stats.max = @max(stats.max, v);
        } else out = .{ .min = v, .max = v };
    }
    return out;
}

fn normalize(value: ?f64, stats: ?Stats) ?f64 {
    const v = value orelse return null;
    const s = stats orelse return null;
    if (s.max <= s.min) return 0.5;
    return (v - s.min) / (s.max - s.min);
}

/// `combinedCost` (`profiles.js:103-110`): the sum of the finite prices.
fn combinedCost(cost: ?Cost) ?f64 {
    const c = cost orelse return null;
    var sum: f64 = 0;
    var any = false;
    for ([_]?f64{ c.input, c.output, c.cache_read, c.cache_write }) |maybe| {
        const v = maybe orelse continue;
        if (!std.math.isFinite(v)) continue;
        sum += v;
        any = true;
    }
    return if (any) sum else null;
}

/// JavaScript's `Math.round`: half rounds up.
fn jsRound(x: f64) f64 {
    return @floor(x + 0.5);
}

/// `extractVersionScore` (`profiles.js:77-82`): the largest number in the id.
fn versionScore(id: []const u8) f64 {
    var best: f64 = 0;
    var found = false;
    var i: usize = 0;
    while (i < id.len) {
        if (!std.ascii.isDigit(id[i])) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < id.len and std.ascii.isDigit(id[j])) j += 1;
        // `(\d+(?:\.\d+)?)`: a fraction only when digits follow the dot.
        if (j + 1 < id.len and id[j] == '.' and std.ascii.isDigit(id[j + 1])) {
            j += 1;
            while (j < id.len and std.ascii.isDigit(id[j])) j += 1;
        }
        const n = std.fmt.parseFloat(f64, id[i..j]) catch 0;
        if (!found or n > best) best = n;
        found = true;
        i = j;
    }
    return if (found) best else 0;
}

const Tokens = struct {
    items: std.ArrayListUnmanaged([]const u8) = .empty,

    fn has(self: Tokens, word: []const u8) bool {
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item, word)) return true;
        }
        return false;
    }

    fn hasAny(self: Tokens, words: []const []const u8) bool {
        for (words) |word| {
            if (self.has(word)) return true;
        }
        return false;
    }
};

/// `modelNameTokens` (`profiles.js:83-90`): lower-cased, split between letters
/// and digits, then on everything that is no letter, digit or dot.
fn nameTokens(a: Allocator, name: []const u8) Error!Tokens {
    var spaced: std.ArrayListUnmanaged(u8) = .empty;
    defer spaced.deinit(a);
    var prev: u8 = 0;
    for (name) |raw| {
        const c = std.ascii.toLower(raw);
        if (prev != 0 and ((std.ascii.isAlphabetic(prev) and std.ascii.isDigit(c)) or (std.ascii.isDigit(prev) and std.ascii.isAlphabetic(c)))) {
            try spaced.append(a, ' ');
        }
        try spaced.append(a, c);
        prev = c;
    }
    var tokens = Tokens{};
    var start: ?usize = null;
    for (spaced.items, 0..) |c, index| {
        const keep = std.ascii.isAlphanumeric(c) or c == '.';
        if (keep) {
            if (start == null) start = index;
        } else if (start) |s| {
            try tokens.items.append(a, try a.dupe(u8, spaced.items[s..index]));
            start = null;
        }
    }
    if (start) |s| try tokens.items.append(a, try a.dupe(u8, spaced.items[s..]));
    return tokens;
}

/// `inferProfileBand` (`profiles.js:91-102`).
fn profileBand(tokens: Tokens) u8 {
    if (tokens.hasAny(&.{ "spark", "flash", "nano", "tiny", "instant" })) return 0;
    if (tokens.hasAny(&.{ "mini", "haiku", "small" })) return 1;
    if (tokens.hasAny(&.{ "opus", "max", "ultra", "pro" })) return 4;
    if (tokens.hasAny(&.{ "sonnet", "turbo", "plus" })) return 3;
    return 2;
}

/// What the classification reads of one model.
pub const ClassifyInput = struct {
    id: []const u8,
    name: ?[]const u8 = null,
    reasoning: ?bool = null,
    context_window: ?f64 = null,
    max_tokens: ?f64 = null,
    cost: ?Cost = null,
};

/// The statistics a classification normalizes against
/// (`buildClassificationContext`, `profiles.js:124-130`).
pub const ClassifyContext = struct {
    cost: ?Stats,
    context_window: ?Stats,
    max_tokens: ?Stats,
};

pub fn classificationContext(a: Allocator, inputs: []const ClassifyInput) Error!ClassifyContext {
    var costs = try a.alloc(?f64, inputs.len);
    defer a.free(costs);
    var windows = try a.alloc(?f64, inputs.len);
    defer a.free(windows);
    var maxes = try a.alloc(?f64, inputs.len);
    defer a.free(maxes);
    for (inputs, 0..) |input, index| {
        costs[index] = combinedCost(input.cost);
        windows[index] = input.context_window;
        maxes[index] = input.max_tokens;
    }
    return .{ .cost = collectStats(costs), .context_window = collectStats(windows), .max_tokens = collectStats(maxes) };
}

pub const Classification = struct {
    profile_rank: i64,
    cost_tier: []const u8,
    quality_tier: []const u8,
    latency_tier: []const u8,
    role_tier: []const u8,
    agents: []const []const u8,
    official_metadata: bool,
};

fn clamp01(x: f64) f64 {
    return @max(0, @min(1, x));
}

/// `classifyModel` (`profiles.js:159-209`).
pub fn classify(a: Allocator, input: ClassifyInput, context: ClassifyContext) Error!Classification {
    const trimmed_name = if (input.name) |n| std.mem.trim(u8, n, " \t\r\n") else "";
    const model_name = if (trimmed_name.len != 0) trimmed_name else input.id;
    const tokens = try nameTokens(a, model_name);
    const band = profileBand(tokens);
    const version = versionScore(input.id);
    const cost_norm = normalize(combinedCost(input.cost), context.cost);
    const context_norm = normalize(input.context_window, context.context_window);
    const max_tokens_norm = normalize(input.max_tokens, context.max_tokens);
    const official = cost_norm != null or context_norm != null or max_tokens_norm != null;

    var signals: [5]f64 = undefined;
    var count: usize = 0;
    signals[count] = @as(f64, @floatFromInt(band)) / 4;
    count += 1;
    if (context_norm) |v| {
        signals[count] = v;
        count += 1;
    }
    if (max_tokens_norm) |v| {
        signals[count] = v;
        count += 1;
    }
    if (input.reasoning) |r| {
        signals[count] = if (r) 1 else 0;
        count += 1;
    }
    const fast = tokens.hasAny(&.{ "highspeed", "flash", "instant", "turbo" });
    const slow = tokens.hasAny(&.{ "pro", "ultra", "opus", "max" });
    var sum: f64 = 0;
    for (signals[0..count]) |v| sum += v;
    var quality = sum / @as(f64, @floatFromInt(count));
    if (fast) quality -= 0.2;
    quality = clamp01(quality);

    const cost_tier: []const u8 = if (cost_norm) |rank|
        (if (rank <= 0.33) "cheap" else if (rank <= 0.66) "medium" else "expensive")
    else if (band == 0) "cheap" else if (band >= 3) "expensive" else "medium";
    const quality_tier: []const u8 = if (quality <= 0.33) "weak" else if (quality <= 0.66) "medium" else "strong";
    const latency_tier: []const u8 = if (fast) "fast" else if (slow) "slow" else if (cost_norm) |rank|
        (if (rank <= 0.33) "fast" else if (rank <= 0.66) "medium" else "slow")
    else if (band <= 1) "fast" else if (band >= 3) "slow" else "medium";
    const role_tier: []const u8 = if (std.mem.eql(u8, quality_tier, "strong"))
        "strong"
    else if (std.mem.eql(u8, quality_tier, "medium"))
        (if (std.mem.eql(u8, cost_tier, "cheap")) "cheap" else "medium")
    else
        "cheap";
    const agents: []const []const u8 = if (std.mem.eql(u8, role_tier, "cheap"))
        &.{ "scout", "delegate" }
    else if (std.mem.eql(u8, role_tier, "medium"))
        &.{ "researcher", "reviewer" }
    else
        &.{ "worker", "reviewer", "oracle" };
    const penalty: f64 = if (fast) 125 else 0;
    const rank = jsRound((quality * 100) * 10) + jsRound(version * 25) - penalty;
    return .{
        .profile_rank = @intFromFloat(rank),
        .cost_tier = cost_tier,
        .quality_tier = quality_tier,
        .latency_tier = latency_tier,
        .role_tier = role_tier,
        .agents = agents,
        .official_metadata = official,
    };
}

// ---------------------------------------------------------------------------
// The probe (`profiles.js:210-236`)
// ---------------------------------------------------------------------------

/// What a probe found.
pub const Probe = struct {
    status: []const u8,
    message: ?[]const u8 = null,
};

/// The prompt every probe sends (`profiles.js:225`).
pub const probe_prompt = "Reply with exactly \"OK\".";

/// How long a probe may take (`profiles.js:228`).
pub const probe_timeout_ms: u64 = 45_000;

/// How a probe runs the executable. The defaults are the product's: the
/// executable the run is, in the run's own environment.
pub const ProbeSpec = struct {
    /// The executable that answers the probe; null is this process's own
    /// executable (`PI_SUBAGENT_PI_BINARY` names another).
    exe: ?[]const u8 = null,
    /// Environment variables the probe's process gets on top of the run's own.
    env: []const paths.EnvVar = &.{},
    timeout_ms: u64 = probe_timeout_ms,
    lock: *const model_tags.Lock = &model_tags.process,
};

fn containsAny(text: []const u8, words: []const []const u8) bool {
    for (words) |word| {
        if (std.ascii.findIgnoreCase(text, word) != null) return true;
    }
    return false;
}

/// `resolveProbeStatus` (`profiles.js:210-220`).
pub fn probeStatus(text: []const u8, timed_out: bool) []const u8 {
    if (timed_out) return "timeout";
    if (text.len == 0) return "error";
    if (containsAny(text, &.{ "unauthorised", "unauthorized", "forbidden", "api key", "auth", "billing", "credit", "quota" })) return "auth";
    if (containsAny(text, &.{ "not found", "unknown model", "model unavailable", "model disabled", "unsupported model", "unavailable" })) return "unavailable";
    return "error";
}

pub const ExecResult = struct {
    /// The exit code; null when the process was killed by a signal.
    code: ?i32,
    stdout: []u8,
    stderr: []u8,
    killed: bool,
};

extern "kernel32" fn TerminateProcess(process: std.os.windows.HANDLE, exit_code: u32) callconv(.winapi) std.os.windows.BOOL;

const WaitCtx = struct {
    child: std.process.Child,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    term: ?std.process.Child.Term = null,

    fn run(self: *WaitCtx) void {
        if (self.child.wait(iog.get())) |term| {
            self.term = term;
        } else |_| {}
        self.done.store(true, .release);
    }
};

var exec_counter: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

/// `pi.exec(command, args, { cwd, timeout })`: runs the command, collects both
/// streams, and kills it when it runs past the timeout.
pub fn execCapture(a: Allocator, argv: []const []const u8, cwd: []const u8, overlay: []const paths.EnvVar, timeout_ms: u64) Error!ExecResult {
    const tmp = try pi_exec.tempDir(a);
    const stamp = iog.unixMilli();
    const n = exec_counter.fetchAdd(1, .monotonic);
    const out_path = try std.fmt.allocPrint(a, "{s}{c}pi-subagents-probe-{d}-{d}.out", .{ tmp, std.fs.path.sep, stamp, n });
    const err_path = try std.fmt.allocPrint(a, "{s}{c}pi-subagents-probe-{d}-{d}.err", .{ tmp, std.fs.path.sep, stamp, n });
    const failed = ExecResult{ .code = 1, .stdout = &.{}, .stderr = &.{}, .killed = false };
    const out_file = iog.createFileAbsolute(out_path, .{ .truncate = true }) catch return failed;
    const err_file = iog.createFileAbsolute(err_path, .{ .truncate = true }) catch {
        iog.close(out_file);
        return failed;
    };
    defer {
        std.Io.Dir.deleteFileAbsolute(iog.get(), out_path) catch {};
        std.Io.Dir.deleteFileAbsolute(iog.get(), err_path) catch {};
    }
    var env = iog.environMap(a) catch return error.OutOfMemory;
    defer env.deinit();
    for (overlay) |entry| {
        if (entry.value) |value| {
            env.put(entry.name, value) catch return error.OutOfMemory;
        } else _ = env.swapRemove(entry.name);
    }
    var opts: std.process.SpawnOptions = .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
    };
    if (builtin.os.tag != .windows and builtin.os.tag != .wasi) opts.pgid = 0;
    const child = std.process.spawn(iog.get(), opts) catch |err| {
        iog.close(out_file);
        iog.close(err_file);
        const message = try std.fmt.allocPrint(a, "spawn {s} {s}", .{ argv[0], @errorName(err) });
        return .{ .code = 1, .stdout = &.{}, .stderr = message, .killed = false };
    };
    iog.close(out_file);
    iog.close(err_file);

    var ctx = WaitCtx{ .child = child };
    const thread = std.Thread.spawn(.{}, WaitCtx.run, .{&ctx}) catch return failed;
    const deadline = iog.unixMilli() + @as(i64, @intCast(timeout_ms));
    var killed = false;
    while (!ctx.done.load(.acquire)) {
        if (!killed and iog.unixMilli() >= deadline) {
            killed = true;
            if (ctx.child.id) |id| {
                if (builtin.os.tag == .windows) {
                    _ = TerminateProcess(id, 1);
                } else {
                    _ = std.posix.kill(-id, std.posix.SIG.KILL) catch {};
                }
            }
        }
        iog.sleepNs(10 * std.time.ns_per_ms) catch {};
    }
    thread.join();
    // A probe this function killed has no exit code of its own, on Windows
    // too: `TerminateProcess` makes it exit with the code pz hands it, which
    // is pz's, not the probe's.
    var code: ?i32 = null;
    if (!killed) {
        if (ctx.term) |term| switch (term) {
            .exited => |value| code = value,
            else => {},
        };
    }
    const out_text = readAll(a, out_path);
    const err_text = readAll(a, err_path);
    return .{ .code = code, .stdout = out_text, .stderr = err_text, .killed = killed };
}

fn readAll(a: Allocator, path: []const u8) []u8 {
    const file = iog.openFileAbsolute(path, .{ .mode = .read_only }) catch return &.{};
    defer iog.close(file);
    return iog.readFileAllocHandle(a, file, 1024 * 1024) catch &.{};
}

/// The executable a probe runs (`getPiSpawnCommand`, `pi-spawn.js:213-233`):
/// the one `PI_SUBAGENT_PI_BINARY` names, else this process's own.
fn probeExecutable(a: Allocator, env: paths.Env, spec: ProbeSpec) Error!?[]const u8 {
    if (spec.exe) |exe| return exe;
    if (try env.getTrimmed(a, "PI_SUBAGENT_PI_BINARY")) |named| return named;
    return iog.selfExePathAlloc(a) catch null;
}

/// The first line of a message (`message.split(/\r?\n/, 1)[0]`).
pub fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, text, "\r\n") orelse text.len;
    return text[0..end];
}

/// `probeModel` (`profiles.js:221-236`): one tiny prompt to the model, and what
/// came back.
pub fn probeModel(a: Allocator, env: paths.Env, spec: ProbeSpec, full_id: []const u8) Error!Probe {
    const exe = (try probeExecutable(a, env, spec)) orelse
        return .{ .status = "skipped", .message = "The pz executable could not be resolved." };
    const probe = [_][]const u8{ exe, "-p", "--model", full_id, "--no-tools", probe_prompt, "--private" };
    // In a private session the probe is one as well.
    const argv = probe[0 .. probe.len - @intFromBool(!spec.lock.isOn())];
    const tmp = try pi_exec.tempDir(a);
    const result = try execCapture(a, argv, tmp, spec.env, spec.timeout_ms);
    const stdout = std.mem.trim(u8, result.stdout, " \t\r\n");
    const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
    var combined: std.ArrayListUnmanaged(u8) = .empty;
    if (stderr.len != 0) try combined.appendSlice(a, stderr);
    if (stdout.len != 0) {
        if (combined.items.len != 0) try combined.append(a, '\n');
        try combined.appendSlice(a, stdout);
    }
    const text = std.mem.trim(u8, combined.items, " \t\r\n");
    if (result.code != null and result.code.? == 0) {
        return .{ .status = "ok", .message = if (stdout.len != 0) stdout else "Probe succeeded." };
    }
    const message: []const u8 = if (text.len != 0) text else if (result.code) |code|
        try std.fmt.allocPrint(a, "Probe exited with code {d}.", .{code})
    else
        "Probe exited with code unknown.";
    return .{ .status = probeStatus(text, result.killed), .message = message };
}

// ---------------------------------------------------------------------------
// The catalog
// ---------------------------------------------------------------------------

/// The profiles directory of an agent directory (`getSubagentProfilesRootDir`,
/// `profiles.js:318-320`).
pub fn profilesRoot(a: Allocator, agent_dir: []const u8) Error![]u8 {
    return std.fs.path.join(a, &.{ agent_dir, "profiles", "pi-subagents" });
}

/// `getProviderModelsPath` (`profiles.js:337-339`).
pub fn catalogPath(a: Allocator, agent_dir: []const u8, provider: []const u8) Error![]u8 {
    const root = try profilesRoot(a, agent_dir);
    const name = try std.fmt.allocPrint(a, "{s}.models.json", .{provider});
    return std.fs.path.join(a, &.{ root, "providers", name });
}

fn putStr(a: Allocator, map: *std.json.ObjectMap, key: []const u8, value: []const u8) Error!void {
    try map.put(a, key, .{ .string = value });
}

fn putNum(a: Allocator, map: *std.json.ObjectMap, key: []const u8, value: f64) Error!void {
    try map.put(a, key, .{ .float = value });
}

fn stringArray(a: Allocator, items: []const []const u8) Error!Json {
    var arr = std.json.Array.init(a);
    for (items) |item| try arr.append(.{ .string = item });
    return .{ .array = arr };
}

/// `isProviderModelCatalogStale` (`profiles.js:387-393`).
pub fn catalogIsStale(refreshed_at: ?[]const u8, max_age_days: u32, now_ms: i64) bool {
    const text = refreshed_at orelse return true;
    const at = pi_format.isoToUnixMs(text) orelse return true;
    const max_age_ms: i64 = @as(i64, max_age_days) * 24 * 60 * 60 * 1000;
    return now_ms - at > max_age_ms;
}

fn objectOf(value: ?Json) ?std.json.ObjectMap {
    const v = value orelse return null;
    return if (v == .object) v.object else null;
}

fn stringOf(value: ?Json) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn numberOf(value: ?Json) ?f64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

/// A catalog on disk: the JSON object and where it came from.
pub const Catalog = struct {
    path: []const u8,
    value: Json,
    reused: bool,

    pub fn models(self: Catalog) []const Json {
        const arr = self.value.object.get("models") orelse return &.{};
        return if (arr == .array) arr.array.items else &.{};
    }

    pub fn refreshedAt(self: Catalog) []const u8 {
        return stringOf(self.value.object.get("refreshedAt")) orelse "";
    }
};

pub const RefreshResult = union(enum) {
    ok: struct { catalog: Catalog, heuristic_fallback_count: usize },
    err: []u8,
};

/// `modelUsesHeuristicClassification` (`profiles.js:304-307`).
fn usesHeuristic(model: Json) bool {
    const derived = objectOf(objectOf(model).?.get("derived")) orelse return false;
    const sources = derived.get("classificationSources") orelse return false;
    if (sources != .array) return false;
    var heuristic = false;
    var official = false;
    for (sources.array.items) |item| {
        if (stringOf(item)) |name| {
            if (std.mem.eql(u8, name, "heuristic-name")) heuristic = true;
            if (std.mem.eql(u8, name, "official-metadata")) official = true;
        }
    }
    return heuristic and !official;
}

/// `countHeuristicFallbackModels` (`profiles.js:311-313`).
pub fn heuristicFallbackCount(catalog: Catalog) usize {
    var n: usize = 0;
    for (catalog.models()) |model| {
        if (model == .object and usesHeuristic(model)) n += 1;
    }
    return n;
}

/// `fullId.localeCompare`: ICU's root collation for the characters a model id
/// holds. Punctuation sorts before digits and digits before letters, letters
/// compare without regard to case, and a lower-case letter sorts before its
/// upper-case twin when nothing else differs.
fn collationWeight(c: u8) u16 {
    const punctuation = " _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$";
    if (std.mem.indexOfScalar(u8, punctuation, c)) |index| return @intCast(1 + index);
    if (std.ascii.isDigit(c)) return 100 + (c - '0');
    if (std.ascii.isAlphabetic(c)) return 200 + (std.ascii.toLower(c) - 'a');
    return 300 + @as(u16, c);
}

pub fn localeCompare(left: []const u8, right: []const u8) std.math.Order {
    const common = @min(left.len, right.len);
    for (0..common) |index| {
        const lw = collationWeight(left[index]);
        const rw = collationWeight(right[index]);
        if (lw != rw) return std.math.order(lw, rw);
    }
    if (left.len != right.len) return std.math.order(left.len, right.len);
    for (0..common) |index| {
        if (left[index] == right[index]) continue;
        // The same letter in a different case: lower case first.
        return if (std.ascii.isLower(left[index])) .lt else .gt;
    }
    return .eq;
}

const Built = struct {
    full_id: []const u8,
    rank: i64,
    value: Json,
};

fn builtLess(_: void, left: Built, right: Built) bool {
    if (left.rank != right.rank) return left.rank < right.rank;
    return localeCompare(left.full_id, right.full_id) == .lt;
}

/// `refreshProviderModelCatalog` (`profiles.js:394-470`).
pub fn refresh(
    a: Allocator,
    agent_dir: []const u8,
    registry: []const RegistryModel,
    env: paths.Env,
    spec: ProbeSpec,
    provider: []const u8,
    force: bool,
    probe: bool,
) Error!RefreshResult {
    const file_path = try catalogPath(a, agent_dir, provider);
    const now = iog.unixMilli();
    if (!force) {
        if (readCatalog(a, file_path)) |existing| {
            if (!catalogIsStale(stringOf(existing.object.get("refreshedAt")), default_max_age_days, now)) {
                const catalog = Catalog{ .path = file_path, .value = existing, .reused = true };
                return .{ .ok = .{ .catalog = catalog, .heuristic_fallback_count = heuristicFallbackCount(catalog) } };
            }
        }
    }
    var available: std.ArrayListUnmanaged(RegistryModel) = .empty;
    for (registry) |model| {
        if (std.mem.eql(u8, model.provider, provider)) try available.append(a, model);
    }
    if (available.items.len == 0) {
        return .{ .err = try std.fmt.allocPrint(a, "No models found in the current registry for provider '{s}'.", .{provider}) };
    }
    const inputs = try a.alloc(ClassifyInput, available.items.len);
    for (available.items, 0..) |model, index| {
        inputs[index] = .{ .id = model.id, .name = model.name, .reasoning = model.reasoning, .context_window = model.context_window, .max_tokens = model.max_tokens, .cost = model.cost };
    }
    // Every probe runs before the first classification, as the package's does
    // (`profiles.js:408-416`).
    const probes = try a.alloc(Probe, available.items.len);
    const checked = try a.alloc([24]u8, available.items.len);
    for (available.items, 0..) |model, index| {
        const full = try model.fullId(a);
        probes[index] = if (probe) try probeModel(a, env, spec, full) else Probe{ .status = "skipped", .message = "Live probing disabled." };
        checked[index] = pi_format.isoFromUnixMs(iog.unixMilli());
    }
    const context = try classificationContext(a, inputs);
    const built = try a.alloc(Built, available.items.len);
    for (available.items, 0..) |model, index| {
        const classification = try classify(a, inputs[index], context);
        const full = try model.fullId(a);
        var entry: std.json.ObjectMap = .empty;
        try putStr(a, &entry, "id", model.id);
        try putStr(a, &entry, "fullId", full);
        var observed: std.json.ObjectMap = .empty;
        try observed.put(a, "availableInRegistry", .{ .bool = true });
        if (model.name) |name| try putStr(a, &observed, "name", name);
        if (model.reasoning) |reasoning| try observed.put(a, "reasoning", .{ .bool = reasoning });
        try observed.put(a, "thinkingLevels", try stringArray(a, try supportedThinkingLevels(a, model)));
        if (model.context_window) |value| try putNum(a, &observed, "contextWindow", value);
        if (model.max_tokens) |value| try putNum(a, &observed, "maxTokens", value);
        if (model.cost) |cost| {
            var cost_map: std.json.ObjectMap = .empty;
            if (cost.input) |v| try putNum(a, &cost_map, "input", v);
            if (cost.output) |v| try putNum(a, &cost_map, "output", v);
            if (cost.cache_read) |v| try putNum(a, &cost_map, "cacheRead", v);
            if (cost.cache_write) |v| try putNum(a, &cost_map, "cacheWrite", v);
            try observed.put(a, "cost", .{ .object = cost_map });
        }
        var probe_map: std.json.ObjectMap = .empty;
        try putStr(a, &probe_map, "status", probes[index].status);
        try putStr(a, &probe_map, "checkedAt", try a.dupe(u8, &checked[index]));
        if (probes[index].message) |message| {
            if (message.len != 0) try putStr(a, &probe_map, "message", message);
        }
        try observed.put(a, "probe", .{ .object = probe_map });
        try entry.put(a, "observed", .{ .object = observed });
        var derived: std.json.ObjectMap = .empty;
        try derived.put(a, "profileRank", .{ .integer = classification.profile_rank });
        try putStr(a, &derived, "costTier", classification.cost_tier);
        try putStr(a, &derived, "qualityTier", classification.quality_tier);
        try putStr(a, &derived, "latencyTier", classification.latency_tier);
        try putStr(a, &derived, "recommendedRoleTier", classification.role_tier);
        try derived.put(a, "recommendedAgents", try stringArray(a, classification.agents));
        const sources: []const []const u8 = if (classification.official_metadata) &.{ "official-metadata", "heuristic-name" } else &.{"heuristic-name"};
        try derived.put(a, "classificationSources", try stringArray(a, sources));
        try entry.put(a, "derived", .{ .object = derived });
        const warnings: []const []const u8 = if (!classification.official_metadata) &.{"Classification fell back to name heuristics."} else &.{};
        try entry.put(a, "warnings", try stringArray(a, warnings));
        try entry.put(a, "notes", try stringArray(a, &.{}));
        built[index] = .{ .full_id = full, .rank = classification.profile_rank, .value = .{ .object = entry } };
    }
    std.mem.sort(Built, built, {}, builtLess);
    var models = std.json.Array.init(a);
    for (built) |item| try models.append(item.value);
    var root: std.json.ObjectMap = .empty;
    try putStr(a, &root, "provider", provider);
    try putStr(a, &root, "refreshedAt", try a.dupe(u8, &pi_format.isoFromUnixMs(iog.unixMilli())));
    try root.put(a, "maxAgeDays", .{ .integer = default_max_age_days });
    const sources: []const []const u8 = if (probe) &.{ "runtime-registry", "live-probe", "heuristic-classifier" } else &.{ "runtime-registry", "heuristic-classifier" };
    try root.put(a, "sources", try stringArray(a, sources));
    try root.put(a, "models", .{ .array = models });
    const value = Json{ .object = root };
    writeJson(a, file_path, value) catch |err|
        return .{ .err = try std.fmt.allocPrint(a, "Could not write {s}: {s}", .{ file_path, @errorName(err) }) };
    const catalog = Catalog{ .path = file_path, .value = value, .reused = false };
    return .{ .ok = .{ .catalog = catalog, .heuristic_fallback_count = heuristicFallbackCount(catalog) } };
}

fn readCatalog(a: Allocator, path: []const u8) ?Json {
    const file = iog.openFileAbsolute(path, .{ .mode = .read_only }) catch return null;
    defer iog.close(file);
    const bytes = iog.readFileAllocHandle(a, file, 64 * 1024 * 1024) catch return null;
    const parsed = std.json.parseFromSlice(Json, a, bytes, .{ .allocate = .alloc_always }) catch return null;
    if (parsed.value != .object) return null;
    return parsed.value;
}

/// `writeJsonFile` (`profiles.js:16-19`): the directory first, then the value
/// as `JSON.stringify(value, null, 2)` and a newline.
pub fn writeJson(a: Allocator, path: []const u8, value: Json) !void {
    const cost_mod = @import("subagent_cost.zig");
    const bytes = try cost_mod.jsonStringify(a, value, 2);
    defer a.free(bytes);
    if (std.fs.path.dirname(path)) |dir| iog.makePath(std.Io.Dir.cwd(), dir) catch {};
    const file = try iog.createFileAbsolute(path, .{ .truncate = true });
    defer iog.close(file);
    try iog.fileWriteAll(file, bytes);
}

// ---------------------------------------------------------------------------
// The generated profiles
// ---------------------------------------------------------------------------

/// What `generateProfilesForProvider` returns.
pub const Generated = struct {
    catalog_path: []const u8,
    quota_path: []const u8,
    quality_path: []const u8,
    quota: Tiers,
    quality: Tiers,
    heuristic_fallback_count: usize,
    selected_heuristic_fallback_count: usize,
};

pub const Tiers = struct { cheap: []const u8, medium: []const u8, strong: []const u8 };

pub const GenerateResult = union(enum) { ok: Generated, err: []u8 };

/// One usable model of a catalog, with the fields the selection reads.
const Candidate = struct {
    full_id: []const u8,
    cost: ?f64,
    rank: f64,
    reasoning: bool,
    context_window: f64,
    max_tokens: f64,
    heuristic_only: bool,
};

/// `dominatesModel` (`profiles.js:263-283`): `a` costs no more, ranks no lower
/// and is no smaller than `b`, and is better in at least one of them.
fn dominates(x: Candidate, y: Candidate) bool {
    const cx = x.cost orelse return false;
    const cy = y.cost orelse return false;
    if (cx > cy) return false;
    if (x.rank < y.rank) return false;
    if ((if (x.reasoning) @as(u8, 1) else 0) < (if (y.reasoning) @as(u8, 1) else 0)) return false;
    if (x.context_window < y.context_window) return false;
    if (x.max_tokens < y.max_tokens) return false;
    return cx < cy or x.rank > y.rank or (x.reasoning and !y.reasoning) or x.context_window > y.context_window or x.max_tokens > y.max_tokens;
}

/// `roundIndex` (`profiles.js:237-241`).
fn roundIndex(count: usize, position: f64) usize {
    if (count <= 1) return 0;
    const top: f64 = @floatFromInt(count - 1);
    const raw = jsRound(top * position);
    return @intFromFloat(@max(0, @min(top, raw)));
}

/// `pickTierModels` (`profiles.js:247-259`): `quota` picks from the lower
/// ranks and leaves the strongest model out, `quality` from the upper ranks.
fn pickTiers(models: []const Candidate, quota: bool) Tiers {
    const pool = if (quota and models.len > 1) models[0 .. models.len - 1] else models;
    const cheap: f64 = if (quota) 0 else 1.0 / 3.0;
    const medium: f64 = if (quota) 1.0 / 3.0 else 2.0 / 3.0;
    const strong: f64 = if (quota) 2.0 / 3.0 else 1;
    return .{
        .cheap = pool[roundIndex(pool.len, cheap)].full_id,
        .medium = pool[roundIndex(pool.len, medium)].full_id,
        .strong = pool[roundIndex(pool.len, strong)].full_id,
    };
}

fn profileFile(a: Allocator, tiers: Tiers) Error!Json {
    var overrides: std.json.ObjectMap = .empty;
    const rows = [_]struct { agent: []const u8, model: []const u8 }{
        .{ .agent = "scout", .model = tiers.cheap },
        .{ .agent = "delegate", .model = tiers.cheap },
        .{ .agent = "researcher", .model = tiers.medium },
        .{ .agent = "worker", .model = tiers.strong },
        .{ .agent = "reviewer", .model = tiers.strong },
        .{ .agent = "oracle", .model = tiers.strong },
    };
    for (rows) |row| {
        var one: std.json.ObjectMap = .empty;
        try putStr(a, &one, "model", row.model);
        try overrides.put(a, row.agent, .{ .object = one });
    }
    var subagents: std.json.ObjectMap = .empty;
    try subagents.put(a, "agentOverrides", .{ .object = overrides });
    var root: std.json.ObjectMap = .empty;
    try root.put(a, "subagents", .{ .object = subagents });
    return .{ .object = root };
}

/// `generateProfilesForProvider` (`profiles.js:471-493`).
pub fn generate(
    a: Allocator,
    agent_dir: []const u8,
    registry: []const RegistryModel,
    env: paths.Env,
    spec: ProbeSpec,
    provider: []const u8,
) Error!GenerateResult {
    const refreshed = try refresh(a, agent_dir, registry, env, spec, provider, false, true);
    const done = switch (refreshed) {
        .err => |message| return .{ .err = message },
        .ok => |value| value,
    };
    var usable: std.ArrayListUnmanaged(Candidate) = .empty;
    for (done.catalog.models()) |model_value| {
        const model = objectOf(model_value) orelse return malformed(a, done.catalog.path);
        const observed = objectOf(model.get("observed")) orelse return malformed(a, done.catalog.path);
        const derived = objectOf(model.get("derived")) orelse return malformed(a, done.catalog.path);
        const probe = objectOf(observed.get("probe")) orelse return malformed(a, done.catalog.path);
        const status = stringOf(probe.get("status")) orelse return malformed(a, done.catalog.path);
        const available = observed.get("availableInRegistry") orelse return malformed(a, done.catalog.path);
        if (available != .bool or !available.bool) continue;
        if (std.mem.eql(u8, status, "unavailable") or std.mem.eql(u8, status, "auth") or
            std.mem.eql(u8, status, "timeout") or std.mem.eql(u8, status, "error")) continue;
        var cost: ?Cost = null;
        if (objectOf(observed.get("cost"))) |cost_map| {
            cost = .{ .input = numberOf(cost_map.get("input")), .output = numberOf(cost_map.get("output")), .cache_read = numberOf(cost_map.get("cacheRead")), .cache_write = numberOf(cost_map.get("cacheWrite")) };
        }
        const reasoning = observed.get("reasoning");
        try usable.append(a, .{
            .full_id = stringOf(model.get("fullId")) orelse return malformed(a, done.catalog.path),
            .cost = combinedCost(cost),
            .rank = numberOf(derived.get("profileRank")) orelse return malformed(a, done.catalog.path),
            .reasoning = reasoning != null and reasoning.? == .bool and reasoning.?.bool,
            .context_window = numberOf(observed.get("contextWindow")) orelse 0,
            .max_tokens = numberOf(observed.get("maxTokens")) orelse 0,
            .heuristic_only = usesHeuristic(model_value),
        });
    }
    var kept: std.ArrayListUnmanaged(Candidate) = .empty;
    for (usable.items, 0..) |candidate, index| {
        var dominated = false;
        for (usable.items, 0..) |other, other_index| {
            if (other_index != index and dominates(other, candidate)) {
                dominated = true;
                break;
            }
        }
        if (!dominated) try kept.append(a, candidate);
    }
    if (kept.items.len == 0) {
        return .{ .err = try std.fmt.allocPrint(a, "Provider '{s}' has no usable models after filtering.", .{provider}) };
    }
    const quota = pickTiers(kept.items, true);
    const quality = pickTiers(kept.items, false);
    const root = try profilesRoot(a, agent_dir);
    const quota_name = try std.fmt.allocPrint(a, "{s}.quota.json", .{provider});
    const quality_name = try std.fmt.allocPrint(a, "{s}.quality.json", .{provider});
    const quota_path = try std.fs.path.join(a, &.{ root, quota_name });
    const quality_path = try std.fs.path.join(a, &.{ root, quality_name });
    writeJson(a, quota_path, try profileFile(a, quota)) catch |err|
        return .{ .err = try std.fmt.allocPrint(a, "Could not write {s}: {s}", .{ quota_path, @errorName(err) }) };
    writeJson(a, quality_path, try profileFile(a, quality)) catch |err|
        return .{ .err = try std.fmt.allocPrint(a, "Could not write {s}: {s}", .{ quality_path, @errorName(err) }) };
    var selected: usize = 0;
    for (kept.items) |candidate| {
        if (!candidate.heuristic_only) continue;
        const picked = for ([_][]const u8{ quota.cheap, quota.medium, quota.strong, quality.cheap, quality.medium, quality.strong }) |id| {
            if (std.mem.eql(u8, id, candidate.full_id)) break true;
        } else false;
        if (picked) selected += 1;
    }
    return .{ .ok = .{
        .catalog_path = done.catalog.path,
        .quota_path = quota_path,
        .quality_path = quality_path,
        .quota = quota,
        .quality = quality,
        .heuristic_fallback_count = done.heuristic_fallback_count,
        .selected_heuristic_fallback_count = selected,
    } };
}

fn malformed(a: Allocator, path: []const u8) Error!GenerateResult {
    return .{ .err = try std.fmt.allocPrint(a, "Provider model catalog '{s}' is malformed; refresh it with --force.", .{path}) };
}

// ---------------------------------------------------------------------------
// The profile check
// ---------------------------------------------------------------------------

/// One line of `checkSubagentProfile`'s result (`profiles.js:511-516`).
pub const CheckRow = struct {
    agent: []const u8,
    model: []const u8,
    in_registry: bool,
    probe: Probe,
};

/// An override that names a model: the agent and the model, trimmed.
pub const Entry = struct { agent: []const u8, model: []const u8 };

/// `checkSubagentProfile` (`profiles.js:494-519`) for the overrides that name a
/// model, in the profile's order. A model named twice is probed once.
pub fn check(
    a: Allocator,
    env: paths.Env,
    spec: ProbeSpec,
    registry: []const RegistryModel,
    entries: []const Entry,
) Error![]CheckRow {
    var rows: std.ArrayListUnmanaged(CheckRow) = .empty;
    var cache: std.StringHashMapUnmanaged(Probe) = .empty;
    for (entries) |entry| {
        const found = try findModel(a, entry.model, registry);
        const suffix = splitThinkingSuffix(entry.model).suffix;
        const probe_id = if (found) |model| blk: {
            const full = try model.fullId(a);
            break :blk try std.fmt.allocPrint(a, "{s}{s}", .{ full, suffix });
        } else entry.model;
        const probe = if (cache.get(probe_id)) |cached| cached else blk: {
            const fresh = try probeModel(a, env, spec, probe_id);
            try cache.put(a, probe_id, fresh);
            break :blk fresh;
        };
        try rows.append(a, .{ .agent = entry.agent, .model = entry.model, .in_registry = found != null, .probe = probe });
    }
    return rows.toOwnedSlice(a);
}

// ---------------------------------------------------------------------------
// Tests of the pure parts
// ---------------------------------------------------------------------------

test "P20-C the classification follows the package's arithmetic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Three models with prices, windows and caps: the cheapest and the dearest
    // frame the statistics the middle one is normalized against.
    const inputs = [_]ClassifyInput{
        .{ .id = "acme-flash-1", .name = "Acme Flash", .reasoning = false, .context_window = 100_000, .max_tokens = 4_000, .cost = .{ .input = 0.1, .output = 0.4 } },
        .{ .id = "acme-m2", .reasoning = true, .context_window = 200_000, .max_tokens = 8_000, .cost = .{ .input = 1, .output = 3 } },
        .{ .id = "acme-pro-4.5", .name = "Acme Pro", .reasoning = true, .context_window = 400_000, .max_tokens = 16_000, .cost = .{ .input = 5, .output = 15 } },
    };
    const context = try classificationContext(a, &inputs);
    const flash = try classify(a, inputs[0], context);
    // Band 0, fast, cheapest: the weakest quality, a cheap role.
    try std.testing.expectEqualStrings("cheap", flash.cost_tier);
    try std.testing.expectEqualStrings("weak", flash.quality_tier);
    try std.testing.expectEqualStrings("fast", flash.latency_tier);
    try std.testing.expectEqualStrings("cheap", flash.role_tier);
    try std.testing.expect(flash.official_metadata);
    // quality = (0 + 0 + 0 + 0) / 4 - 0.2, clamped to 0; rank = 0 + round(1 * 25) - 125.
    try std.testing.expectEqual(@as(i64, 25 - 125), flash.profile_rank);
    const pro = try classify(a, inputs[2], context);
    try std.testing.expectEqualStrings("expensive", pro.cost_tier);
    try std.testing.expectEqualStrings("strong", pro.quality_tier);
    try std.testing.expectEqualStrings("slow", pro.latency_tier);
    try std.testing.expectEqualStrings("strong", pro.role_tier);
    try std.testing.expectEqual(@as(usize, 3), pro.agents.len);
    // quality = (1 + 1 + 1 + 1) / 4 = 1 -> 1000; version 4.5 -> round(112.5) = 113.
    try std.testing.expectEqual(@as(i64, 1000 + 113), pro.profile_rank);
    // A model with no metadata at all falls back to its name.
    const bare = try classify(a, .{ .id = "mystery-3" }, try classificationContext(a, &.{.{ .id = "mystery-3" }}));
    try std.testing.expect(!bare.official_metadata);
    try std.testing.expectEqualStrings("medium", bare.cost_tier);
    try std.testing.expectEqualStrings("medium", bare.quality_tier);
}

test "P20-C a probe's reply is sorted into the package's statuses" {
    try std.testing.expectEqualStrings("timeout", probeStatus("anything", true));
    try std.testing.expectEqualStrings("error", probeStatus("", false));
    try std.testing.expectEqualStrings("auth", probeStatus("401 Unauthorized", false));
    try std.testing.expectEqualStrings("auth", probeStatus("Invalid API key", false));
    try std.testing.expectEqualStrings("unavailable", probeStatus("model not found", false));
    try std.testing.expectEqualStrings("error", probeStatus("connection reset", false));
    try std.testing.expectEqualStrings("a", firstLine("a\r\nb"));
}

test "P20-C the model names split and match the way the package's do" {
    const registry = [_]RegistryModel{
        .{ .provider = "acme", .id = "m1" },
        .{ .provider = "acme", .id = "m2", .reasoning = false },
        .{ .provider = "beta", .id = "m2" },
    };
    try std.testing.expectEqualStrings(":high", splitThinkingSuffix("acme/m1:high").suffix);
    try std.testing.expectEqualStrings("acme/m1", splitThinkingSuffix("acme/m1:high").base);
    try std.testing.expectEqualStrings("", splitThinkingSuffix("acme/m1:odd").suffix);
    const found = (try findModel(std.testing.allocator, "acme/m2:low", &registry)).?;
    try std.testing.expectEqualStrings("acme", found.provider);
    // A bare id that two providers share names nothing.
    try std.testing.expect((try findModel(std.testing.allocator, "m2", &registry)) == null);
    try std.testing.expect((try findModel(std.testing.allocator, "m1", &registry)) != null);
    // `reasoning: false` supports `off` only; a model without a map has every
    // level but `max`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(usize, 1), (try supportedThinkingLevels(a, registry[1])).len);
    try std.testing.expectEqual(@as(usize, 6), (try supportedThinkingLevels(a, registry[0])).len);
    try std.testing.expectEqual(std.math.Order.lt, localeCompare("acme/m1", "Acme/m2"));
    try std.testing.expectEqual(std.math.Order.lt, localeCompare("a-b", "a1"));
}
