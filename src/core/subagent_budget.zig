//! P20: the package's budgets, ported from pi-subagents 0.73.1.
//!
//! * `usageBudget` (`src/runs/shared/usage-budget.js`): tokens and/or cost with
//!   a soft and a hard limit, measured on the ROOT's reported usage. The tool
//!   schema says it "blocks launches. Running children are not stopped": the
//!   check belongs in front of a NEW launch (`launchBlock`), never in the loop
//!   of a running child.
//! * `toolBudget` (`src/runs/shared/tool-budget.js`): counted by the child on
//!   every `tool_call` (`subagent-prompt-runtime.js:373-396`). After the hard
//!   limit the named tools (default read/grep/find/ls, or `*`) are blocked with
//!   the package's message; the soft limit sends one steer nudge.
//! * `checkpointBeforeDeadlineMs` (`subagent-runner.js:3131-3160`): the runner
//!   steers the child this many ms before the deadline.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Json = std.json.Value;

pub const Error = Allocator.Error;

// ---------------------------------------------------------------------------
// usageBudget
// ---------------------------------------------------------------------------

pub const Limit = struct { soft: ?f64 = null, hard: f64 };

pub const UsageBudget = struct {
    tokens: ?Limit = null,
    cost_usd: ?Limit = null,
};

pub const UsageResult = struct {
    budget: ?UsageBudget = null,
    /// The package's error text, owned by the caller's allocator.
    err: ?[]u8 = null,
};

fn number(v: Json) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| if (std.math.isFinite(f)) f else null,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

const LimitResult = union(enum) { limit: Limit, err: []u8 };

fn validateLimit(a: Allocator, value: Json, label: []const u8) Error!LimitResult {
    if (value != .object) return .{ .err = try std.fmt.allocPrint(a, "{s} must be an object.", .{label}) };
    var it = value.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (!std.mem.eql(u8, k, "soft") and !std.mem.eql(u8, k, "hard"))
            return .{ .err = try std.fmt.allocPrint(a, "{s}.{s} is not supported.", .{ label, k }) };
    }
    const hard = if (value.object.get("hard")) |h| number(h) else null;
    if (hard == null or hard.? <= 0)
        return .{ .err = try std.fmt.allocPrint(a, "{s}.hard must be a positive number.", .{label}) };
    var soft: ?f64 = null;
    if (value.object.get("soft")) |s| {
        const n = number(s);
        if (n == null or n.? <= 0)
            return .{ .err = try std.fmt.allocPrint(a, "{s}.soft must be a positive number.", .{label}) };
        if (n.? > hard.?)
            return .{ .err = try std.fmt.allocPrint(a, "{s}.soft must be less than or equal to {s}.hard.", .{ label, label }) };
        soft = n;
    }
    return .{ .limit = .{ .soft = soft, .hard = hard.? } };
}

/// `validateUsageBudgetConfig` (`usage-budget.js:17-43`). A null value is no
/// budget.
pub fn validateUsage(a: Allocator, value: ?Json, label: []const u8) Error!UsageResult {
    const v = value orelse return .{};
    if (v != .object) return .{ .err = try std.fmt.allocPrint(a, "{s} must be an object.", .{label}) };
    var it = v.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (!std.mem.eql(u8, k, "tokens") and !std.mem.eql(u8, k, "costUsd"))
            return .{ .err = try std.fmt.allocPrint(a, "{s}.{s} is not supported.", .{ label, k }) };
    }
    var budget: UsageBudget = .{};
    if (v.object.get("tokens")) |t| {
        const l = try std.fmt.allocPrint(a, "{s}.tokens", .{label});
        defer a.free(l);
        switch (try validateLimit(a, t, l)) {
            .err => |m| return .{ .err = m },
            .limit => |x| budget.tokens = x,
        }
    }
    if (v.object.get("costUsd")) |c| {
        const l = try std.fmt.allocPrint(a, "{s}.costUsd", .{label});
        defer a.free(l);
        switch (try validateLimit(a, c, l)) {
            .err => |m| return .{ .err = m },
            .limit => |x| budget.cost_usd = x,
        }
    }
    if (budget.tokens == null and budget.cost_usd == null)
        return .{ .err = try std.fmt.allocPrint(a, "{s} must include tokens or costUsd.", .{label}) };
    return .{ .budget = budget };
}

pub const Outcome = enum { within_budget, soft_exceeded, hard_exceeded };

pub const Metric = struct { limit: Limit, used: f64, outcome: Outcome };

pub const Reason = enum { tokens, cost_usd };

