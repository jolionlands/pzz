//! An in-memory Windows-style file system and environment for the Pi-profile tests.
//!
//! Paths use backslashes and compare case-insensitively, like NTFS. A directory exists when
//! an entry names it or when a file lies below it. The real file system is never touched, so a
//! test can put an `AGENTS.md` anywhere up to the drive root without reading the owner's own.
const std = @import("std");
const pi_context = @import("../core/pi_context.zig");

const Allocator = std.mem.Allocator;

pub const MemFs = struct {
    pub const Entry = struct { path: []const u8, dir: bool = false, content: []const u8 = "", unreadable: bool = false };

    entries: []const Entry,

    pub fn fs(self: *MemFs) pi_context.Fs {
        return .{ .context = self, .kind_fn = kind, .read_fn = read, .real_fn = real };
    }

    pub fn ctx(self: *MemFs) pi_context.Ctx {
        return .{ .fs = self.fs(), .flavor = .win32 };
    }

    fn find(self: *const MemFs, path: []const u8) ?Entry {
        for (self.entries) |entry| if (std.ascii.eqlIgnoreCase(entry.path, path)) return entry;
        return null;
    }

    fn kindOf(self: *const MemFs, path: []const u8) pi_context.PathKind {
        if (self.find(path)) |entry| return if (entry.dir) .dir else .file;
        for (self.entries) |entry| {
            if (entry.path.len > path.len and std.ascii.eqlIgnoreCase(entry.path[0..path.len], path) and
                (path[path.len - 1] == '\\' or entry.path[path.len] == '\\')) return .dir;
        }
        return .none;
    }

    fn kind(context: *anyopaque, path: []const u8) pi_context.PathKind {
        const self: *MemFs = @ptrCast(@alignCast(context));
        return self.kindOf(path);
    }

    fn read(context: *anyopaque, alloc: Allocator, path: []const u8, max: usize) pi_context.ReadError![]u8 {
        const self: *MemFs = @ptrCast(@alignCast(context));
        const entry = self.find(path) orelse return error.Unreadable;
        if (entry.dir or entry.unreadable) return error.Unreadable;
        if (entry.content.len > max) return error.TooLarge;
        return alloc.dupe(u8, entry.content);
    }

    fn real(context: *anyopaque, alloc: Allocator, path: []const u8) Allocator.Error!?[]u8 {
        const self: *MemFs = @ptrCast(@alignCast(context));
        if (self.kindOf(path) == .none) return null;
        return try alloc.dupe(u8, path);
    }
};

pub const FakeEnv = struct {
    pairs: []const [2][]const u8,

    pub fn env(self: *const FakeEnv) pi_context.Env {
        return .{ .context = self, .get_fn = get };
    }

    fn get(context: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const FakeEnv = @ptrCast(@alignCast(context.?));
        for (self.pairs) |pair| if (std.mem.eql(u8, pair[0], name)) return pair[1];
        return null;
    }
};
