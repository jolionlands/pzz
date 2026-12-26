//! P17 observer -> reflector -> dropper loop of pi-blackhole 0.5.3
//! (`src/om/consolidation.ts`, `src/om/agents/*`), native. The model call goes
//! through a `Transport` callback (`providerTransport` adapts a Provider);
//! `FakeModel` is a test adapter only. Cursors and ledger are durable.
const std = @import("std");
const bh = @import("blackhole.zig");
const prompts = @import("blackhole_prompts.zig");

const Allocator = std.mem.Allocator;

pub const Kind = enum { message, om_custom, summary };

pub const Entry = struct {
    id: []const u8,
    tokens: u64,
    kind: Kind = .message,
    /// Rendered text shown to the observer (`serialize.ts`); "" in due-only tests.
    content: []const u8 = "",
    /// `YYYY-MM-DD HH:MM` of the entry, "?" when unknown.
    timestamp: []const u8 = "?",
};

pub const CursorState = enum { initial, recorded, empty, @"error", skipped, not_due };

pub const Cursors = struct {
    observer: ?[]const u8 = null,
    reflector: ?[]const u8 = null,
    dropper: ?[]const u8 = null,
};

pub const Due = struct { observer: bool = false, reflector: bool = false, dropper: bool = false };

fn indexOfId(entries: []const Entry, id: ?[]const u8) ?usize {
    const want = id orelse return null;
    for (entries, 0..) |e, i| if (std.mem.eql(u8, e.id, want)) return i;
    return null;
}

fn isSource(e: Entry) bool {
    return e.kind != .om_custom;
}

/// Tokens of source entries strictly after index `idx` (null = from the start).
fn tokensAfter(entries: []const Entry, idx: ?usize) u64 {
    var sum: u64 = 0;
    const from = if (idx) |i| i + 1 else 0;
    for (entries[from..]) |e| if (isSource(e)) {
        sum +|= e.tokens;
    };
    return sum;
}

/// Index of the last observation marker (`om_custom`), the coverage point.
fn lastMarker(entries: []const Entry) ?usize {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        if (entries[i].kind == .om_custom) return i;
    }
    return null;
}

/// `anyStageDue` (`consolidation.ts:199-335`).
pub fn anyStageDue(cfg: *const bh.Config, entries: []const Entry, cur: Cursors, pool_tokens: u64) Due {
    var due: Due = .{};
    const marker = lastMarker(entries);
    const o_idx = indexOfId(entries, cur.observer);
    due.observer = tokensAfter(entries, if (cur.observer != null and o_idx != null) o_idx else marker) >= cfg.observe_after_tokens;
    const r_idx = indexOfId(entries, cur.reflector);
    if (cur.reflector == null or r_idx == null) {
        due.reflector = tokensAfter(entries, null) >= cfg.reflect_after_tokens;
    } else {
        const new_batch = if (marker) |m| m > r_idx.? else false;
        due.reflector = tokensAfter(entries, r_idx) >= cfg.reflect_after_tokens and new_batch;
    }
    if (due.observer or due.reflector) return due;
    if (cfg.observations_pool_max_tokens == 0) return due;
    const fullness = @as(f64, @floatFromInt(pool_tokens)) / @as(f64, @floatFromInt(cfg.observations_pool_max_tokens));
    if (fullness < cfg.dropper_pool_fullness_threshold) return due;
    const pressure = cfg.dropper_pressure_threshold * @as(f64, @floatFromInt(cfg.reflector_input_max_tokens));
    if (@as(f64, @floatFromInt(pool_tokens)) >= pressure) {
        due.dropper = true;
        return due;
    }
    const d_idx = indexOfId(entries, cur.dropper);
    if (cur.dropper == null or d_idx == null) {
        due.dropper = tokensAfter(entries, null) >= cfg.reflect_after_tokens;
    } else {
        const new_batch = if (marker) |m| m > d_idx.? else false;
        due.dropper = tokensAfter(entries, d_idx) >= cfg.reflect_after_tokens and new_batch;
    }
    return due;
}

/// `capSourceEntriesToTokens`: newest first, always keep at least one.
pub fn capSourceEntriesToTokens(alloc: Allocator, entries: []const Entry, max: u64) ![]Entry {
    var start: usize = entries.len;
    var sum: u64 = 0;
    while (start > 0) {
        const t = entries[start - 1].tokens;
        if (start != entries.len and (sum > max or t > max - sum)) break;
        sum +|= t;
        start -= 1;
    }
    return alloc.dupe(Entry, entries[start..]);
}

pub const model = @import("blackhole_loop_model.zig");
pub const records = @import("blackhole_loop_records.zig");
pub const FakeModel = model.FakeModel;
pub const Step = model.Step;
pub const Transport = model.Transport;
pub const Request = model.Request;
pub const Turn = model.Turn;

/// Where ledger entries go: the root runtime appends a custom session entry
/// (`pi.appendEntry`) for each call. Null in tests: appends are only counted.
pub const Sink = struct {
    ctx: *anyopaque,
    append: *const fn (ctx: *anyopaque, custom_type: []const u8, data_json: []const u8) anyerror!void,
};

/// Live progress lines, emitted as they happen (stage starts before any
/// provider I/O, failure notices as they occur) rather than only buffered
/// into `Outcome.notices` for after the run returns.
pub const Progress = struct {
    ctx: *anyopaque,
    emit: *const fn (ctx: *anyopaque, line: []const u8) anyerror!void,
};