pub const UsageState = struct {
    tokens: ?Metric = null,
    cost_usd: ?Metric = null,
    exhausted: bool = false,
    reason: ?Reason = null,
};

/// What the root has reported so far.
pub const Totals = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cost_usd: f64 = 0,
};

fn metric(limit: ?Limit, used: f64) ?Metric {
    const l = limit orelse return null;
    const outcome: Outcome = if (used >= l.hard) .hard_exceeded else if (l.soft != null and used >= l.soft.?) .soft_exceeded else .within_budget;
    return .{ .limit = l, .used = used, .outcome = outcome };
}

/// `usageBudgetState` (`usage-budget.js:56-71`): tokens are input + output.
pub fn usageState(config: UsageBudget, totals: Totals) UsageState {
    // The pin adds two JS Numbers: the sum is an f64 and never wraps.
    const used: f64 = @as(f64, @floatFromInt(totals.input_tokens)) + @as(f64, @floatFromInt(totals.output_tokens));
    const tokens = metric(config.tokens, used);
    const cost = metric(config.cost_usd, totals.cost_usd);
    const reason: ?Reason = if (tokens != null and tokens.?.outcome == .hard_exceeded) .tokens else if (cost != null and cost.?.outcome == .hard_exceeded) .cost_usd else null;
    return .{ .tokens = tokens, .cost_usd = cost, .exhausted = reason != null, .reason = reason };
}

/// `usageBudgetExceededMessage` (`usage-budget.js:72-78`).
pub fn usageExceededMessage(a: Allocator, state: UsageState) Error![]u8 {
    if (state.reason) |r| switch (r) {
        .tokens => if (state.tokens) |t| return std.fmt.allocPrint(a, "Usage budget exhausted: reported tokens {f} reached hard limit {f}.", .{ JsNumber{ .v = t.used }, JsNumber{ .v = t.limit.hard } }),
        .cost_usd => if (state.cost_usd) |c| return std.fmt.allocPrint(a, "Usage budget exhausted: reported cost ${d:.6} reached hard limit ${d:.6}.", .{ c.used, c.limit.hard }),
    };
    return a.dupe(u8, "Usage budget exhausted.");
}

/// Formats a finite f64 as JS `String(number)` does for integral budget
/// values: plain digits below 1e21, `1e+21` style at and above it. Fractional
/// values use Zig's shortest round-trip `{d}`.
pub const JsNumber = struct {
    v: f64,
    pub fn format(self: JsNumber, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const x = self.v;
        if (std.math.isNan(x)) return w.writeAll("NaN");
        if (std.math.isInf(x)) return w.writeAll(if (x > 0) "Infinity" else "-Infinity");
        if (@abs(x) >= 1e21) {
            var buf: [64]u8 = undefined;
            var bw = std.Io.Writer.fixed(&buf);
            try bw.print("{e}", .{x});
            const e = bw.buffered();
            const at = std.mem.indexOfScalar(u8, e, 'e') orelse return w.writeAll(e);
            try w.writeAll(e[0 .. at + 1]);
            if (at + 1 < e.len and e[at + 1] != '-') try w.writeByte('+');
            return w.writeAll(e[at + 1 ..]);
        }
        if (@floor(x) == x) return w.print("{d}", .{@as(i128, @intFromFloat(x))});
        return w.print("{d}", .{x});
    }
};

/// The refusal a NEW launch gets when the root's reported usage already
/// reached a hard limit; null lets the launch go ahead. Running children are
/// never touched.
pub fn launchBlock(a: Allocator, config: ?UsageBudget, totals: Totals) Error!?[]u8 {
    const c = config orelse return null;
    const state = usageState(c, totals);
    if (!state.exhausted) return null;
    return try usageExceededMessage(a, state);
}

// ---------------------------------------------------------------------------
// toolBudget
// ---------------------------------------------------------------------------

pub const default_block = [_][]const u8{ "read", "grep", "find", "ls" };

pub const Block = union(enum) {
    all,
    names: []const []const u8,
};

/// `hard` and `soft` are JS Numbers in the pin (`tool-budget.js:17-24` only
/// asks `Number.isInteger`), so they are f64: 5e9 and 1e100 are valid
/// budgets and every comparison is the pin's Number comparison.
pub const ToolBudget = struct {
    hard: f64,
    soft: ?f64 = null,
    block: Block = .{ .names = &default_block },
};

pub const ToolResult = struct {
    budget: ?ToolBudget = null,
    err: ?[]u8 = null,
};

