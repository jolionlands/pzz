//! Small, strictly additive batches on a large Pi v3 file. The publication
//! sentinel doubles as a durable intent record. Never patch an existing row.
//! Removing the intent after sync commits a batch. A failed or interrupted
//! attempt can be undone only on the same file, after checking its entire
//! prior revision and every byte appended by that attempt.
const std = @import("std");
const iog = @import("iog");
const secure = @import("../fs_secure.zig");
const max_bytes = @import("json_depth.zig").max_bytes;
const chunk_len = @import("listing.zig").chunk_len;
const File = std.Io.File;
const Allocator = std.mem.Allocator;

pub const min_size = 256 * 1024;
pub const max_delta = 1024 * 1024;
const magic = "pzundo1\n";
const header_len = 48;

fn fingerprint(file: File, size: usize) !u64 {
    var hash = std.hash.Wyhash.init(0);
    var buf: [chunk_len]u8 = undefined;
    var pos: usize = 0;
    while (pos < size) {
        const bytes = buf[0..@min(size - pos, buf.len)];
        if (try file.readPositionalAll(iog.get(), bytes, pos) != bytes.len) return error.SessionChanged;
        hash.update(bytes);
        pos += bytes.len;
    }
    return hash.final();
}

const Intent = struct {
    inode: File.INode,
    size: usize,
    revision: u64,
    delta: []const u8,

    fn record(self: Intent, journal: File) anyerror!void {
        var buf: [header_len]u8 = undefined;
        @memcpy(buf[0..8], magic);
        std.mem.writeInt(u64, buf[8..16], @intCast(self.inode), .little);
        std.mem.writeInt(u64, buf[16..24], self.size, .little);
        std.mem.writeInt(u64, buf[24..32], self.revision, .little);
        std.mem.writeInt(u64, buf[32..40], self.delta.len, .little);
        std.mem.writeInt(u64, buf[40..48], checksum(buf[0..40], self.delta), .little);
        try journal.writeStreamingAll(iog.get(), &buf);
        try journal.writeStreamingAll(iog.get(), self.delta);
    }

    fn checksum(header: []const u8, delta: []const u8) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, header), delta);
    }

    fn decode(bytes: []const u8) !Intent {
        if (bytes.len <= header_len or !std.mem.startsWith(u8, bytes, magic)) return error.SessionBusy;
        const size = std.mem.readInt(u64, bytes[16..24], .little);
        const delta = bytes[header_len..];
        if (size < min_size or size > max_bytes or delta.len > max_delta or delta.len > max_bytes - size or
            delta.len != std.mem.readInt(u64, bytes[32..40], .little) or
            delta[delta.len - 1] != '\n' or checksum(bytes[0..40], delta) != std.mem.readInt(u64, bytes[40..48], .little))
            return error.SessionChanged;
        return .{
            .inode = std.math.cast(File.INode, std.mem.readInt(u64, bytes[8..16], .little)) orelse return error.SessionChanged,
            .size = @intCast(size),
            .revision = std.mem.readInt(u64, bytes[24..32], .little),
            .delta = delta,
        };
    }

    /// Refuse even a same-length edit or a coincidental, unrelated torn tail.
    fn progress(self: Intent, file: File) !usize {
        const stat = try file.stat(iog.get());
        if (stat.inode != self.inode or stat.size < self.size or stat.size > self.size + self.delta.len)
            return error.SessionChanged;
        if (try fingerprint(file, self.size) != self.revision) return error.SessionChanged;
        const count: usize = @intCast(stat.size - self.size);
        var buf: [8192]u8 = undefined;
        var pos: usize = 0;
        while (pos < count) {
            const bytes = buf[0..@min(buf.len, count - pos)];
            if (try file.readPositionalAll(iog.get(), bytes, self.size + pos) != bytes.len or
                !std.mem.eql(u8, bytes, self.delta[pos..][0..bytes.len])) return error.SessionChanged;
            pos += bytes.len;
        }
        if (try file.length(iog.get()) != stat.size) return error.SessionChanged;
        return count;
    }

    fn publish(self: Intent, file: File, dir: std.Io.Dir, sentinel: []const u8) !void {
        try file.writePositionalAll(iog.get(), self.delta, self.size);
        try file.sync(iog.get());
        // No fallible operation follows the commit point. Until then a
        // caller may still retry a queued event or discard an immediate one.
        try dir.deleteFile(iog.get(), sentinel);
    }

    fn rollback(self: Intent, file: File, dir: std.Io.Dir, name: []const u8, sentinel: []const u8) !void {
        const written = try self.progress(file);
        try sameFile(dir, name, self.inode);
        if (written != 0) try file.setLength(iog.get(), self.size);
        // A previous rollback may have truncated but failed to sync. Retry
        // the sync even if the file is already back at the original size.
        try file.sync(iog.get());
        try dir.deleteFile(iog.get(), sentinel);
    }
};