pub const Options = struct {
    config: bh.Config,
    /// Session entries in order; `content` is the rendered text the observer sees.
    entries: []const Entry,
    /// Scripted test model; mutually exclusive with `transport`.
    model: ?*FakeModel = null,
    /// Production model callback (root runtime).
    transport: ?Transport = null,
    /// The transport's session fallback identity. Its request still uses null.
    session_model: ?bh.WorkerModel = null,
    sink: ?Sink = null,
    /// Live progress sink; null keeps notices buffered-only (tests).
    progress: ?Progress = null,
    /// Folded active ledger state (`plugins/blackhole.zig` `fold`).
    observations: []const plug.Observation = &.{},
    reflections: []const plug.Reflection = &.{},
    cursors: Cursors = .{},
    /// Run every stage regardless of `anyStageDue`.
    force_all_stages: bool = false,
    only_stage: ?bh.Stage = null,
    /// Durable cursor store (`p17-cursors.json`), reloaded on restart.
    state_dir: ?std.Io.Dir = null,
    /// Pinned pending file `<agent_dir>/pi-blackhole/<session_id>-pending.json`
    /// (blackhole.zig). Both must be set for durable-first appends.
    agent_dir: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    /// `YYYY-MM-DD HH:MM` local now, supplied by the root runtime.
    now_timestamp: []const u8 = "1970-01-01 00:00",
    /// Unix seconds now, for the retry gate and cooldowns; 0 = gating off.
    now_epoch_s: u64 = 0,
};

pub const Outcome = struct {
    arena: std.heap.ArenaAllocator,
    trace: []const u8 = "",
    notices: []const []const u8 = &.{},
    ledger_appends: usize = 0,
    model_calls: usize = 0,
    observer_cursor_state: CursorState = .not_due,
    reflector_cursor_state: CursorState = .not_due,
    dropper_cursor_state: CursorState = .not_due,
    /// 30s retry gate armed by an all-candidates failure.
    retry_gated: bool = false,
    cancelled: bool = false,
    cursors: Cursors = .{},
    /// Pending batches replayed through the sink at the start of this run.
    replayed: usize = 0,
    /// Cumulative provider usage of this state_dir (persisted).
    usage: model.Usage = .{},

    pub fn deinit(self: *Outcome, _: Allocator) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const retry_gate_seconds: u64 = 30;
pub const cursor_file = "p17-cursors.json";

const plug = @import("../core/tools/plugins/blackhole.zig");
pub const state = @import("blackhole_loop_state.zig");
const iog = @import("iog");
const Value = std.json.Value;

fn dupeOpt(a: Allocator, s: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (s) |x| try a.dupe(u8, x) else null;
}

fn objString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| if (s.len == 0) null else s,
        else => null,
    };
}

/// Durable cursors: a missing file is the initial state; a corrupt one is an
/// error (never silently reset, that would re-observe the whole session).
fn loadCursors(a: Allocator, dir: std.Io.Dir) !Cursors {
    const file = iog.openFile(dir, cursor_file, .{}) catch |e| switch (e) {
        error.FileNotFound => return .{},
        else => return e,
    };
    defer iog.close(file);
    const raw = try iog.readFileAllocHandle(a, file, 1024 * 1024);
    const parsed = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
    const obj = switch (parsed) {
        .object => |o| o,
        else => return error.InvalidCursorFile,
    };
    return .{
        .observer = objString(obj, "observer"),
        .reflector = objString(obj, "reflector"),
        .dropper = objString(obj, "dropper"),
    };
}

fn saveCursors(a: Allocator, dir: std.Io.Dir, c: Cursors) !void {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.json.Stringify.value(.{ .observer = c.observer, .reflector = c.reflector, .dropper = c.dropper }, .{}, &out.writer);
    try @import("../core/fs_secure.zig").atomicWriteAt(dir, cursor_file, out.written());
}

fn sumTokens(obs: []const plug.Observation) u64 {
    var n: u64 = 0;
    for (obs) |o| n +|= @intCast(@max(o.token_count, 0));
    return n;
}

fn estimateTokens(text: []const u8) i64 {
    return @intCast((text.len + 3) / 4);
}

fn joinLines(a: Allocator, lines: []const []const u8) Allocator.Error![]const u8 {
    if (lines.len == 0) return "(none yet)";
    return std.mem.join(a, "\n", lines);
}

const observer_schema =
    \\{"type":"object","required":["observations"],"properties":{"observations":{"type":"array","minItems":1,"items":{"type":"object","required":["content","relevance","sourceEntryIds"],"properties":{"content":{"type":"string","minLength":1},"relevance":{"enum":["low","medium","high","critical"]},"sourceEntryIds":{"type":"array","minItems":1,"items":{"type":"string","minLength":1}}}}}}}
;
const reflector_schema =
    \\{"type":"object","required":["reflections"],"properties":{"reflections":{"type":"array","minItems":1,"items":{"type":"object","required":["content","supportingObservationIds"],"properties":{"content":{"type":"string","minLength":1},"supportingObservationIds":{"type":"array","minItems":1,"items":{"type":"string","minLength":1}}}}}}}
;
const dropper_schema =
    \\{"type":"object","required":["ids"],"properties":{"ids":{"type":"array","minItems":1,"items":{"type":"string","minLength":1}},"reason":{"type":"string"}}}
;

const Obs = plug.Observation;
const Refl = plug.Reflection;

