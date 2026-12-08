//! CORE-05b owner rulings: Pi has no cwd wall; native pz keeps it.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("../tools.zig");
const read = @import("read.zig");
const write = @import("write.zig");
const edit = @import("edit.zig");
const guard = @import("path_guard.zig");
const shared = @import("shared.zig");
const noop = @import("../testutil/noop_sink.zig");

fn run(call: tools.Call) !tools.Result {
    const a = std.testing.allocator;
    var sink: noop.Impl = .{};
    return switch (call.kind) {
        .read => read.Handler.init(.{ .alloc = a, .max_bytes = 65536 }).run(call, &sink.sink),
        .write => write.Handler.init(.{ .alloc = a }).run(call, &sink.sink),
        .edit => edit.Handler.init(.{ .alloc = a, .max_bytes = 65536 }).run(call, &sink.sink),
        else => error.InvalidArgs,
    };
}

fn fileCall(kind: tools.Kind, path: []const u8, cwd: []const u8, pi: bool) tools.Call {
    return .{
        .id = "c05b", .kind = kind, .src = .model, .at_ms = 0,
        .context = .{ .cwd = cwd, .session_id = "synthetic", .pi = if (pi) .{} else null },
        .args = switch (kind) {
            .read => .{ .read = .{ .path = path } },
            .write => .{ .write = .{ .path = path, .content = "alpha\n" } },
            .edit => .{ .edit = .{ .path = path, .edits = &.{.{ .oldText = "alpha", .newText = "beta" }} } },
            else => unreachable,
        },
    };
}

test "c05b-r3-authorities direct read write edit preserve named refusal" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // native guard uses Linux statx on macOS
    // Refusal is a documented divergence from Pi's complete Node UTS #46 parser.
    // Direct handler calls must not lose its name as NoCwd/Io or retry literally.
    const a = std.testing.allocator;
    for ([_][]const u8{
        "file://BÜCHER/share/a", "file://%C3%BC/share/a", "file://K/share/a",
        "file://xn--bcher-kva/share/a", "file://XN--BCHER-KVA/share/a",
        "file://host.%78n--bcher-kva/share/a", "file://xn--/share/a",
    }) |path| {
        for ([_]tools.Kind{ .read, .write, .edit }) |kind| {
            const result = run(fileCall(kind, path, "C:\\synthetic", true));
            defer if (result) |value| shared.deinitResult(a, value) else |_| {};
            try std.testing.expectError(error.UnsupportedFileUrlAuthority, result);
        }
    }
}

test "c05b Pi file tools allow absolute and dotdot paths outside cwd; native refuses" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // native guard uses Linux statx on macOS
    // Pi path-utils.js:42-43; write.js:32, edit.js:95, read.js:56: resolve, no wall.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "workspace");
    var workspace = try tmp.dir.openDir(iog.get(), "workspace", .{});
    defer workspace.close(iog.get());
    const cwd = try iog.realpathAlloc(std.testing.allocator, workspace, ".");
    defer std.testing.allocator.free(cwd);
    const absolute = try std.fs.path.resolve(std.testing.allocator, &.{ cwd, "../outside.txt" });
    defer std.testing.allocator.free(absolute);
    var cd = try guard.CwdGuard.enter(workspace);
    defer cd.deinit();
    for ([_]tools.Kind{ .write, .read, .edit }) |kind| {
        try std.testing.expectError(error.Denied, run(fileCall(kind, "../outside.txt", cwd, false)));
        const result = try run(fileCall(kind, if (kind == .read) absolute else "../outside.txt", cwd, true));
        defer shared.deinitResult(std.testing.allocator, result);
        try std.testing.expect(result.final == .ok);
        if (kind == .read) try std.testing.expectEqualStrings("alpha\n", result.out[0].chunk);
    }
    const bytes = try tmp.dir.readFileAlloc(iog.get(), "outside.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("beta\n", bytes);
}

test "c05b Pi file cancel texts are Operation aborted; native retains Cancelled" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // native guard uses Linux statx on macOS
    // Pi read.js:45,51; write.js:41; edit.js:103.
    const Cancel = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
        fn canceled(_: *@This()) bool { return true; }
    };
    var cancel: Cancel = .{};
    for ([_]tools.Kind{ .read, .write, .edit }) |kind| {
        var call = fileCall(kind, "unused.txt", if (builtin.os.tag == .windows) "C:\\synthetic" else "/synthetic", false);
        call.cancel = &cancel.cancel_src;
        try std.testing.expectError(error.Cancelled, run(call));
        call.context.?.pi = .{};
        const result = try run(call);
        defer shared.deinitResult(std.testing.allocator, result);
        try std.testing.expect(result.final == .failed);
        try std.testing.expectEqualStrings("Operation aborted", result.final.failed.msg);
    }
}

test "c05b Windows Pi device floor refuses names before filesystem mutation" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd);
    var cd = try guard.CwdGuard.enter(tmp.dir);
    defer cd.deinit();
    for ([_][]const u8{ "CON", "nul.txt", "LPT1", "COM1", "CONIN$", "\\\\.\\NUL", "\\\\?\\GLOBALROOT\\Device\\Null" }) |name| {
        for ([_]tools.Kind{ .read, .write, .edit }) |kind| {
            try std.testing.expectError(error.Denied, run(fileCall(kind, name, cwd, true)));
        }
    }
}

