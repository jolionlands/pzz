//! Slice C review P1-1: Pi's `grep` streams rg's `--json` output, stops and kills rg at the match limit, and an
//! abort kills a running rg (`grep.js:114-119,154-185`). These tests run real children: a pinned rg over a
//! tree with far more matches than the limit, a child that prints matches and then blocks (it must be killed at
//! the limit, not waited for), and a child that blocks silently (a cancel must kill it).
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("../tools.zig");
const path_guard = @import("path_guard.zig");
const pi_proc = @import("pi_proc.zig");
const pi_grep = @import("pi_grep.zig");
const pinned_tools = @import("../testutil/pinned.zig");

const Allocator = std.mem.Allocator;

fn requireWindows() !void {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
}

/// The pinned directory, after proving rg is there: without it these tests have
/// no child to run, so they skip (one line names the path).
fn pinnedDir(a: Allocator) ![]const u8 {
    const dir = try pinned_tools.dir(a);
    _ = try pinned_tools.require(a, dir, "rg");
    return dir;
}

/// A runner that records how the streaming run ended and how much stdout it kept.
const Spy = struct {
    end: ?pi_proc.StreamEnd = null,
    stdout_len: usize = 0,
    /// When set, the child that runs is this argv, not rg (a stand-in that prints matches and then blocks).
    stand_in: ?[]const []const u8 = null,

    fn stream(ctx: ?*anyopaque, alloc: Allocator, argv: []const []const u8, control: pi_proc.StreamControl) pi_proc.RunError!pi_proc.StreamResult {
        const self: *Spy = @ptrCast(@alignCast(ctx.?));
        const result = try pi_proc.runStreaming(alloc, self.stand_in orelse argv, control);
        self.end = result.end;
        self.stdout_len = result.run.stdout.len;
        return result;
    }

    fn run(_: ?*anyopaque, _: Allocator, _: []const []const u8) pi_proc.RunError!pi_proc.RunResult {
        return error.SpawnFailed;
    }

    fn runner(self: *Spy) pi_proc.Runner {
        return .{ .ctx = self, .run_fn = run, .stream_fn = stream };
    }
};

test "CC1c rg is stopped at the match limit: a tree with 120000 matches answers after 3" {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bin = try pinnedDir(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 120000 matching lines in one file (about 1.7 MB of rg JSON), then 3 more files.
    var big: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 120000) : (i += 1) try big.print(a, "needle line number {d}\n", .{i});
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "big.txt", .data = big.items });
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    var spy: Spy = .{};
    const outcome = try pi_grep.execute(std.testing.allocator, cwd, null, .{ .pattern = "needle", .path = "big.txt", .limit = 3 }, .{ .runner = spy.runner(), .bin_dir = bin }, null);
    defer outcome.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("big.txt:1: needle line number 0\nbig.txt:2: needle line number 1\nbig.txt:3: needle line number 2\n\n[3 matches limit reached. Use limit=6 for more, or refine pattern]", outcome.ok.text);
    try std.testing.expectEqualStrings("{\"matchLimitReached\":3}", outcome.ok.details_json.?);
    // The child was stopped, not waited for, and far less than the whole output was read.
    try std.testing.expectEqual(pi_proc.StreamEnd.stopped, spy.end.?);
    try std.testing.expect(spy.stdout_len < 1024 * 1024);
}

test "CC1c a child that prints matches and then blocks is killed at the limit, not waited for" {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bin = try pinnedDir(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a.txt", .data = "x\n" });
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const forward = try a.dupe(u8, cwd);
    std.mem.replaceScalar(u8, forward, '\\', '/');
    const script = try std.fmt.allocPrint(a, "1..5 | ForEach-Object {{ '{{\"type\":\"match\",\"data\":{{\"path\":{{\"text\":\"{s}/a.txt\"}},\"lines\":{{\"text\":\"x\\n\"}},\"line_number\":' + $_ + '}}}}' }}; Start-Sleep 60", .{forward});
    var spy: Spy = .{ .stand_in = &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script } };
    const started = std.Io.Clock.Timestamp.now(iog.get(), .awake);
    const outcome = try pi_grep.execute(std.testing.allocator, cwd, null, .{ .pattern = "x", .path = "a.txt", .limit = 2 }, .{ .runner = spy.runner(), .bin_dir = bin }, null);
    defer outcome.deinit(std.testing.allocator);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(iog.get(), .awake)).raw.toMilliseconds();
    try std.testing.expectEqualStrings("a.txt:1: x\na.txt:2: x\n\n[2 matches limit reached. Use limit=4 for more, or refine pattern]", outcome.ok.text);
    try std.testing.expectEqual(pi_proc.StreamEnd.stopped, spy.end.?);
    // The child sleeps 60 s; PowerShell start-up takes a few seconds at most.
    try std.testing.expect(elapsed_ms < 30_000);
}

const CancelAfter = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), @This().isCanceled).vt },
    polls: usize = 0,
    after: usize,
    fn isCanceled(self: *@This()) bool {
        self.polls += 1;
        return self.polls > self.after;
    }
};

test "CC3d an abort kills a running child that prints nothing, and grep answers Operation aborted" {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bin = try pinnedDir(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a.txt", .data = "x\n" });
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    var spy: Spy = .{ .stand_in = &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 60" } };
    // execute polls the cancel source a few times before the child runs; the runner then polls about every 50 ms.
    var cancel: CancelAfter = .{ .after = 6 };
    const started = std.Io.Clock.Timestamp.now(iog.get(), .awake);
    const outcome = try pi_grep.execute(std.testing.allocator, cwd, null, .{ .pattern = "x", .path = "a.txt" }, .{ .runner = spy.runner(), .bin_dir = bin }, &cancel.cancel_src);
    defer outcome.deinit(std.testing.allocator);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(iog.get(), .awake)).raw.toMilliseconds();
    try std.testing.expectEqualStrings("Operation aborted", outcome.failed.text);
    try std.testing.expectEqual(pi_proc.StreamEnd.canceled, spy.end.?);
    try std.testing.expect(elapsed_ms < 30_000);
}