/// `Number.isInteger`: a finite number without a fraction, of any size.
fn integer(v: Json) ?f64 {
    const f = number(v) orelse return null;
    return if (std.math.isFinite(f) and @floor(f) == f) f else null;
}

/// `validateToolBudgetConfig` (`tool-budget.js:17-42`). `names` of the result
/// are owned by `a`.
pub fn validateTool(a: Allocator, value: ?Json, label: []const u8, minimum_hard: i64) Error!ToolResult {
    const v = value orelse return .{};
    if (v != .object) return .{ .err = try std.fmt.allocPrint(a, "{s} must be an object with hard and optional soft/block.", .{label}) };
    const hard = if (v.object.get("hard")) |h| integer(h) else null;
    if (hard == null or hard.? < @as(f64, @floatFromInt(minimum_hard)))
        return .{ .err = try std.fmt.allocPrint(a, "{s}.hard must be an integer >= {d}.", .{ label, minimum_hard }) };
    var soft: ?f64 = null;
    if (v.object.get("soft")) |s| {
        const n = integer(s);
        if (n == null or n.? < 1)
            return .{ .err = try std.fmt.allocPrint(a, "{s}.soft must be an integer >= 1 when provided.", .{label}) };
        if (n.? > hard.?)
            return .{ .err = try std.fmt.allocPrint(a, "{s}.soft must be <= {s}.hard.", .{ label, label }) };
        soft = n;
    }
    var block: Block = .{ .names = &default_block };
    if (v.object.get("block")) |b| {
        switch (b) {
            .string => |s| {
                if (!std.mem.eql(u8, s, "*"))
                    return .{ .err = try std.fmt.allocPrint(a, "{s}.block must be \"*\" or an array of tool names.", .{label}) };
                block = .all;
            },
            .array => |items| {
                if (items.items.len == 0)
                    return .{ .err = try std.fmt.allocPrint(a, "{s}.block must contain at least one tool name.", .{label}) };
                var names: std.ArrayListUnmanaged([]const u8) = .empty;
                for (items.items) |item| {
                    const trimmed = if (item == .string) std.mem.trim(u8, item.string, " \t\r\n") else "";
                    if (trimmed.len == 0)
                        return .{ .err = try std.fmt.allocPrint(a, "{s}.block must contain non-empty tool names.", .{label}) };
                    var dup = false;
                    for (names.items) |n| dup = dup or std.mem.eql(u8, n, trimmed);
                    if (!dup) try names.append(a, try a.dupe(u8, trimmed));
                }
                block = .{ .names = try names.toOwnedSlice(a) };
            },
            else => return .{ .err = try std.fmt.allocPrint(a, "{s}.block must be \"*\" or an array of tool names.", .{label}) },
        }
    }
    return .{ .budget = .{
        .hard = hard.?,
        .soft = soft,
        .block = block,
    } };
}

pub const ToolOutcome = enum { within_budget, soft_reached, hard_blocked };

/// `toolBudgetState` (`tool-budget.js:49-57`).
pub fn toolOutcome(b: ToolBudget, tool_count: u64) ToolOutcome {
    const c: f64 = @floatFromInt(tool_count);
    if (c > b.hard) return .hard_blocked;
    if (b.soft != null and c >= b.soft.?) return .soft_reached;
    return .within_budget;
}

/// `shouldBlockToolForBudget` (`tool-budget.js:58-62`).
pub fn shouldBlock(b: ToolBudget, tool: []const u8, next_count: u64) bool {
    if (@as(f64, @floatFromInt(next_count)) <= b.hard) return false;
    switch (b.block) {
        .all => return true,
        .names => |names| {
            for (names) |n| if (std.mem.eql(u8, n, tool)) return true;
            return false;
        },
    }
}

fn plural(n: f64) []const u8 {
    return if (n == 1) "" else "s";
}

pub fn softNudge(a: Allocator, b: ToolBudget, tool_count: u64) Error![]u8 {
    const c: f64 = @floatFromInt(tool_count);
    return std.fmt.allocPrint(a, "Tool budget soft limit reached after {f} tool call{s} (soft {f}, hard {f}). Stop starting new browsing/search work and finalize from the context you already have.", .{ JsNumber{ .v = c }, plural(c), JsNumber{ .v = b.soft orelse 0 }, JsNumber{ .v = b.hard } });
}

pub fn blockedMessage(a: Allocator, b: ToolBudget, tool: []const u8, tool_count: u64) Error![]u8 {
    return blockedMessageN(a, b, tool, @floatFromInt(tool_count));
}