/// Per-attempt accumulation; only appended after the attempt succeeds.
const Acc = struct {
    obs: std.ArrayList(Obs) = .empty,
    refl: std.ArrayList(Refl) = .empty,
    drops: std.ArrayList([]const u8) = .empty,
    duplicates: usize = 0,
    rejected: usize = 0,
    fn count(self: *const Acc, stage: bh.Stage) usize {
        return switch (stage) {
            .observer => self.obs.items.len,
            .reflector => self.refl.items.len,
            .dropper => self.drops.items.len,
        };
    }
};

fn strField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn strList(a: Allocator, v: ?Value) Allocator.Error!?[]const []const u8 {
    const arr = switch (v orelse return null) {
        .array => |x| x,
        else => return null,
    };
    var out: std.ArrayList([]const u8) = .empty;
    for (arr.items) |item| switch (item) {
        .string => |s| try out.append(a, s),
        else => return null,
    };
    return try out.toOwnedSlice(a);
}

fn hasId(items: anytype, id: []const u8) bool {
    for (items) |x| if (std.mem.eql(u8, x.id, id)) return true;
    return false;
}

/// Everything one stage run needs. All allocation is in `a` (the Outcome arena).
const Ctx = struct {
    a: Allocator,
    opts: *const Options,
    tr: Transport,
    trace: std.ArrayList(u8) = .empty,
    notices: std.ArrayList([]const u8) = .empty,
    appends: usize = 0,
    cancelled: bool = false,
    stale: bool = false,
    model_calls: usize = 0,
    gen: u64 = 0,
    /// Live cursors, saved after each committed batch.
    cur: Cursors = .{},
    st: state.State = .{},

    fn ev(self: *Ctx, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        if (self.trace.items.len > 0) try self.trace.append(self.a, ' ');
        try self.trace.print(self.a, fmt, args);
    }
};

/// Buffer a notice and, when a live progress sink is set, show it now.
fn addNotice(c: *Ctx, line: []const u8) !void {
    try c.notices.append(c.a, line);
    if (c.opts.progress) |p| try p.emit(p.ctx, line);
}

fn stageStart(c: *Ctx, st: bh.Stage) !void {
    try c.ev("{s}.start", .{bh.stageName(st)});
    // Visible before any provider I/O for this stage, so a long worker
    // call never looks like a hang with no sign consolidation is running.
    if (c.opts.progress) |p| {
        const line = try std.fmt.allocPrint(c.a, "Observational memory: {s} starting", .{bh.stageName(st)});
        try p.emit(p.ctx, line);
    }
}

/// Execute one tool call; returns the tool-result text for the model.
fn handleTool(c: *Ctx, st: bh.Stage, json: []const u8, acc: *Acc, allowed: []const []const u8, in: *const StageInput) ![]const u8 {
    const a = c.a;
    const parsed = std.json.parseFromSliceLeaky(Value, a, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return "Invalid tool arguments: not valid JSON.",
    };
    const root = switch (parsed) {
        .object => |o| o,
        else => return "Invalid tool arguments: expected an object.",
    };
    switch (st) {
        .observer => return observerTool(c, root, acc, allowed, in),
        .reflector => return reflectorTool(c, root, acc, allowed, in),
        .dropper => return dropperTool(c, root, acc, allowed, in),
    }
}

/// What a stage reads: allowed ids and the prompt context.
const StageInput = struct {
    sources: []const Entry = &.{},
    observations: []const Obs = &.{},
    reflections: []const Refl = &.{},
    max_drops: usize = 0,
};

fn sourceTimestamp(in: *const StageInput, ids: []const []const u8, now: []const u8) []const u8 {
    var best: ?[]const u8 = null;
    for (ids) |id| for (in.sources) |s| {
        if (!std.mem.eql(u8, s.id, id) or std.mem.startsWith(u8, s.timestamp, "?")) continue;
        if (best == null or std.mem.order(u8, s.timestamp, best.?) == .gt) best = s.timestamp;
    };
    return best orelse now;
}

fn observerTool(c: *Ctx, root: std.json.ObjectMap, acc: *Acc, allowed: []const []const u8, in: *const StageInput) ![]const u8 {
    const a = c.a;
    const list = switch (root.get("observations") orelse return "Invalid tool arguments: observations required.") {
        .array => |x| x,
        else => return "Invalid tool arguments: observations must be an array.",
    };
    if (list.items.len == 0) return "Invalid tool arguments: observations must not be empty.";
    var added: usize = 0;
    var dups: usize = 0;
    var rej: usize = 0;
    for (list.items) |item| {
        const o = switch (item) {
            .object => |x| x,
            else => return "Invalid tool arguments: each observation must be an object.",
        };
        const raw = strField(o, "content") orelse return "Invalid tool arguments: content required.";
        const rel = plug.Relevance.parse(strField(o, "relevance") orelse "") orelse return "Invalid tool arguments: relevance must be low|medium|high|critical.";
        const ids = (try strList(a, o.get("sourceEntryIds"))) orelse return "Invalid tool arguments: sourceEntryIds required.";
        if (raw.len == 0 or ids.len == 0) return "Invalid tool arguments: empty content or sourceEntryIds.";
        const norm = (try records.normalizeSourceIds(a, ids, allowed)) orelse {
            rej += 1;
            continue;
        };
        const content = try records.truncateRecordContent(a, raw);
        const hid = try a.alloc(u8, 12);
        const id = records.hashId(hid[0..12], content);
        if (hasId(acc.obs.items, id)) {
            dups += 1;
            continue;
        }
        try acc.obs.append(a, .{ .id = id, .content = content, .timestamp = sourceTimestamp(in, norm, c.opts.now_timestamp), .relevance = rel, .source_entry_ids = norm, .token_count = estimateTokens(content) });
        added += 1;
    }
    acc.duplicates += dups;
    acc.rejected += rej;
    const dup_part = if (dups > 0) try std.fmt.allocPrint(a, "({d} duplicate{s} skipped).", .{ dups, if (dups == 1) "" else "s" }) else ".";
    const rej_part = if (rej > 0) try std.fmt.allocPrint(a, " {d} observation{s} rejected for missing or invalid sourceEntryIds.", .{ rej, if (rej == 1) "" else "s" }) else "";
    return std.fmt.allocPrint(a, "Recorded {d} new observation{s} {s}{s} Total so far this run: {d}. Continue if the chunk still has uncovered content; otherwise stop calling the tool and emit a short plain-text confirmation.", .{ added, if (added == 1) "" else "s", dup_part, rej_part, acc.obs.items.len });
}

