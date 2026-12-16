//! MEM-PTY: a small chat must not cost memory in proportion to the number of turns.
//!
//! The owner's pz held about 1 GB (private bytes 427 MB at 40 minutes on Windows, where the working
//! set had been trimmed to 8 MB) in a small chat. The interactive run's allocator was an arena, so
//! every `free` was a no-op, and every turn replayed the whole session file and parsed it again for
//! the compaction check, into memory that was never returned (diagnosis on branch `mem-diag`: on a
//! ReleaseSafe build, 40 turns of a stub chat with a 1.3 MB session held 2.1 GB, 98 % of it memory
//! the code had already freed).
//!
//! Drive the real binary through a terminal with streamed loopback replies.
//! Compare private memory after warm-up and at the end using anonymous RSS
//! plus swap on Linux and committed private bytes on Windows. These measure
//! growth within each run. The two OS counters are not interchangeable.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const stream = @import("pty_stream_test.zig");

const H = harness.tui;
const is_win = builtin.os.tag == .windows;
const ready = if (is_win) "%/" else "startup help";
const enter = if (is_win) "\r" else "\n";
const InteractiveStep = H.InteractiveStep;

const turns: usize = 34;
const warm: usize = 4;
/// Allow for allocator and debug-build variation. Windows counts
/// committed pages even when they are not in the working set.
const bound_kib: u64 = if (is_win) 64 * 1024 else 10 * 1024;

const lexicon = [_][]const u8{ "alpha", "bravo", "charlie", "delta", "echo" };

/// `n` words cycling through the lexicon, then `last`.
fn wordList(alloc: std.mem.Allocator, n: usize, last: ?[]const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(alloc);
    var k: usize = 0;
    while (k < n) : (k += 1) try list.append(alloc, lexicon[k % lexicon.len]);
    if (last) |word| try list.append(alloc, word);
    return list.toOwnedSlice(alloc);
}

// A no-op save path would make this workload much cheaper. Check that
// the session on disk contains the final assistant reply after shutdown.
fn savedLast(alloc: std.mem.Allocator, path: []const u8, last: []const u8) !bool {
    var dir = try iog.cwd().openDir(iog.get(), path, .{ .iterate = true });
    defer dir.close(iog.get());
    var it = dir.iterate();
    while (try it.next(iog.get())) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const data = try dir.readFileAlloc(iog.get(), entry.name, alloc, .limited(4 << 20));
        defer alloc.free(data);
        if (std.mem.indexOf(u8, data, last) != null) return true;
    }
    return false;
}

test "MEM-PTY: private memory stays flat over 34 turns of a small chat" {
    if (builtin.os.tag != .linux and !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    try iog.makePath(tmp.dir, "sessions");
    const sessions = try iog.realpathAlloc(alloc, tmp.dir, "sessions");
    defer alloc.free(sessions);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    const thinking = try wordList(alloc, 30, null);
    defer alloc.free(thinking);
    const answer = try wordList(alloc, 120, "zulu");
    defer alloc.free(answer);
    var stub = stream.SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        // A Windows timer tick for every SSE delta exceeds ConPTY's
        // watchdog. Keep all 151 deltas but send them back to back there.
        .gap_ms = if (is_win) 0 else 1,
        .words = answer,
        .thinking = thinking,
        .serves = turns,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":128000,\"maxTokens\":4096,\"reasoning\":true}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();

    var steps: std.ArrayList(InteractiveStep) = .empty;
    defer steps.deinit(alloc);
    var texts: std.ArrayList([]u8) = .empty;
    defer {
        for (texts.items) |t| alloc.free(t);
        texts.deinit(alloc);
    }
    try steps.append(alloc, .{ .wait_for = .{ .text = ready, .timeout_ms = 15000 } });
    var i: usize = 0;
    while (i < turns) : (i += 1) {
        const say = try std.fmt.allocPrint(alloc, "turn {d} please explain allocators" ++ enter, .{i});
        try texts.append(alloc, say);
        try steps.append(alloc, .{ .inject = say });
        // With several connections the stub tags each answer word with the connection's index.
        const seen = try std.fmt.allocPrint(alloc, "zulu{d}", .{i});
        try texts.append(alloc, seen);
        try steps.append(alloc, .{ .wait_for = .{ .text = seen, .timeout_ms = 30000 } });
        try steps.append(alloc, .{ .sleep = 300 });
        // A streamed word is visible before the turn has finished saving.
        // Sample between turns, after the busy row has disappeared.
        if (i + 1 == warm or i + 1 == turns) {
            for ([_][]const u8{ "Streaming", "Working", "Finishing" }) |busy| {
                try steps.append(alloc, if (is_win)
                    .{ .wait_gone = .{ .text = busy, .timeout_ms = 10000 } }
                else
                    .{ .wait_for = .{ .text = busy, .visible = false, .timeout_ms = 10000 } });
            }
        }
        if (i + 1 == warm) try steps.append(alloc, .{ .sample_private = "warm" });
    }
    try steps.append(alloc, .{ .sample_private = "end" });
    try steps.append(alloc, .{ .inject = "\x03\x03\x03" });
    try steps.append(alloc, .{ .sleep = 500 });

    const thread = try std.Thread.spawn(.{}, stream.SlowSse.serve, .{&stub});
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--provider", "acme", "--model", "m", "--session-dir", sessions,
    }, steps.items) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    const term = if (is_win) out.term orelse return error.ChildDidNotExit else out.term;
    try std.testing.expect(term == .exited and term.exited == 0);
    const last = texts.items[texts.items.len - 1];
    try std.testing.expect(std.mem.indexOf(u8, out.output, last) != null);
    try std.testing.expect(try savedLast(alloc, sessions, last));
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const warm_kib = try std.fmt.parseInt(u64, out.snapshots[0].grid, 10);
    const end_kib = try std.fmt.parseInt(u64, out.snapshots[1].grid, 10);
    std.debug.print("MEM-PTY: private {d} KiB after {d} turns, {d} KiB after {d}\n", .{ warm_kib, warm, end_kib, turns });
    // A procfs that gave no figure would make the bound vacuous.
    try std.testing.expect(warm_kib > 1024 and end_kib > 1024);
    try std.testing.expect(end_kib < warm_kib + bound_kib);
}
