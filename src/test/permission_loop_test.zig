//! The permission modes at the loop: pz's own tools, run for real in a folder of
//! their own, with a person who answers from a list, or with nobody.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const core = @import("../core.zig");
const loop = core.loop;
const builtin_tools = core.tools.builtin;

const Quiet = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: loop.ModeEv) !void {}
};

const Person = struct {
    approver: loop.Approver = .{ .vt = &loop.Approver.BindAsk(@This(), check, ask).vt },
    yes: bool = true,
    fail: ?anyerror = null,
    stops: ?*Stop = null,
    asked: std.ArrayList(u8) = .empty,

    /// The native approval: no mode but `full` may come here.
    fn check(_: *@This(), _: loop.CmdCache.Key, _: bool) !void {
        return error.TestUnexpectedResult;
    }

    fn ask(self: *@This(), question: loop.Approver.Question) !void {
        try self.asked.print(testing.allocator, "{s}\n", .{question.text});
        if (self.stops) |stop| stop.on = true;
        if (self.fail) |err| return err;
        if (!self.yes) return error.ApprovalDenied;
    }

    fn expectAsked(self: *@This(), want: []const u8) !void {
        try testing.expectEqualStrings(want, self.asked.items);
        self.asked.clearRetainingCapacity();
    }
};

const Stop = struct {
    cancel_src: loop.CancelSrc = .{ .vt = &loop.CancelSrc.Bind(@This(), canceled).vt },
    on: bool = false,
    fn canceled(self: *@This()) bool {
        return self.on;
    }
};

/// A repository with pz started in `sub`, a file next to it, and a link from
/// `sub` to that place.
const Folder = struct {
    tmp: testing.TmpDir,
    guard: @import("../core/tools/path_guard.zig").CwdGuard,
    arena: std.mem.Allocator,
    cwd: []const u8,
    rt: builtin_tools.Runtime,
    quiet: Quiet = .{},
    stop: Stop = .{},
    pi: bool,
    mode: core.permission.Mode = .full,
    live: bool = false,
    person: ?*Person = null,
    calls: usize = 0,

    fn init(self: *Folder, arena: std.mem.Allocator, pi: bool) !void {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        for ([_][]const u8{ "repo/.git", "repo/sub", "repo/other" }) |dir| try iog.makePath(tmp.dir, dir);
        try iog.writeFile(tmp.dir, "repo/sub/a.txt", "one\n");
        if (builtin.os.tag != .windows) try tmp.dir.symLink(iog.get(), "../other", "repo/sub/out", .{ .is_directory = true });
        var sub = try tmp.dir.openDir(iog.get(), "repo/sub", .{});
        defer sub.close(iog.get());
        self.* = .{
            .tmp = tmp,
            .guard = try .enter(sub),
            .arena = arena,
            .cwd = try iog.realpathAlloc(arena, tmp.dir, "repo/sub"),
            .rt = builtin_tools.Runtime.init(.{
                .alloc = testing.allocator,
                .pi = if (pi) .{ .order = &.{ "read", "bash", "edit", "write", "ls", "grep", "find", "todo_write", "codemode" } } else null,
            }),
            .pi = pi,
        };
    }

    fn deinit(self: *Folder) void {
        self.rt.deinit();
        self.guard.deinit();
        self.tmp.cleanup();
    }

    /// What the model reads, and whether it is an error.
    fn run(self: *Folder, name: []const u8, args: []const u8) !struct { text: []const u8, err: bool } {
        self.calls += 1;
        const result = try loop.runTool(.{
            .alloc = testing.allocator,
            .sid = "modes",
            .pi_turns = self.pi,
            .cwd = self.cwd,
            .prompt = "test",
            .model = "m",
            .provider = undefined,
            .store = undefined,
            .reg = self.rt.registry(),
            .mode = &self.quiet.mode_sink,
            .cancel = &self.stop.cancel_src,
            .permission = .{ .mode = self.mode, .root = self.cwd, .live = self.live },
            .approval = .{ .loc = .{ .repo_root = self.cwd }, .policy = .{ .version = core.policy.ver_current } },
            .approver = if (self.person) |person| &person.approver else null,
        }, .{ .id = try std.fmt.allocPrint(self.arena, "call-{d}", .{self.calls}), .name = name, .args = args });
        defer result.deinit(testing.allocator);
        return .{ .text = try self.arena.dupe(u8, result.output), .err = result.is_err };
    }

    fn exists(self: *Folder, path: []const u8) bool {
        _ = self.tmp.dir.statFile(iog.get(), path, .{ .follow_symlinks = false }) catch return false;
        return true;
    }
};

const Call = struct { name: []const u8, args: []const u8, leaves: []const u8, inside: bool = false, edit: bool = false };
const calls = [_]Call{
    .{ .name = "write", .args = "{\"path\":\"new/b.txt\",\"content\":\"b\"}", .leaves = "repo/sub/new/b.txt", .inside = true, .edit = true },
    .{ .name = "write", .args = "{\"path\":\"../other/up.txt\",\"content\":\"b\"}", .leaves = "repo/other/up.txt", .edit = true },
    .{ .name = "write", .args = "{\"path\":\"out/link.txt\",\"content\":\"b\"}", .leaves = "repo/other/link.txt", .edit = true },
    .{ .name = "bash", .args = "{\"command\":\"echo hi > shell.txt\"}", .leaves = "repo/sub/shell.txt" },
};