fn reflectorTool(c: *Ctx, root: std.json.ObjectMap, acc: *Acc, allowed: []const []const u8, in: *const StageInput) ![]const u8 {
    const a = c.a;
    const list = switch (root.get("reflections") orelse return "Invalid tool arguments: reflections required.") {
        .array => |x| x,
        else => return "Invalid tool arguments: reflections must be an array.",
    };
    if (list.items.len == 0) return "Invalid tool arguments: reflections must not be empty.";
    var added: usize = 0;
    var dups: usize = 0;
    var rej: usize = 0;
    for (list.items) |item| {
        const o = switch (item) {
            .object => |x| x,
            else => return "Invalid tool arguments: each reflection must be an object.",
        };
        const raw = strField(o, "content") orelse return "Invalid tool arguments: content required.";
        const ids = (try strList(a, o.get("supportingObservationIds"))) orelse return "Invalid tool arguments: supportingObservationIds required.";
        if (raw.len == 0 or ids.len == 0) return "Invalid tool arguments: empty content or supportingObservationIds.";
        const norm = (try records.normalizeSupportingIds(a, ids, allowed)) orelse {
            rej += 1;
            continue;
        };
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        const content = try records.truncateRecordContent(a, trimmed);
        if (content.len == 0 or std.mem.indexOfAny(u8, content, "\r\n") != null) {
            rej += 1;
            continue;
        }
        const hid = try a.alloc(u8, 12);
        const id = records.hashId(hid[0..12], content);
        if (hasId(acc.refl.items, id) or hasId(in.reflections, id)) {
            dups += 1;
            continue;
        }
        try acc.refl.append(a, .{ .id = id, .content = content, .supporting_observation_ids = norm, .token_count = estimateTokens(content) });
        added += 1;
    }
    acc.duplicates += dups;
    acc.rejected += rej;
    return std.fmt.allocPrint(a, "Recorded {d} reflection{s}; {d} duplicate{s}; {d} rejected. Total this run: {d}.", .{ added, if (added == 1) "" else "s", dups, if (dups == 1) "" else "s", rej, acc.refl.items.len });
}

fn dropperTool(c: *Ctx, root: std.json.ObjectMap, acc: *Acc, allowed: []const []const u8, in: *const StageInput) ![]const u8 {
    const a = c.a;
    const ids = (try strList(a, root.get("ids"))) orelse return "Invalid tool arguments: ids required.";
    if (ids.len == 0) return "Invalid tool arguments: ids must not be empty.";
    var added: usize = 0;
    for (ids) |id| {
        if (!records.contains(allowed, id)) continue;
        var seen = false;
        for (acc.drops.items) |d| if (std.mem.eql(u8, d, id)) {
            seen = true;
        };
        if (seen) continue;
        try acc.drops.append(a, id);
        added += 1;
    }
    return std.fmt.allocPrint(a, "Queued {d} drop candidate{s}. Candidates this run: {d}. Maximum drops allowed: {d}.", .{ added, if (added == 1) "" else "s", acc.drops.items.len, in.max_drops });
}

/// One attempt on one model. Returns the accumulated records, error.AttemptFailed
/// when the provider errored with nothing collected, error.Cancelled on abort,
/// error.StaleGeneration when the session restarted underneath us.
fn attempt(c: *Ctx, st: bh.Stage, mdl: ?bh.WorkerModel, req: Request, acc: *Acc, allowed: []const []const u8, in: *const StageInput) !void {
    const gen0 = c.tr.generation(c.tr.ctx);
    var r = req;
    r.model = mdl;
    try c.tr.begin(c.tr.ctx, r);
    var result: ?[]const u8 = null;
    var turns: u32 = 0;
    while (turns < c.opts.config.agent_max_turns) : (turns += 1) {
        const turn = try c.tr.next(c.tr.ctx, c.a, result);
        c.model_calls += 1;
        if (c.tr.generation(c.tr.ctx) != gen0) return error.StaleGeneration;
        switch (turn) {
            .cancel => return error.Cancelled,
            .fail => |msg| {
                if (acc.count(st) == 0) {
                    try addNotice(c, try std.fmt.allocPrint(c.a, "{s} API error: {s}", .{ bh.stageName(st), msg }));
                    return error.AttemptFailed;
                }
                return;
            },
            .text => return,
            .tool_error => |message| result = message,
            .tool_call => |json| result = try handleTool(c, st, json, acc, allowed, in),
        }
    }
}