test "c05b Windows Pi same-volume junction write read edit; native still refuses" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const win_guard = @import("path_guard_win.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "workspace");
    try tmp.dir.createDirPath(iog.get(), "outside");
    const cwd = try iog.realpathAlloc(a, tmp.dir, "workspace");
    defer a.free(cwd);
    const outside = try iog.realpathAlloc(a, tmp.dir, "outside");
    defer a.free(outside);
    try win_guard.makeJunction(a, tmp.dir, "workspace/link", outside);
    // A second link in the target path exercises the bounded recursive walk.
    try win_guard.makeJunction(a, tmp.dir, "workspace/chain", cwd);
    const workspace = try tmp.dir.openDir(iog.get(), "workspace", .{});
    defer workspace.close(iog.get());
    var cd = try guard.CwdGuard.enter(workspace);
    defer cd.deinit();
    for ([_]tools.Kind{ .write, .read, .edit }) |kind| {
        try std.testing.expectError(error.Denied, run(fileCall(kind, "chain/link/new/deep.txt", cwd, false)));
        const result = try run(fileCall(kind, "chain/link/new/deep.txt", cwd, true));
        defer shared.deinitResult(a, result);
        try std.testing.expect(result.final == .ok);
    }
    const bytes = try tmp.dir.readFileAlloc(iog.get(), "outside/new/deep.txt", a, .limited(64));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("beta\n", bytes);
}

test "c05b Windows Pi dangling directory junction never creates its target" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Pi tools/write.js:41-48 mkdir(dirname) fails through a dangling directory link.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "workspace");
    const cwd = try iog.realpathAlloc(a, tmp.dir, "workspace");
    defer a.free(cwd);
    const target = try std.fs.path.resolve(a, &.{ cwd, "../must-not-appear" });
    defer a.free(target);
    try @import("path_guard_win.zig").makeJunction(a, tmp.dir, "workspace/link", target);
    const workspace = try tmp.dir.openDir(iog.get(), "workspace", .{});
    defer workspace.close(iog.get());
    var cd = try guard.CwdGuard.enter(workspace);
    defer cd.deinit();
    // Pi core/tools/write.js:19-20,44-45: recursive mkdir rejects, so write
    // propagates the mapped error.NotFound, not a successful Result with .failed.
    const written = run(fileCall(.write, "link/new/file.txt", cwd, true));
    defer if (written) |result| shared.deinitResult(a, result) else |_| {};
    try std.testing.expectError(error.NotFound, written);
    for ([_]tools.Kind{ .read, .edit }) |kind| {
        const result = try run(fileCall(kind, "link/new/file.txt", cwd, true));
        defer shared.deinitResult(a, result);
        try std.testing.expect(result.final == .failed);
        try std.testing.expect(result.final.failed.kind == .not_found);
    }
    const missing = tmp.dir.openDir(iog.get(), "must-not-appear", .{});
    defer if (missing) |dir| dir.close(iog.get()) else |_| {};
    try std.testing.expectError(error.FileNotFound, missing);
}

test "c05b Windows Pi drive-root junction roundtrip only touches its own fixture; native refuses" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Round2: .parity-notes/sdd/core-05-owner-decisions.md:41,45;
    // .parity-notes/sdd/core-05-apply-part2-brief.md:14-23: accept a drive-root target.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    // The root is only a junction target, never a place to create/probe fixture files.
    // A UNC temp directory cannot supply the drive-letter root this fixture needs.
    if (cwd.len <= 3 or !std.ascii.isAlphabetic(cwd[0]) or cwd[1] != ':' or cwd[2] != '\\')
        return error.SkipZigTest;
    try @import("path_guard_win.zig").makeJunction(a, tmp.dir, "root", cwd[0..3]);
    const path = try std.fs.path.join(a, &.{ "root", cwd[3..], "root-roundtrip.txt" });
    defer a.free(path);
    var cd = try guard.CwdGuard.enter(tmp.dir);
    defer cd.deinit();
    for ([_]tools.Kind{ .write, .read, .edit }) |kind| {
        try std.testing.expectError(error.Denied, run(fileCall(kind, path, cwd, false)));
        const result = try run(fileCall(kind, path, cwd, true));
        defer shared.deinitResult(a, result);
        try std.testing.expect(result.final == .ok);
        if (kind == .read) try std.testing.expectEqualStrings("alpha\n", result.out[0].chunk);
    }
    const result = try run(fileCall(.read, path, cwd, true));
    defer shared.deinitResult(a, result);
    try std.testing.expect(result.final == .ok);
    try std.testing.expectEqualStrings("beta\n", result.out[0].chunk);
    const bytes = try tmp.dir.readFileAlloc(iog.get(), "root-roundtrip.txt", a, .limited(64));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("beta\n", bytes);
}

// Keep this module reachable from normal test discovery as well as the scoped runner.

fn r2ExpectContents(dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    const a = std.testing.allocator;
    const bytes = try dir.readFileAlloc(iog.get(), path, a, .limited(64));
    defer a.free(bytes);
    try std.testing.expectEqualStrings(expected, bytes);
}

fn r2ExpectDenied(call: tools.Call) !void {
    const outcome = run(call);
    defer {
        if (outcome) |result| {
            shared.deinitResult(std.testing.allocator, result);
        } else |_| {}
    }
    try std.testing.expectError(error.Denied, outcome);
}

fn r2ExpectFileError(expected: anyerror, outcome: anyerror!std.Io.File) !void {
    defer {
        if (outcome) |file| {
            file.close(iog.get());
        } else |_| {}
    }
    try std.testing.expectError(expected, outcome);
}

