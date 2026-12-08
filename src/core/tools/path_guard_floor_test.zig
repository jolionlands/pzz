//! Tests-only T3 regression slice. Owner ruling core-05-owner-decisions.md:40:
//! no cwd wall does not remove device/link hardening. No oracle execution claimed.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const pg = @import("path_guard.zig");
const oh = @import("ohsnap"){};
const a = std.testing.allocator;

fn deniedOpen(path: []const u8, write: bool) !bool {
    if (pg.openFileOpMode(a, path, .{ .mode = if (write) .read_write else .read_only }, null, false)) |value| {
        var op = value;
        defer op.deinit();
        // Never read or write: in particular the /dev/null probe is metadata/open only.
        return false;
    } else |err| switch (err) {
        error.AccessDenied => return true,
        else => return err,
    }
}

fn statFd(fd: std.posix.fd_t) !std.os.linux.Statx {
    var st = std.mem.zeroes(std.os.linux.Statx);
    if (std.c.statx(fd, "", 0x1000, std.os.linux.STATX.BASIC_STATS, &st) != 0) return error.FixtureStatFailed;
    return st;
}

test "c05b-floor Linux Pi device read refuses without device IO" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const device = try iog.cwd().openFile(iog.get(), "/dev/null", .{});
    defer device.close(iog.get());
    const st = try statFd(device.handle);
    try std.testing.expect((st.mode & std.posix.S.IFMT) == std.posix.S.IFCHR);
    try std.testing.expect(try deniedOpen("/dev/null", false));
}

test "c05b-floor Linux Pi hardlink read refuses" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "base", .data = "keep" });
    const Libc = struct {
        extern "c" fn linkat(c_int, [*:0]const u8, c_int, [*:0]const u8, c_int) c_int;
    };
    if (Libc.linkat(tmp.dir.handle, "base", tmp.dir.handle, "alias", 0) != 0) return error.FixtureLinkFailed;
    const path = try iog.realpathAlloc(a, tmp.dir, "alias");
    defer a.free(path);
    const file = try tmp.dir.openFile(iog.get(), "alias", .{});
    defer file.close(iog.get());
    try std.testing.expectEqual(@as(u32, 2), (try statFd(file.handle)).nlink);
    try std.testing.expect(try deniedOpen(path, false));
}

// Pi write.js:44-48 uses recursive mkdir then writeFile. This positive control
// preserves that outside-cwd freedom; native confinement must remain intact.
test "c05b-floor Linux Pi same-volume outside cwd read write succeeds" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(iog.get(), "jail", .default_dir);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside", .data = "keep" });
    const jail = try tmp.dir.openDir(iog.get(), "jail", .{});
    defer jail.close(iog.get());
    var cwd = try pg.CwdGuard.enter(jail);
    defer cwd.deinit();
    try std.testing.expectError(error.AccessDenied, pg.openFileMode(a, "../outside", .{}, true));
    var op = try pg.createFileOpParentsMode(a, "../outside", .{ .truncate = true }, null, false);
    defer op.deinit();
    try op.beforeWrite();
    try op.file.writeStreamingAll(iog.get(), "new");
    const file = try pg.openFileMode(a, "../outside", .{}, false);
    defer file.close(iog.get());
    const text = try tmp.dir.readFileAlloc(iog.get(), "outside", a, .limited(64));
    defer a.free(text);
    try std.testing.expectEqualStrings("new", text);
}

// Only creates a private, exclusive child in an already-existing /dev/shm.
// No mounts/configuration changes; skips if unavailable or the device is the same.
fn crossDevice(create: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const other = iog.cwd().openDir(iog.get(), "/dev/shm", .{}) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer other.close(iog.get());
    const one = try statFd(tmp.dir.handle);
    const two = try statFd(other.handle);
    if (one.dev_major == two.dev_major and one.dev_minor == two.dev_minor) return error.SkipZigTest;
    var name_buf: [128]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "pz-c05b-{s}", .{tmp.sub_path});
    try other.createDir(iog.get(), name, .default_dir);
    defer other.deleteTree(iog.get(), name) catch |err| std.debug.panic("fixture cleanup failed: {s}", .{@errorName(err)});
    const scratch = try other.openDir(iog.get(), name, .{});
    defer scratch.close(iog.get());
    try scratch.writeFile(iog.get(), .{ .sub_path = "target", .data = "keep" });
    const target = try iog.realpathAlloc(a, scratch, "target");
    defer a.free(target);
    try tmp.dir.symLink(iog.get(), target, "link", .{});
    const base = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(base);
    const link = try std.fs.path.join(a, &.{ base, "link" });
    defer a.free(link);
    var refused = false;
    if (create) {
        if (pg.createFileOpParentsMode(a, link, .{ .truncate = true }, null, false)) |value| {
            var op = value;
            op.deinit(); // no caller write, unsafe open alone can already truncate
        } else |err| switch (err) {
            error.AccessDenied => refused = true,
            else => return err,
        }
    } else {
        refused = try deniedOpen(link, true); // must refuse BEFORE a caller can write
    }
    const kept = try scratch.readFileAlloc(iog.get(), "target", a, .limited(64));
    defer a.free(kept);
    const summary = try std.fmt.allocPrint(a, "denied={};target={s}", .{ refused, kept });
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "denied=true;target=keep"
    ).expectEqual(summary);
}

