//! MEM-PTY: a small chat must not cost memory in proportion to the number of turns.
//!
//! The owner's pz held about 1 GB (private bytes 427 MB at 40 minutes on Windows, where the working
//! set had been trimmed to 8 MB) in a small chat. The interactive run's allocator was an arena, so
//! every `free` was a no-op, and every turn replayed the whole session file and parsed it again for
//! the compaction check, into memory that was never returned (diagnosis on branch `mem-diag`: on a
//! ReleaseSafe build, 40 turns of a stub chat with a 1.3 MB session held 2.1 GB, 98 % of it memory
//! the code had already freed).
//!
//! This drives the real binary through a terminal against a loopback chat-completions stub for
//! `turns` turns, and reads the child's private memory (`RssAnon` + `VmSwap`) after a warm-up and at
//! the end. The growth over the measured turns must stay under a bound that a flat curve meets with
//! a wide margin and a per-turn leak does not. Linux only: it reads procfs.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const stream = @import("pty_stream_test.zig");

const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

const turns: usize = 34;
const warm: usize = 4;
/// Growth allowed between the warm-up and the last turn, in KiB. A flat run measures well under a
/// quarter of this; the arena run measured hundreds of MiB on the same scenario.
const bound_kib: u64 = 64 * 1024;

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

test "MEM-PTY: private memory stays flat over 34 turns of a small chat" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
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
        .gap_ms = 1,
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
    try steps.append(alloc, .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } });
    var i: usize = 0;
    while (i < turns) : (i += 1) {
        const say = try std.fmt.allocPrint(alloc, "turn {d} please explain allocators\n", .{i});
        try texts.append(alloc, say);
        try steps.append(alloc, .{ .inject = say });
        // With several connections the stub tags each answer word with the connection's index.
        const seen = try std.fmt.allocPrint(alloc, "zulu{d}", .{i});
        try texts.append(alloc, seen);
        try steps.append(alloc, .{ .wait_for = .{ .text = seen, .timeout_ms = 30000 } });
        try steps.append(alloc, .{ .sleep = 300 });
        if (i + 1 == warm) try steps.append(alloc, .{ .sample_private = "warm" });
    }
    try steps.append(alloc, .{ .sample_private = "end" });
    try steps.append(alloc, .{ .inject = "\x03\x03" });
    try steps.append(alloc, .{ .sleep = 500 });

    const thread = try std.Thread.spawn(.{}, stream.SlowSse.serve, .{&stub});
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--provider", "acme", "--model", "m",
    }, steps.items) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const warm_kib = try std.fmt.parseInt(u64, out.snapshots[0].grid, 10);
    const end_kib = try std.fmt.parseInt(u64, out.snapshots[1].grid, 10);
    std.debug.print("MEM-PTY: private {d} KiB after {d} turns, {d} KiB after {d}\n", .{ warm_kib, warm, end_kib, turns });
    // A procfs that gave no figure would make the bound vacuous.
    try std.testing.expect(warm_kib > 1024);
    try std.testing.expect(end_kib < warm_kib + bound_kib);
}