fn r2ExpectPiLinkBoundary(dir: std.Io.Dir, cwd: []const u8, relative: []const u8, terminal: []const u8) !void {
    const a = std.testing.allocator;
    const absolute = try std.fs.path.join(a, &.{ cwd, relative });
    defer a.free(absolute);
    var expected: []const u8 = "alpha\n";
    for ([_]tools.Kind{ .read, .write, .edit }) |kind| {
        var denied = fileCall(kind, relative, cwd, false);
        if (kind == .write) denied.args.write.content = "clobbered\n";
        try r2ExpectDenied(denied);
        try r2ExpectContents(dir, terminal, expected);
        var call = fileCall(kind, absolute, cwd, true);
        if (kind == .write) call.args.write.content = "alpha\nwritten\n";
        const result = try run(call);
        defer shared.deinitResult(a, result);
        try std.testing.expect(result.final == .ok);
        if (kind == .read) try std.testing.expectEqualStrings(expected, result.out[0].chunk);
        if (kind == .write) expected = "alpha\nwritten\n";
        if (kind == .edit) expected = "beta\nwritten\n";
        try r2ExpectContents(dir, terminal, expected);
    }
}

test "c05b-r2-junction-chain-over-32" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Round2: .parity-notes/sdd/core-05-owner-decisions.md:41,45;
    // .parity-notes/sdd/core-05-apply-part2-brief.md:14-23: retain bounded link traversal and native refusal.
    const a = std.testing.allocator;
    const win = @import("path_guard_win.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "link-33");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "link-33/victim.txt", .data = "alpha\n" });
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    // Thirty-three distinct same-volume junctions end at a plain directory, not a cycle.
    // Build backwards so every target already exists; all targets stay inside tmp.
    for (0..33) |offset| {
        const index = 32 - offset;
        const name = try std.fmt.allocPrint(a, "link-{d}", .{index});
        defer a.free(name);
        const target_name = try std.fmt.allocPrint(a, "link-{d}", .{index + 1});
        defer a.free(target_name);
        const target = try std.fs.path.join(a, &.{ cwd, target_name });
        defer a.free(target);
        try win.makeJunction(a, tmp.dir, name, target);
    }
    // A second leg starts only after the first 16 links (link-17..link-32) resolve.
    // Its 17 links give 33 total traversals, but neither target chain exceeds 17.
    try tmp.dir.createDirPath(iog.get(), "link-33/split-17");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "link-33/split-17/victim.txt", .data = "alpha\n" });
    for (0..17) |offset| {
        const index = 16 - offset;
        const name = try std.fmt.allocPrint(a, "link-33/split-{d}", .{index});
        defer a.free(name);
        const target_name = try std.fmt.allocPrint(a, "split-{d}", .{index + 1});
        defer a.free(target_name);
        const target = try std.fs.path.join(a, &.{ cwd, "link-33", target_name });
        defer a.free(target);
        try win.makeJunction(a, tmp.dir, name, target);
    }
    const fixtures = [_]struct {
        over_limit: []const u8,
        boundary: []const u8,
        terminal: []const u8,
    }{
        // The linear boundary traverses link-1..link-32: exactly 32 links.
        .{ .over_limit = "link-0/victim.txt", .boundary = "link-1/victim.txt", .terminal = "link-33/victim.txt" },
        // Split totals are 16+17 (refused) and 16+16 (accepted), not just recursion depth.
        .{ .over_limit = "link-17/split-0/victim.txt", .boundary = "link-17/split-1/victim.txt", .terminal = "link-33/split-17/victim.txt" },
    };
    var cd = try guard.CwdGuard.enter(tmp.dir);
    defer cd.deinit();
    for (fixtures) |fixture| {
        const absolute = try std.fs.path.join(a, &.{ cwd, fixture.over_limit });
        defer a.free(absolute);
        // Pi's raw guard must hit the operation-wide link budget, not the terminal file.
        try r2ExpectFileError(error.SymLinkLoop, guard.openFileMode(a, absolute, .{ .mode = .read_only }, false));
        try r2ExpectFileError(error.SymLinkLoop, guard.createFileParentsMode(a, absolute, .{ .truncate = true }, null, false));
        for ([_]bool{ false, true }) |pi| {
            for ([_]tools.Kind{ .read, .write, .edit }) |kind| {
                var call = fileCall(kind, if (pi) absolute else fixture.over_limit, cwd, pi);
                if (kind == .write) call.args.write.content = "clobbered\n";
                try r2ExpectDenied(call);
                try r2ExpectContents(tmp.dir, fixture.terminal, "alpha\n");
            }
        }
        // Exactly 32 links must work for Pi read/write/edit; native still refuses.
        try r2ExpectPiLinkBoundary(tmp.dir, cwd, fixture.boundary, fixture.terminal);
    }
}

test "c05b-r2-hardlink-read-write-edit-native-pi" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Round2: .parity-notes/sdd/core-05-owner-decisions.md:41,45;
    // .parity-notes/sdd/core-05-apply-part2-brief.md:14-23: retain hardlink refusal in both modes.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "original.txt", .data = "alpha\n" });
    try @import("path_guard_win.zig").makeHardLink(a, tmp.dir, "original.txt", "alias.txt");
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    var cd = try guard.CwdGuard.enter(tmp.dir);
    defer cd.deinit();
    for ([_]bool{ false, true }) |pi| {
        for ([_]tools.Kind{ .read, .write, .edit }) |kind| {
            var call = fileCall(kind, "alias.txt", cwd, pi);
            if (kind == .write) call.args.write.content = "clobbered\n";
            try r2ExpectDenied(call);
            try r2ExpectContents(tmp.dir, "original.txt", "alpha\n");
            try r2ExpectContents(tmp.dir, "alias.txt", "alpha\n");
        }
    }
}