fn blockedMessageN(a: Allocator, b: ToolBudget, tool: []const u8, c: f64) Error![]u8 {
    return std.fmt.allocPrint(a, "Tool budget hard limit reached after {f} tool call{s} (hard {f}). The '{s}' tool is blocked so you can finalize from the context you already have.", .{ JsNumber{ .v = c }, plural(c), JsNumber{ .v = b.hard }, tool });
}

/// `isToolBudgetBlockedMessage` (`tool-budget.js:77-86`): the whole text must
/// be the runtime's message for this exact budget and tool, with a count past
/// the hard limit.
pub fn isBlockedMessage(a: Allocator, b: ToolBudget, result_text: []const u8, blocked_tool: ?[]const u8) Error!bool {
    const tool = std.mem.trim(u8, blocked_tool orelse return false, " \t\r\n");
    if (tool.len == 0) return false;
    const text = std.mem.trim(u8, result_text, " \t\r\n");
    const prefix = "Tool budget hard limit reached after ";
    if (!std.mem.startsWith(u8, text, prefix)) return false;
    var end: usize = prefix.len;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    // The pin's regex wants `(hard (\d+))`: a hard JS prints as `1e+21` or
    // larger never matches it.
    if (b.hard >= 1e21) return false;
    // `Number(blockedToolCount)` of a digit run: always a Number.
    if (end == prefix.len) return false;
    const count = std.fmt.parseFloat(f64, text[prefix.len..end]) catch return false;
    if (count <= b.hard) return false;
    const expected = try blockedMessageN(a, b, tool, count);
    defer a.free(expected);
    return std.mem.eql(u8, expected, text);
}

/// The child-side counter of `registerToolBudget`
/// (`subagent-prompt-runtime.js:373-396`): one `observe` per `tool_call`.
pub const ToolGate = struct {
    budget: ToolBudget,
    /// Not exact past 2^53: the pin's JS Number count stops growing at
    /// 2^53 (`n + 1 === n`), while this u64 keeps counting and is rounded to
    /// f64 for each comparison. Both need 2^53 tool calls in one run, which
    /// no run reaches; no upper limit is imposed here.
    count: u64 = 0,
    soft_nudged: bool = false,

    pub const Decision = struct {
        /// The steer message to send once the soft limit is reached.
        nudge: ?[]u8 = null,
        /// The reason the tool call is blocked with.
        block_reason: ?[]u8 = null,
    };

    pub fn observe(self: *ToolGate, a: Allocator, tool: []const u8) Error!Decision {
        self.count +|= 1;
        var d: Decision = .{};
        errdefer if (d.nudge) |n| a.free(n);
        if (self.budget.soft) |soft| {
            if (@as(f64, @floatFromInt(self.count)) >= soft and !self.soft_nudged) {
                self.soft_nudged = true;
                d.nudge = try softNudge(a, self.budget, self.count);
            }
        }
        if (shouldBlock(self.budget, tool, self.count)) d.block_reason = try blockedMessage(a, self.budget, tool, self.count);
        return d;
    }
};

// ---------------------------------------------------------------------------
// checkpointBeforeDeadlineMs
// ---------------------------------------------------------------------------

/// When the runner steers the child, as a delay from now, or null for none
/// (`subagent-runner.js:3133-3137`): the delay is `remaining - checkpoint`
/// and only a delay of a second or more is scheduled.
pub fn checkpointDelayMs(remaining_ms: i64, checkpoint_ms: ?i64) ?i64 {
    const cp = checkpoint_ms orelse return null;
    if (cp <= 0) return null;
    const delay = remaining_ms - cp;
    if (delay < 1_000) return null;
    return delay;
}

// ---------------------------------------------------------------------------
// RED tests (P20 codefix): extreme public JSON must not panic.
// ---------------------------------------------------------------------------

fn parseJson(a: Allocator, text: []const u8) !std.json.Parsed(Json) {
    return std.json.parseFromSlice(Json, a, text, .{});
}