test "PZZ-22 a Pi run does what its mode says, with a person and without one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the link and the shell line
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (std.enums.values(core.permission.Mode)) |mode| for ([_]?bool{ true, false, null }) |answer| for (calls) |call| {
        errdefer std.debug.print("{s} {any} {s} {s}\n", .{ @tagName(mode), answer, call.name, call.args });
        var folder: Folder = undefined;
        try folder.init(arena, true);
        defer folder.deinit();
        var person = Person{ .yes = answer orelse false };
        defer person.asked.deinit(testing.allocator);
        folder.mode = mode;
        folder.person = if (answer == null) null else &person;
        const asks = mode == .ask or (mode == .accept_edits and !call.inside);
        const got = try folder.run(call.name, call.args);
        const ran = !asks or answer == true;
        try testing.expectEqual(ran, folder.exists(call.leaves));
        try testing.expectEqual(!ran, got.err);
        try testing.expectEqual(asks and answer != null, person.asked.items.len != 0);
        if (ran) continue;
        try testing.expect(std.mem.startsWith(u8, got.text, if (answer == null) "approval required: " else "approval denied: "));
        try testing.expect(std.mem.indexOf(u8, got.text, core.permission.label(mode)) != null);
        if (answer == null) try testing.expect(std.mem.indexOf(u8, got.text, "there is no person to ask") != null);
    };
}

test "PZZ-22 reads run in every mode with nobody to ask, and an edit follows the same rule as a write" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var folder: Folder = undefined;
    try folder.init(arena_state.allocator(), true);
    defer folder.deinit();
    try iog.writeFile(folder.tmp.dir, "repo/other/x.txt", "one\n");
    for ([_]core.permission.Mode{ .ask, .accept_edits }) |mode| {
        folder.mode = mode;
        try testing.expectEqualStrings("one\n", (try folder.run("read", "{\"path\":\"../other/x.txt\"}")).text);
        try testing.expect(!(try folder.run("ls", "{}")).err);
        try testing.expect(!(try folder.run("todo_write", "{\"todos\":[{\"content\":\"c\",\"status\":\"pending\"}]}")).err);
    }
    const edit = "{{\"path\":\"{s}\",\"edits\":[{{\"oldText\":\"one\",\"newText\":\"two\"}}]}}";
    folder.mode = .ask;
    try testing.expect((try folder.run("edit", try std.fmt.allocPrint(folder.arena, edit, .{"a.txt"}))).err);
    folder.mode = .accept_edits;
    try testing.expect(!(try folder.run("edit", try std.fmt.allocPrint(folder.arena, edit, .{"a.txt"}))).err);
    try testing.expect((try folder.run("edit", try std.fmt.allocPrint(folder.arena, edit, .{"out/x.txt"}))).err);
    try testing.expectEqualStrings("one\n", try folder.tmp.dir.readFileAlloc(iog.get(), "repo/other/x.txt", folder.arena, .limited(100)));
}

test "PZZ-22 the question shows the whole command and the file that is really opened, every time" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var folder: Folder = undefined;
    try folder.init(arena, true);
    defer folder.deinit();
    var person = Person{ .yes = false };
    defer person.asked.deinit(testing.allocator);
    folder.person = &person;
    folder.mode = .ask;
    const long = try arena.alloc(u8, 3000);
    @memset(long, 'x');
    _ = try folder.run("bash", try std.fmt.allocPrint(arena, "{{\"command\":\"true {s}\"}}", .{long}));
    try person.expectAsked(try std.fmt.allocPrint(arena, "Run bash `true {s}`? The permission mode is \"ask\".\n", .{long}));
    _ = try folder.run("write", "{\"path\":\"@a.txt\",\"content\":\"b\"}");
    try person.expectAsked(try std.fmt.allocPrint(arena, "Run write {s}/a.txt? The permission mode is \"ask\".\n", .{folder.cwd}));
    folder.mode = .accept_edits;
    _ = try folder.run("write", "{\"path\":\"./out/../../other/b.txt\",\"content\":\"b\"}");
    try person.expectAsked(try std.fmt.allocPrint(arena, "Run write {s}/other/b.txt? The file is not inside the working folder. The permission mode is \"accept edits\".\n", .{std.fs.path.dirname(folder.cwd).?}));
    _ = try folder.run("write", "{\"path\":\".git/hooks/pre-commit\",\"content\":\"b\"}");
    try person.expectAsked(try std.fmt.allocPrint(arena, "Run write {s}/.git/hooks/pre-commit? The file belongs to git or to pz's own settings, where it can run commands later. The permission mode is \"accept edits\".\n", .{folder.cwd}));
    try testing.expect(!folder.exists("repo/sub/.git"));
    // A yes is for one call: the same command asks again.
    person.yes = true;
    for (0..2) |_| {
        try testing.expect(!(try folder.run("bash", "{\"command\":\"true\"}")).err);
        try person.expectAsked("Run bash `true`? The permission mode is \"accept edits\".\n");
    }
}