test "c05b-r2-cancel-after-open-before-truncate-native-pi" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Round2: .parity-notes/sdd/core-05-owner-decisions.md:41,45;
    // .parity-notes/sdd/core-05-apply-part2-brief.md:14-23: removing the cwd wall must not weaken cancellation safety.
    const Cancel = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
        cancelled: bool = false,
        fn canceled(self: *@This()) bool { return self.cancelled; }
    };
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), @This().run).vt },
        cancel: *Cancel,
        after_open_calls: usize = 0,
        fn run(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            self.after_open_calls += 1;
            self.cancel.cancelled = true;
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const absolute = try std.fs.path.join(a, &.{ cwd, "victim.txt" });
    defer a.free(absolute);
    var cd = try guard.CwdGuard.enter(tmp.dir);
    defer cd.deinit();
    for ([_]bool{ false, true }) |pi| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "victim.txt", .data = "alpha\n" });
        var cancel: Cancel = .{};
        var hook: Hook = .{ .cancel = &cancel };
        var installed = guard.installRaceHook(&hook.race_hook);
        defer installed.deinit();
        // Call the guarded create directly: the only cancellation comes from the after-open hook.
        try r2ExpectFileError(error.Cancelled, guard.createFileParentsMode(a, if (pi) absolute else "victim.txt", .{ .truncate = true }, &cancel.cancel_src, !pi));
        try std.testing.expectEqual(@as(usize, 1), hook.after_open_calls);
        try std.testing.expect(cancel.cancelled);
        try r2ExpectContents(tmp.dir, "victim.txt", "alpha\n");
    }
}

test "c05b-r3-08 late handler cancellation preserves edit and write bytes native pi" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Cancel = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
        cancelled: bool = false,
        fn canceled(self: *@This()) bool { return self.cancelled; }
    };
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), @This().run).vt },
        cancel: *Cancel,
        calls: usize = 0,
        fn run(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            self.calls += 1;
            self.cancel.cancelled = true;
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    var cd = try guard.CwdGuard.enter(tmp.dir);
    defer cd.deinit();
    for ([_]bool{ false, true }) |pi| {
        for ([_]tools.Kind{ .edit, .write }) |kind| {
            try tmp.dir.writeFile(iog.get(), .{ .sub_path = "victim.txt", .data = "alpha\n" });
            var cancel: Cancel = .{};
            var hook: Hook = .{ .cancel = &cancel };
            var installed = guard.installRaceHook(&hook.race_hook);
            defer installed.deinit();
            var call = fileCall(kind, "victim.txt", cwd, pi);
            call.cancel = &cancel.cancel_src;
            const outcome = run(call);
            defer if (outcome) |result| shared.deinitResult(a, result) else |_| {};
            if (pi) {
                const result = try outcome;
                try std.testing.expect(result.final == .failed);
                try std.testing.expectEqualStrings("Operation aborted", result.final.failed.msg);
            } else try std.testing.expectError(error.Cancelled, outcome);
            try std.testing.expectEqual(@as(usize, 1), hook.calls);
            try r2ExpectContents(tmp.dir, "victim.txt", "alpha\n");
        }
    }
}

test "c05b-r2-ancestor-rename-replacement-native-pi" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Round2: .parity-notes/sdd/core-05-owner-decisions.md:41,45;
    // .parity-notes/sdd/core-05-apply-part2-brief.md:14-23: retain ancestor pins against write redirection in both modes.
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), @This().run).vt },
        dir: std.Io.Dir,
        outside: []const u8,
        after_open_calls: usize = 0,
        blocked: bool = false,
        moved: bool = false,
        replaced: bool = false,
        fn run(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            self.after_open_calls += 1;
            self.dir.rename("parent", self.dir, "moved", iog.get()) catch |err| switch (err) {
                error.AccessDenied, error.FileBusy => {
                    self.blocked = true;
                    return;
                },
                else => return err,
            };
            self.moved = true;
            try @import("path_guard_win.zig").makeJunction(std.testing.allocator, self.dir, "parent", self.outside);
            self.replaced = true;
        }
    };
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |pi| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(iog.get(), "parent/deep");
        try tmp.dir.createDirPath(iog.get(), "outside/deep");
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "parent/deep/victim.txt", .data = "alpha\n" });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside/deep/victim.txt", .data = "outside\n" });
        const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
        defer a.free(cwd);
        const outside = try iog.realpathAlloc(a, tmp.dir, "outside");
        defer a.free(outside);
        var cd = try guard.CwdGuard.enter(tmp.dir);
        defer cd.deinit();
        var hook: Hook = .{ .dir = tmp.dir, .outside = outside };
        var installed = guard.installRaceHook(&hook.race_hook);
        defer installed.deinit();
        var call = fileCall(.write, "parent/deep/victim.txt", cwd, pi);
        call.args.write.content = "beta\n";
        const outcome = run(call);
        defer {
            if (outcome) |result| {
                shared.deinitResult(a, result);
            } else |_| {}
        }
        try std.testing.expectEqual(@as(usize, 1), hook.after_open_calls);
        try std.testing.expect(hook.blocked or hook.replaced);
        var expected: []const u8 = "alpha\n";
        if (outcome) |result| {
            // Success is safe only when the retained ancestor handle blocked the swap.
            try std.testing.expect(result.final == .ok);
            try std.testing.expect(hook.blocked);
            try std.testing.expect(!hook.moved);
            expected = "beta\n";
        } else |_| {
            // A completed replacement must instead be refused before truncation/publication.
            try std.testing.expectError(error.Denied, outcome);
        }
        try r2ExpectContents(tmp.dir, if (hook.moved) "moved/deep/victim.txt" else "parent/deep/victim.txt", expected);
        try r2ExpectContents(tmp.dir, "outside/deep/victim.txt", "outside\n");
    }
}

