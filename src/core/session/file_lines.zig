//! One confined handle, one chunk and scratch for lines crossing a boundary.
//! Returned bytes live until the next call. Offsets include blank lines and CR.
const std = @import("std");
const iog = @import("iog");
const chunk_len = @import("listing.zig").chunk_len;
const max_bytes = @import("json_depth.zig").max_bytes;

pub const Lines = struct {
    alloc: std.mem.Allocator,
    file: std.Io.File,
    chunk: []u8,
    rest: []const u8 = "",
    overflow: std.ArrayList(u8) = .empty,
    hash: std.hash.Wyhash = .init(0),
    size: usize,
    offset: usize = 0,
    start: usize = 0,
    count: usize = 0,
    max_line: usize,

    pub fn init(alloc: std.mem.Allocator, file: std.Io.File, max_line: usize) !Lines {
        const len = try file.length(iog.get());
        if (len > max_bytes) return error.StreamTooLong;
        if (len == 0) return error.EmptySessionFile;
        return .{
            .alloc = alloc,
            .file = file,
            .size = @intCast(len),
            .max_line = max_line,
            .chunk = try alloc.alloc(u8, @min(chunk_len, len)),
        };
    }

    pub fn deinit(self: *Lines) void {
        self.overflow.deinit(self.alloc);
        self.alloc.free(self.chunk);
    }

    pub fn next(self: *Lines) !?[]const u8 {
        self.start = self.offset;
        self.overflow.clearRetainingCapacity();
        while (true) {
            if (self.rest.len == 0) {
                if (self.offset == self.size) {
                    if (try self.file.length(iog.get()) != self.size) return error.SessionChanged;
                    if (self.start != self.size) return error.TornSessionLine;
                    return null;
                }
                const buf = self.chunk[0..@min(self.chunk.len, self.size - self.offset)];
                if (try self.file.readPositionalAll(iog.get(), buf, self.offset) != buf.len) return error.SessionChanged;
                self.hash.update(buf);
                self.rest = buf;
            }
            const nl = std.mem.indexOfScalar(u8, self.rest, '\n');
            const n = nl orelse self.rest.len;
            if (n > self.max_line - self.overflow.items.len) return error.ReplayLineTooLong;
            const piece = self.rest[0..n];
            const consumed = n + @as(usize, @intFromBool(nl != null));
            self.rest = self.rest[consumed..];
            self.offset += consumed;
            if (nl != null) {
                self.count += 1;
                if (self.overflow.items.len == 0) return piece;
            }
            try self.overflow.appendSlice(self.alloc, piece);
            if (nl != null) return self.overflow.items;
        }
    }
};
