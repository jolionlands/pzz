//! RESUME-PTY: pi's `/resume` on a large session folder, from the keyboard of
//! a real terminal (ConPTY on Windows, forkpty on POSIX).
//!
//! The owner's `/resume` froze (2026-12-05): the selector read every session
//! file of the folder in full before its first frame, three times over, and
//! the run's memory grew by about a gigabyte a minute until it died. The
//! selector now lists the folder's files, draws its first frame, and reads
//! each file's row facts in slices of the UI loop.
//!
//! The folder here is about 80 MB: a 64 MB session of large tool results, a
//! 12 MB session of user and assistant turns, and thirty small sessions. The
//! test asserts that the first frame comes within 5 s, that the load ends
//! with every session listed (pi's scope toggle back in the header), and
//! that Esc closes the selector.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");

const is_win = builtin.os.tag == .windows;
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

const ready = if (is_win) "%/" else "startup help";
const enter = if (is_win) "\r" else "\n";
const cols: u16 = 120;
const rows: u16 = 40;

/// pi's folder name for a working directory (`sessionDirNameAlloc`): one
/// leading separator dropped, every separator and `:` a `-`, `--` around it.
fn piFolderName(alloc: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const start: usize = if (cwd.len > 0 and (cwd[0] == '/' or cwd[0] == '\\')) 1 else 0;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "--");
    for (cwd[start..]) |c| try out.append(alloc, switch (c) {
        '/', '\\', ':' => '-',
        else => c,
    });
    try out.appendSlice(alloc, "--");
    return out.toOwnedSlice(alloc);
}

/// A session file of at least `bytes` bytes: turns of a user message whose
/// text starts with `tag`, an assistant message and a tool result of
/// `tool_kb` KiB.
fn writeSession(dir: std.Io.Dir, name: []const u8, tag: []const u8, bytes: usize, tool_kb: usize) !void {
    const alloc = std.testing.allocator;
    const file = try dir.createFile(iog.get(), name, .{});
    defer file.close(iog.get());
    const filler = try alloc.alloc(u8, @max(tool_kb, 4) * 1024);
    defer alloc.free(filler);
    @memset(filler, 'x');
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    try line.print(alloc, "{{\"type\":\"session\",\"version\":3,\"id\":\"{s}\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}}\n", .{tag});
    try iog.fileWriteAll(file, line.items);
    var written = line.items.len;
    var turn: usize = 0;
    while (turn == 0 or written < bytes) : (turn += 1) {
        line.clearRetainingCapacity();
        try line.print(alloc, "{{\"type\":\"message\",\"id\":\"u{d}\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"{s} turn {d} {s}\"}}],\"timestamp\":1767225601000}}}}\n", .{ turn, tag, turn, filler[0..1024] });
        try line.print(alloc, "{{\"type\":\"message\",\"id\":\"a{d}\",\"parentId\":\"u{d}\",\"timestamp\":\"2026-01-01T00:00:02.000Z\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}],\"usage\":{{\"totalTokens\":100}},\"stopReason\":\"stop\"}}}}\n", .{ turn, turn, filler[0..4096] });
        try line.print(alloc, "{{\"type\":\"message\",\"id\":\"t{d}\",\"parentId\":\"a{d}\",\"timestamp\":\"2026-01-01T00:00:03.000Z\",\"message\":{{\"role\":\"toolResult\",\"toolCallId\":\"c\",\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}}}\n", .{ turn, turn, filler[0 .. tool_kb * 1024] });
        try iog.fileWriteAll(file, line.items);
        written += line.items.len;
    }
}

test "RESUME-PTY /resume on an 80 MB folder draws its first frame within 5 s, lists every session, and Esc closes it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "work");
    try iog.makePath(tmp.dir, "profile");
    const work = try iog.realpathAlloc(alloc, tmp.dir, "work");
    defer alloc.free(work);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = "{\"providers\":{\"acme\":{\"baseUrl\":\"http://127.0.0.1:9/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\",\"models\":[{\"id\":\"alpha\",\"contextWindow\":32000,\"maxTokens\":4096}]}}}" });

    // The working directory's folder of the profile's session store.
    const folder = try piFolderName(alloc, work);
    defer alloc.free(folder);
    const sessions = try std.fs.path.join(alloc, &.{ "profile", "sessions", folder });
    defer alloc.free(sessions);
    try iog.makePath(tmp.dir, sessions);
    var dir = try tmp.dir.openDir(iog.get(), sessions, .{});
    defer dir.close(iog.get());
    try writeSession(dir, "2026-03-01T00-00-00-000Z_huge.jsonl", "HUGETAG", 64 << 20, 1024);
    try writeSession(dir, "2026-03-02T00-00-00-000Z_turns.jsonl", "TURNSTAG", 12 << 20, 4);
    for (0..30) |i| {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "2026-01-01T00-00-{d:0>2}-000Z_s{d}.jsonl", .{ i, i });
        try writeSession(dir, name, "SMALLTAG", 1, 1);
    }

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/resume" ++ enter },
        // The bound: the old selector read the whole folder first.
        .{ .wait_for = .{ .text = "Resume Session", .timeout_ms = 5000 } },
        // Every session read: pi's scope toggle is back in the header, and
        // the newest session is the last row of the folder's list.
        .{ .wait_for = .{ .text = "\u{25C9} Current Folder", .timeout_ms = 60000 } },
        .{ .sleep = 300 },
        .{ .snapshot = "loaded" },
        .{ .inject = "\x1b" },
        .{ .sleep = 800 },
        .{ .snapshot = "closed" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 800 },
    };
    var out = try H.runPtyInteractive(alloc, work, &env, &.{
        "--pi-profile", profile, "--tui-mode", "regular", "--provider", "acme", "--model", "alpha",
    }, &steps);
    defer out.deinit(alloc);

    const loaded = out.snapshots[0].grid;
    const closed = out.snapshots[1].grid;
    // The loaded list names the sessions (oldest first: the small ones).
    try std.testing.expect(std.mem.indexOf(u8, loaded, "SMALLTAG turn 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, loaded, "Loading") == null);
    // Esc closed the selector.
    if (std.mem.indexOf(u8, closed, "Resume Session") != null) {
        std.debug.print("RESUME-PTY: the selector is still open after Esc:\n{s}\n", .{closed});
        return error.TestUnexpectedResult;
    }
}