test "c05b-r3-08 edit retains ancestors after initial open until publication native pi" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // The second cancellation sample after afterOpen occurs after open returns,
    // during edit computation. This catches releasing ancestors with the open.
    const Probe = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
        dir: std.Io.Dir,
        outside: []const u8,
        opened: bool = false,
        samples: usize = 0,
        attempted: bool = false,
        blocked: bool = false,
        moved: bool = false,
        replaced: bool = false,
        unexpected: ?anyerror = null,
        fn canceled(self: *@This()) bool {
            if (!self.opened) return false;
            self.samples += 1;
            if (self.samples != 2) return false;
            self.attempted = true;
            self.dir.rename("parent", self.dir, "moved", iog.get()) catch |err| {
                switch (err) {
                    error.AccessDenied, error.FileBusy => self.blocked = true,
                    else => self.unexpected = err,
                }
                return false;
            };
            self.moved = true;
            @import("path_guard_win.zig").makeJunction(std.testing.allocator, self.dir, "parent", self.outside) catch |err| {
                self.unexpected = err;
                return false;
            };
            self.replaced = true;
            return false;
        }
    };
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), @This().run).vt },
        probe: *Probe,
        calls: usize = 0,
        fn run(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            self.calls += 1;
            self.probe.opened = true;
        }
    };
    const a = std.testing.allocator;
    const oh = @import("ohsnap"){};
    for ([_]bool{ false, true }) |pi| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(iog.get(), "parent/deep");
        try tmp.dir.createDirPath(iog.get(), "outside/deep");
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "parent/deep/victim.txt", .data = "alpha\n" });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside/deep/victim.txt", .data = "outside\n" });
        const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
        defer a.free(cwd);
        const outside = try iog.realpathAlloc(a, tmp.dir, "outside");
        defer a.free(outside);
        var cd = try guard.CwdGuard.enter(tmp.dir);
        defer cd.deinit();
        var probe: Probe = .{ .dir = tmp.dir, .outside = outside };
        var hook: Hook = .{ .probe = &probe };
        var installed = guard.installRaceHook(&hook.race_hook);
        defer installed.deinit();
        var call = fileCall(.edit, "parent/deep/victim.txt", cwd, pi);
        call.cancel = &probe.cancel_src;
        const outcome = run(call);
        defer if (outcome) |result| shared.deinitResult(a, result) else |_| {};
        if (probe.unexpected) |err| return err;
        const result_name = if (outcome) |result| @tagName(result.final) else |err| @errorName(err);
        const original = try tmp.dir.readFileAlloc(iog.get(), if (probe.moved) "moved/deep/victim.txt" else "parent/deep/victim.txt", a, .limited(64));
        defer a.free(original);
        const outside_bytes = try tmp.dir.readFileAlloc(iog.get(), "outside/deep/victim.txt", a, .limited(64));
        defer a.free(outside_bytes);
        const state = try std.fmt.allocPrint(a, "outcome={s}\nhook={d}\nattempted={}\nblocked={}\nmoved={}\nreplaced={}\noriginal={s}outside={s}", .{
            result_name, hook.calls, probe.attempted, probe.blocked, probe.moved, probe.replaced, original, outside_bytes,
        });
        defer a.free(state);
        try oh.snap(@src(),
            \\[]u8
            \\  "outcome=ok
            \\hook=1
            \\attempted=true
            \\blocked=true
            \\moved=false
            \\replaced=false
            \\original=beta
            \\outside=outside
            \\"
        ).expectEqual(state);
    }
}

// ---------------------------------------------------------------------------
// Round 5 (review 2), Q1: a write truncates only after its last recheck and cancel sample.
// ---------------------------------------------------------------------------

/// Reports a cancel from the `from`-th sample on (1-based; 0 never cancels), counting every sample.
const SampleCancel = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
    from: usize,
    samples: usize = 0,
    fn canceled(self: *@This()) bool {
        self.samples += 1;
        return self.from != 0 and self.samples >= self.from;
    }
};

test "c05b-r5-q1 write never leaves a truncated target for a cancel at any sample, native and Pi" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Pi core/tools/write.js:43-49: abort is checked before the truncating writeFile and after it, never in the
    // middle of it. The sweep cancels at every sample the call takes, so the one between the truncation and
    // the first byte (beforeWrite) cannot hide: a target that is empty after an aborted call is the failure.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const absolute = try std.fs.path.join(a, &.{ cwd, "victim.txt" });
    defer a.free(absolute);
    var cd = try guard.CwdGuard.enter(tmp.dir);
    defer cd.deinit();
    var report: std.Io.Writer.Allocating = .init(a);
    defer report.deinit();
    for ([_]bool{ false, true }) |pi| {
        var empty: usize = 0;
        var aborted_old: usize = 0;
        var aborted_new: usize = 0;
        var completed: usize = 0;
        var other: usize = 0;
        var from: usize = 1;
        while (true) : (from += 1) {
            try tmp.dir.writeFile(iog.get(), .{ .sub_path = "victim.txt", .data = "alpha\n" });
            var cancel: SampleCancel = .{ .from = from };
            var call = fileCall(.write, if (pi) absolute else "victim.txt", cwd, pi);
            call.args.write.content = "beta\n";
            call.cancel = &cancel.cancel_src;
            const outcome = run(call);
            defer if (outcome) |result| shared.deinitResult(a, result) else |_| {};
            const bytes = try tmp.dir.readFileAlloc(iog.get(), "victim.txt", a, .limited(64));
            defer a.free(bytes);
            const aborted = if (outcome) |result| switch (result.final) {
                .failed => |failed| pi and std.mem.eql(u8, failed.msg, "Operation aborted"),
                .cancelled => !pi,
                else => false,
            } else |err| !pi and err == error.Cancelled;
            if (bytes.len == 0) empty += 1 else if (aborted and std.mem.eql(u8, bytes, "alpha\n")) aborted_old += 1 else if (aborted and std.mem.eql(u8, bytes, "beta\n")) aborted_new += 1 else if (!aborted and std.mem.eql(u8, bytes, "beta\n")) completed += 1 else other += 1;
            if (cancel.samples < from) break; // the call finished before the cancel sample existed
        }
        try report.writer.print("{s}: empty={d} aborted_before_bytes={} aborted_after_bytes={} completed={d} other={d}\n", .{
            if (pi) "pi" else "native", empty, aborted_old >= 3, aborted_new >= 1, completed, other,
        });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "native: empty=0 aborted_before_bytes=true aborted_after_bytes=true completed=1 other=0
        \\pi: empty=0 aborted_before_bytes=true aborted_after_bytes=true completed=1 other=0
        \\"
    ).expectEqual(report.written());
}