fn allocationOpen(alloc: std.mem.Allocator, path: []const u8) !void {
    var op = try pg.openFileOpMode(alloc, path, .{ .mode = .read_write }, null, false);
    defer op.deinit();
    try op.beforeWrite();
}

test "c05b-floor Linux Pi same-device symlink allocation failures unwind" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "base", .data = "keep" });
    try tmp.dir.symLink(iog.get(), "base", "link", .{});
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "link" });
    defer a.free(path);
    try std.testing.checkAllAllocationFailures(a, allocationOpen, .{path});
    const kept = try tmp.dir.readFileAlloc(iog.get(), "base", a, .limited(64));
    defer a.free(kept);
    try std.testing.expectEqualStrings("keep", kept);
}

test "c05b-floor Linux Pi symlink hop boundary and regular-file floor" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "base", .data = "keep" });
    try tmp.dir.createDir(iog.get(), "directory", .default_dir);
    var cwd = try pg.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try std.testing.expect(try deniedOpen("directory", false));
    for (0..41) |index| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "link{d}", .{index});
        var target_buf: [32]u8 = undefined;
        const target = if (index == 0) "base" else try std.fmt.bufPrint(&target_buf, "link{d}", .{index - 1});
        try tmp.dir.symLink(iog.get(), target, name, .{});
    }
    const accepted = try pg.openFileMode(a, "link39", .{}, false);
    accepted.close(iog.get());
    try std.testing.expectError(error.SymLinkLoop, pg.openFileMode(a, "link40", .{}, false));
}

test "c05b-floor Linux Pi cross-device symlink open mutation refuses before write" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try crossDevice(false);
}

test "c05b-floor Linux Pi cross-device symlink create refuses before truncate" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try crossDevice(true);
}

// A same-device directory link must not reset the mutation's device floor
// before its remaining pathname crosses an existing mount. No mounts are made.
fn crossDeviceAfterDirectoryLink(create: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.Io.Dir.openDirAbsolute(iog.get(), "/", .{});
    defer root.close(iog.get());
    const other = iog.cwd().openDir(iog.get(), "/dev/shm", .{}) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer other.close(iog.get());
    const origin = try statFd(tmp.dir.handle);
    const initial_target = try statFd(root.handle);
    const foreign = try statFd(other.handle);
    if (origin.dev_major != initial_target.dev_major or origin.dev_minor != initial_target.dev_minor or
        (origin.dev_major == foreign.dev_major and origin.dev_minor == foreign.dev_minor))
    {
        std.debug.print("c05b-floor directory-link fixture requires origin/root same device and /dev/shm foreign\n", .{});
        return error.SkipZigTest;
    }
    var name_buf: [128]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "pz-c05b-tail-{s}", .{tmp.sub_path});
    // Exclusive mkdir: cleanup owns only this private child, never /dev/shm.
    try other.createDir(iog.get(), name, .default_dir);
    defer other.deleteTree(iog.get(), name) catch |err| std.debug.panic("fixture cleanup failed: {s}", .{@errorName(err)});
    const scratch = try other.openDir(iog.get(), name, .{});
    defer scratch.close(iog.get());
    try scratch.writeFile(iog.get(), .{ .sub_path = "target", .data = "keep" });
    const file = try scratch.openFile(iog.get(), "target", .{});
    defer file.close(iog.get());
    const final_target = try statFd(file.handle);
    try std.testing.expect((final_target.mode & std.posix.S.IFMT) == std.posix.S.IFREG);
    try std.testing.expectEqual(@as(u32, 1), final_target.nlink);
    try std.testing.expectEqual(foreign.dev_major, final_target.dev_major);
    try std.testing.expectEqual(foreign.dev_minor, final_target.dev_minor);
    try std.testing.expect(origin.dev_major != final_target.dev_major or origin.dev_minor != final_target.dev_minor);
    const target = try iog.realpathAlloc(a, scratch, "target");
    defer a.free(target);
    try std.testing.expect(target.len > 1 and target[0] == '/');
    try tmp.dir.symLink(iog.get(), "/", "link", .{ .is_directory = true });
    const base = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(base);
    // Strip only the leading slash: link resolves to / on origin's device,
    // then the suffix enters the foreign device before reaching our own file.
    const path = try std.fs.path.join(a, &.{ base, "link", target[1..] });
    defer a.free(path);
    var refused = false;
    if (create) {
        if (pg.createFileOpParentsMode(a, path, .{ .truncate = true }, null, false)) |value| {
            var op = value;
            defer op.deinit();
            try op.beforeWrite(); // no caller data write, but requested truncation must be gated
        } else |err| switch (err) {
            error.AccessDenied => refused = true,
            else => return err,
        }
    } else {
        refused = try deniedOpen(path, true);
    }
    const kept = try scratch.readFileAlloc(iog.get(), "target", a, .limited(64));
    defer a.free(kept);
    const summary = try std.fmt.allocPrint(a, "denied={};target={s}", .{ refused, kept });
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "denied=true;target=keep"
    ).expectEqual(summary);
}

