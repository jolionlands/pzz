//! Counted path storage. No allocator resize/remap, including final shrinking.
const std = @import("std");
const A = std.mem.Allocator;

fn sep(c: u8, windows: bool) bool { return c == '/' or (windows and c == '\\'); }
fn disk(path: []const u8, windows: bool) []const u8 {
    return if (windows) std.fs.path.diskDesignatorWindows(path) else "";
}
fn compatible(path: []const u8, device: []const u8, windows: bool) bool {
    const d = disk(path, windows);
    return d.len == 0 or std.ascii.eqlIgnoreCase(d, device);
}

/// std.fs.path.resolve's lexical operation, with counted component/output
/// storage rather than a growable byte list and a remapping toOwnedSlice.
/// The host flavor is explicit so Windows behavior can be checked on POSIX.
pub fn resolve(alloc: A, paths: []const []const u8, windows: bool) A.Error![]u8 {
    var device: []const u8 = "";
    var device_slash = false;
    var end = paths.len;
    while (end > 0) {
        end -= 1;
        device = disk(paths[end], windows);
        if (device.len != 0) {
            device_slash = paths[end].len > device.len and sep(paths[end][device.len], windows);
            break;
        }
    }
    var first: usize = 0;
    var absolute = false;
    var capacity: usize = 0;
    var device_seen = false;
    for (paths, 0..) |path, index| {
        if (!compatible(path, device, windows)) continue;
        const d = disk(path, windows);
        if (d.len != 0 and !device_seen) {
            first = index;
            absolute = false;
            capacity = 0;
            device_seen = true;
        }
        const rest = path[d.len..];
        if ((rest.len > 0 and sep(rest[0], windows)) or (d.len > 2 and sep(d[0], windows))) {
            first = index;
            absolute = true;
            capacity = 0;
        }
        var it = std.mem.tokenizeAny(u8, rest, if (windows) "/\\" else "/");
        while (it.next()) |_| capacity = std.math.add(usize, capacity, 1) catch return error.OutOfMemory;
    }
    const parts = try alloc.alloc([]const u8, capacity);
    defer alloc.free(parts);
    var count: usize = 0;
    for (paths[first..]) |path| {
        if (!compatible(path, device, windows)) continue;
        var it = std.mem.tokenizeAny(u8, path[disk(path, windows).len..], if (windows) "/\\" else "/");
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (count > 0 and !std.mem.eql(u8, parts[count - 1], "..")) {
                    count -= 1;
                    continue;
                }
                if (absolute) continue;
            }
            parts[count] = part;
            count += 1;
        }
    }
    const prefix_slash = (absolute and (device.len <= 2 or device_slash)) or (count > 0 and device.len > 2);
    var size = std.math.add(usize, device.len, @intFromBool(prefix_slash)) catch return error.OutOfMemory;
    for (parts[0..count], 0..) |part, index| {
        size = std.math.add(usize, size, part.len) catch return error.OutOfMemory;
        if (index != 0) size = std.math.add(usize, size, 1) catch return error.OutOfMemory;
    }
    if (size == 0) return alloc.dupe(u8, ".");
    const out = try alloc.alloc(u8, size);
    const slash: u8 = if (windows) '\\' else '/';
    var at: usize = 0;
    for (device) |c| {
        out[at] = if (sep(c, windows)) slash else c;
        at += 1;
    }
    if (device.len == 2 and device[1] == ':') out[0] = std.ascii.toUpper(out[0]);
    if (prefix_slash) {
        out[at] = slash;
        at += 1;
    }
    for (parts[0..count], 0..) |part, index| {
        if (index != 0) { out[at] = slash; at += 1; }
        @memcpy(out[at..][0..part.len], part);
        at += part.len;
    }
    std.debug.assert(at == size);
    return out;
}

test "ttbrf counted resolve preserves std lexical paths on both flavors" {
    const a = std.testing.allocator;
    const paths = [_][]const u8{ "", ".", "..", "../..", "a/../b", "/", "/a//b/", "C:", "C:foo", "c:/a/b", "D:\\other", "\\root", "//server/share", "\\\\server\\share\\..\\x" };
    for ([_]bool{ false, true }) |windows| for (paths) |base| for (paths) |input| {
        const args: []const []const u8 = &.{ base, input };
        const want = if (windows) try std.fs.path.resolveWindows(a, args) else try std.fs.path.resolvePosix(a, args);
        defer a.free(want);
        const got = try resolve(a, args, windows);
        defer a.free(got);
        std.testing.expectEqualStrings(want, got) catch |err| {
            std.debug.print("windows={};base={s};input={s}\n", .{ windows, base, input });
            return err;
        };
    };
}

test "ttbrf counted resolve preserves std lexical paths for three or more inputs and device roots" {
    const a = std.testing.allocator;
    const sets = [_][]const []const u8{
        &.{ "a", "b", "c" },
        &.{ "/a", "b", "../c", "d" },
        &.{ "C:\\x", "y", "..", "..", "z" },
        &.{ "C:\\x", "D:\\y", "z", "C:w" },
        &.{ "C:", "\\\\server\\share", "a", "..\\b" },
        &.{ "\\\\?\\C:\\a", "b", "..\\c" },
        &.{ "\\\\?\\C:\\a", "\\\\?\\D:\\b", "c" },
        &.{ "\\\\.\\C:\\a", "b", "..", "c" },
        &.{ "\\\\.\\pipe\\x", "y", ".." },
        &.{ "//?/C:/a/", "./b", "../../c" },
        &.{ "\\\\?\\UNC\\server\\share\\a", "b" },
        &.{"\\\\server\\share\\"},
        &.{ "rel", "\\\\.\\C:\\a", "b" },
    };
    for ([_]bool{ false, true }) |windows| for (sets) |args| {
        const want = if (windows) try std.fs.path.resolveWindows(a, args) else try std.fs.path.resolvePosix(a, args);
        defer a.free(want);
        const got = try resolve(a, args, windows);
        defer a.free(got);
        std.testing.expectEqualStrings(want, got) catch |err| {
            std.debug.print("windows={} args={any}\n", .{ windows, args });
            return err;
        };
    };
}