const Work = struct {
    obs: std.ArrayList(Obs) = .empty,
    refl: std.ArrayList(Refl) = .empty,
};

fn requestFor(st: bh.Stage, user: []const u8, cfg: *const bh.Config) Request {
    return switch (st) {
        .observer => .{ .stage = st, .model = null, .system = prompts.observer, .user = user, .tool_name = "record_observations", .tool_description = "Record a batch of new observations distilled from the conversation chunk. Call this multiple times as you work through the chunk. Stop calling when coverage is complete, then emit a short plain-text confirmation to end the run.", .tool_schema_json = observer_schema, .max_tokens = bh.boundedMaxTokens(null, bh.agent_loop_max_tokens), .config = cfg },
        .reflector => .{ .stage = st, .model = null, .system = prompts.reflector, .user = user, .tool_name = "record_reflections", .tool_description = "Record new reflections.", .tool_schema_json = reflector_schema, .max_tokens = bh.boundedMaxTokens(null, bh.agent_loop_max_tokens), .config = cfg },
        .dropper => .{ .stage = st, .model = null, .system = prompts.dropper, .user = user, .tool_name = "drop_observations", .tool_description = "Propose active observation ids that are safe to remove from compacted memory.", .tool_schema_json = dropper_schema, .max_tokens = bh.boundedMaxTokens(null, bh.agent_loop_max_tokens), .config = cfg },
    };
}

fn obsLines(a: Allocator, obs: []const Obs, with_cov: ?[]const Refl) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (obs) |o| {
        if (with_cov) |rs| {
            try lines.append(a, try std.fmt.allocPrint(a, "[{s}] {s} [{s}] [coverage: {s}] {s}", .{ o.id, o.timestamp, @tagName(o.relevance), records.tierName(records.supportCount(rs, o.id)), o.content }));
        } else try lines.append(a, try plug.observationLine(a, o));
    }
    return joinLines(a, lines.items);
}

fn reflLines(a: Allocator, rs: []const Refl) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (rs) |r| try lines.append(a, try plug.reflectionLine(a, r));
    return joinLines(a, lines.items);
}

fn userText(c: *Ctx, st: bh.Stage, w: *const Work, in: *const StageInput) ![]const u8 {
    const a = c.a;
    const refl = try reflLines(a, w.refl.items);
    switch (st) {
        .observer => {
            var chunk: std.ArrayList(u8) = .empty;
            for (in.sources) |s| try chunk.print(a, "[Source entry id: {s}]\n{s}\n\n", .{ s.id, s.content });
            return std.fmt.allocPrint(a, "CURRENT REFLECTIONS:\n{s}\n\nCURRENT OBSERVATIONS:\n{s}\n\nCompress the following new conversation chunk into observations by calling record_observations one or more times. Do not restate facts already present in current reflections or current observations. Stop calling the tool and reply with a short plain-text confirmation once the chunk is fully covered.\n\nNEW CONVERSATION CHUNK:\n{s}", .{ refl, try obsLines(a, w.obs.items, null), chunk.items });
        },
        .reflector => return std.fmt.allocPrint(a, "NEW REFLECTIONS TO PROCESS:\n{s}\n\nNEW OBSERVATIONS TO PROCESS:\n{s}\n\nCrystallize any missing durable facts or patterns into new reflections. If nothing is stable enough, do not call the tool.", .{ refl, try obsLines(a, w.obs.items, null) }),
        .dropper => {
            const tokens = sumTokens(w.obs.items);
            const budget = c.opts.config.observations_pool_max_tokens;
            const full = if (budget == 0) 0.0 else @as(f64, @floatFromInt(tokens)) / @as(f64, @floatFromInt(budget));
            return std.fmt.allocPrint(a, "CURRENT REFLECTIONS:\n{s}\n\nNEW OBSERVATIONS TO EVALUATE FOR DROPPING:\n{s}\n\nObservation pool pressure: ~{d} tokens; target budget: ~{d} tokens; fullness: ~{d}%.\nDrop urgency: {s}.\nMaximum drops allowed this run: {d} observation{s}.\nThis maximum is a hard upper bound, not a target. Drop fewer or none if fewer observations are clearly safe.", .{ refl, try obsLines(a, w.obs.items, w.refl.items), tokens, budget, @as(u64, @intFromFloat(@round(full * 100))), records.urgency(full), in.max_drops, if (in.max_drops == 1) "" else "s" });
        },
    }
}

/// consolidation.ts:86 `MAX_STAGE_ATTEMPTS`.
const max_stage_attempts: usize = 10;

const StageResult = struct { state: CursorState, records: usize = 0 };

/// Candidate order (`buildCandidateList` + fallbacks), then the session model.
fn candidates(a: Allocator, cfg: *const bh.Config, st: bh.Stage) Allocator.Error![]const ?bh.WorkerModel {
    var out: std.ArrayList(?bh.WorkerModel) = .empty;
    const base = bh.candidateList(cfg, st);
    if (base[0]) |m| try out.append(a, m);
    const fb = switch (st) {
        .observer => cfg.observer_fallback_models,
        .reflector => cfg.reflector_fallback_models,
        .dropper => cfg.dropper_fallback_models,
    };
    for (fb) |m| try out.append(a, m);
    if (base[2]) |m| try out.append(a, m);
    if (cfg.session_fallback) try out.append(a, null);
    return out.toOwnedSlice(a);
}

