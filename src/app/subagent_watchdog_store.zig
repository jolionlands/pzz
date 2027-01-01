//! Row P20, part C (`P20-C`): the main watchdog's view of the run.
//!
//! The package's watchdog listens to Pi's events: `before_agent_start`,
//! `turn_end`, `tool_result` and `agent_end` (`register-main.js:571-603`). pz's
//! run records the same happenings as session events (the user's prompt, the
//! assistant's text, the tool calls and their results, the stop of a turn), so
//! this store sits in front of the session store, hands every event on, and
//! tells the watchdog what Pi would have told it: a `prompt` starts an agent
//! run, a `stop` ends a turn (Pi's `turn_end` carries the assistant message and
//! the tool results), and a `stop` that is not a request for tools ends the
//! run (`agent_end`), where the boundary review runs.
const std = @import("std");
const core = @import("../core.zig");
const cmds = @import("subagents_cmds.zig");
const wd = @import("subagent_watchdog.zig");

const Allocator = std.mem.Allocator;
const Json = std.json.Value;

pub const Store = struct {
    session_store: core.session.SessionStore = .{ .vt = &core.session.SessionStore.BindThrough(@This(), append, replay, deinit).vt },
    inner: *core.session.SessionStore,
    alloc: Allocator,
    cwd: []const u8,
    /// The assistant's text of the turn so far.
    text: std.ArrayListUnmanaged(u8) = .empty,
    /// The turn's content blocks after the text: tool calls.
    calls: std.ArrayListUnmanaged(Call) = .empty,
    results: std.ArrayListUnmanaged(Result) = .empty,

    const Call = struct { id: []u8, name: []u8, args: []u8 };
    const Result = struct { id: []u8, output: []u8, is_err: bool, details: ?[]u8 };

    pub fn init(alloc: Allocator, inner: *core.session.SessionStore, cwd: []const u8) Store {
        return .{ .inner = inner, .alloc = alloc, .cwd = cwd };
    }

    fn runtime() ?*wd.Runtime {
        return cmds.watchdogRuntime(cmds.Ctx.fromGlobals(std.heap.page_allocator)) catch null;
    }

    fn clearTurn(self: *Store) void {
        self.text.clearRetainingCapacity();
        for (self.calls.items) |call| {
            self.alloc.free(call.id);
            self.alloc.free(call.name);
            self.alloc.free(call.args);
        }
        self.calls.clearRetainingCapacity();
        for (self.results.items) |result| {
            self.alloc.free(result.id);
            self.alloc.free(result.output);
            if (result.details) |details| self.alloc.free(details);
        }
        self.results.clearRetainingCapacity();
    }

    fn append(self: *Store, sid: []const u8, event: core.session.Event) !void {
        try self.inner.append(sid, event);
        self.watch(event) catch {};
    }

    fn replay(self: *Store, sid: []const u8) !*core.session.Reader {
        return self.inner.replay(sid);
    }

    fn deinit(self: *Store) void {
        self.clearTurn();
        self.text.deinit(self.alloc);
        self.calls.deinit(self.alloc);
        self.results.deinit(self.alloc);
        self.inner.deinit();
    }

    /// What the event means to the watchdog.
    fn watch(self: *Store, event: core.session.Event) !void {
        // A record a tool saves for itself arrives on that tool's thread and
        // says nothing to the watchdog, whose turn state is the turn's alone.
        if (event.data == .noop) return;
        const rt = runtime() orelse return;
        try self.watchWithRuntime(rt, event);
    }

    fn watchWithRuntime(self: *Store, rt: *wd.Runtime, event: core.session.Event) !void {
        switch (event.data) {
            .prompt => |prompt| {
                if (event.steering_prompt) return;
                self.clearTurn();
                try rt.beforeAgentStart(prompt.text, self.cwd);
            },
            .text => |chunk| try self.text.appendSlice(self.alloc, chunk.text),
            .tool_call => |call| try self.calls.append(self.alloc, .{
                .id = try self.alloc.dupe(u8, call.id),
                .name = try self.alloc.dupe(u8, call.name),
                .args = try self.alloc.dupe(u8, call.args),
            }),
            .tool_result => |result| {
                try self.results.append(self.alloc, .{
                    .id = try self.alloc.dupe(u8, result.id),
                    .output = try self.alloc.dupe(u8, result.output),
                    .is_err = result.is_err,
                    .details = if (result.details_json) |details| try self.alloc.dupe(u8, details) else null,
                });
                try rt.toolResult(self.cwd);
            },
            .stop => |stop| {
                try self.endTurn(rt);
                if (stop.reason != .tool) try rt.agentEnd(self.cwd);
            },
            else => {},
        }
    }

    /// Pi's `turn_end` event: the assistant message and the tool results.
    fn endTurn(self: *Store, rt: *wd.Runtime) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var content = std.json.Array.init(a);
        if (self.text.items.len != 0) {
            var block: std.json.ObjectMap = .empty;
            try block.put(a, "type", .{ .string = "text" });
            try block.put(a, "text", .{ .string = self.text.items });
            try content.append(.{ .object = block });
        }
        for (self.calls.items) |call| {
            var block: std.json.ObjectMap = .empty;
            try block.put(a, "type", .{ .string = "toolCall" });
            try block.put(a, "id", .{ .string = call.id });
            try block.put(a, "name", .{ .string = call.name });
            const parsed = std.json.parseFromSlice(Json, a, call.args, .{}) catch null;
            try block.put(a, "arguments", if (parsed) |p| p.value else Json{ .string = call.args });
            try content.append(.{ .object = block });
        }
        var message: std.json.ObjectMap = .empty;
        try message.put(a, "role", .{ .string = "assistant" });
        try message.put(a, "content", .{ .array = content });
        try message.put(a, "stopReason", .{ .string = if (self.calls.items.len == 0) "stop" else "toolUse" });
        var results = std.json.Array.init(a);
        for (self.results.items) |result| {
            var item: std.json.ObjectMap = .empty;
            try item.put(a, "role", .{ .string = "toolResult" });
            try item.put(a, "toolCallId", .{ .string = result.id });
            var name: []const u8 = "tool";
            for (self.calls.items) |call| {
                if (std.mem.eql(u8, call.id, result.id)) name = call.name;
            }
            try item.put(a, "toolName", .{ .string = name });
            var parts = std.json.Array.init(a);
            var part: std.json.ObjectMap = .empty;
            try part.put(a, "type", .{ .string = "text" });
            try part.put(a, "text", .{ .string = result.output });
            try parts.append(.{ .object = part });
            try item.put(a, "content", .{ .array = parts });
            try item.put(a, "isError", .{ .bool = result.is_err });
            if (result.details) |details| {
                if (std.json.parseFromSlice(Json, a, details, .{})) |p| try item.put(a, "details", p.value) else |_| {}
            }
            try results.append(.{ .object = item });
        }
        var event: std.json.ObjectMap = .empty;
        try event.put(a, "type", .{ .string = "turn_end" });
        try event.put(a, "message", .{ .object = message });
        try event.put(a, "toolResults", .{ .array = results });
        try rt.turnEnd(.{ .object = event }, self.cwd);
        self.clearTurn();
    }
};

