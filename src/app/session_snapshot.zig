//! App readers inspect a committed snapshot. Only the document reader may
//! recover an interrupted save, never an import or a directory scan.
const std = @import("std");
const iog = @import("iog");
const append_log = @import("../core/session/append_log.zig");

pub fn open(dir: std.Io.Dir, name: []const u8) !std.Io.File {
    if (std.ascii.endsWithIgnoreCase(name, ".jsonl.lock")) return error.SessionBusy;
    return append_log.openView(dir, name);
}

pub fn read(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, max: usize) ![]u8 {
    const file = try open(dir, name);
    defer file.close(iog.get());
    const bytes = try iog.readFileAllocHandle(alloc, file, max);
    errdefer alloc.free(bytes);
    // An import or export may name a copy or a Windows short name. A
    // binary undo record must never reach the session parser under an alias.
    if (std.mem.startsWith(u8, bytes, "pzundo")) return error.SessionBusy;
    return bytes;
}

pub fn readPath(alloc: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    var dir = try iog.cwd().openDir(iog.get(), std.fs.path.dirname(path) orelse ".", .{});
    defer dir.close(iog.get());
    return read(alloc, dir, std.fs.path.basename(path), max);
}
