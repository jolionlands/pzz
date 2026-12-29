//! The question behind an MCP tool nobody has approved yet.
//!
//! The manager refuses such a tool unless its gate allows the call
//! (`core/mcp/manager.zig`). This gate asks the person at the run: allow it
//! once, allow it always in this project, or refuse it. A run with nobody to
//! ask (print, json, a pipe) has no question channel, and the call stays
//! refused.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const builtin_tools = core.tools.builtin;
const manager = core.mcp.manager;
const AskArgs = core.tools.Call.AskArgs;

/// The bytes of the call's arguments the question shows.
const max_args_shown: usize = 200;

pub const Asker = struct {
    gate: manager.Gate = .{ .vt = &manager.Gate.Bind(Asker, decide).vt },
    /// Tools run on several threads, so it must be thread-safe.
    alloc: std.mem.Allocator,
    /// The run's tools, which know where a question goes.
    tools: *const builtin_tools.Runtime,
    /// One question at a time.
    mu: std.Io.Mutex = .init,
    /// What was allowed for good, by server and tool: a call that waited while
    /// another call of the same tool was asked about does not ask again.
    allowed: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *Asker) void {
        var keys = self.allowed.keyIterator();
        while (keys.next()) |key| self.alloc.free(key.*);
        self.allowed.deinit(self.alloc);
    }

    fn decide(self: *Asker, req: manager.Request) anyerror!manager.Decision {
        const hook = self.tools.approval_ask orelse self.tools.ask_hook orelse return .deny;
        const key = try std.fmt.allocPrint(self.alloc, "{s}\x00{s}", .{ req.server, req.tool });
        defer self.alloc.free(key);

        try self.mu.lock(iog.get());
        defer self.mu.unlock(iog.get());
        if (req.can_remember and self.allowed.contains(key)) return .allow_always;

        const decision = try self.ask(hook, req);
        if (decision == .allow_always) {
            const owned = try self.alloc.dupe(u8, key);
            errdefer self.alloc.free(owned);
            try self.allowed.put(self.alloc, owned, {});
        }
        return decision;
    }

    fn ask(self: *Asker, hook: *builtin_tools.AskHook, req: manager.Request) !manager.Decision {
        const question = try questionText(self.alloc, req);
        defer self.alloc.free(question);
        const options: []const AskArgs.Option = &.{
            .{ .label = "Allow once" },
            .{ .label = "Allow always in this project" },
            .{ .label = "Refuse" },
        };
        const questions = [_]AskArgs.Question{.{
            .id = "mcp",
            .header = if (req.can_remember) "Allow this MCP tool?" else "Allow this MCP tool? This project's own files name the server, so pz asks every time.",
            .question = question,
            .options = if (req.can_remember) options else &.{ options[0], options[2] },
            .allow_other = false,
        }};
        const raw = while (true) {
            break hook.run(.{ .questions = &questions }) catch |err| switch (err) {
                // Another tool's question is on the screen. A canceled run ends
                // the wait: the hook answers `Canceled` then.
                error.AlreadyRunning => {
                    try iog.sleepNs(20 * std.time.ns_per_ms);
                    continue;
                },
                else => return err,
            };
        };
        defer self.alloc.free(raw);
        const Reply = struct { cancelled: bool = false, answers: []const struct { answer: []const u8 = "" } = &.{} };
        var reply = try std.json.parseFromSlice(Reply, self.alloc, raw, .{ .ignore_unknown_fields = true });
        defer reply.deinit();
        if (reply.value.cancelled or reply.value.answers.len != 1) return .deny;
        const answer = reply.value.answers[0].answer;
        if (std.mem.eql(u8, answer, options[0].label)) return .allow_once;
        if (req.can_remember and std.mem.eql(u8, answer, options[1].label)) return .allow_always;
        return .deny;
    }
};

/// `Run mcp <server> <tool>?`, with the arguments the model sent.
fn questionText(alloc: std.mem.Allocator, req: manager.Request) ![]u8 {
    const args = std.mem.trim(u8, req.args_json, " \t\r\n");
    if (args.len == 0 or std.mem.eql(u8, args, "{}")) return std.fmt.allocPrint(alloc, "Run mcp {s} {s}?", .{ req.server, req.tool });
    var end = @min(args.len, max_args_shown);
    while (end < args.len and end > 0 and args[end] & 0xC0 == 0x80) end -= 1;
    return std.fmt.allocPrint(alloc, "Run mcp {s} {s} with {s}{s}?", .{ req.server, req.tool, args[0..end], if (end < args.len) "…" else "" });
}