test "PZZ tool steering keeps watchdog cadence and tool observations in the same run" {
    const iog = @import("iog");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const Probe = struct {
        fn review(_: ?*anyopaque, _: *wd.Runtime, _: wd.ReviewRequest) wd.ReviewResult {
            return .{ .failed = "unexpected review" };
        }
    };
    const rt = try wd.Runtime.init(alloc, cwd, cwd, .{ .review = Probe.review });
    defer rt.deinit();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    var fs = try core.session.FsStore.init(.{ .alloc = alloc, .dir = dir });
    defer fs.deinit();
    var store = Store.init(alloc, fs.sessionStore(), cwd);
    defer store.text.deinit(alloc);
    try store.watchWithRuntime(rt, .{ .data = .{ .prompt = .{ .text = "initial" } } });
    rt.tool_results_this_run = 1;
    try store.watchWithRuntime(rt, .{ .data = .{ .text = .{ .text = "in progress" } } });
    try store.watchWithRuntime(rt, .{ .steering_prompt = true, .data = .{ .prompt = .{ .text = "redirect" } } });
    try std.testing.expectEqual(@as(u64, 1), rt.tool_results_this_run);
    try std.testing.expectEqualStrings("in progress", store.text.items);
    try store.watchWithRuntime(rt, .{ .data = .{ .prompt = .{ .text = "new run" } } });
    try std.testing.expectEqual(@as(u64, 0), rt.tool_results_this_run);
    try std.testing.expectEqual(@as(usize, 0), store.text.items.len);
}

test "WRAPPED-VIEW a store in front of the session store still replays a view, not the whole session" {
    const iog = @import("iog");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    var fs = try core.session.FsStore.init(.{ .alloc = alloc, .dir = dir });
    defer fs.deinit();
    const inner = fs.sessionStore();
    const big = try alloc.alloc(u8, 300 * 1024);
    defer alloc.free(big);
    @memset(big, 'x');
    try inner.append("s1", .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "run it" } } });
    try inner.append("s1", .{ .at_ms = 2, .data = .{ .tool_call = .{ .id = "c1", .name = "bash", .args = "{\"command\":\"ls\"}" } } });
    try inner.append("s1", .{ .at_ms = 3, .data = .{ .tool_result = .{ .id = "c1", .output = big } } });
    try inner.append("s1", .{ .at_ms = 4, .data = .{ .text = .{ .text = "done" } } });

    // The wrapper's own deinit would close the inner store: it is not called.
    var wrapped = Store.init(alloc, inner, "/w");
    var view = try wrapped.session_store.replayView("s1");
    defer view.deinit();
    var seen: usize = 0;
    while (try view.next()) |ev| {
        if (ev.data != .tool_result) continue;
        seen += 1;
        try std.testing.expect(ev.data.tool_result.output.len < 10 * 1024);
    }
    try std.testing.expectEqual(@as(usize, 1), seen);
}