fn sameFile(dir: std.Io.Dir, name: []const u8, inode: File.INode) !void {
    const stat = dir.statFile(iog.get(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.SessionChanged,
        else => return err,
    };
    if (stat.kind != .file or stat.inode != inode) return error.SessionChanged;
}

/// Caller owns the sentinel and an exclusive file lock until after cleanup.
pub fn commit(dir: std.Io.Dir, name: []const u8, file: File, sentinel: []const u8, managed: *bool, size: usize, revision: u64, delta: []const u8) !void {
    if (size < min_size or size > max_bytes or delta.len == 0 or delta.len > max_delta or delta.len > max_bytes - size)
        return error.SessionTooLarge;
    const stat = try file.stat(iog.get());
    if (stat.size != size or try fingerprint(file, size) != revision) return error.SessionChanged;
    const intent = Intent{ .inode = stat.inode, .size = size, .revision = revision, .delta = delta };
    // A crash during staging can leave the ordinary empty sentinel. Only a
    // complete, synced record is ever visible under the recovery name.
    try secure.atomicWriteAtFn(dir, sentinel, intent, Intent.record);
    try sameFile(dir, name, stat.inode);
    if (try file.length(iog.get()) != size) return error.SessionChanged;
    // From here the journal owns its own removal. An error during undo
    // leaves a verified undo record, never a redo of a rejected operation.
    managed.* = true;
    intent.publish(file, dir, sentinel) catch |err| {
        try intent.rollback(file, dir, name, sentinel);
        return err;
    };
}

fn recover(alloc: Allocator, dir: std.Io.Dir, name: []const u8, sentinel: []const u8) !void {
    const io = iog.get();
    const file = try secure.openConfined(dir, name, .{ .mode = .read_write });
    defer file.close(io);
    try file.lock(io, .exclusive);
    // Reopen the marker under the exclusive lock. A different reader may
    // already have finished recovery while we dropped the shared lock.
    const bytes = record: {
        const journal = secure.openConfined(dir, sentinel, .{ .mode = .read_only }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer journal.close(io);
        const len = try journal.length(io);
        if (len == 0) return;
        if (len > header_len + max_delta) return error.SessionBusy;
        const buf = try alloc.alloc(u8, @intCast(len));
        errdefer alloc.free(buf);
        if (try journal.readPositionalAll(io, buf, 0) != buf.len) return error.SessionChanged;
        break :record buf;
    };
    defer alloc.free(bytes);
    const intent = try Intent.decode(bytes);
    try intent.rollback(file, dir, name, sentinel);
}

pub fn openRead(alloc: Allocator, dir: std.Io.Dir, name: []const u8) !File {
    return openChecked(alloc, dir, name);
}

/// A picker or offset scan must not modify a session or index provisional
/// bytes. Leave recovery to the document reader when the session is opened.
pub fn openView(dir: std.Io.Dir, name: []const u8) !File {
    return openChecked(null, dir, name);
}

/// Read handles are shared for their lifetime. A non-empty sentinel
/// observed under this lock cannot belong to a writer still doing an append.
fn openChecked(alloc: ?Allocator, dir: std.Io.Dir, name: []const u8) !File {
    const io = iog.get();
    var buf: [std.Io.Dir.max_name_bytes + ".lock".len]u8 = undefined;
    const sentinel = std.fmt.bufPrint(&buf, "{s}.lock", .{name}) catch return error.NameTooLong;
    for (0..2) |_| {
        const file = try secure.openSnapshot(dir, name);
        var owned = true;
        defer if (owned) file.close(io);
        if (alloc != null) {
            try file.lock(io, .shared);
        } else if (!try file.tryLock(io, .shared)) {
            // The picker opens its next file on the UI thread.
            return error.SessionBusy;
        }
        const stat = dir.statFile(io, sentinel, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                owned = false;
                return file;
            },
            else => return err,
        };
        if (stat.size == 0) {
            owned = false;
            return file;
        }
        file.close(io);
        owned = false;
        try recover(alloc orelse return error.SessionBusy, dir, name, sentinel);
    }
    return error.SessionBusy;
}

const test_header = "{\"type\":\"session\",\"version\":3,\"id\":\"s\"}\n";
const test_batch = "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"test\"}}\n" ++
    "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\",\"message\":{\"role\":\"assistant\",\"content\":\"ok\"}}\n";

fn simulateCrash(dir: std.Io.Dir, written: usize) !void {
    const io = iog.get();
    const a = std.testing.allocator;
    const original = try a.alloc(u8, min_size);
    defer a.free(original);
    @memset(original, ' ');
    @memcpy(original[0..test_header.len], test_header);
    original[original.len - 1] = '\n';
    const file = try secure.createConfined(dir, "s.jsonl", .{ .read = true, .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, original);
    const journal = try secure.createConfined(dir, "s.jsonl.lock", .{ .exclusive = true });
    defer journal.close(io);
    const intent = Intent{
        .inode = (try file.stat(io)).inode,
        .size = original.len,
        .revision = std.hash.Wyhash.hash(0, original),
        .delta = test_batch,
    };
    try intent.record(journal);
    try journal.sync(io);
    if (written > 0) try file.writePositionalAll(io, test_batch[0..written], original.len);
    try file.sync(io);
}

test "RAM-28 passive scans never wait on an active session writer" {
    const Probe = struct {
        done: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn scan(self: *@This(), dir: std.Io.Dir) void {
            defer self.done.set(iog.get());
            const view = openView(dir, "s.jsonl") catch |err| {
                self.failure = err;
                return;
            };
            view.close(iog.get());
        }
    };
    const io = iog.get();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var probe: Probe = .{};
    {
        const file = try secure.createConfined(tmp.dir, "s.jsonl", .{ .read = true, .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, test_header);
        try file.lock(io, .exclusive);
        const thread = try std.Thread.spawn(.{}, Probe.scan, .{ &probe, tmp.dir });
        defer thread.join();
        // A blocking regression must release the waiter even on timeout.
        defer file.unlock(io);
        try probe.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake } });
    }
    const failure = probe.failure orelse return error.ExpectedSessionBusy;
    try std.testing.expect(failure == error.SessionBusy);
    const view = try openView(tmp.dir, "s.jsonl");
    defer view.close(io);
}