/// The root directory of the project around `cwd`: the nearest directory at or above `cwd` that
/// holds a `.git` or a `.jj`, else `cwd`. A linked worktree is a project of its
/// own.
pub fn projectRootAlloc(alloc: std.mem.Allocator, cwd: []const u8) ![]u8 {
    var dir = cwd;
    while (true) {
        for ([_][]const u8{ ".git", ".jj" }) |marker| {
            const path = try std.fs.path.join(alloc, &.{ dir, marker });
            defer alloc.free(path);
            if (iog.pathExistsAbsolute(path)) return alloc.dupe(u8, dir);
        }
        dir = std.fs.path.dirname(dir) orelse return alloc.dupe(u8, cwd);
    }
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

const Person = struct {
    ask_hook: builtin_tools.AskHook = .{ .vt = &builtin_tools.AskHook.Bind(@This(), run).vt },
    alloc: std.mem.Allocator = testing.allocator,
    /// The label the person picks; null is Esc.
    pick: ?[]const u8 = null,
    fail: ?anyerror = null,
    /// How often another question is in the way first.
    busy: usize = 0,
    asked: std.ArrayList(u8) = .empty,

    fn run(self: *Person, args: AskArgs) anyerror![]u8 {
        if (self.busy != 0) {
            self.busy -= 1;
            return error.AlreadyRunning;
        }
        if (self.fail) |err| return err;
        const q = args.questions[0];
        try self.asked.print(self.alloc, "{s}|{s}", .{ q.header, q.question });
        for (q.options) |option| try self.asked.print(self.alloc, "|{s}", .{option.label});
        try self.asked.append(self.alloc, '\n');
        const pick = self.pick orelse return self.alloc.dupe(u8, "{\"cancelled\":true,\"answers\":[]}");
        return std.fmt.allocPrint(self.alloc, "{{\"cancelled\":false,\"answers\":[{{\"id\":\"mcp\",\"answer\":{f},\"index\":0}}]}}", .{std.json.fmt(pick, .{})});
    }

    fn expectAsked(self: *Person, want: []const u8) !void {
        try testing.expectEqualStrings(want, self.asked.items);
        self.asked.clearRetainingCapacity();
    }
};

test "MCP-ASK the gate offers once, always in this project and refuse" {
    var rt = builtin_tools.Runtime.init(.{ .alloc = testing.allocator });
    defer rt.deinit();
    var asker = Asker{ .alloc = testing.allocator, .tools = &rt };
    defer asker.deinit();
    const gate = &asker.gate;
    const req = manager.Request{ .server = "docs", .tool = "search", .args_json = "{\"q\":\"zig\"}" };

    // Nobody to ask: refused.
    try testing.expectEqual(manager.Decision.deny, try gate.decide(req));

    var person = Person{};
    defer person.asked.deinit(testing.allocator);
    rt.ask_hook = &person.ask_hook;
    const shown = "Allow this MCP tool?|Run mcp docs search with {\"q\":\"zig\"}?|Allow once|Allow always in this project|Refuse\n";
    for ([_]struct { ?[]const u8, manager.Decision }{
        .{ null, .deny },
        .{ "Refuse", .deny },
        .{ "Yes", .deny },
        .{ "Allow once", .allow_once },
        .{ "Allow once", .allow_once },
    }) |case| {
        person.pick = case[0];
        try testing.expectEqual(case[1], try gate.decide(req));
        try person.expectAsked(shown);
    }
    // Another tool's question is in the way for a moment.
    person.busy = 2;
    person.pick = "Allow always in this project";
    try testing.expectEqual(manager.Decision.allow_always, try gate.decide(req));
    try person.expectAsked(shown);
    // Allowed for good: no second question for this tool, one for another.
    try testing.expectEqual(manager.Decision.allow_always, try gate.decide(req));
    try person.expectAsked("");
    person.pick = "Refuse";
    try testing.expectEqual(manager.Decision.deny, try gate.decide(.{ .server = "docs", .tool = "delete", .args_json = "{}" }));
    try person.expectAsked("Allow this MCP tool?|Run mcp docs delete?|Allow once|Allow always in this project|Refuse\n");
    // A canceled run is not an answer.
    person.fail = error.Canceled;
    try testing.expectError(error.Canceled, gate.decide(.{ .server = "docs", .tool = "delete" }));
}

test "MCP-ASK a server of the working directory is asked about every time" {
    var rt = builtin_tools.Runtime.init(.{ .alloc = testing.allocator });
    defer rt.deinit();
    var asker = Asker{ .alloc = testing.allocator, .tools = &rt };
    defer asker.deinit();
    var general = Person{ .pick = "Allow once" };
    defer general.asked.deinit(testing.allocator);
    var approvals = Person{ .pick = "Allow always in this project" };
    defer approvals.asked.deinit(testing.allocator);
    rt.ask_hook = &general.ask_hook;
    // The TUI has a channel of its own for approvals.
    rt.approval_ask = &approvals.ask_hook;
    const long: [max_args_shown]u8 = @splat('x');
    const args = "{\"text\":\"" ++ long ++ "\"}";
    // An answer that was not offered allows nothing.
    try testing.expectEqual(manager.Decision.deny, try asker.gate.decide(.{ .server = "local", .tool = "run", .args_json = args, .can_remember = false }));
    try general.expectAsked("");
    try approvals.expectAsked("Allow this MCP tool? This project's own files name the server, so pz asks every time.|Run mcp local run with " ++ args[0..max_args_shown] ++ "…?|Allow once|Refuse\n");
}

test "MCP-ASK a project is the repository around the working directory" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "repo/.git");
    try iog.makePath(tmp.dir, "repo/src/deep");
    try iog.makePath(tmp.dir, "repo/tree/lib");
    try iog.writeFile(tmp.dir, "repo/tree/.git", "gitdir: elsewhere");
    for ([_][2][]const u8{ .{ "repo", "repo" }, .{ "repo/src/deep", "repo" }, .{ "repo/tree/lib", "repo/tree" } }) |case| {
        const cwd = try iog.realpathAlloc(alloc, tmp.dir, case[0]);
        defer alloc.free(cwd);
        const want = try iog.realpathAlloc(alloc, tmp.dir, case[1]);
        defer alloc.free(want);
        const got = try projectRootAlloc(alloc, cwd);
        defer alloc.free(got);
        try testing.expectEqualStrings(want, got);
    }
}
