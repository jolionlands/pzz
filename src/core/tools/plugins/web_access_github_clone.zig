//! Checkout ownership and process policy from github-extract.ts:210-627.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const github = @import("web_access_github.zig");
const api = @import("web_access_github_api.zig");
const Allocator = std.mem.Allocator;
pub const Runtime = struct { parent: []u8, root: []u8 };
const platform = switch (builtin.os.tag) {
    .windows => "win32",
    .macos => "darwin",
    else => @tagName(builtin.os.tag),
};
const Owner = struct { version: u8 = 1, pid: u32, platform: []const u8, bootId: ?[]const u8 = null, startTime: ?[]const u8 = null };

fn read(a: Allocator, path: []const u8, max: usize) ![]u8 {
    const file = try iog.openFileAbsolute(path, .{ .follow_symlinks = false });
    defer iog.close(file);
    const stat = try file.stat(iog.get());
    if (stat.kind != .file or stat.size > max) return error.InvalidOwner;
    return iog.readFileAllocHandle(a, file, max);
}
fn bootId(a: Allocator) ![]const u8 {
    return std.mem.trim(u8, try read(a, "/proc/sys/kernel/random/boot_id", 1024), " \t\r\n");
}
const Process = struct { state: u8, start: []const u8 };
fn process(a: Allocator, pid: u32) !Process {
    const path = try std.fmt.allocPrint(a, "/proc/{d}/stat", .{pid});
    const text = try read(a, path, 64 * 1024);
    const close = std.mem.lastIndexOf(u8, text, ") ") orelse return error.InvalidOwner;
    var it = std.mem.tokenizeAny(u8, text[close + 2 ..], " \t\r\n");
    const state = it.next() orelse return error.InvalidOwner;
    if (state.len != 1) return error.InvalidOwner;
    var start: []const u8 = "";
    for (1..20) |_| start = it.next() orelse return error.InvalidOwner;
    if (start.len == 0) return error.InvalidOwner;
    for (start) |c| if (!std.ascii.isDigit(c)) return error.InvalidOwner;
    return .{ .state = state[0], .start = start };
}
fn currentPid() u32 {
    return if (builtin.os.tag == .windows) std.os.windows.GetCurrentProcessId() else @intCast(std.c.getpid());
}
fn ownerIsDead(a: Allocator, value: std.json.Value, current_boot: ?[]const u8) Allocator.Error!bool {
    if (value != .object) return false;
    const v = value.object.get("version") orelse return false;
    const p = value.object.get("pid") orelse return false;
    const os = value.object.get("platform") orelse return false;
    if (v != .integer or v.integer != 1 or p != .integer or p.integer <= 0 or p.integer > std.math.maxInt(u32) or os != .string or !std.mem.eql(u8, os.string, platform)) return false;
    if (builtin.os.tag == .linux) {
        const boot = value.object.get("bootId") orelse return false;
        const start = value.object.get("startTime") orelse return false;
        if (boot != .string or boot.string.len == 0 or boot.string.len > 256 or start != .string or start.string.len == 0) return false;
        for (start.string) |c| if (!std.ascii.isDigit(c)) return false;
        const b = current_boot orelse return false;
        const running = process(a, @intCast(p.integer)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return err == error.FileNotFound,
        };
        return running.state == 'Z' or running.state == 'X' or !std.mem.eql(u8, running.start, start.string) or !std.mem.eql(u8, boot.string, b);
    }
    if (builtin.os.tag == .windows) {
        const W = std.os.windows;
        const handle = Win.OpenProcess(0x1000, .FALSE, @intCast(p.integer)) orelse return W.GetLastError() == .INVALID_PARAMETER;
        defer W.CloseHandle(handle);
        var exit_code: u32 = 0;
        return Win.GetExitCodeProcess(handle, &exit_code).toBool() and exit_code != 259;
    }
    std.posix.kill(@intCast(p.integer), @fromBackingInt(@intCast(0))) catch |err| return err == error.ProcessNotFound;
    return false;
}
const Win = struct {
    const W = std.os.windows;
    extern "kernel32" fn OpenProcess(access: u32, inherit: W.BOOL, process_id: u32) callconv(.winapi) ?W.HANDLE;
    extern "kernel32" fn GetExitCodeProcess(handle: W.HANDLE, exit_code: *u32) callconv(.winapi) W.BOOL;
};

