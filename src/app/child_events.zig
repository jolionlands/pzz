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

/// Shared parser for a complete fixture and the running child's record stream.
/// The caller owns each returned document only until it finishes inspecting it.
pub const Collector = struct {
    alloc: std.mem.Allocator,
    text: std.ArrayListUnmanaged(u8) = .empty,
    pi_text: ?[]u8 = null,
    calls: std.ArrayListUnmanaged(Call) = .empty,
    usage: agent.Usage = .{},
    pending: agent.Usage = .{},
    track_calls: bool = true,
    /// What the server said when the latest request failed. A later answer
    /// clears it.
    failure: ?[]u8 = null,

    pub fn deinit(self: *Collector) void {
        self.text.deinit(self.alloc);
        if (self.pi_text) |t| self.alloc.free(t);
        if (self.failure) |t| self.alloc.free(t);
        for (self.calls.items) |call| self.alloc.free(call.name);
        self.calls.deinit(self.alloc);
    }

    pub fn record(self: *Collector, line: []const u8) ParseError!?std.json.Parsed(std.json.Value) {
        if (line.len == 0 or line[0] != '{') return null;
        var doc = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.MalformedRecord,
        };
        errdefer doc.deinit();
        try one(self.alloc, doc.value, &self.text, &self.pi_text, if (self.track_calls) &self.calls else null, &self.usage, &self.pending);
        try self.noteFailure(doc.value);
        return doc;
    }

    fn noteFailure(self: *Collector, v: std.json.Value) std.mem.Allocator.Error!void {
        const typ = string(v, "type") orelse return;
        const why: ?[]const u8 = if (std.mem.eql(u8, typ, "message_end")) blk: {
            const msg = field(v, "message") orelse return;
            if (!std.mem.eql(u8, string(msg, "role") orelse return, "assistant")) return;
            if (!std.mem.eql(u8, string(msg, "stopReason") orelse "", "error")) break :blk null;
            break :blk string(msg, "errorMessage") orelse "The model's answer ended with an error.";
        } else if (std.mem.eql(u8, typ, "provider")) blk: {
            const ev = field(v, "event") orelse return;
            if (string(ev, "err")) |text| break :blk text;
            if (field(ev, "text") == null and field(ev, "tool_call") == null) return;
            break :blk null;
        } else return;
        const next = if (why) |text| blk: {
            var end = @min(text.len, 4096);
            while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
            break :blk try self.alloc.dupe(u8, text[0..end]);
        } else null;
        if (self.failure) |old| self.alloc.free(old);
        self.failure = next;
    }

    /// What the run used so far, the request that is open included.
    pub fn spent(self: *Collector) agent.Usage {
        flushPending(&self.usage, &self.pending);
        return self.usage;
    }

    /// The failure the run ended with, now the caller's.
    pub fn takeFailure(self: *Collector) ?[]u8 {
        defer self.failure = null;
        return self.failure;
    }

    pub fn finish(self: *Collector) ParseError!Parsed {
        flushPending(&self.usage, &self.pending);
        const final = if (self.pi_text) |text| blk: {
            self.pi_text = null;
            break :blk text;
        } else try self.text.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(final);
        return .{ .text = final, .usage = self.usage, .calls = try self.calls.toOwnedSlice(self.alloc) };
    }
};

fn string(v: std.json.Value, key: []const u8) ?[]const u8 {
    const item = field(v, key) orelse return null;
    return if (item == .string) item.string else null;
}

/// Only visible assistant text is eligible for a preview. Tool arguments,
/// thinking, user messages, usage and message_end are never forwarded.
pub fn delta(v: std.json.Value) ?[]const u8 {
    const typ = string(v, "type") orelse return null;
    if (std.mem.eql(u8, typ, "provider")) return string(field(v, "event") orelse return null, "text");
    if (!std.mem.eql(u8, typ, "message_update")) return null;
    const ev = field(v, "assistantMessageEvent") orelse return null;
    const kind = string(ev, "type") orelse return null;
    if (!std.mem.eql(u8, kind, "text_delta")) return null;
    return string(ev, "delta");
}

/// The tool a record starts, in either vocabulary, with its raw arguments: an
/// object in Pi's records, a JSON text in pz's own.
pub const ToolStart = struct { name: []const u8, args: ?std.json.Value };