test "P20 toolBudget hard and soft above u32 are accepted as the pin accepts them" {
    // tool-budget.js:17-24 only asks Number.isInteger and >= minimumHard:
    // a hard of 5e9 is a valid budget there, so it must be one here.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { text: []const u8, hard: f64, soft: ?f64 };
    for ([_]Case{
        .{ .text = "{\"hard\":5000000000}", .hard = 5000000000, .soft = null },
        .{ .text = "{\"hard\":4294967296}", .hard = 4294967296, .soft = null },
        .{ .text = "{\"hard\":5000000000.0}", .hard = 5000000000, .soft = null },
        .{ .text = "{\"hard\":5000000000,\"soft\":4294967296}", .hard = 5000000000, .soft = 4294967296 },
    }) |c| {
        const p = try parseJson(a, c.text);
        const r = try validateTool(a, p.value, "toolBudget", 1);
        try std.testing.expect(r.err == null);
        const b = r.budget orelse return error.TestExpectedBudget;
        try std.testing.expectEqual(c.hard, b.hard);
        if (c.soft) |s| try std.testing.expectEqual(s, b.soft.?) else try std.testing.expect(b.soft == null);
    }
}

test "P20 toolBudget hard beyond u64 (1e100) is accepted and gates by the pin's comparisons" {
    // Number.isInteger(1e100) is true in tool-budget.js, so 1e100 is valid.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parseJson(a, "{\"hard\":1e100,\"soft\":1e20}");
    const r = try validateTool(a, p.value, "toolBudget", 1);
    try std.testing.expect(r.err == null);
    const b = r.budget orelse return error.TestExpectedBudget;
    try std.testing.expectEqual(@as(f64, 1e100), b.hard);
    var gate = ToolGate{ .budget = b };
    const d = try gate.observe(a, "read");
    try std.testing.expect(d.nudge == null and d.block_reason == null);
    // A fractional hard is still not an integer.
    // Messages print the Number as JS would.
    const nudge = try softNudge(a, .{ .hard = 1e22, .soft = 5e9 }, 1);
    try std.testing.expect(std.mem.indexOf(u8, nudge, "1 tool call (soft 5000000000, hard 1e+22)") != null);
    const blocked = try blockedMessage(a, .{ .hard = 5e9 }, "read", 5000000001);
    try std.testing.expect(try isBlockedMessage(a, .{ .hard = 5e9 }, blocked, "read"));
    try std.testing.expect(!try isBlockedMessage(a, b, "Tool budget hard limit reached after 2 tool calls (hard 1e+100). The 'read' tool is blocked so you can finalize from the context you already have.", "read"));
    const q = try parseJson(a, "{\"hard\":1.5}");
    try std.testing.expectEqualStrings("toolBudget.hard must be an integer >= 1.", (try validateTool(a, q.value, "toolBudget", 1)).err.?);
}

test "P20 usage tokens add as the pin's f64 sum, past u64 without overflow" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const p = try parseJson(arena.allocator(), "{\"tokens\":{\"hard\":10}}");
    const v = try validateUsage(arena.allocator(), p.value, "usageBudget");
    const max = std.math.maxInt(u64);
    const s = usageState(v.budget.?, .{ .input_tokens = max, .output_tokens = max });
    try std.testing.expect(s.exhausted);
    try std.testing.expectEqual(Reason.tokens, s.reason.?);
}

test "P20 usage exhausted message survives totals at the top of u64" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const p = try parseJson(arena.allocator(), "{\"tokens\":{\"hard\":1e19}}");
    const v = try validateUsage(arena.allocator(), p.value, "usageBudget");
    // @floatFromInt(maxInt(u64)) rounds up to 2^64, outside u64.
    const msg = (try launchBlock(a, v.budget.?, .{ .input_tokens = std.math.maxInt(u64) })) orelse return error.TestExpectedError;
    defer a.free(msg);
    try std.testing.expect(std.mem.startsWith(u8, msg, "Usage budget exhausted: reported tokens "));
    // A hard limit of 1e300 written into a state by hand must not panic either.
    const huge: UsageState = .{
        .tokens = .{ .limit = .{ .hard = 1e300 }, .used = 1e300, .outcome = .hard_exceeded },
        .exhausted = true,
        .reason = .tokens,
    };
    const m2 = try usageExceededMessage(a, huge);
    defer a.free(m2);
    try std.testing.expect(std.mem.startsWith(u8, m2, "Usage budget exhausted: reported tokens "));
}

/// The steer message of the checkpoint (`subagent-runner.js:3146`).
pub fn checkpointMessage(a: Allocator, remaining_ms: i64) Error![]u8 {
    const clamped: i64 = @max(0, remaining_ms);
    const seconds = @divFloor(clamped + 500, 1000);
    return std.fmt.allocPrint(a, "Deadline checkpoint from the runner: this run is killed in about {d} seconds. Finish the current tool call only, then stop and reply with a handoff: changed files, build/test state, remaining work, and commit/PR state. Do not start new work.", .{seconds});
}