/// Durable-first append: the validated batch is persisted BEFORE the sink is
/// called and removed only after the sink succeeded, so a sink error (or a
/// crash) keeps the records for replay. Sink errors propagate.
fn appendLedger(c: *Ctx, custom_type: []const u8, covers: []const u8, data: anytype) !void {
    var w: std.Io.Writer.Allocating = .init(c.a);
    try std.json.Stringify.value(data, .{}, &w.writer);
    const durable = c.opts.agent_dir != null and c.opts.session_id != null;
    if (durable) try writePending(c, custom_type, covers, w.written());
    if (c.opts.sink) |s| try s.append(s.ctx, custom_type, w.written());
    // Order: sink -> durable cursor -> remove pending. A cursor-save failure
    // keeps the pending row; replay then skips the sink if the ledger has it.
    cursorPtr(&c.cur, stageOfType(custom_type).?).* = covers;
    if (c.opts.state_dir) |d| try saveCursors(c.a, d, c.cur);
    if (durable) try bh.removePendingBatch(c.a, c.opts.agent_dir.?, c.opts.session_id.?, custom_type, covers);
    c.appends += 1;
}

fn writePending(c: *Ctx, custom_type: []const u8, covers: []const u8, data: []const u8) !void {
    const ad = c.opts.agent_dir.?;
    const sid = c.opts.session_id.?;
    if (std.mem.eql(u8, custom_type, plug.om_observations_recorded)) return bh.writePendingObservation(c.a, ad, sid, covers, data);
    if (std.mem.eql(u8, custom_type, plug.om_reflections_recorded)) return bh.writePendingReflection(c.a, ad, sid, covers, data);
    if (std.mem.eql(u8, custom_type, plug.om_observations_dropped)) return bh.writePendingDropped(c.a, ad, sid, covers, data);
    return error.UnknownPendingType;
}

fn stageOfType(t: []const u8) ?bh.Stage {
    if (std.mem.eql(u8, t, plug.om_observations_recorded)) return .observer;
    if (std.mem.eql(u8, t, plug.om_reflections_recorded)) return .reflector;
    if (std.mem.eql(u8, t, plug.om_observations_dropped)) return .dropper;
    return null;
}

fn cursorPtr(cur: *Cursors, st: bh.Stage) *?[]const u8 {
    return switch (st) {
        .observer => &cur.observer,
        .reflector => &cur.reflector,
        .dropper => &cur.dropper,
    };
}

/// True when the folded ledger state already reflects this batch: every
/// recorded id is active (observer/reflector), or no dropped id is active.
fn ledgerHas(opts: *const Options, st: bh.Stage, data: Value) bool {
    const obj = switch (data) {
        .object => |o| o,
        else => return false,
    };
    const key = switch (st) {
        .observer => "observations",
        .reflector => "reflections",
        .dropper => "observationIds",
    };
    const arr = switch (obj.get(key) orelse return false) {
        .array => |x| x,
        else => return false,
    };
    if (arr.items.len == 0) return false;
    for (arr.items) |item| {
        const id = switch (item) {
            .string => |s| s,
            .object => |o| objString(o, "id") orelse return false,
            else => return false,
        };
        const active = switch (st) {
            .reflector => hasId(opts.reflections, id),
            else => hasId(opts.observations, id),
        };
        if (active == (st == .dropper)) return false;
    }
    return true;
}

/// Replays pending batches left by an earlier run, oldest first. A batch is
/// replayed only if its coverage point still exists in the entries and is past the cursor;
/// otherwise it is dropped with a notice. Sink errors propagate and leave the
/// unreplayed rows (including the failing one) in the file.
fn replayPending(c: *Ctx, cur: *Cursors, replayed: *usize) !void {
    const ad = c.opts.agent_dir orelse return;
    const sid = c.opts.session_id orelse return;
    const pending = (try bh.readPending(c.a, ad, sid)) orelse return;
    const parsed = try std.json.parseFromSliceLeaky(Value, c.a, pending.raw, .{});
    const obj = switch (parsed) {
        .object => |o| o,
        else => return error.InvalidPendingFile,
    };
    const kinds = [_]struct { plural: []const u8, custom_type: []const u8 }{
        .{ .plural = "observationBatches", .custom_type = plug.om_observations_recorded },
        .{ .plural = "reflectionBatches", .custom_type = plug.om_reflections_recorded },
        .{ .plural = "droppedBatches", .custom_type = plug.om_observations_dropped },
    };
    for (kinds) |kind| {
        const arr = switch (obj.get(kind.plural) orelse continue) {
            .array => |x| x,
            else => return error.InvalidPendingFile,
        };
        const st = stageOfType(kind.custom_type).?;
        for (arr.items) |item| {
            const b = switch (item) {
                .object => |o| o,
                else => return error.InvalidPendingFile,
            };
            const covers = objString(b, "coversUpToId") orelse return error.InvalidPendingFile;
            const data = b.get("data") orelse return error.InvalidPendingFile;
            const cp = cursorPtr(cur, st);
            const at = indexOfId(c.opts.entries, covers);
            const past = if (indexOfId(c.opts.entries, cp.*)) |ci| (at != null and ci >= at.?) else false;
            if (at == null or past) {
                const why = if (at == null) "coverage point gone" else "cursor already past it";
                try addNotice(c, try std.fmt.allocPrint(c.a, "Observational memory: dropped pending {s} batch ({s})", .{ bh.stageName(st), why }));
            } else {
                // The ledger already holds it when an earlier run's sink
                // succeeded but the cursor save failed: do not append twice.
                if (!ledgerHas(c.opts, st, data)) {
                    const text = try std.json.Stringify.valueAlloc(c.a, data, .{});
                    if (c.opts.sink) |s| try s.append(s.ctx, kind.custom_type, text);
                    replayed.* += 1;
                }
                cp.* = covers;
                if (c.opts.state_dir) |d| try saveCursors(c.a, d, cur.*);
            }
            try bh.removePendingBatch(c.a, ad, sid, kind.custom_type, covers);
        }
    }
}