extern "kernel32" fn SetFileAttributesW(name: [*:0]const u16, attributes: u32) callconv(.winapi) c_int;

test "c05b-r5-q1 write succeeds when a benign attribute changes under the retained handle, native and Pi" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // The retained leaf is identified by volume and file index; ARCHIVE (set by every write, cleared by every
    // backup) or HIDDEN flipping under it is not a different object and must not fail the write.
    const Hook = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), @This().run).vt },
        path_w: [:0]const u16,
        calls: usize = 0,
        changed: bool = false,
        fn run(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            self.calls += 1;
            // FILE_ATTRIBUTE_HIDDEN alone: ARCHIVE goes away and HIDDEN appears.
            self.changed = SetFileAttributesW(self.path_w.ptr, 0x2) != 0;
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const absolute = try std.fs.path.join(a, &.{ cwd, "victim.txt" });
    defer a.free(absolute);
    const absolute_w = try std.unicode.utf8ToUtf16LeAllocZ(a, absolute);
    defer a.free(absolute_w);
    var cd = try guard.CwdGuard.enter(tmp.dir);
    defer cd.deinit();
    var report: std.Io.Writer.Allocating = .init(a);
    defer report.deinit();
    for ([_]bool{ false, true }) |pi| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "victim.txt", .data = "alpha\n" });
        _ = SetFileAttributesW(absolute_w.ptr, 0x20); // back to a plain archived file
        var hook: Hook = .{ .path_w = absolute_w };
        var installed = guard.installRaceHook(&hook.race_hook);
        defer installed.deinit();
        var call = fileCall(.write, if (pi) absolute else "victim.txt", cwd, pi);
        call.args.write.content = "beta\n";
        const outcome = run(call);
        defer if (outcome) |result| shared.deinitResult(a, result) else |_| {};
        _ = SetFileAttributesW(absolute_w.ptr, 0x80); // visible again so the temp tree can be removed
        const bytes = try tmp.dir.readFileAlloc(iog.get(), "victim.txt", a, .limited(64));
        defer a.free(bytes);
        try report.writer.print("{s}: hook={d} changed={} outcome={s} file={s}", .{
            if (pi) "pi" else "native", hook.calls, hook.changed,
            if (outcome) |result| @tagName(result.final) else |err| @errorName(err), bytes,
        });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "native: hook=1 changed=true outcome=ok file=beta
        \\pi: hook=1 changed=true outcome=ok file=beta
        \\"
    ).expectEqual(report.written());
}

// ---------------------------------------------------------------------------
// Round 5 (review 2), Q2: a volume without per-directory case sensitivity is not a refusal.
// ---------------------------------------------------------------------------

const NtCaseInfo = extern struct { flags: u32 };

/// The NTSTATUS that FileCaseSensitiveInformation gives for the directory `dir`.
fn caseInfoStatus(dir: std.Io.Dir) u32 {
    const win = std.os.windows;
    var info: NtCaseInfo = .{ .flags = 0 };
    var iosb: win.IO_STATUS_BLOCK = undefined;
    return @backingInt(win.ntdll.NtQueryInformationFile(dir.handle, &iosb, &info, @sizeOf(NtCaseInfo), .CaseSensitive));
}

fn outcomeName(result: anyerror!tools.Result) []const u8 {
    return if (result) |value| @tagName(value.final) else |err| @errorName(err);
}

