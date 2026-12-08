//! Slice C review P2-3: the guards of `path_guard.openDirMode(.., cwd_wall = false)` against the ones
//! `openFileMode(.., cwd_wall = false)` applies: DOS device names, `\\?\` and `\\.\` paths, UNC roots, junction
//! chains and loops, and the drive-root branch. A path the file open refuses must be refused the same way by
//! the directory open; a path it walks (a junction chain) the directory open walks too.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const path_guard = @import("path_guard.zig");

const Allocator = std.mem.Allocator;

fn requireWindows() !void {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
}

/// The error name of opening `path` as a directory (no wall), or "ok".
fn dirResult(a: Allocator, path: []const u8) ![]const u8 {
    if (path_guard.openDirMode(a, path, .{ .iterate = true }, false)) |dir| {
        dir.close(iog.get());
        return "ok";
    } else |err| return @errorName(err);
}

fn fileResult(a: Allocator, path: []const u8) ![]const u8 {
    if (path_guard.openFileMode(a, path, .{ .mode = .read_only }, false)) |file| {
        file.close(iog.get());
        return "ok";
    } else |err| return @errorName(err);
}

fn mklinkJunction(a: Allocator, link: []const u8, target: []const u8) !void {
    const result = try std.process.run(a, iog.get(), .{ .argv = &.{ "cmd.exe", "/d", "/c", "mklink", "/J", link, target } });
    switch (result.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    std.debug.print("mklink /J {s} {s} failed: {s}{s}\n", .{ link, target, result.stdout, result.stderr });
    return error.CannotCreateJunction;
}

test "P2-3 openDirMode refuses DOS device names, device namespaces and bad roots exactly as openFileMode does" {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "d");
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    const refused = [_][]const u8{
        "C:\\CON",
        "C:\\NUL",
        "C:\\AUX\\x",
        "C:\\COM1",
        "C:\\nul.txt",
        "\\\\?\\C:\\Windows",
        "\\\\.\\C:\\Windows",
        "\\\\.\\NUL",
        "\\\\?\\UNC\\server\\share",
        "\\\\server",
        "\\\\",
        "C:",
        "C:relative",
        "C:\\a\\..\\..\\x\\CON",
    };
    for (refused) |p| {
        const d = try dirResult(a, p);
        const f = try fileResult(a, p);
        if (!std.mem.eql(u8, d, f) or std.mem.eql(u8, d, "ok")) {
            std.debug.print("path {s}: directory open {s}, file open {s}\n", .{ p, d, f });
            return error.TestExpectedEqual;
        }
    }
    // A device name below the fixture is refused too.
    const below = try std.fmt.allocPrint(a, "{s}\\d\\CON", .{root});
    try std.testing.expectEqualStrings(try fileResult(a, below), try dirResult(a, below));
    try std.testing.expect(!std.mem.eql(u8, "ok", try dirResult(a, below)));
    // An unreachable UNC share fails without a hang and with an error, never "ok".
    try std.testing.expect(!std.mem.eql(u8, "ok", try dirResult(a, "\\\\no-such-host.invalid\\share\\dir")));
}

test "P2-3 openDirMode: the drive root, a junction chain and a junction loop" {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "real");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "real/f.txt", .data = "x" });
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    // The drive-root branch: the root of the fixture's drive lists.
    const drive = try std.fmt.allocPrint(a, "{c}:\\", .{root[0]});
    try std.testing.expectEqualStrings("ok", try dirResult(a, drive));
    // Junction chain: c1 -> c2 -> real. Both opens walk it.
    const real = try std.fmt.allocPrint(a, "{s}\\real", .{root});
    const c2 = try std.fmt.allocPrint(a, "{s}\\c2", .{root});
    const c1 = try std.fmt.allocPrint(a, "{s}\\c1", .{root});
    try mklinkJunction(a, c2, real);
    try mklinkJunction(a, c1, c2);
    try std.testing.expectEqualStrings("ok", try dirResult(a, c1));
    const through = try std.fmt.allocPrint(a, "{s}\\f.txt", .{c1});
    try std.testing.expectEqualStrings("ok", try fileResult(a, through));
    // Junction loop: la -> lb -> la. Both opens refuse it, and refuse it the same way.
    const la = try std.fmt.allocPrint(a, "{s}\\la", .{root});
    const lb = try std.fmt.allocPrint(a, "{s}\\lb", .{root});
    try mklinkJunction(a, la, lb);
    try mklinkJunction(a, lb, la);
    const loop_file = try std.fmt.allocPrint(a, "{s}\\f.txt", .{la});
    const d = try dirResult(a, la);
    try std.testing.expect(!std.mem.eql(u8, d, "ok"));
    try std.testing.expectEqualStrings(try fileResult(a, loop_file), try dirResult(a, loop_file));
}