fn commit(c: *Ctx, st: bh.Stage, acc: *const Acc, covers: []const u8, w: *Work) !void {
    switch (st) {
        .observer => {
            const rows = try c.a.alloc(ObsRow, acc.obs.items.len);
            for (acc.obs.items, rows) |o, *r| r.* = .{ .id = o.id, .content = o.content, .timestamp = o.timestamp, .relevance = @tagName(o.relevance), .sourceEntryIds = o.source_entry_ids, .tokenCount = o.token_count };
            try appendLedger(c, plug.om_observations_recorded, covers, .{ .observations = rows, .coversUpToId = covers });
            try w.obs.appendSlice(c.a, acc.obs.items);
        },
        .reflector => {
            const rows = try c.a.alloc(ReflRow, acc.refl.items.len);
            for (acc.refl.items, rows) |r0, *r| r.* = .{ .id = r0.id, .content = r0.content, .supportingObservationIds = r0.supporting_observation_ids, .tokenCount = r0.token_count };
            try appendLedger(c, plug.om_reflections_recorded, covers, .{ .reflections = rows, .coversUpToId = covers });
            try w.refl.appendSlice(c.a, acc.refl.items);
        },
        .dropper => try appendLedger(c, plug.om_observations_dropped, covers, .{ .observationIds = acc.drops.items, .coversUpToId = covers }),
    }
}

const ObsRow = struct { id: []const u8, content: []const u8, timestamp: []const u8, relevance: []const u8, sourceEntryIds: []const []const u8, tokenCount: i64 };
const ReflRow = struct { id: []const u8, content: []const u8, supportingObservationIds: []const []const u8, tokenCount: i64 };

fn runStage(c: *Ctx, st: bh.Stage, w: *Work, in: *StageInput, allowed: []const []const u8, covers: []const u8) !StageResult {
    const a = c.a;
    if (allowed.len == 0) return .{ .state = .empty };
    if (st == .dropper and in.max_drops == 0) return .{ .state = .skipped };
    try stageStart(c, st);
    const user = try userText(c, st, w, in);
    const req = requestFor(st, user, &c.opts.config);
    // A fallback, the shared model and the session can name the same route.
    // Only an attempt failure reaches the next candidate in this stage.
    const Attempt = struct { target: ?bh.WorkerModel, warned: bool = false };
    var tried: [max_stage_attempts]Attempt = undefined;
    var attempts: usize = 0;
    choose: for (try candidates(a, &c.opts.config, st)) |mdl| {
        if (attempts >= tried.len) break;
        const target = mdl orelse c.opts.session_model;
        if (target) |m| {
            // cooldownHours sets the duration on failure. An existing cooldown
            // belongs to the route even if this entry omits the duration.
            if (c.opts.now_epoch_s != 0 and c.st.cooldowns.len != 0 and
                state.cooldownUntil(c.st, try m.key(a)) > c.opts.now_epoch_s)
            {
                try addNotice(c, try bh.cooldownNotice(a, st, m));
                continue;
            }
            for (tried[0..attempts]) |*prior| {
                const prev = prior.target orelse continue;
                if (!std.mem.eql(u8, prev.provider, m.provider) or !std.mem.eql(u8, prev.id, m.id)) continue;
                if (!prior.warned) {
                    try addNotice(c, try bh.failedThisCycleNotice(a, st, m));
                    prior.warned = true;
                }
                continue :choose;
            }
        }
        tried[attempts] = .{ .target = target };
        attempts += 1;
        var acc: Acc = .{};
        attempt(c, st, mdl, req, &acc, allowed, in) catch |e| switch (e) {
            error.AttemptFailed => {
                if (mdl) |m| if (m.cooldown_hours) |h| if (c.opts.now_epoch_s != 0) {
                    try state.setCooldown(a, &c.st, try m.key(a), c.opts.now_epoch_s + @as(u64, h) * 3600);
                };
                try c.ev("{s}.retry", .{bh.stageName(st)});
                continue;
            },
            error.Cancelled => {
                c.cancelled = true;
                return .{ .state = .initial };
            },
            error.StaleGeneration => {
                c.stale = true;
                return .{ .state = .initial };
            },
            else => return e,
        };
        var n = acc.count(st);
        if (st == .dropper) {
            const picked = try records.selectDrops(a, acc.drops.items, w.obs.items, in.max_drops, w.refl.items);
            acc.drops.clearRetainingCapacity();
            try acc.drops.appendSlice(a, picked);
            n = picked.len;
        }
        if (n > 0) try commit(c, st, &acc, covers, w);
        try c.ev("{s}.record({d})", .{ bh.stageName(st), n });
        try c.ev("{s}.end", .{bh.stageName(st)});
        return .{ .state = if (n > 0) .recorded else .empty, .records = n };
    }
    try c.ev("{s}.end", .{bh.stageName(st)});
    return .{ .state = .@"error" };
}