pub fn toolStart(v: std.json.Value) ?ToolStart {
    const typ = string(v, "type") orelse return null;
    if (std.mem.eql(u8, typ, "tool_execution_start"))
        return .{ .name = string(v, "toolName") orelse return null, .args = field(v, "args") };
    if (!std.mem.eql(u8, typ, "provider")) return null;
    const call = field(field(v, "event") orelse return null, "tool_call") orelse return null;
    return .{ .name = string(call, "name") orelse return null, .args = field(call, "args") };
}

/// The wait a record announces before the same request goes out again.
pub const RetryWait = struct { delay_ms: i64, reason: []const u8 };

pub fn retryWait(v: std.json.Value) ?RetryWait {
    const typ = string(v, "type") orelse return null;
    if (!std.mem.eql(u8, typ, "auto_retry_start")) return null;
    const delay = field(v, "delayMs") orelse return null;
    return .{ .delay_ms = if (delay == .integer) delay.integer else 0, .reason = string(v, "errorMessage") orelse "" };
}

/// Whether a record ends such a wait: the new answer starts, or the last try
/// failed. `auto_retry_end` alone comes only after the whole answer.
pub fn retryOver(v: std.json.Value) bool {
    const typ = string(v, "type") orelse return false;
    return std.mem.eql(u8, typ, "turn_start") or std.mem.eql(u8, typ, "auto_retry_end");
}

/// The tokens of the provider request a record closes: what it read, cached or
/// not, plus what it wrote. Null for a record without usage.
pub fn requestTokens(v: std.json.Value) ?u64 {
    var u: agent.Usage = .{};
    const typ = string(v, "type") orelse return null;
    if (std.mem.eql(u8, typ, "provider")) {
        addNative(&u, field(field(v, "event") orelse return null, "usage") orelse return null);
    } else if (std.mem.eql(u8, typ, "message_end")) {
        const msg = field(v, "message") orelse return null;
        const role = string(msg, "role") orelse return null;
        if (!std.mem.eql(u8, role, "assistant")) return null;
        addPi(&u, field(msg, "usage") orelse return null);
    } else return null;
    const total = u.input +| u.output +| u.cache_read +| u.cache_write;
    return if (total == 0) null else total;
}

/// The arguments that say what a tool call works on, most telling first.
const telling = [_][]const u8{
    "file_path", "command", "cmd",   "pattern", "query",  "queries", "url",  "urls", "path",
    "agent",     "task",    "tasks", "id",      "prompt", "message", "code", "name", "text",
};

/// The argument to show beside a tool's name: borrowed from `args`, or from
/// `arena` when they are JSON text. Empty when no argument is telling.
pub fn toolDetail(arena: std.mem.Allocator, args: ?std.json.Value) std.mem.Allocator.Error![]const u8 {
    var value = args orelse return "";
    if (value == .string) {
        value = std.json.parseFromSliceLeaky(std.json.Value, arena, value.string, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Not JSON: a bare command is its own description.
            else => return value.string,
        };
    }
    for (telling) |key| {
        var found = field(value, key) orelse continue;
        if (found == .array and found.array.items.len != 0) found = found.array.items[0];
        if (found == .string and found.string.len != 0) return found.string;
    }
    return "";
}

pub fn parse(alloc: std.mem.Allocator, bytes: []const u8) ParseError!Parsed {
    var collector = Collector{ .alloc = alloc };
    defer collector.deinit();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (try collector.record(line)) |doc| doc.deinit();
    }
    return collector.finish();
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

fn one(alloc: std.mem.Allocator, v: std.json.Value, text: *std.ArrayListUnmanaged(u8), pi_text: *?[]u8, calls: ?*std.ArrayListUnmanaged(Call), usage: *agent.Usage, pending: *agent.Usage) !void {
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
        if (field(ev, "tool_call")) |tc| if (calls) |list| try addCall(alloc, list, field(tc, "name"));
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
        const next = try buf.toOwnedSlice(alloc);
        if (pi_text.*) |old| alloc.free(old);
        pi_text.* = next;
    } else if (std.mem.eql(u8, typ, "tool_execution_start")) {
        if (calls) |list| try addCall(alloc, list, field(v, "toolName"));
    }
}

fn addCall(alloc: std.mem.Allocator, calls: *std.ArrayListUnmanaged(Call), name: ?std.json.Value) !void {
    const n = name orelse return;
    if (n != .string) return;
    const dup = try alloc.dupe(u8, n.string);
    errdefer alloc.free(dup);
    try calls.append(alloc, .{ .name = dup });
}
