//! The session create and fork path.
//!
//! `--session-id` validates an exact project session id; the first assistant
//! output commits the document. `--fork` copies a session into a new one. The
//! two live here so the runtime only has to call them.
const std = @import("std");
const iog = @import("iog");
const path = @import("path.zig");
const session_fork = @import("fork.zig");
const selector = @import("selector.zig");

/// The largest session file that is forked.
pub const max_session_bytes = @import("pi_format.zig").max_session_bytes;

/// The errors the create and fork path raises.
pub const Error = error{
    /// The session id is not a plain file name.
    InvalidSessionId,
    /// The session to fork cannot be read.
    SourceUnreadable,
    /// The forked session cannot be written.
    DestinationUnwritable,
    OutOfMemory,
};

/// Validate an exact id without committing an empty session file.
///
/// An id that already has a session is left alone: the session is not
/// truncated and its events stay.
pub fn createExact(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8) !void {
    _ = alloc;
    _ = dir;
    try path.validateSessionId(sid);
}

/// Fork a session into a new one.
///
/// `source` is a session id in `dir` or a path to a `.jsonl` session file.
/// The copy is written as `dest_sid` and the source is not touched.
pub fn fork(alloc: std.mem.Allocator, dir: std.Io.Dir, source: []const u8, dest_sid: []const u8) !void {
    try path.validateSid(dest_sid);
    if (path.looksLikePath(source)) {
        var plan = try selector.fromPath(alloc, source);
        defer plan.deinit(alloc);
        var src_dir = try iog.cwd().openDir(iog.get(), plan.dir_path, .{});
        defer src_dir.close(iog.get());
        return session_fork.copySession(alloc, src_dir, plan.sid, dir, dest_sid);
    }
    return session_fork.copySession(alloc, dir, source, dir, dest_sid);
}

test "createExact withholds a new session and leaves an existing one alone" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    defer dir.close(iog.get());

    try createExact(alloc, dir, "s1");
    const name = try path.sidJsonlAlloc(alloc, "s1");
    defer alloc.free(name);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(iog.get(), name, .{}));

    // A second call does not truncate the file.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = name, .data = "kept" });
    try createExact(alloc, dir, "s1");
    const content = try tmp.dir.readFileAlloc(iog.get(), name, alloc, .limited(64));
    defer alloc.free(content);
    try std.testing.expectEqualStrings("kept", content);
}

test "fork copies the session into a new one" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    defer dir.close(iog.get());

    const raw = @embedFile("fixtures/pi_session_v3.jsonl");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s1.jsonl", .data = raw });

    try fork(alloc, dir, "s1", "s2");
    const forked = try path.sidJsonlAlloc(alloc, "s2");
    defer alloc.free(forked);
    const pi = @import("pi_format.zig");
    var session = try pi.readSessionFile(alloc, tmp.dir, forked);
    defer session.deinit();
    try std.testing.expectEqualStrings("s2", session.header.id);
    try std.testing.expect(std.fs.path.isAbsolute(session.header.parent_session.?));
    try std.testing.expectEqualStrings("s1.jsonl", std.fs.path.basename(session.header.parent_session.?));
    try std.testing.expectEqual(@as(usize, 12), session.entries.items.len);
}

test "store fork refuses to overwrite an existing destination" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "src.jsonl", .data = @embedFile("fixtures/pi_session_v3.jsonl") });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "dst.jsonl", .data = "do not replace" });
    try std.testing.expectError(error.SessionAlreadyExists, fork(alloc, tmp.dir, "src", "dst"));
    const retained = try tmp.dir.readFileAlloc(iog.get(), "dst.jsonl", alloc, .limited(64));
    defer alloc.free(retained);
    try std.testing.expectEqualStrings("do not replace", retained);
}

test "fork refuses a session id that is not a plain name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    defer dir.close(iog.get());

    try std.testing.expectError(error.InvalidSessionId, fork(alloc, dir, "s1", "../escape"));
}