test "RAM-28 undo an uncommitted batch once, including a crash exactly between complete rows" {
    const io = iog.get();
    const a = std.testing.allocator;
    const boundary = std.mem.indexOfScalar(u8, test_batch, '\n').? + 1;
    for ([_]usize{ 0, 1, boundary, test_batch.len - 1, test_batch.len }) |written| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try simulateCrash(tmp.dir, written);
        const scan = try a.create(@import("listing.zig").Scan);
        defer a.destroy(scan);
        scan.* = .{};
        try std.testing.expectError(error.SessionBusy, scan.open(tmp.dir, "s.jsonl"));
        try std.testing.expectError(error.SessionBusy, @import("index.zig").Builder.open(a, tmp.dir, "s.jsonl"));
        try std.testing.expectEqual(min_size + written, (try tmp.dir.statFile(io, "s.jsonl", .{})).size);
        for (0..2) |_| {
            const file = try openRead(a, tmp.dir, "s.jsonl");
            defer file.close(io);
            try std.testing.expectEqual(@as(u64, min_size), try file.length(io));
            var header: [test_header.len]u8 = undefined;
            try std.testing.expectEqual(test_header.len, try file.readPositionalAll(io, &header, 0));
            try std.testing.expectEqualStrings(test_header, &header);
        }
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "s.jsonl.lock", .{}));
    }
}

test "RAM-28 a failed undo followed by a queued retry publishes one copy of the batch" {
    const io = iog.get();
    const a = std.testing.allocator;
    for ([_]usize{ 1, test_batch.len }) |written| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try simulateCrash(tmp.dir, written);
        var mem: [64]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&mem);
        try std.testing.expectError(error.OutOfMemory, openRead(fixed.allocator(), tmp.dir, "s.jsonl"));
        _ = try tmp.dir.statFile(io, "s.jsonl.lock", .{});
        var writer = try @import("writer.zig").Writer.init(a, tmp.dir, .{});
        defer writer.deinit();
        try writer.appendBuffered("s", .{ .data = .{ .prompt = .{ .text = "test" } } });
        try writer.append("s", .{ .data = .{ .text = .{ .text = "ok" } } });
        try writer.flushAll();
        var reader = try @import("reader.zig").ReplayReader.init(a, tmp.dir, "s", .{});
        defer reader.deinit();
        try std.testing.expectEqual(@as(usize, 2), reader.events.len);
        try std.testing.expectEqualStrings("test", reader.events[0].data.prompt.text);
        try std.testing.expectEqualStrings("ok", reader.events[1].data.text.text);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "s.jsonl.lock", .{}));
    }
}

test "RAM-28 never recover onto changed history, unrelated tail bytes or a corrupt journal" {
    const io = iog.get();
    const a = std.testing.allocator;
    for ([_]enum { prefix, tail, journal, replaced }{ .prefix, .tail, .journal, .replaced }) |what| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try simulateCrash(tmp.dir, 7);
        if (what == .replaced) {
            try tmp.dir.rename("s.jsonl", tmp.dir, "old.jsonl", io);
            const bytes = try tmp.dir.readFileAlloc(io, "old.jsonl", a, .limited(max_bytes));
            defer a.free(bytes);
            try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = bytes });
        } else {
            const file = try secure.openConfined(tmp.dir, if (what == .journal) "s.jsonl.lock" else "s.jsonl", .{ .mode = .read_write });
            defer file.close(io);
            try file.writePositionalAll(io, "!", if (what == .prefix) 0 else if (what == .tail) min_size else header_len);
        }
        const before = try tmp.dir.readFileAlloc(io, "s.jsonl", a, .limited(max_bytes));
        defer a.free(before);
        try std.testing.expectError(error.SessionChanged, openRead(a, tmp.dir, "s.jsonl"));
        const after = try tmp.dir.readFileAlloc(io, "s.jsonl", a, .limited(max_bytes));
        defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
        _ = try tmp.dir.statFile(io, "s.jsonl.lock", .{});
    }
}