pub fn removeRuntime(parent: []const u8, root: []const u8) !void {
    if (!std.fs.path.isAbsolute(parent) or !std.mem.eql(u8, std.fs.path.dirname(root) orelse "", parent) or !std.mem.startsWith(u8, std.fs.path.basename(root), "runtime-")) return error.UnownedRuntime;
    try iog.cwd().deleteTree(iog.get(), root);
}
pub fn removeDestination(root: []const u8, path: []const u8) !void {
    const name = std.fs.path.basename(path);
    if (!std.fs.path.isAbsolute(root) or !std.mem.eql(u8, std.fs.path.dirname(path) orelse "", root) or name.len != 64) return error.UnownedDestination;
    for (name) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.UnownedDestination;
    try iog.cwd().deleteTree(iog.get(), path);
}
fn sweep(a: Allocator, parent: []const u8) !void {
    const dir = try std.Io.Dir.openDirAbsolute(iog.get(), parent, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(iog.get());
    const boot = if (builtin.os.tag == .linux) bootId(a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    } else null;
    var it = dir.iterate();
    while (try it.next(iog.get())) |entry| {
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, "runtime-")) continue;
        const root = try std.fs.path.join(a, &.{ parent, entry.name });
        const real = iog.realpathAlloc(a, iog.cwd(), root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!std.mem.eql(u8, root, real)) continue;
        const owner_path = try std.fs.path.join(a, &.{ root, ".owner.json" });
        const raw = read(a, owner_path, 1024) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const value = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (try ownerIsDead(a, value, boot)) try removeRuntime(parent, root);
    }
}
pub fn createRuntime(ca: Allocator, clone_path: []const u8) !Runtime {
    var arena = std.heap.ArenaAllocator.init(ca);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try iog.cwdAlloc(a);
    const configured = try std.fs.path.resolve(a, &.{ cwd, clone_path });
    try iog.makePath(iog.cwd(), configured);
    const parent = try iog.realpathAlloc(ca, iog.cwd(), configured);
    errdefer ca.free(parent);
    // No borrowed state is detached: the sweep joins before runtime creation.
    sweep(a, parent) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.log.err("GitHub stale checkout cleanup failed: {s}", .{@errorName(err)}),
    };
    var root: []u8 = undefined;
    for (0..32) |_| {
        var random: [12]u8 = undefined;
        iog.randomBytes(&random);
        const name = std.fmt.bytesToHex(random, .lower);
        const runtime_name = try std.fmt.allocPrint(a, "runtime-{s}", .{name});
        root = try std.fs.path.join(ca, &.{ parent, runtime_name });
        iog.cwd().createDir(iog.get(), root, if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700)) catch |err| {
            ca.free(root);
            if (err == error.PathAlreadyExists) continue;
            return err;
        };
        break;
    } else return error.RuntimeCollision;
    errdefer {
        removeRuntime(parent, root) catch |err| std.log.err("GitHub runtime rollback failed: {s}", .{@errorName(err)});
        ca.free(root);
    }
    const real = try iog.realpathAlloc(a, iog.cwd(), root);
    if (!std.mem.eql(u8, real, root) or !std.mem.eql(u8, std.fs.path.dirname(real) orelse "", parent)) return error.UnownedRuntime;
    var owner: Owner = .{ .pid = currentPid(), .platform = platform };
    if (builtin.os.tag == .linux) {
        const boot = bootId(a) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        const proc = process(a, owner.pid) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (boot != null and proc != null) {
            owner.bootId = boot;
            owner.startTime = proc.?.start;
        }
    }
    const owner_path = try std.fs.path.join(a, &.{ root, ".owner.json" });
    const file = try iog.createFileAbsolute(owner_path, .{ .exclusive = true, .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) });
    defer iog.close(file);
    try iog.fileWriteAll(file, try std.json.Stringify.valueAlloc(a, owner, .{ .emit_null_optional_fields = false }));
    return .{ .parent = parent, .root = root };
}

pub fn destination(a: Allocator, root: []const u8, info: github.Info) Allocator.Error![]u8 {
    const json = try std.json.Stringify.valueAlloc(a, .{ info.owner, info.repo, info.ref }, .{});
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(json, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    return std.fs.path.join(a, &.{ root, &hex });
}
fn timeout(seconds: f64) u64 {
    const ms = seconds * 1000;
    // Node setTimeout's overflow and sub-millisecond behavior.
    return if (!std.math.isFinite(ms) or ms < 1 or ms > 2147483647) 1 else @intFromFloat(@floor(ms));
}
pub fn run(ctx: *const plugin.Ctx, a: Allocator, cache: *github.Cache, info: github.Info, config: github.Config, path: []const u8) !bool {
    const root = cache.runtime.?.root;
    try removeDestination(root, path);
    errdefer removeDestination(root, path) catch |err| std.log.err("GitHub partial checkout rollback failed: {s}", .{@errorName(err)});
    const gh = try api.available(ctx, a, cache);
    var argv: std.ArrayList([]const u8) = .empty;
    const repo = try std.fmt.allocPrint(a, "{s}/{s}", .{ info.owner, info.repo });
    if (gh) try argv.appendSlice(a, &.{ "gh", "repo", "clone", repo, path, "--", "--depth", "1", "--single-branch" }) else try argv.appendSlice(a, &.{ "git", "clone", "--depth", "1", "--single-branch" });
    if (info.ref) |ref| try argv.appendSlice(a, &.{ "--branch", ref });
    if (!gh) try argv.appendSlice(a, &.{ try std.fmt.allocPrint(a, "https://github.com/{s}.git", .{repo}), path });
    var env = try ctx.env.snapshot(a);
    defer env.deinit();
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GCM_INTERACTIVE", "Never");
    try env.put("GH_PROMPT_DISABLED", "1");
    const result = ctx.proc.request(a, .{ .argv = argv.items, .env_map = &env, .timeout_ms = timeout(config.clone_timeout_seconds), .stdout_limit = 1024, .stderr_limit = 1024, .cancel = ctx.cancel, .tree = true, .discard_output = true }) catch |err| {
        try removeDestination(root, path);
        return switch (err) {
            error.OutOfMemory, error.RequestUnsupported => err,
            else => false,
        };
    };
    defer result.deinit(a);
    if (result.code == 0) return true;
    try removeDestination(root, path);
    return false;
}