test "c05b-floor Linux Pi directory-link suffix cross-device mutating open refuses" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try crossDeviceAfterDirectoryLink(false);
}

test "c05b-floor Linux Pi directory-link suffix cross-device truncate create refuses" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try crossDeviceAfterDirectoryLink(true);
}

test "c05b-floor Linux ancestor link race refuses before truncation" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(iog.get(), "target", .default_dir);
    try tmp.dir.createDir(iog.get(), "other", .default_dir);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "target/file", .data = "keep" });
    try tmp.dir.symLink(iog.get(), "target", "link", .{});
    const Swap = struct {
        race_hook: pg.RaceHook = .{ .vt = &pg.RaceHook.Bind(@This(), after).vt },
        dir: std.Io.Dir,
        fn after(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            try self.dir.deleteFile(iog.get(), "link");
            try self.dir.symLink(iog.get(), "other", "link", .{});
        }
    };
    var swap: Swap = .{ .dir = tmp.dir };
    var hook = pg.installRaceHook(&swap.race_hook);
    defer hook.deinit();
    var cwd = try pg.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try std.testing.expectError(error.AccessDenied, pg.createFileOpParentsMode(a, "link/file", .{ .truncate = true }, null, false));
    const kept = try tmp.dir.readFileAlloc(iog.get(), "target/file", a, .limited(64));
    defer a.free(kept);
    try std.testing.expectEqualStrings("keep", kept);
}

test "c05b-floor Windows directory and empty cwd paths reject case sensitivity" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const w = std.os.windows;
    const Api = struct {
        extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?w.HANDLE) callconv(.winapi) w.HANDLE;
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(iog.get(), "sensitive", .default_dir);
    try tmp.dir.createDir(iog.get(), "plain", .default_dir);
    const path = try iog.realpathAlloc(a, tmp.dir, "sensitive");
    defer a.free(path);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, path);
    defer a.free(wide);
    const h = Api.CreateFileW(wide.ptr, 0x0180, 7, null, 3, 0x0220_0000, null);
    if (h == w.INVALID_HANDLE_VALUE) return error.FixtureCaseSensitiveOpenFailed;
    defer w.CloseHandle(h);
    var flags: extern struct { flags: u32 } = .{ .flags = 1 };
    var iosb: w.IO_STATUS_BLOCK = undefined;
    const status = w.ntdll.NtSetInformationFile(h, &iosb, &flags, @sizeOf(@TypeOf(flags)), .CaseSensitive);
    if (status != .SUCCESS) {
        std.debug.print("c05b-floor case-sensitive setup unavailable: 0x{x:0>8}\n", .{@backingInt(status)});
        return error.SkipZigTest;
    }
    // Restore the fixture's flag after every success/failure, before cleanup.
    defer {
        flags.flags = 0;
        const reset = w.ntdll.NtSetInformationFile(h, &iosb, &flags, @sizeOf(@TypeOf(flags)), .CaseSensitive);
        if (reset != .SUCCESS) std.debug.panic("case-sensitive fixture reset failed", .{});
    }
    {
        var cwd = try pg.CwdGuard.enter(tmp.dir);
        defer cwd.deinit();
        const plain = try pg.openDir(a, "plain", .{});
        plain.close(iog.get());
        try std.testing.expectError(error.UnsupportedCaseSensitiveDirectory, pg.openDir(a, "sensitive", .{}));
        try std.testing.expectError(error.UnsupportedCaseSensitiveDirectory, pg.openSubDirInDir(tmp.dir, "sensitive", .{}));
    }
    const sensitive = try tmp.dir.openDir(iog.get(), "sensitive", .{});
    defer sensitive.close(iog.get());
    var cwd = try pg.CwdGuard.enter(sensitive);
    defer cwd.deinit();
    for ([_][]const u8{ "", ".", path }) |spelling| {
        try std.testing.expectError(error.UnsupportedCaseSensitiveDirectory, pg.openDir(a, spelling, .{}));
    }
}