fn lastSourceId(entries: []const Entry) ?[]const u8 {
    var i = entries.len;
    while (i > 0) : (i -= 1) if (isSource(entries[i - 1])) return entries[i - 1].id;
    return null;
}

fn idsOf(a: Allocator, items: anytype) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |it, *o| o.* = it.id;
    return out;
}

/// Run the due stages in order observer -> reflector -> dropper.
/// Errors propagate; cancel / stale-generation end the run without advancing cursors.
pub fn run(gpa: Allocator, opts: Options) !Outcome {
    var out: Outcome = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    errdefer out.arena.deinit();
    const a = out.arena.allocator();
    const tr: Transport = if (opts.transport) |t| t else if (opts.model) |m| m.transport() else return error.NoModelTransport;
    var c: Ctx = .{ .a = a, .opts = &opts, .tr = tr };
    var cur = opts.cursors;
    if (opts.state_dir) |d| {
        cur = try loadCursors(a, d);
        c.st = try state.loadState(a, d);
    }
    out.cursors = cur;
    out.usage = c.st.usage;
    if (!opts.config.memory) return out;
    c.gen = tr.generation(tr.ctx);
    const usage0: model.Usage = if (tr.usage) |f| f(tr.ctx) else .{};
    try replayPending(&c, &cur, &out.replayed);
    out.cursors = cur;
    c.cur = cur;
    if (opts.now_epoch_s != 0 and c.st.gateUntil > opts.now_epoch_s) {
        out.retry_gated = true;
        out.notices = c.notices.items;
        return out;
    }

    var w: Work = .{};
    try w.obs.appendSlice(a, opts.observations);
    try w.refl.appendSlice(a, opts.reflections);
    const due = anyStageDue(&opts.config, opts.entries, cur, sumTokens(w.obs.items));
    const want_o = opts.only_stage == null and (due.observer or opts.force_all_stages) or opts.only_stage == .observer;
    const want_r = opts.only_stage == null and (due.reflector or opts.force_all_stages) or opts.only_stage == .reflector;
    const want_d = opts.only_stage == null and (due.dropper or opts.force_all_stages) or opts.only_stage == .dropper;
    const last = lastSourceId(opts.entries);

    var failed_all = false;
    if (want_o) {
        const start = if (indexOfId(opts.entries, cur.observer)) |i| i + 1 else if (lastMarker(opts.entries)) |m| m + 1 else 0;
        var src: std.ArrayList(Entry) = .empty;
        for (opts.entries[start..]) |e| if (isSource(e)) try src.append(a, e);
        const capped = try capSourceEntriesToTokens(a, src.items, opts.config.observer_chunk_max_tokens);
        var in: StageInput = .{ .sources = capped };
        const r = try runStage(&c, .observer, &w, &in, try idsOf(a, capped), if (capped.len > 0) capped[capped.len - 1].id else "");
        out.observer_cursor_state = r.state;
        if (r.state == .recorded or r.state == .empty) cur.observer = if (capped.len > 0) capped[capped.len - 1].id else cur.observer;
        c.cur = cur; // keep the durable-save copy in step (empty stages advance too)
        failed_all = failed_all or r.state == .@"error";
    }
    if (want_r and !c.cancelled and !c.stale) {
        var in: StageInput = .{ .observations = w.obs.items, .reflections = w.refl.items };
        const r = try runStage(&c, .reflector, &w, &in, try idsOf(a, w.obs.items), last orelse "");
        out.reflector_cursor_state = r.state;
        if (r.state == .recorded or r.state == .empty) cur.reflector = last orelse cur.reflector;
        c.cur = cur;
        failed_all = failed_all or r.state == .@"error";
    }
    if (want_d and !c.cancelled and !c.stale) {
        const tokens = sumTokens(w.obs.items);
        const cfg = &opts.config;
        const md = records.maxDropCount(w.obs.items, tokens, cfg.observations_pool_max_tokens, 0.1);
        var in: StageInput = .{ .observations = w.obs.items, .reflections = w.refl.items, .max_drops = md };
        const r = try runStage(&c, .dropper, &w, &in, try idsOf(a, w.obs.items), last orelse "");
        out.dropper_cursor_state = r.state;
        if (r.state == .recorded or r.state == .empty) cur.dropper = last orelse cur.dropper;
        c.cur = cur;
        failed_all = failed_all or r.state == .@"error";
    }
    out.cancelled = c.cancelled;
    out.retry_gated = failed_all;
    if (!c.cancelled and !c.stale) {
        out.cursors = cur;
        if (opts.state_dir) |d| try saveCursors(a, d, cur);
    }
    if (tr.usage) |f| {
        const usage1 = f(tr.ctx);
        c.st.usage.in_tok +|= usage1.in_tok -| usage0.in_tok;
        c.st.usage.out_tok +|= usage1.out_tok -| usage0.out_tok;
        c.st.usage.tot_tok +|= usage1.tot_tok -| usage0.tot_tok;
        c.st.usage.cache_read +|= usage1.cache_read -| usage0.cache_read;
        c.st.usage.cache_write +|= usage1.cache_write -| usage0.cache_write;
    }
    if (failed_all and opts.now_epoch_s != 0) c.st.gateUntil = opts.now_epoch_s + retry_gate_seconds;
    if (opts.state_dir) |d| try state.saveState(a, d, c.st);
    out.usage = c.st.usage;
    out.trace = c.trace.items;
    out.notices = c.notices.items;
    out.ledger_appends = c.appends;
    out.model_calls = c.model_calls;
    return out;
}