test "c05b-r5-q2 non-NTFS volume (PZ_C05B_NONNTFS_ROOT): reads work in both modes, Pi mutates, native write keeps its refusal" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Set PZ_C05B_NONNTFS_ROOT to a directory on an exFAT or FAT32 volume, or on an SMB share, that the operator
    // mounted for this check (its own scratch tree, "pz-c05b-q2-*", is created and removed below). Pi writes
    // on FAT (Node has no case-sensitivity probe); the base's native reads and edit never asked for one; the
    // base's native write (pinCwd and PinnedPath) did, and still does.
    const a = std.testing.allocator;
    var env = try iog.environMap(a);
    defer env.deinit();
    const root = env.get("PZ_C05B_NONNTFS_ROOT") orelse return error.SkipZigTest;
    var volume = try std.Io.Dir.openDirAbsolute(iog.get(), root, .{});
    defer volume.close(iog.get());
    var random: [4]u8 = undefined;
    iog.randomBytes(&random);
    const name = try std.fmt.allocPrint(a, "pz-c05b-q2-{x}", .{random});
    defer a.free(name);
    try volume.createDirPath(iog.get(), name);
    defer volume.deleteTree(iog.get(), name) catch |err| std.debug.print("c05b-r5-q2 cleanup of {s} failed: {s}\n", .{ name, @errorName(err) });
    var base = try volume.openDir(iog.get(), name, .{});
    defer base.close(iog.get());
    try base.createDirPath(iog.get(), "sub");
    const status = caseInfoStatus(base);
    std.debug.print("c05b-r5-q2 probe: root={s} FileCaseSensitiveInformation status=0x{x:0>8}\n", .{ root, status });
    if (status == 0) return error.SkipZigTest; // the volume answers the query: this check is for one that does not
    try base.writeFile(iog.get(), .{ .sub_path = "sub/file.txt", .data = "alpha\n" });
    const cwd = try iog.realpathAlloc(a, base, ".");
    defer a.free(cwd);
    const absolute = try std.fs.path.join(a, &.{ cwd, "sub", "file.txt" });
    defer a.free(absolute);
    const absolute_new = try std.fs.path.join(a, &.{ cwd, "made", "deep", "new.txt" });
    defer a.free(absolute_new);
    var cd = try guard.CwdGuard.enter(base);
    defer cd.deinit();

    var report: std.Io.Writer.Allocating = .init(a);
    defer report.deinit();
    // Native: reads and edit as in the base; write (parents) refused as in the base.
    for ([_]struct { label: []const u8, kind: tools.Kind, path: []const u8 }{
        .{ .label = "native read", .kind = .read, .path = "sub/file.txt" },
        .{ .label = "native edit", .kind = .edit, .path = "sub/file.txt" },
        .{ .label = "native write", .kind = .write, .path = "fresh/file.txt" },
    }) |row| {
        const result = run(fileCall(row.kind, row.path, cwd, false));
        defer if (result) |value| shared.deinitResult(a, value) else |_| {};
        try report.writer.print("{s}: {s}\n", .{ row.label, outcomeName(result) });
    }
    {
        const dir = guard.openDir(a, "sub", .{ .iterate = true });
        defer if (dir) |opened| opened.close(iog.get()) else |_| {};
        try report.writer.print("native openDir: {s}\n", .{if (dir) |_| "ok" else |err| @errorName(err)});
    }
    // Pi: absolute paths, every tool. The edit works on the file the write just made.
    for ([_]struct { label: []const u8, kind: tools.Kind, path: []const u8 }{
        .{ .label = "pi read", .kind = .read, .path = absolute },
        .{ .label = "pi write", .kind = .write, .path = absolute_new },
        .{ .label = "pi edit", .kind = .edit, .path = absolute_new },
    }) |row| {
        const result = run(fileCall(row.kind, row.path, cwd, true));
        defer if (result) |value| shared.deinitResult(a, value) else |_| {};
        try report.writer.print("{s}: {s}\n", .{ row.label, outcomeName(result) });
    }
    // A tool that failed above leaves its file as it was (or absent); say so instead of stopping the report.
    const edited = base.readFileAlloc(iog.get(), "sub/file.txt", a, .limited(64)) catch |err| try std.fmt.allocPrint(a, "<{s}>\n", .{@errorName(err)});
    defer a.free(edited);
    const created = base.readFileAlloc(iog.get(), "made/deep/new.txt", a, .limited(64)) catch |err| try std.fmt.allocPrint(a, "<{s}>\n", .{@errorName(err)});
    defer a.free(created);
    try report.writer.print("sub/file.txt after: {s}", .{edited});
    try report.writer.print("made/deep/new.txt after: {s}", .{created});
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "native read: ok
        \\native edit: ok
        \\native write: Io
        \\native openDir: ok
        \\pi read: ok
        \\pi write: ok
        \\pi edit: ok
        \\sub/file.txt after: beta
        \\made/deep/new.txt after: beta
        \\"
    ).expectEqual(report.written());
}

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?std.os.windows.HANDLE) callconv(.winapi) std.os.windows.HANDLE;

test "c05b-r5-q2 a case-sensitive NTFS directory is still refused by the walk, native and Pi" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Reading "unsupported" as "not case-sensitive" must not weaken the answer NTFS actually gives. NTFS lets
    // the switch change only on an empty directory, so it is turned on before the file is made; `plain` is the
    // control that the same calls succeed.
    const win = std.os.windows;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "sensitive");
    try tmp.dir.createDirPath(iog.get(), "plain");
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const directory = try std.fs.path.join(a, &.{ cwd, "sensitive" });
    defer a.free(directory);
    const directory_w = try std.unicode.utf8ToUtf16LeAllocZ(a, directory);
    defer a.free(directory_w);
    // FILE_WRITE_ATTRIBUTES | FILE_READ_ATTRIBUTES, share all, OPEN_EXISTING, BACKUP_SEMANTICS | OPEN_REPARSE_POINT.
    const handle = CreateFileW(directory_w.ptr, 0x0180, 7, null, 3, 0x0200_0000 | 0x0020_0000, null);
    if (handle == win.INVALID_HANDLE_VALUE) return error.FixtureCaseSensitiveOpenFailed;
    defer win.CloseHandle(handle);
    var flags: extern struct { flags: u32 } = .{ .flags = 1 };
    var iosb: win.IO_STATUS_BLOCK = undefined;
    const set = win.ntdll.NtSetInformationFile(handle, &iosb, &flags, @sizeOf(@TypeOf(flags)), .CaseSensitive);
    if (set != .SUCCESS) {
        std.debug.print("c05b-r5-q2 LIMIT: this host cannot make a directory case sensitive: 0x{x:0>8}\n", .{@backingInt(set)});
        return error.SkipZigTest;
    }
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "sensitive/file.txt", .data = "alpha\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "plain/file.txt", .data = "alpha\n" });
    var cd = try guard.CwdGuard.enter(tmp.dir);
    defer cd.deinit();
    var report: std.Io.Writer.Allocating = .init(a);
    defer report.deinit();
    for ([_][]const u8{ "sensitive", "plain" }) |name| {
        const absolute = try std.fs.path.join(a, &.{ cwd, name, "file.txt" });
        defer a.free(absolute);
        const relative_new = try std.fs.path.join(a, &.{ name, "new.txt" });
        defer a.free(relative_new);
        const relative_old = try std.fs.path.join(a, &.{ name, "file.txt" });
        defer a.free(relative_old);
        for ([_]struct { label: []const u8, kind: tools.Kind, path: []const u8, pi: bool }{
            .{ .label = "native read", .kind = .read, .path = relative_old, .pi = false },
            .{ .label = "native write", .kind = .write, .path = relative_new, .pi = false },
            .{ .label = "pi read", .kind = .read, .path = absolute, .pi = true },
            .{ .label = "pi edit", .kind = .edit, .path = absolute, .pi = true },
        }) |row| {
            const result = run(fileCall(row.kind, row.path, cwd, row.pi));
            defer if (result) |value| shared.deinitResult(a, value) else |_| {};
            try report.writer.print("{s} {s}: {s}\n", .{ name, row.label, outcomeName(result) });
        }
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "sensitive native read: Io
        \\sensitive native write: Io
        \\sensitive pi read: Io
        \\sensitive pi edit: Io
        \\plain native read: ok
        \\plain native write: ok
        \\plain pi read: ok
        \\plain pi edit: ok
        \\"
    ).expectEqual(report.written());
}

