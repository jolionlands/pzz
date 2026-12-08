//! The session lifecycle slice: the session flags of the command line and
//! the `--resume` picker.
//!
//! The tests drive the public entry points (`cli.parse` and
//! `runtime.execWithIo`), so the same file runs against the base of the
//! slice and against the slice itself.
const std = @import("std");
const iog = @import("iog");
const cli = @import("../app/cli.zig");
const runtime = @import("../app/runtime.zig");

test "session slice: --fork cannot be combined with --continue" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(
        error.ForkSessionConflict,
        cli.parse(alloc, tmp.dir, &.{ "--fork", "abc", "--continue" }, .{}),
    );
}

test "session slice: --fork cannot be combined with --resume or --no-session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(
        error.ForkSessionConflict,
        cli.parse(alloc, tmp.dir, &.{ "--fork", "abc", "--resume" }, .{}),
    );
    try std.testing.expectError(
        error.ForkSessionConflict,
        cli.parse(alloc, tmp.dir, &.{ "--no-session", "--fork", "abc" }, .{}),
    );
    try std.testing.expectError(
        error.ForkSessionConflict,
        cli.parse(alloc, tmp.dir, &.{ "--session", "abc", "--fork", "abc" }, .{}),
    );
}

test "session slice: --session-id cannot be combined with a session selection" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(
        error.SessionIdConflict,
        cli.parse(alloc, tmp.dir, &.{ "--session-id", "new-1", "--continue" }, .{}),
    );
    try std.testing.expectError(
        error.SessionIdConflict,
        cli.parse(alloc, tmp.dir, &.{ "--resume", "--session-id", "new-1" }, .{}),
    );
    try std.testing.expectError(
        error.SessionIdConflict,
        cli.parse(alloc, tmp.dir, &.{ "--session", "abc", "--session-id", "new-1" }, .{}),
    );
}

test "session slice: the session id follows the rule of pi" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A leading or a trailing non-alphanumeric is refused, and so is a
    // character outside the letters, the digits, '.', '_' and '-'.
    try std.testing.expectError(
        error.InvalidSessionId,
        cli.parse(alloc, tmp.dir, &.{ "--session-id", "-bad" }, .{}),
    );
    try std.testing.expectError(
        error.InvalidSessionId,
        cli.parse(alloc, tmp.dir, &.{ "--session-id", "bad-" }, .{}),
    );
    try std.testing.expectError(
        error.InvalidSessionId,
        cli.parse(alloc, tmp.dir, &.{ "--session-id", "a/b" }, .{}),
    );
    // An empty value is refused too, by the parse itself.
    try std.testing.expectError(
        error.MissingSessionIdValue,
        cli.parse(alloc, tmp.dir, &.{ "--session-id", "" }, .{}),
    );

    // A plain id is fine, and so is a fork with a new id.
    var ok = try cli.parse(alloc, tmp.dir, &.{ "--session-id", "abc-1.2_x" }, .{});
    defer ok.deinit(alloc);
    var forked = try cli.parse(alloc, tmp.dir, &.{ "--fork", "abc", "--session-id", "new-1" }, .{});
    defer forked.deinit(alloc);
}

test "session slice: --resume needs an interactive terminal in a headless run" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A session the picker could have offered.
    {
        const f = try tmp.dir.createFile(iog.get(), "100.jsonl", .{});
        defer f.close(iog.get());
        try iog.fileWriteAll(f, "{\"version\":1,\"at_ms\":1,\"data\":{\"prompt\":{\"text\":\"hi\"}}}\n");
    }
    const sess_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(sess_abs);

    var cfg = cli.Run{
        .mode = .print,
        .prompt = "hello",
        .session = .resm,
        .cfg = .{
            .mode = .print,
            .model = try alloc.dupe(u8, "m"),
            .provider = try alloc.dupe(u8, "p"),
            .session_dir = try alloc.dupe(u8, sess_abs),
        },
    };
    defer cfg.cfg.deinit(alloc);

    var r_in_fbs = std.Io.Reader.fixed("hello\n");
    var out_buf: [4096]u8 = undefined;
    var w_out_fbs = std.Io.Writer.fixed(&out_buf);

    // pi opens the session picker for `--resume`; a headless run has no
    // picker, so the flag is refused instead of quietly continuing the most
    // recent session.
    try std.testing.expectError(
        error.SessionPickerNeedsTty,
        runtime.execWithIo(alloc, cfg, &r_in_fbs, &w_out_fbs),
    );
}