test "PZZ-23 a turn follows the mode of its session from one call to the next" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var folder: Folder = undefined;
    try folder.init(arena_state.allocator(), true);
    defer folder.deinit();
    const before = core.permission.current();
    defer core.permission.setCurrent(before);
    var person = Person{ .yes = false };
    defer person.asked.deinit(testing.allocator);
    folder.person = &person;
    folder.live = true;
    // The turn started in `full`. The person lowers the mode, and raises it.
    for ([_]core.permission.Mode{ .full, .ask, .accept_edits, .full }, 0..) |mode, at| {
        core.permission.setCurrent(mode);
        const got = try folder.run("bash", try std.fmt.allocPrint(folder.arena, "{{\"command\":\"echo hi > {d}.txt\"}}", .{at}));
        try testing.expectEqual(mode != .full, got.err);
        try testing.expectEqual(mode == .full, folder.exists(try std.fmt.allocPrint(folder.arena, "repo/sub/{d}.txt", .{at})));
        if (mode == .full) try person.expectAsked("") else {
            try person.expectAsked(try std.fmt.allocPrint(folder.arena, "Run bash `echo hi > {d}.txt`? The permission mode is \"{s}\".\n", .{ at, core.permission.label(mode) }));
            try testing.expect(std.mem.indexOf(u8, got.text, core.permission.label(mode)) != null);
        }
    }
    // A run that does not follow the session keeps the mode it was given.
    folder.live = false;
    core.permission.setCurrent(.ask);
    try testing.expect(!(try folder.run("bash", "{\"command\":\"true\"}")).err);
}

test "PZZ-22 a turn stopped at the question ends like one stopped at a tool" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var folder: Folder = undefined;
    try folder.init(arena_state.allocator(), true);
    defer folder.deinit();
    var person = Person{ .fail = error.Canceled };
    defer person.asked.deinit(testing.allocator);
    folder.person = &person;
    folder.mode = .ask;
    // The question fails for another reason than the turn's stop: no answer is
    // made up for it.
    try testing.expectError(error.Canceled, folder.run(calls[0].name, calls[0].args));
    person.stops = &folder.stop;
    const got = try folder.run(calls[0].name, calls[0].args);
    try testing.expect(got.err);
    try testing.expectEqualStrings("Operation aborted", got.text);
    try testing.expect(!folder.exists(calls[0].leaves));
}

test "PZZ-22 a script's calls are asked about one by one, and the script is not" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var folder: Folder = undefined;
    try folder.init(arena_state.allocator(), true);
    defer folder.deinit();
    folder.rt.pi.?.codemode.active = true;
    var person = Person{};
    defer person.asked.deinit(testing.allocator);
    const script = "{\"code\":\"const r = await tools.read({path:'a.txt'}); await tools.write({path:'s.txt',content:'s'}); await tools.bash({command:'echo hi > shell.txt'}); return 'through ' + r;\"}";
    // Nobody to ask: the read went through, the rest did not.
    for ([_]core.permission.Mode{ .ask, .accept_edits }) |mode| {
        folder.mode = mode;
        const got = try folder.run("codemode", script);
        try testing.expect(got.err);
        try testing.expect(std.mem.indexOf(u8, got.text, "there is no person to ask") != null);
        try testing.expectEqual(mode == .accept_edits, folder.exists("repo/sub/s.txt"));
        try testing.expect(!folder.exists("repo/sub/shell.txt"));
    }
    folder.person = &person;
    const got = try folder.run("codemode", script);
    try testing.expect(!got.err);
    try person.expectAsked("Run bash `echo hi > shell.txt`? The permission mode is \"accept edits\".\n");
    try testing.expect(folder.exists("repo/sub/shell.txt"));
}

test "PZZ-22 a native run keeps its own approval under full, and the mode decides under the others" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var folder: Folder = undefined;
    try folder.init(arena_state.allocator(), false);
    defer folder.deinit();
    const write = "{\"path\":\"n.txt\",\"content\":\"n\"}";
    const full = try folder.run("write", write);
    try testing.expect(full.err);
    try testing.expect(std.mem.endsWith(u8, full.text, " derived from untrusted input"));
    folder.mode = .ask;
    try testing.expect(std.mem.indexOf(u8, (try folder.run("write", write)).text, "there is no person to ask") != null);
    try testing.expect(!folder.exists("repo/sub/n.txt"));
    folder.mode = .accept_edits;
    try testing.expect(!(try folder.run("write", write)).err);
    try testing.expect(folder.exists("repo/sub/n.txt"));
    try testing.expect((try folder.run("write", "{\"path\":\"out/n.txt\",\"content\":\"n\"}")).err);
    try testing.expect((try folder.run("bash", "{\"cmd\":\"true\"}")).err);
    try testing.expect((try folder.run("web", "{\"method\":\"GET\",\"url\":\"http://127.0.0.1:1/\"}")).err);
}