extern "kernel32" fn GetLogicalDrives() callconv(.winapi) u32;

fn describeOutcome(a: std.mem.Allocator, result: anyerror!tools.Result) ![]u8 {
    if (result) |value| {
        return switch (value.final) {
            .failed => |failed| std.fmt.allocPrint(a, "failed/{s}", .{@tagName(failed.kind)}),
            else => std.fmt.allocPrint(a, "{s}", .{@tagName(value.final)}),
        };
    } else |err| return std.fmt.allocPrint(a, "{s}", .{@errorName(err)});
}

test "c05b-r5-q5 Pi file tools on a drive or share that is not there: not found, never denied" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Node (installed 25.9.0) says ENOENT for `open` and `mkdir` of Z:\x when there is no Z:. AccessRoot.init
    // answered AccessDenied for every failed open of a root, and the tools turned that into Denied.
    const a = std.testing.allocator;
    const used = GetLogicalDrives();
    var letter: u8 = 'Z';
    while (letter > 'D' and used & (@as(u32, 1) << @intCast(letter - 'A')) != 0) letter -= 1;
    if (used & (@as(u32, 1) << @intCast(letter - 'A')) != 0) return error.SkipZigTest; // no free drive letter
    const drive_path = try std.fmt.allocPrint(a, "{c}:\\pz-c05b-q5\\x.txt", .{letter});
    defer a.free(drive_path);
    var report: std.Io.Writer.Allocating = .init(a);
    defer report.deinit();
    for ([_]struct { label: []const u8, path: []const u8 }{
        .{ .label = "missing drive", .path = drive_path },
        .{ .label = "missing share", .path = "\\\\localhost\\pz-c05b-no-such-share\\x.txt" },
    }) |row| {
        for ([_]tools.Kind{ .read, .write, .edit }) |kind| {
            const result = run(fileCall(kind, row.path, "C:\\synthetic", true));
            defer if (result) |value| shared.deinitResult(a, value) else |_| {};
            const text = try describeOutcome(a, result);
            defer a.free(text);
            try report.writer.print("{s} {s}: {s}\n", .{ row.label, @tagName(kind), text });
        }
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "missing drive read: failed/not_found
        \\missing drive write: NotFound
        \\missing drive edit: failed/not_found
        \\missing share read: failed/not_found
        \\missing share write: NotFound
        \\missing share edit: failed/not_found
        \\"
    ).expectEqual(report.written());
}

test "c05b-r5-q3 POSIX T3: Pi read write edit reach outside the working directory, native refuses" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // the native POSIX guard reads links with Linux statx
    // Pi path-utils.js:42-43 resolves against the cwd and stops there: no wall. write.js:32-48, read.js:56 and
    // edit.js:95 open what that gives. Native pz keeps its wall (openParentDir refuses "..", relPath refuses a
    // path that does not start with the cwd).
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "workspace");
    var workspace = try tmp.dir.openDir(iog.get(), "workspace", .{});
    defer workspace.close(iog.get());
    const cwd = try iog.realpathAlloc(a, workspace, ".");
    defer a.free(cwd);
    const absolute = try std.fs.path.resolve(a, &.{ cwd, "../outside.txt" });
    defer a.free(absolute);
    var cd = try guard.CwdGuard.enter(workspace);
    defer cd.deinit();
    var report: std.Io.Writer.Allocating = .init(a);
    defer report.deinit();
    for ([_]tools.Kind{ .write, .read, .edit }) |kind| {
        const native_dotdot = run(fileCall(kind, "../outside.txt", cwd, false));
        defer if (native_dotdot) |value| shared.deinitResult(a, value) else |_| {};
        const native_absolute = run(fileCall(kind, absolute, cwd, false));
        defer if (native_absolute) |value| shared.deinitResult(a, value) else |_| {};
        const pi = run(fileCall(kind, if (kind == .read) absolute else "../outside.txt", cwd, true));
        defer if (pi) |value| shared.deinitResult(a, value) else |_| {};
        try report.writer.print("{s}: native ../ {s}; native absolute {s}; pi {s}", .{
            @tagName(kind), outcomeName(native_dotdot), outcomeName(native_absolute), outcomeName(pi),
        });
        if (kind == .read) try report.writer.print(" ({s})", .{if (pi) |value| std.mem.trimEnd(u8, value.out[0].chunk, "\n") else |_| "-"});
        try report.writer.writeByte('\n');
    }
    const bytes = try tmp.dir.readFileAlloc(iog.get(), "outside.txt", a, .limited(64));
    defer a.free(bytes);
    try report.writer.print("outside.txt: {s}", .{bytes});
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "write: native ../ Denied; native absolute Denied; pi ok
        \\read: native ../ Denied; native absolute Denied; pi ok (alpha)
        \\edit: native ../ Denied; native absolute Denied; pi ok
        \\outside.txt: beta
        \\"
    ).expectEqual(report.written());
}
