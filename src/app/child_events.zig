//! Reads the JSONL a child's `--mode json` run prints: the assistant text, the
//! summed usage, and the tool calls (fed to `subagent_budget.ToolGate`).
//! Two vocabularies exist: pz's own records (`{"type":"provider","event":
//! {"text":..}|{"usage":{in_tok..}}|{"tool_call":{..}}}`) and Pi 1.4.0's
//! (`message_end` carries `message.usage`, `tool_execution_start` the call).
const std = @import("std");
const agent = @import("../core/agent.zig");

pub const Call = struct { name: []u8 };

pub const Parsed = struct {
    text: []u8,
    usage: agent.Usage = .{},
    calls: []Call,

    pub fn deinit(self: *Parsed, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        for (self.calls) |c| alloc.free(c.name);
        alloc.free(self.calls);
    }
};

fn num(v: ?std.json.Value) u64 {
    const val = v orelse return 0;
    return switch (val) {
        .integer => |i| if (i < 0) 0 else @intCast(i),
        .float => |f| if (f < 0 or f >= 1.8e19) 0 else @intFromFloat(f),
        else => 0,
    };
}

fn field(v: std.json.Value, name: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(name);
}

/// `cost.total` (USD) as micro-USD. Non-finite, non-positive and out-of-range
/// values count as 0 rather than trapping the float-to-int conversion.
fn costMicro(cost: ?std.json.Value) u64 {
    const c = cost orelse return 0;
    const t = field(c, "total") orelse return 0;
    const f: f64 = switch (t) {
        .float => |x| x,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
    if (!std.math.isFinite(f) or f <= 0 or f > 1.8e13) return 0;
    return @intFromFloat(@round(f * 1_000_000.0));
}

fn addNative(u: *agent.Usage, o: std.json.Value) void {
    u.add(.{ .input = num(field(o, "in_tok")), .output = num(field(o, "out_tok")), .cache_read = num(field(o, "cache_read")), .cache_write = num(field(o, "cache_write")), .cost_micro_usd = costMicro(field(o, "cost")) });
}

fn addPi(u: *agent.Usage, o: std.json.Value) void {
    const micro = costMicro(field(o, "cost"));
    u.add(.{ .input = num(field(o, "input")), .output = num(field(o, "output")), .cache_read = num(field(o, "cacheRead")), .cache_write = num(field(o, "cacheWrite")), .cost_micro_usd = micro });
}

pub const ParseError = std.mem.Allocator.Error || error{ MalformedRecord, UnknownSchema };

/// Parses every record line of `bytes`. Lines that do not start with `{` are
/// banner text and are ignored; a line that does start with `{` must be JSON
/// (`error.MalformedRecord`) and name a string `type` (`error.UnknownSchema`).
/// Record types this reader does not use are skipped on purpose: Pi prints
/// many. The caller owns the result.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8) ParseError!Parsed {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text.deinit(alloc);
    var pi_text: ?[]u8 = null;
    defer if (pi_text) |t| alloc.free(t);
    var calls: std.ArrayListUnmanaged(Call) = .empty;
    errdefer {
        for (calls.items) |c| alloc.free(c.name);
        calls.deinit(alloc);
    }
    var usage: agent.Usage = .{};
    var pending: agent.Usage = .{};
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] != '{') continue;
        // A line that opens a record and is not JSON is a corrupt record: it
        // may have carried usage, so it fails the parse instead of vanishing.
        var doc = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.MalformedRecord,
        };
        defer doc.deinit();
        try one(alloc, doc.value, &text, &pi_text, &calls, &usage, &pending);
    }
    flushPending(&usage, &pending);
    const final = if (pi_text) |t| try alloc.dupe(u8, t) else try text.toOwnedSlice(alloc);
    text.deinit(alloc);
    return .{ .text = final, .usage = usage, .calls = try calls.toOwnedSlice(alloc) };
}

fn mergeMax(into: *agent.Usage, f: agent.Usage) void {
    into.input = @max(into.input, f.input);
    into.output = @max(into.output, f.output);
    into.cache_read = @max(into.cache_read, f.cache_read);
    into.cache_write = @max(into.cache_write, f.cache_write);
    into.cost_micro_usd = @max(into.cost_micro_usd, f.cost_micro_usd);
}

fn flushPending(total: *agent.Usage, pending: *agent.Usage) void {
    total.add(pending.*);
    pending.* = .{};
}

fn one(alloc: std.mem.Allocator, v: std.json.Value, text: *std.ArrayListUnmanaged(u8), pi_text: *?[]u8, calls: *std.ArrayListUnmanaged(Call), usage: *agent.Usage, pending: *agent.Usage) !void {
    // Valid JSON of a record always names its type; a record that does not is
    // an unknown schema, not something to skip.
    const typ = switch (field(v, "type") orelse return error.UnknownSchema) {
        .string => |s| s,
        else => return error.UnknownSchema,
    };
    if (std.mem.eql(u8, typ, "provider")) {
        const ev = field(v, "event") orelse return;
        if (field(ev, "text")) |t| if (t == .string) try text.appendSlice(alloc, t.string);
        // Native usage frames are cumulative within one provider request (a
        // stream may emit several): keep the field-wise maximum as the
        // request's usage and fold it into the total at the request's stop.
        if (field(ev, "usage")) |u| {
            var frame: agent.Usage = .{};
            addNative(&frame, u);
            mergeMax(&pending.*, frame);
        }
        if (field(ev, "stop") != null) flushPending(usage, pending);
        if (field(ev, "tool_call")) |tc| try addCall(alloc, calls, field(tc, "name"));
    } else if (std.mem.eql(u8, typ, "message_end")) {
        const msg = field(v, "message") orelse return;
        const role = field(msg, "role") orelse return;
        if (role != .string or !std.mem.eql(u8, role.string, "assistant")) return;
        if (field(msg, "usage")) |u| addPi(usage, u);
        const content = field(msg, "content") orelse return;
        if (content != .array) return;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(alloc);
        for (content.array.items) |blk| {
            const kind = field(blk, "type") orelse continue;
            if (kind != .string or !std.mem.eql(u8, kind.string, "text")) continue;
            if (field(blk, "text")) |t| if (t == .string) try buf.appendSlice(alloc, t.string);
        }
        if (pi_text.*) |old| alloc.free(old);
        pi_text.* = try buf.toOwnedSlice(alloc);
    } else if (std.mem.eql(u8, typ, "tool_execution_start")) {
        try addCall(alloc, calls, field(v, "toolName"));
    }
}

fn addCall(alloc: std.mem.Allocator, calls: *std.ArrayListUnmanaged(Call), name: ?std.json.Value) !void {
    const n = name orelse return;
    if (n != .string) return;
    const dup = try alloc.dupe(u8, n.string);
    errdefer alloc.free(dup);
    try calls.append(alloc, .{ .name = dup });
}
