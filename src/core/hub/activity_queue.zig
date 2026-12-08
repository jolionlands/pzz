//! Bounded caller-driven activity spool. Delivery confers no authorization.
//! Delivery and deterministic hooks are dependencies, never authorization.
const std = @import("std");
const iog = @import("iog");
const Allocator = std.mem.Allocator;

pub const Config = struct { spool_dir: []const u8 };
pub const Failure = enum { local_queue_unavailable, delivery_unavailable_events_retained, event_rejected, invalid_spool_entry, lease_unavailable };
pub const Status = struct {
    buffered: usize = 0,
    pending: usize = 0,
    dropped: usize = 0,
    flushing: bool = false,
    last_error: ?Failure = null,
};
pub const Clock = struct {
    context: ?*anyopaque,
    /// Nondecreasing elapsed milliseconds; deadlines use this clock's origin.
    monotonic_ms: *const fn (?*anyopaque) u64,
    /// Unix epoch milliseconds; filesystem mtime and event occurrence use this domain.
    wall_ms: *const fn (?*anyopaque) u64,
};
pub const Uuid = struct {
    context: ?*anyopaque,
    next: *const fn (?*anyopaque, *[36]u8) anyerror!void,
};
pub const Delivery = struct {
    context: ?*anyopaque,
    /// Response bytes belong to allocator. Production must supply an authorized adapter.
    send: *const fn (?*anyopaque, Allocator, []const u8) anyerror![]u8,
};
pub const Point = enum { before_open, before_write, before_sync, before_rename, before_unlink, before_lease_release };
pub const Hooks = struct {
    context: ?*anyopaque,
    checkpoint: *const fn (?*anyopaque, Point) anyerror!void,
    writer_ready: *const fn (?*anyopaque) bool,
    acknowledged: *const fn (?*anyopaque, []const u8, []const u8) anyerror!void,
};
pub const Deps = struct { clock: Clock, uuid: Uuid, delivery: Delivery, hooks: ?Hooks = null };

pub const Queue = struct {
    alloc: Allocator,
    config: Config,
    deps: Deps,
    dir: std.Io.Dir,
    state: Status = .{},
    writes: std.ArrayListUnmanaged(Write) = .empty,
    order: std.ArrayListUnmanaged([69]u8) = .empty,

    const Write = struct { raw: []u8, id: []u8, since: u64 };
    const Entry = struct { name: []u8, raw: []u8, id: []u8, inode: std.Io.File.INode, occurred: i64, rank: usize };
    const Lease = struct { file: ?std.Io.File, inode: std.Io.File.INode, token: [36]u8, name: []const u8 };

    pub fn init(alloc: Allocator, config: Config, deps: Deps) anyerror!Queue {
        if (@import("builtin").os.tag != .windows) return error.UnsupportedActivityFilesystem;
        if (!std.fs.path.isAbsolute(config.spool_dir)) return error.UnsafeSpoolPath;
        const dir = try std.Io.Dir.openDirAbsolute(iog.get(), config.spool_dir, .{ .iterate = true, .follow_symlinks = false });
        errdefer dir.close(iog.get());
        const stat = try (std.Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } }).stat(iog.get());
        if (stat.kind != .directory) return error.UnsafeSpoolPath;
        const canonical = try iog.realpathAlloc(alloc, dir, ".");
        defer alloc.free(canonical);
        if (!samePath(canonical, config.spool_dir)) return error.UnsafeSpoolPath;
        const owned = try alloc.dupe(u8, config.spool_dir);
        errdefer alloc.free(owned);
        var result: Queue = .{ .alloc = alloc, .config = .{ .spool_dir = owned }, .deps = deps, .dir = dir };
        result.state.pending = try result.countFiles();
        return result;
    }
    pub fn enqueue(self: *Queue, event_json: []const u8) anyerror!void {
        if (event_json.len > 8192) { self.state.dropped += 1; return error.EventTooLarge; }
        if (self.writes.items.len >= 128) { self.state.dropped += 1; return error.MemoryQueueFull; }
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, event_json, .{});
        defer parsed.deinit();
        const id = try eventId(parsed.value);
        for (self.writes.items) |write| {
            if (std.mem.eql(u8, write.id, id)) {
                if (!std.mem.eql(u8, write.raw, event_json)) return error.IdempotencyConflict;
                return;
            }
        }
        const owned_id = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(owned_id);
        const raw = try self.alloc.dupe(u8, event_json);
        errdefer self.alloc.free(raw);
        try self.writes.append(self.alloc, .{ .id = owned_id, .raw = raw, .since = self.now() });
        self.state.buffered = self.writes.items.len;
    }
    /// One nonblocking caller-driven unit. Never starts a detached worker.
    pub fn pump(self: *Queue) anyerror!void {
        if (self.writes.items.len == 0) return;
        if (self.deps.hooks) |hooks| if (!hooks.writer_ready(hooks.context)) return;
        var lease = self.acquire(".append-lock") catch |err| {
            if (err == error.LeaseUnavailable) {
                if (self.now() -| self.writes.items[0].since < 200) return;
                self.dropFirst();
                self.state.last_error = .lease_unavailable;
            } else self.state.last_error = .local_queue_unavailable;
            return err;
        };
        defer self.release(&lease) catch { self.state.last_error = .lease_unavailable; };
        self.publish(self.writes.items[0]) catch |err| {
            if (err != error.OutOfMemory) self.dropFirst();
            self.state.last_error = .local_queue_unavailable;
            return err;
        };
        self.freeFirst();
    }
    pub fn drain(self: *Queue, deadline_ms: u64) anyerror!void {
        var attempts: usize = 0;
        while (self.writes.items.len != 0) : (attempts += 1) {
            // Repeated millisecond samples permit progress; a frozen clock is still bounded.
            if (attempts >= 512) return error.DrainTimeout;
            const instant = self.now();
            if (instant >= deadline_ms) return error.DrainTimeout;
            try self.pump();
        }
    }
    pub fn flushWith(self: *Queue, delivery: Delivery) anyerror!void {
        if (self.state.flushing) return error.FlushBusy;
        self.state.flushing = true;
        defer self.state.flushing = false;
        self.flushInner(delivery) catch |err| {
            if (err == error.FlushBusy or err == error.OutOfMemory) return err;
            if (self.state.last_error != .event_rejected and self.state.last_error != .invalid_spool_entry)
                self.state.last_error = .delivery_unavailable_events_retained;
        };
    }
    pub fn flush(self: *Queue) anyerror!void {
        try self.flushWith(self.deps.delivery);
    }
    pub fn status(self: *const Queue) Status {
        return self.state;
    }
    pub fn deinit(self: *Queue) void {
        for (self.writes.items) |write| { self.alloc.free(write.raw); self.alloc.free(write.id); }
        self.writes.deinit(self.alloc);
        self.order.deinit(self.alloc);
        self.dir.close(iog.get());
        self.alloc.free(self.config.spool_dir);
        self.* = undefined;
    }

    fn now(self: *const Queue) u64 { return self.deps.clock.monotonic_ms(self.deps.clock.context); }
    fn checkpoint(self: *Queue, point: Point) !void { if (self.deps.hooks) |hooks| try hooks.checkpoint(hooks.context, point); }
    fn freeFirst(self: *Queue) void {
        const write = self.writes.orderedRemove(0);
        self.alloc.free(write.raw); self.alloc.free(write.id);
        self.state.buffered = self.writes.items.len;
    }
    fn dropFirst(self: *Queue) void { self.freeFirst(); self.state.dropped += 1; }
    fn countFiles(self: *Queue) !usize {
        var iter = self.dir.iterate();
        var count: usize = 0;
        var scanned: usize = 0;
        while (try iter.next(iog.get())) |entry| {
            scanned += 1;
            if (scanned > 4096) return error.SpoolEntryLimit;
            if (std.mem.endsWith(u8, entry.name, ".json")) {
                count += 1;
                if (count > 1024) return error.DiskQueueFull;
            }
        }
        return count;
    }
    fn publish(self: *Queue, write: Write) !void {
        const name = eventFilename(write.id);
        if (self.dir.statFile(iog.get(), &name, .{ .follow_symlinks = false })) |_| {
            const file = try self.boundOpen(&name, false, false, true);
            defer file.close(iog.get());
            const raw = try iog.readFileAllocHandle(self.alloc, file, 8193);
            defer self.alloc.free(raw);
            if (!std.mem.eql(u8, raw, write.raw)) return error.IdempotencyConflict;
            return;
        } else |err| if (err != error.FileNotFound) return err;
        self.state.pending = try self.countFiles();
        if (self.state.pending >= 1024) return error.DiskQueueFull;
        if (self.order.items.len >= 1024) {
            var n: usize = 0;
            while (n < self.order.items.len) {
                if (self.dir.statFile(iog.get(), &self.order.items[n], .{ .follow_symlinks = false })) |_| { n += 1; }
                else |err| {
                    if (err != error.FileNotFound) return err;
                    _ = self.order.orderedRemove(n);
                }
            }
            if (self.order.items.len >= 1024) return error.DiskQueueFull;
        }
        try self.order.ensureUnusedCapacity(self.alloc, 1);
        var uuid: [36]u8 = undefined;
        try self.deps.uuid.next(self.deps.uuid.context, &uuid);
        var temp_buf: [112]u8 = undefined;
        const temp = try std.fmt.bufPrint(&temp_buf, "{s}.tmp-{s}", .{ name, uuid });
        try self.checkpoint(.before_open);
        const file = try self.boundOpen(temp, true, true, true);
        defer file.close(iog.get());
        var published = false;
        defer if (!published) self.dispose(file) catch { self.state.last_error = .local_queue_unavailable; };
        try self.checkpoint(.before_write);
        try file.writeStreamingAll(iog.get(), write.raw);
        try self.checkpoint(.before_sync);
        try file.sync(iog.get());
        try self.checkpoint(.before_rename);
        try self.renameHandle(file, &name);
        published = true;
        self.order.appendAssumeCapacity(name);
        self.state.pending += 1;
    }
    fn acquire(self: *Queue, name: []const u8) !Lease {
        var token: [36]u8 = undefined;
        try self.deps.uuid.next(self.deps.uuid.context, &token);
        const file: ?std.Io.File = self.boundOpen(name, true, true, false) catch |err| blk: {
            if (err != error.PathAlreadyExists) return err;
            const old = self.boundOpen(name, false, false, true) catch |open_err| {
                if (open_err == error.FileBusy) return error.LeaseUnavailable;
                return open_err;
            };
            defer old.close(iog.get());
            const stat = try old.stat(iog.get());
            const modified = std.math.cast(u64, @divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms)) orelse return error.LeaseUnavailable;
            if (self.deps.clock.wall_ms(self.deps.clock.context) -| modified <= 30000) return error.LeaseUnavailable;
            try self.dispose(old);
            // Dispose is handle-bound. Close completes deletion before exclusive create.
            // The scoped close above happens at block exit; do not recreate until then.
            break :blk null;
        };
        if (file) |created| return self.finishLease(created, token, name);
        return self.finishLease(try self.boundOpen(name, true, true, false), token, name);
    }
    fn finishLease(self: *Queue, file: std.Io.File, token: [36]u8, name: []const u8) !Lease {
        errdefer file.close(iog.get());
        errdefer self.dispose(file) catch { self.state.last_error = .lease_unavailable; };
        try file.writeStreamingAll(iog.get(), &token);
        const stat = try file.stat(iog.get());
        return .{ .file = file, .inode = stat.inode, .token = token, .name = name };
    }
    fn release(self: *Queue, lease: *Lease) !void {
        defer if (lease.file) |file| file.close(iog.get());
        try self.checkpoint(.before_lease_release);
        if (lease.file) |file| file.close(iog.get());
        lease.file = null;
        const current = self.boundOpen(lease.name, false, false, true) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        defer current.close(iog.get());
        const stat = try current.stat(iog.get());
        if (stat.inode != lease.inode) return;
        var token: [37]u8 = undefined;
        const len = try current.readPositionalAll(iog.get(), &token, 0);
        if (len != 36 or !std.mem.eql(u8, token[0..len], &lease.token)) return;
        try self.dispose(current);
    }
    fn flushInner(self: *Queue, delivery: Delivery) !void {
        try self.drain(self.now() +| 250);
        var lease = self.acquire(".flush-lock") catch |err| {
            if (err == error.LeaseUnavailable or err == error.FileBusy) return error.FlushBusy;
            return err;
        };
        defer self.release(&lease) catch { self.state.last_error = .lease_unavailable; };
        var entries: std.ArrayListUnmanaged(Entry) = .empty;
        defer entries.deinit(self.alloc);
        defer for (entries.items) |entry| self.freeEntry(entry);
        var iter = self.dir.iterate();
        var visited: usize = 0;
        var scanned: usize = 0;
        while (try iter.next(iog.get())) |item| {
            scanned += 1;
            if (scanned > 4096) return error.SpoolEntryLimit;
            if (!std.mem.endsWith(u8, item.name, ".json")) continue;
            visited += 1;
            if (visited > 1024) return error.DiskQueueFull;
            if (item.kind != .file) { self.state.last_error = .invalid_spool_entry; continue; }
            const file = self.boundOpen(item.name, false, false, true) catch |err| {
                self.state.last_error = .invalid_spool_entry;
                return err;
            };
            defer file.close(iog.get());
            const stat = try file.stat(iog.get());
            if (stat.size > 8192) { try self.removeCorrupt(file, item.name); continue; }
            const raw = try iog.readFileAllocHandle(self.alloc, file, 8193);
            var raw_owned = true;
            defer if (raw_owned) self.alloc.free(raw);
            var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, raw, .{}) catch |err| {
                if (err == error.OutOfMemory) return err;
                try self.removeCorrupt(file, item.name); continue;
            };
            defer parsed.deinit();
            const id = eventId(parsed.value) catch { try self.removeCorrupt(file, item.name); continue; };
            const owned_name = try self.alloc.dupe(u8, item.name);
            errdefer self.alloc.free(owned_name);
            const owned_id = try self.alloc.dupe(u8, id);
            errdefer self.alloc.free(owned_id);
            var rank: usize = std.math.maxInt(usize);
            for (self.order.items, 0..) |ordered, n| if (std.mem.eql(u8, &ordered, item.name)) { rank = n; break; };
            const timestamp = parsed.value.object.get("occurred_at_ms");
            const occurred = if (timestamp != null and timestamp.? == .integer) timestamp.?.integer else 0;
            try entries.append(self.alloc, .{ .name = owned_name, .raw = raw, .id = owned_id, .inode = stat.inode, .occurred = occurred, .rank = rank });
            raw_owned = false;
        }
        std.mem.sort(Entry, entries.items, {}, entryBefore);
        var count: usize = 0;
        var bytes: usize = 0;
        for (entries.items) |entry| {
            if (count == 32 or bytes + entry.raw.len > 192 * 1024) break;
            bytes += entry.raw.len; count += 1;
        }
        if (count == 0) return;
        const selected = entries.items[0..count];
        const request = try self.alloc.alloc(u8, bytes + count - 1 + "{\"events\":[]}".len);
        defer self.alloc.free(request);
        const prefix = "{\"events\":[";
        @memcpy(request[0..prefix.len], prefix);
        var at = prefix.len;
        for (selected, 0..) |entry, n| {
            if (n != 0) { request[at] = ','; at += 1; }
            @memcpy(request[at..][0..entry.raw.len], entry.raw); at += entry.raw.len;
        }
        @memcpy(request[at..], "]}");
        const response = try delivery.send(delivery.context, self.alloc, request);
        defer self.alloc.free(response);
        if (response.len > 256 * 1024) return error.InvalidAcknowledgement;
        var ack = try std.json.parseFromSlice(std.json.Value, self.alloc, response, .{});
        defer ack.deinit();
        if (ack.value != .object) return error.InvalidAcknowledgement;
        const durability = ack.value.object.get("durability") orelse return error.InvalidAcknowledgement;
        if (durability != .string or !std.mem.eql(u8, durability.string, "durable")) return error.NonDurableAcknowledgement;
        const results = ack.value.object.get("results") orelse return error.InvalidAcknowledgement;
        if (results != .array or results.array.items.len > 64) return error.InvalidAcknowledgement;
        for (results.array.items, 0..) |row, n| {
            if (row != .object) return error.InvalidAcknowledgement;
            const id = row.object.get("event_id") orelse return error.InvalidAcknowledgement;
            const result = row.object.get("status") orelse return error.InvalidAcknowledgement;
            if (id != .string or result != .string) return error.InvalidAcknowledgement;
            var matched = false;
            for (selected) |entry| if (std.mem.eql(u8, entry.id, id.string)) { matched = true; break; };
            if (!matched) return error.InvalidAcknowledgement;
            if (!std.mem.eql(u8, result.string, "accepted") and !std.mem.eql(u8, result.string, "duplicate") and !std.mem.eql(u8, result.string, "rejected")) return error.InvalidAcknowledgement;
            if (row.object.get("repo_id")) |repo| if (repo != .string or !safeText(repo.string, 256, true)) return error.InvalidAcknowledgement;
            for (results.array.items[0..n]) |previous| if (std.mem.eql(u8, previous.object.get("event_id").?.string, id.string)) return error.InvalidAcknowledgement;
        }
        for (selected) |entry| {
            for (results.array.items) |row| {
                if (!std.mem.eql(u8, row.object.get("event_id").?.string, entry.id)) continue;
                if (!try self.removeUnchanged(entry)) break;
                const result = row.object.get("status").?.string;
                if (std.mem.eql(u8, result, "rejected")) { self.state.dropped += 1; self.state.last_error = .event_rejected; }
                else if (self.deps.hooks) |hooks| {
                    const repo = row.object.get("repo_id");
                    try hooks.acknowledged(hooks.context, entry.raw, if (repo) |value| value.string else "");
                }
                break;
            }
        }
    }
    fn freeEntry(self: *Queue, entry: Entry) void { self.alloc.free(entry.name); self.alloc.free(entry.raw); self.alloc.free(entry.id); }
    fn removeCorrupt(self: *Queue, file: std.Io.File, name: []const u8) !void {
        try self.dispose(file); self.state.pending -|= 1; self.state.dropped += 1;
        self.state.last_error = .invalid_spool_entry;
        self.forgetOrder(name);
    }
    fn removeUnchanged(self: *Queue, entry: Entry) !bool {
        const file = try self.boundOpen(entry.name, false, false, true);
        defer file.close(iog.get());
        const stat = try file.stat(iog.get());
        if (stat.inode != entry.inode or stat.size != entry.raw.len) return false;
        const current = try iog.readFileAllocHandle(self.alloc, file, 8193);
        defer self.alloc.free(current);
        if (!std.mem.eql(u8, current, entry.raw)) return false;
        try self.checkpoint(.before_unlink);
        try self.dispose(file);
        self.state.pending -|= 1;
        self.forgetOrder(entry.name);
        return true;
    }
    fn forgetOrder(self: *Queue, path: []const u8) void {
        for (self.order.items, 0..) |name, n| if (std.mem.eql(u8, &name, path)) { _ = self.order.orderedRemove(n); break; };
    }
    /// The restrictive open denies WRITE/DELETE sharing until handle disposal.
    /// No name-based deletion fallback exists. Other platforms are unavailable.
    fn boundOpen(self: *Queue, name: []const u8, create: bool, write: bool, restrictive: bool) !std.Io.File {
        // The spool's files are opened with the Windows handle API, and the
        // directory handle of another host is not one. The host is a
        // compile-time fact, so the Windows-only code is not part of a build
        // for another host at all.
        if (@import("builtin").os.tag != .windows) return error.UnsupportedActivityFilesystem;
        if (name.len == 0 or name.len > 1024 or std.mem.indexOfAny(u8, name, "/\\:") != null) return error.UnsafeSpoolPath;
        const w = std.os.windows;
        var wide_buffer: [1024]u16 = undefined;
        const wide = wide_buffer[0..try std.unicode.utf8ToUtf16Le(&wide_buffer, name)];
        var handle: w.HANDLE = undefined;
        var io_status: w.IO_STATUS_BLOCK = undefined;
        const rc = w.ntdll.NtCreateFile(&handle,
            .{ .STANDARD = .{ .SYNCHRONIZE = true, .RIGHTS = .{ .DELETE = true } }, .GENERIC = .{ .READ = true, .WRITE = write } },
            &.{ .RootDirectory = self.dir.handle, .ObjectName = @constCast(&w.UNICODE_STRING.init(wide)) },
            &io_status, null, .{ .NORMAL = true }, if (restrictive) .{ .READ = true } else .VALID_FLAGS,
            if (create) .CREATE else .OPEN,
            .{ .IO = .SYNCHRONOUS_NONALERT, .NON_DIRECTORY_FILE = true, .OPEN_REPARSE_POINT = true }, null, 0);
        switch (rc) {
            .SUCCESS => {},
            .OBJECT_NAME_COLLISION => return error.PathAlreadyExists,
            .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
            .SHARING_VIOLATION, .DELETE_PENDING => return error.FileBusy,
            .ACCESS_DENIED => return error.AccessDenied,
            else => return error.ActivityFileOpenFailed,
        }
        const file: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
        errdefer file.close(iog.get());
        const stat = try file.stat(iog.get());
        if (stat.kind != .file or stat.nlink != 1) return error.UnsafeSpoolPath;
        return file;
    }
    fn dispose(self: *Queue, file: std.Io.File) !void {
        _ = self;
        // The disposal uses the Windows handle API; see `boundOpen`.
        if (@import("builtin").os.tag != .windows) return error.UnsupportedActivityFilesystem;
        const w = std.os.windows;
        var info: w.FILE.DISPOSITION.INFORMATION = .{ .DeleteFile = .TRUE };
        var io_status: w.IO_STATUS_BLOCK = undefined;
        if (w.ntdll.NtSetInformationFile(file.handle, &io_status, &info, @sizeOf(@TypeOf(info)), .Disposition) != .SUCCESS) return error.ActivityFileDeleteFailed;
    }
    fn renameHandle(self: *Queue, file: std.Io.File, name: []const u8) !void {
        // The rename uses the Windows handle API; see `boundOpen`.
        if (@import("builtin").os.tag != .windows) return error.UnsupportedActivityFilesystem;
        const w = std.os.windows;
        var wide_buffer: [1024]u16 = undefined;
        if (name.len > wide_buffer.len) return error.UnsafeSpoolPath;
        const wide = wide_buffer[0..try std.unicode.utf8ToUtf16Le(&wide_buffer, name)];
        var info: w.FILE.RENAME_INFORMATION = .init(.{ .RootDirectory = self.dir.handle, .FileName = wide });
        const bytes = info.toBuffer();
        var io_status: w.IO_STATUS_BLOCK = undefined;
        if (w.ntdll.NtSetInformationFile(file.handle, &io_status, bytes.ptr, @intCast(bytes.len), .Rename) != .SUCCESS) return error.ActivityFileRenameFailed;
    }
};

fn entryBefore(_: void, a: Queue.Entry, b: Queue.Entry) bool {
    if (a.rank != b.rank) {
        if (a.rank == std.math.maxInt(usize)) return true;
        if (b.rank == std.math.maxInt(usize)) return false;
        return a.rank < b.rank;
    }
    if (a.occurred != b.occurred) return a.occurred < b.occurred;
    return std.mem.order(u8, a.id, b.id) == .lt;
}
pub fn samePath(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (std.ascii.toLower(if (x == '/') '\\' else x) != std.ascii.toLower(if (y == '/') '\\' else y)) return false;
    return true;
}
fn safeText(value: []const u8, limit: usize, empty: bool) bool {
    if ((!empty and value.len == 0) or value.len > limit or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |c| if (c < 32 or c == 127) return false;
    return true;
}
fn eventId(value: std.json.Value) ![]const u8 {
    if (value != .object) return error.InvalidEvent;
    const id = value.object.get("event_id") orelse return error.InvalidEvent;
    if (id != .string or !safeText(id.string, 128, false)) return error.InvalidEvent;
    return id.string;
}
fn eventFilename(id: []const u8) [69]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(id, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    var out: [69]u8 = undefined;
    @memcpy(out[0..64], &hex); @memcpy(out[64..], ".json");
    return out;
}

/// Synthetic filesystem construction and dependency doubles only. These do not
/// implement Queue, its filesystem adapter, lease decisions or ack processing.
pub const test_support = struct {
    pub const instance = "11111111-1111-4111-8111-111111111111";
    /// Whether the missing-fixture reason was already printed. The reason is
    /// printed once per test binary, not once per test.
    var skip_reported: bool = false;
    pub const Fixture = struct {
        root: []u8,
        path: []u8,
        dir: std.Io.Dir,

        pub fn init(label: []const u8) !Fixture {
            const a = std.testing.allocator;
            var env = try iog.environMap(a);
            defer env.deinit();
            const raw = env.get("PZ_MW04_FIXTURE_ROOT") orelse {
                // The spool's own filesystem is a Windows-only one and the
                // fixture is the protected volume it lives on. The product
                // works on Windows; a host that has no such volume
                // provisioned cannot run the tests that need it at all, so
                // they skip here with this reason instead of reporting a
                // product failure. This is the rule the MW04D2 tests follow
                // (`core/tools/path_guard_win.zig`).
                if (!skip_reported) {
                    skip_reported = true;
                    std.debug.print("MW04: PZ_MW04_FIXTURE_ROOT is not set; the protected volume the activity spool lives on is not provisioned on this host, so the tests that need it skip\n", .{});
                }
                return error.SkipZigTest;
            };
            if (!std.fs.path.isAbsolute(raw)) return error.InvalidProtectedFixture;
            const root = try a.dupe(u8, raw);
            errdefer a.free(root);
            const root_dir = try std.Io.Dir.openDirAbsolute(iog.get(), root, .{ .iterate = true, .follow_symlinks = false });
            defer root_dir.close(iog.get());
            try marker(root_dir, ".mw04-owned-fixture", "pz-mw04-synthetic-v1\n");
            // Handoff from root's ACL verification; the marker is not an ACL check.
            try marker(root_dir, ".mw04-acl-qualified", "owner-only-ntfs-v1\n");
            if (label.len == 0 or std.mem.indexOfAny(u8, label, "/\\:") != null or std.mem.eql(u8, label, "..")) return error.InvalidFixtureLabel;
            const relative = try std.fs.path.join(a, &.{ "cases", label });
            defer a.free(relative);
            try root_dir.createDirPath(iog.get(), relative);
            const dir = try root_dir.openDir(iog.get(), relative, .{ .iterate = true, .follow_symlinks = false });
            errdefer dir.close(iog.get());
            const path = try std.fs.path.join(a, &.{ root, relative });
            return .{ .root = root, .path = path, .dir = dir };
        }
        pub fn deinit(self: *Fixture) void {
            self.dir.close(iog.get());
            std.testing.allocator.free(self.root);
            std.testing.allocator.free(self.path);
        }
        pub fn marker(dir: std.Io.Dir, name: []const u8, expected: []const u8) !void {
            const raw = dir.readFileAlloc(iog.get(), name, std.testing.allocator, .limited(128)) catch return error.MissingFixtureQualification;
            defer std.testing.allocator.free(raw);
            if (!std.mem.eql(u8, raw, expected)) return error.InvalidFixtureSentinel;
        }
        pub fn write(self: *Fixture, name: []const u8, raw: []const u8) !void {
            const file = try self.dir.createFile(iog.get(), name, .{});
            defer file.close(iog.get());
            try file.writeStreamingAll(iog.get(), raw);
            try file.sync(iog.get());
        }
        pub fn writeFast(self: *Fixture, name: []const u8, raw: []const u8) !void {
            // Capacity fixture construction does not claim crash durability.
            try self.dir.writeFile(iog.get(), .{ .sub_path = name, .data = raw });
        }
        pub fn read(self: *Fixture, name: []const u8) ![]u8 {
            return self.dir.readFileAlloc(iog.get(), name, std.testing.allocator, .limited(300 * 1024));
        }
        pub fn exists(self: *Fixture, name: []const u8) !bool {
            _ = self.dir.statFile(iog.get(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => return false,
                else => return err,
            };
            return true;
        }
        pub fn put(self: *Fixture, event_id: []const u8, raw: []const u8) !void {
            const name = filename(event_id);
            try self.write(&name, raw);
        }
        pub fn countJson(self: *Fixture) !usize {
            var iter = self.dir.iterate();
            var count: usize = 0;
            while (try iter.next(iog.get())) |entry| {
                if (std.mem.endsWith(u8, entry.name, ".json")) count += 1;
            }
            return count;
        }
        pub fn requireLink(self: *Fixture) !void {
            const root_dir = try std.Io.Dir.openDirAbsolute(iog.get(), self.root, .{});
            defer root_dir.close(iog.get());
            try marker(root_dir, ".mw04-link-qualified", "contained-link-v1\n");
            const link_dir = try root_dir.openDir(iog.get(), "link_fixture", .{});
            defer link_dir.close(iog.get());
            const stat = try link_dir.statFile(iog.get(), "redirect", .{ .follow_symlinks = false });
            if (stat.kind != .sym_link) return error.RealLinkRequired;
            const expected = try iog.realpathAlloc(std.testing.allocator, root_dir, "link_target");
            defer std.testing.allocator.free(expected);
            const actual = try iog.realpathAlloc(std.testing.allocator, link_dir, "redirect");
            defer std.testing.allocator.free(actual);
            if (!std.mem.eql(u8, expected, actual)) return error.LinkOutsideSyntheticTarget;
            try marker(root_dir, "link_target/marker.txt", "mw04-link-target\n");
        }
    };

    pub fn id(number: usize, buf: *[36]u8) []const u8 {
        @memcpy(buf, "00000000-0000-4000-8000-000000000000");
        var value = number;
        var at: usize = 36;
        while (at > 24) {
            at -= 1;
            buf[at] = '0' + @as(u8, @intCast(value % 10));
            value /= 10;
        }
        return buf;
    }
    pub fn filename(event_id: []const u8) [69]u8 {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(event_id, &hash, .{});
        const hex = std.fmt.bytesToHex(hash, .lower);
        var out: [69]u8 = undefined;
        @memcpy(out[0..64], &hex);
        @memcpy(out[64..], ".json");
        return out;
    }
    pub fn event(a: Allocator, event_id: []const u8, padded: usize) ![]u8 {
        const raw = try std.fmt.allocPrint(a, "{{\"event_id\":\"{s}\",\"source_kind\":\"pz\",\"source_instance_id\":\"{s}\",\"client_session_id\":\"session-a\",\"occurred_at_ms\":1000,\"capture_method\":\"pz.tool_result\",\"event_kind\":\"tool_completed\",\"cwd\":\"C:/synthetic/a\",\"tool_name\":\"read\",\"success\":true}}", .{ event_id, instance });
        if (padded <= raw.len) return raw;
        defer a.free(raw);
        const out = try a.alloc(u8, padded);
        @memcpy(out[0..raw.len], raw);
        @memset(out[raw.len..], ' ');
        return out;
    }
    pub fn ack(a: Allocator, event_id: []const u8, state: []const u8, durability: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "{{\"durability\":\"{s}\",\"results\":[{{\"event_id\":\"{s}\",\"status\":\"{s}\",\"evidence_id\":1,\"repo_id\":\"repo-a\"}}]}}", .{ durability, event_id, state });
    }
    /// Scripted dependency samples only; all queue decisions still use Queue.
    pub const DomainClock = struct {
        monotonic: u64 = 1000,
        wall: u64 = 1800000000000,
        advance: u64 = 0,
        monotonic_samples: []const u64 = &.{},
        wall_jumps: []const u64 = &.{},
        monotonic_reads: usize = 0,
        wall_reads: usize = 0,
        release_fake: ?*Fake = null,
        release_after: ?usize = null,

        fn readMonotonic(context: ?*anyopaque) u64 {
            const domain: *DomainClock = @ptrCast(@alignCast(context.?));
            const index = domain.monotonic_reads;
            if (index < domain.monotonic_samples.len) domain.monotonic = domain.monotonic_samples[index];
            if (index < domain.wall_jumps.len) domain.wall = domain.wall_jumps[index];
            domain.monotonic_reads += 1;
            if (domain.release_after) |count| if (domain.monotonic_reads >= count) {
                if (domain.release_fake) |fake| fake.blocked = false;
            };
            const sample = domain.monotonic;
            domain.monotonic +|= domain.advance;
            return sample;
        }
        fn readWall(context: ?*anyopaque) u64 {
            const domain: *DomainClock = @ptrCast(@alignCast(context.?));
            domain.wall_reads += 1;
            return domain.wall;
        }
        pub fn value(domain: *DomainClock) Clock {
            return .{ .context = domain, .monotonic_ms = readMonotonic, .wall_ms = readWall };
        }
    };
    pub const Fake = struct {
        now: u64 = 1000,
        clock_step: u64 = 0,
        clock_calls: usize = 0,
        serial: usize = 0,
        blocked: bool = false,
        fault: ?Point = null,
        points: usize = 0,
        reply: []const u8 = "{\"durability\":\"durable\",\"results\":[]}",
        outage: bool = false,
        requests: std.ArrayListUnmanaged([]u8) = .empty,
        acks: std.ArrayListUnmanaged([]u8) = .empty,
        replace_fixture: ?*Fixture = null,
        replace_name: ?[]const u8 = null,
        replace_bytes: []const u8 = "new-owner",
        secondary: ?*Queue = null,
        secondary_busy: bool = false,
        reenter: bool = false,

        fn self(context: ?*anyopaque) *Fake {
            return @ptrCast(@alignCast(context.?));
        }
        fn clock(context: ?*anyopaque) u64 {
            const f = self(context);
            f.clock_calls += 1;
            const now = f.now;
            f.now += f.clock_step;
            return now;
        }
        fn uuid(context: ?*anyopaque, out: *[36]u8) !void {
            const f = self(context);
            f.serial += 1;
            _ = id(f.serial, out);
        }
        fn ready(context: ?*anyopaque) bool {
            return !self(context).blocked;
        }
        fn checkpoint(context: ?*anyopaque, point: Point) !void {
            const f = self(context);
            f.points += 1;
            if (point == .before_lease_release) {
                if (f.replace_fixture) |fixture| {
                    if (f.replace_name) |name| try fixture.write(name, f.replace_bytes);
                }
            }
            if (f.fault == point) return error.InjectedFilesystemFailure;
        }
        fn send(context: ?*anyopaque, a: Allocator, request: []const u8) ![]u8 {
            const f = self(context);
            const copy = try std.testing.allocator.dupe(u8, request);
            f.requests.append(std.testing.allocator, copy) catch |err| {
                std.testing.allocator.free(copy);
                return err;
            };
            if (f.reenter) {
                f.reenter = false;
                if (f.secondary) |other| {
                    other.flush() catch |err| {
                        if (err != error.FlushBusy) return err;
                        f.secondary_busy = true;
                    };
                }
            }
            if (f.replace_fixture) |fixture| {
                if (f.replace_name) |name| try fixture.write(name, f.replace_bytes);
            }
            if (f.outage) return error.DeliveryUnavailable;
            return a.dupe(u8, f.reply);
        }
        fn acknowledged(context: ?*anyopaque, raw: []const u8, repo_id: []const u8) !void {
            const text = try std.fmt.allocPrint(std.testing.allocator, "{s}|{s}", .{ raw, repo_id });
            errdefer std.testing.allocator.free(text);
            try self(context).acks.append(std.testing.allocator, text);
        }
        pub fn deps(f: *Fake) Deps {
            return .{
                .clock = .{ .context = f, .monotonic_ms = clock, .wall_ms = clock },
                .uuid = .{ .context = f, .next = uuid },
                .delivery = .{ .context = f, .send = send },
                .hooks = .{ .context = f, .checkpoint = checkpoint, .writer_ready = ready, .acknowledged = acknowledged },
            };
        }
        pub fn deinit(f: *Fake) void {
            for (f.requests.items) |raw| std.testing.allocator.free(raw);
            for (f.acks.items) |raw| std.testing.allocator.free(raw);
            f.requests.deinit(std.testing.allocator);
            f.acks.deinit(std.testing.allocator);
        }
    };
};

const ts = test_support;
const testing = std.testing;

test "MW04Q durable spool publication and restart" {
    var fixture = try ts.Fixture.init("publication");
    defer fixture.deinit();
    var fake: ts.Fake = .{};
    defer fake.deinit();
    var id_buf: [36]u8 = undefined;
    const event_id = ts.id(1, &id_buf);
    const raw = try ts.event(testing.allocator, event_id, 0);
    defer testing.allocator.free(raw);
    const name = ts.filename(event_id);
    {
        var initial = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, fake.deps());
        defer initial.deinit();
        try initial.enqueue(raw);
        try initial.drain(fake.now + 250);
        // Actual RED must reach this missing durable publication assertion.
        try testing.expect(try fixture.exists(&name));
        const stored = try fixture.read(&name);
        defer testing.allocator.free(stored);
        try testing.expectEqualStrings(raw, stored);
        try testing.expectEqual(@as(usize, 1), try fixture.countJson());
    }
    var q = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, fake.deps());
    defer q.deinit();
    fake.outage = true;
    try q.flush();
    try testing.expect(try fixture.exists(&name));
    try testing.expect(q.status().last_error == .delivery_unavailable_events_retained);
    const reply = try ts.ack(testing.allocator, event_id, "duplicate", "durable");
    defer testing.allocator.free(reply);
    fake.reply = reply;
    fake.outage = false;
    try q.flush();
    try testing.expect(!try fixture.exists(&name));
    try testing.expectEqual(@as(usize, 2), fake.requests.items.len);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, fake.requests.items[1], .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("_meta") == null);
    const replayed = parsed.value.object.get("events").?.array.items[0].object.get("event_id").?.string;
    try testing.expectEqualStrings(event_id, replayed);
}

test "MW04Q ordered source capture and bounds" {
    var fixture = try ts.Fixture.init("bounds-memory");
    defer fixture.deinit();
    var fake: ts.Fake = .{ .blocked = true };
    defer fake.deinit();
    var q = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, fake.deps());
    defer q.deinit();
    var id_buf: [36]u8 = undefined;
    const exact = try ts.event(testing.allocator, ts.id(10, &id_buf), 8192);
    defer testing.allocator.free(exact);
    try q.enqueue(exact);
    try testing.expectEqual(@as(usize, 1), q.status().buffered);
    const oversized = try ts.event(testing.allocator, ts.id(11, &id_buf), 8193);
    defer testing.allocator.free(oversized);
    try testing.expectError(error.EventTooLarge, q.enqueue(oversized));
    for (0..127) |n| {
        const raw = try ts.event(testing.allocator, ts.id(n + 12, &id_buf), 0);
        defer testing.allocator.free(raw);
        try q.enqueue(raw);
    }
    try testing.expectError(error.MemoryQueueFull, q.enqueue(exact));
    try testing.expectEqual(@as(usize, 128), q.status().buffered);
    fake.blocked = false;
    try q.drain(fake.now + 250);

    var disk = try ts.Fixture.init("bounds-disk");
    defer disk.deinit();
    for (0..1024) |n| {
        const event_id = ts.id(n + 1000, &id_buf);
        const raw = try ts.event(testing.allocator, event_id, 0);
        defer testing.allocator.free(raw);
        const name = ts.filename(event_id);
        try disk.writeFast(&name, raw);
    }
    var dq = try Queue.init(testing.allocator, .{ .spool_dir = disk.path }, fake.deps());
    defer dq.deinit();
    try dq.enqueue(exact);
    try testing.expectError(error.DiskQueueFull, dq.drain(fake.now + 250));
    try testing.expectEqual(@as(usize, 1024), try disk.countJson());

    var batch = try ts.Fixture.init("bounds-batch");
    defer batch.deinit();
    var bq = try Queue.init(testing.allocator, .{ .spool_dir = batch.path }, fake.deps());
    defer bq.deinit();
    // Capture order must differ from lexicographic hash order, even at equal time.
    var a_buf: [36]u8 = undefined;
    var b_buf: [36]u8 = undefined;
    const a_id = ts.id(1, &a_buf);
    const b_id = ts.id(2, &b_buf);
    const a_name = ts.filename(a_id);
    const b_name = ts.filename(b_id);
    const first = if (std.mem.order(u8, &a_name, &b_name) == .gt) a_id else b_id;
    const second = if (std.mem.eql(u8, first, a_id)) b_id else a_id;
    for (0..33) |n| {
        const event_id = if (n == 0) first else if (n == 1) second else ts.id(n + 2000, &id_buf);
        const raw = try ts.event(testing.allocator, event_id, 0);
        defer testing.allocator.free(raw);
        try bq.enqueue(raw);
    }
    try bq.drain(fake.now + 250);
    try bq.flush();
    try testing.expectEqual(@as(usize, 1), fake.requests.items.len);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, fake.requests.items[0], .{});
    defer parsed.deinit();
    const events = parsed.value.object.get("events").?.array.items;
    try testing.expectEqual(@as(usize, 32), events.len);
    try testing.expectEqualStrings(first, events[0].object.get("event_id").?.string);
    try testing.expectEqualStrings(second, events[1].object.get("event_id").?.string);

    var bytes = try ts.Fixture.init("bounds-bytes");
    defer bytes.deinit();
    var byteq = try Queue.init(testing.allocator, .{ .spool_dir = bytes.path }, fake.deps());
    defer byteq.deinit();
    for (0..25) |n| {
        const raw = try ts.event(testing.allocator, ts.id(n + 3000, &id_buf), if (n < 24) 8192 else 8193 - 1);
        defer testing.allocator.free(raw);
        try byteq.enqueue(raw);
    }
    try byteq.drain(fake.now + 250);
    try byteq.flush();
    var limit = try std.json.parseFromSlice(std.json.Value, testing.allocator, fake.requests.items[1], .{});
    defer limit.deinit();
    try testing.expectEqual(@as(usize, 24), limit.value.object.get("events").?.array.items.len);
    try testing.expect(fake.requests.items[1].len < 256 * 1024);
    var plus_one = try ts.Fixture.init("bounds-bytes-plus-one");
    defer plus_one.deinit();
    var pq = try Queue.init(testing.allocator, .{ .spool_dir = plus_one.path }, fake.deps());
    defer pq.deinit();
    const smallest = try ts.event(testing.allocator, ts.id(4024, &id_buf), 0);
    defer testing.allocator.free(smallest);
    for (0..25) |n| {
        const padding: usize = if (n < 23) 8192 else if (n == 23) 8192 - smallest.len + 1 else 0;
        const raw = try ts.event(testing.allocator, ts.id(n + 4000, &id_buf), padding);
        defer testing.allocator.free(raw);
        try pq.enqueue(raw);
    }
    try pq.drain(fake.now + 250);
    try pq.flush();
    var one = try std.json.parseFromSlice(std.json.Value, testing.allocator, fake.requests.items[2], .{});
    defer one.deinit();
    try testing.expectEqual(@as(usize, 24), one.value.object.get("events").?.array.items.len);
    const summary = try std.fmt.allocPrint(testing.allocator, "memory={d},disk={d},batch={d},bytes_batch={d},dropped={d}", .{ q.status().buffered, try disk.countJson(), events.len, limit.value.object.get("events").?.array.items.len, q.status().dropped });
    defer testing.allocator.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "memory=0,disk=1024,batch=32,bytes_batch=24,dropped=2"
    ).expectEqual(summary);
}

test "MW04Q durable acknowledgement matrix" {
    const Case = struct { reply: []const u8, removed: bool, dropped: usize, notified: usize };
    const event_id = "00000000-0000-4000-8000-000000000001";
    const good = "{\"event_id\":\"00000000-0000-4000-8000-000000000001\",\"status\":\"accepted\",\"repo_id\":\"repo-a\"}";
    const cases = [_]Case{
        .{ .reply = "{\"durability\":\"durable\",\"results\":[" ++ good ++ "]}", .removed = true, .dropped = 0, .notified = 1 },
        .{ .reply = "{\"durability\":\"durable\",\"results\":[{\"event_id\":\"00000000-0000-4000-8000-000000000001\",\"status\":\"duplicate\",\"repo_id\":\"repo-a\"}]}", .removed = true, .dropped = 0, .notified = 1 },
        .{ .reply = "{\"durability\":\"durable\",\"results\":[{\"event_id\":\"00000000-0000-4000-8000-000000000001\",\"status\":\"rejected\",\"reason\":\"InvalidSource\"}]}", .removed = true, .dropped = 1, .notified = 0 },
        .{ .reply = "{\"durability\":\"durable\",\"results\":[]}", .removed = false, .dropped = 0, .notified = 0 },
        .{ .reply = "{\"durability\":\"pending\",\"results\":[" ++ good ++ "]}", .removed = false, .dropped = 0, .notified = 0 },
        .{ .reply = "{\"durability\":\"durable\",\"results\":[{\"event_id\":\"00000000-0000-4000-8000-000000000001\",\"status\":\"invented\"}]}", .removed = false, .dropped = 0, .notified = 0 },
        .{ .reply = "{\"durability\":\"durable\",\"results\":[" ++ good ++ "," ++ good ++ "]}", .removed = false, .dropped = 0, .notified = 0 },
        .{ .reply = "{\"durability\":\"durable\",\"results\":[" ++ good ++ ",{\"event_id\":\"00000000-0000-4000-8000-000000000001\",\"status\":\"rejected\"}]}", .removed = false, .dropped = 0, .notified = 0 },
        .{ .reply = "{\"durability\":\"durable\",\"results\":[{\"event_id\":\"not-in-this-batch\",\"status\":\"accepted\"}]}", .removed = false, .dropped = 0, .notified = 0 },
        .{ .reply = "{broken", .removed = false, .dropped = 0, .notified = 0 },
        .{ .reply = "{\"results\":[" ++ good ++ "]}", .removed = false, .dropped = 0, .notified = 0 },
    };
    var summaries: std.ArrayListUnmanaged([]u8) = .empty;
    defer summaries.deinit(testing.allocator);
    defer for (summaries.items) |row| testing.allocator.free(row);
    for (cases, 0..) |case, n| {
        var label: [48]u8 = undefined;
        var fixture = try ts.Fixture.init(try std.fmt.bufPrint(&label, "ack-{d}", .{n}));
        defer fixture.deinit();
        const raw = try ts.event(testing.allocator, event_id, 0);
        defer testing.allocator.free(raw);
        try fixture.put(event_id, raw);
        var fake: ts.Fake = .{ .reply = case.reply };
        defer fake.deinit();
        var q = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, fake.deps());
        defer q.deinit();
        try q.flush();
        const name = ts.filename(event_id);
        try testing.expectEqual(!case.removed, try fixture.exists(&name));
        try testing.expectEqual(case.dropped, q.status().dropped);
        try testing.expectEqual(case.notified, fake.acks.items.len);
        if (case.notified != 0) {
            const expected = try std.fmt.allocPrint(testing.allocator, "{s}|repo-a", .{raw});
            defer testing.allocator.free(expected);
            try testing.expectEqualStrings(expected, fake.acks.items[0]);
        }
        if (case.dropped != 0) try testing.expect(q.status().last_error == .event_rejected);
        const summary = try std.fmt.allocPrint(testing.allocator, "{d}:{d}/{d}/{d}", .{ n, try fixture.countJson(), q.status().dropped, fake.acks.items.len });
        summaries.append(testing.allocator, summary) catch |err| {
            testing.allocator.free(summary);
            return err;
        };
    }
    const matrix = try std.mem.join(testing.allocator, ",", summaries.items);
    defer testing.allocator.free(matrix);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "0:0/0/1,1:0/0/1,2:0/1/0,3:1/0/0,4:1/0/0,5:1/0/0,6:1/0/0,7:1/0/0,8:1/0/0,9:1/0/0,10:1/0/0"
    ).expectEqual(matrix);
    var fixture = try ts.Fixture.init("ack-replaced");
    defer fixture.deinit();
    const raw = try ts.event(testing.allocator, event_id, 0);
    defer testing.allocator.free(raw);
    try fixture.put(event_id, raw);
    const name = ts.filename(event_id);
    var fake: ts.Fake = .{ .reply = cases[0].reply, .replace_fixture = &fixture, .replace_name = &name, .replace_bytes = "new-owned-file-must-survive" };
    defer fake.deinit();
    var q = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, fake.deps());
    defer q.deinit();
    try q.flush();
    const kept = try fixture.read(&name);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("new-owned-file-must-survive", kept);
}

test "MW04Q exclusive leases and foreign release" {
    var fixture = try ts.Fixture.init("leases");
    defer fixture.deinit();
    try fixture.write(".append-lock", "external-owner");
    const stat = try fixture.dir.statFile(iog.get(), ".append-lock", .{});
    const modified = std.math.cast(u64, @divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms)) orelse return error.InvalidFixtureTimestamp;
    var fake: ts.Fake = .{ .now = modified, .clock_step = 5 };
    defer fake.deinit();
    var q = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, fake.deps());
    defer q.deinit();
    const event_id = "00000000-0000-4000-8000-000000000001";
    const raw = try ts.event(testing.allocator, event_id, 0);
    defer testing.allocator.free(raw);
    try q.enqueue(raw);
    try q.pump();
    try testing.expectEqual(@as(usize, 1), q.status().buffered);
    fake.now = modified + 200;
    try testing.expectError(error.LeaseUnavailable, q.drain(fake.now + 250));
    const owner = try fixture.read(".append-lock");
    defer testing.allocator.free(owner);
    try testing.expectEqualStrings("external-owner", owner);
    fake.now = modified + 30000;
    fake.clock_step = 0;
    try q.enqueue(raw);
    try q.pump();
    const boundary = try fixture.read(".append-lock");
    defer testing.allocator.free(boundary);
    try testing.expectEqualStrings("external-owner", boundary);
    fake.now += 1;
    fake.replace_fixture = &fixture;
    fake.replace_name = ".append-lock";
    try q.drain(fake.now + 250);
    const foreign = try fixture.read(".append-lock");
    defer testing.allocator.free(foreign);
    try testing.expectEqualStrings("new-owner", foreign);
    fake.replace_fixture = null;
    fake.replace_name = null;
    var other = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, fake.deps());
    defer other.deinit();
    fake.secondary = &other;
    fake.reenter = true;
    try q.flush();
    try testing.expect(fake.secondary_busy);
    try testing.expectEqual(@as(usize, 1), fake.requests.items.len);
    try testing.expect(!try fixture.exists(".flush-lock"));
}

test "MW04Q corrupt files and filesystem failures" {
    var fixture = try ts.Fixture.init("corrupt");
    defer fixture.deinit();
    // Root supplies link_fixture/redirect -> root/link_target before this test.
    try fixture.requireLink();
    const link_path = try std.fs.path.join(testing.allocator, &.{ fixture.root, "link_fixture", "redirect" });
    defer testing.allocator.free(link_path);
    var link_fake: ts.Fake = .{};
    defer link_fake.deinit();
    if (Queue.init(testing.allocator, .{ .spool_dir = link_path }, link_fake.deps())) |value| {
        var unsafe_queue = value;
        unsafe_queue.deinit();
        return error.ExpectedUnsafeSpoolPath;
    } else |err| try testing.expect(err == error.UnsafeSpoolPath);
    try fixture.dir.createDirPath(iog.get(), "directory.json");
    try fixture.write("malformed.json", "{broken");
    try fixture.write("utf8.json", "{\"event_id\":\"\xff\"}");
    const huge = try testing.allocator.alloc(u8, 8193);
    defer testing.allocator.free(huge);
    @memset(huge, 'x');
    try fixture.write("huge.json", huge);
    const event_id = "00000000-0000-4000-8000-000000000001";
    const raw = try ts.event(testing.allocator, event_id, 0);
    defer testing.allocator.free(raw);
    try fixture.put(event_id, raw);
    var fake: ts.Fake = .{};
    defer fake.deinit();
    var q = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, fake.deps());
    defer q.deinit();
    try q.flush();
    try testing.expectEqual(@as(usize, 3), q.status().dropped);
    try testing.expect(!try fixture.exists("malformed.json"));
    try testing.expect(!try fixture.exists("utf8.json"));
    try testing.expect(!try fixture.exists("huge.json"));
    try fixture.requireLink();
    const valid_name = ts.filename(event_id);
    try testing.expect(try fixture.exists(&valid_name));
    try testing.expect(q.status().last_error == .invalid_spool_entry);

    for ([_]Point{ .before_open, .before_write, .before_sync, .before_rename, .before_unlink }, 0..) |point, n| {
        var label: [40]u8 = undefined;
        var fault_fixture = try ts.Fixture.init(try std.fmt.bufPrint(&label, "fault-{d}", .{n}));
        defer fault_fixture.deinit();
        try fault_fixture.put(event_id, raw);
        var faults: ts.Fake = .{ .fault = point };
        defer faults.deinit();
        var fq = try Queue.init(testing.allocator, .{ .spool_dir = fault_fixture.path }, faults.deps());
        defer fq.deinit();
        if (point == .before_unlink) {
            const reply = try ts.ack(testing.allocator, event_id, "accepted", "durable");
            defer testing.allocator.free(reply);
            faults.reply = reply;
            try fq.flush();
        } else {
            var next_buf: [36]u8 = undefined;
            const next = try ts.event(testing.allocator, ts.id(2, &next_buf), 0);
            defer testing.allocator.free(next);
            try fq.enqueue(next);
            try testing.expectError(error.InjectedFilesystemFailure, fq.drain(faults.now + 250));
        }
        try testing.expect(faults.points != 0);
        const kept = try fault_fixture.read(&valid_name);
        defer testing.allocator.free(kept);
        try testing.expectEqualStrings(raw, kept);
    }
}

test "MW04Q bounded drain and no overlapping flush" {
    var fixture = try ts.Fixture.init("drain");
    defer fixture.deinit();
    var fake: ts.Fake = .{ .blocked = true, .clock_step = 1 };
    defer fake.deinit();
    var q = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, fake.deps());
    defer q.deinit();
    const event_id = "00000000-0000-4000-8000-000000000001";
    const raw = try ts.event(testing.allocator, event_id, 0);
    defer testing.allocator.free(raw);
    try q.enqueue(raw);
    const deadline = fake.now + 250;
    try testing.expectError(error.DrainTimeout, q.drain(deadline));
    try testing.expect(fake.now <= deadline + 1);
    try testing.expectEqual(@as(usize, 1), q.status().buffered);
    try testing.expectEqual(@as(usize, 0), fake.requests.items.len);
    fake.blocked = false;
    try q.drain(fake.now + 250);
    const name = ts.filename(event_id);
    try testing.expect(try fixture.exists(&name));
    fake.secondary = &q;
    fake.reenter = true;
    try q.flush();
    try testing.expect(fake.secondary_busy);
    try testing.expectEqual(@as(usize, 1), fake.requests.items.len);
    try testing.expect(!q.status().flushing);
}

const AllocationContext = struct { serial: usize = 0, invariant_failed: bool = false };
fn allocationBaseline(fixture: *ts.Fixture, expected: []const u8, context: *AllocationContext) void {
    const name = ts.filename("00000000-0000-4000-8000-000000000001");
    const raw = fixture.read(&name) catch {
        context.invariant_failed = true;
        return;
    };
    defer testing.allocator.free(raw);
    if (!std.mem.eql(u8, raw, expected)) context.invariant_failed = true;
}
fn allocationCase(a: Allocator, context: *AllocationContext) !void {
    context.serial += 1;
    var label: [48]u8 = undefined;
    var fixture = try ts.Fixture.init(try std.fmt.bufPrint(&label, "oom-{d}", .{context.serial}));
    defer fixture.deinit();
    var fake: ts.Fake = .{};
    defer fake.deinit();
    const existing = try ts.event(testing.allocator, "00000000-0000-4000-8000-000000000001", 0);
    defer testing.allocator.free(existing);
    try fixture.put("00000000-0000-4000-8000-000000000001", existing);
    defer allocationBaseline(&fixture, existing, context);
    const expected = try ts.event(testing.allocator, "00000000-0000-4000-8000-000000000002", 0);
    defer testing.allocator.free(expected);
    const input = try a.dupe(u8, expected);
    defer a.free(input);
    var q = try Queue.init(a, .{ .spool_dir = fixture.path }, fake.deps());
    defer q.deinit();
    try q.enqueue(input);
    @memset(input, 'x');
    try q.drain(fake.now + 250);
    const name = ts.filename("00000000-0000-4000-8000-000000000002");
    try testing.expect(try fixture.exists(&name));
    const kept = try fixture.read(&name);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(expected, kept);
    const reply = try ts.ack(a, "00000000-0000-4000-8000-000000000002", "accepted", "durable");
    defer a.free(reply);
    fake.reply = reply;
    try q.flush();
    try testing.expectEqual(@as(usize, 1), fake.acks.items.len);
    try testing.expect(!try fixture.exists(&name));
    var recovered = try Queue.init(a, .{ .spool_dir = fixture.path }, fake.deps());
    defer recovered.deinit();
    try testing.expectEqual(@as(usize, 1), recovered.status().pending);
}
test "MW04Q allocation ownership" {
    var context: AllocationContext = .{};
    try testing.checkAllAllocationFailures(testing.allocator, allocationCase, .{&context});
    try testing.expect(!context.invariant_failed);
}

test "MW04CQ stale lease uses wall time" {
    var fixture = try ts.Fixture.init("clock-lease-wall");
    defer fixture.deinit();
    try fixture.write(".append-lock", "external-owner");
    const stat = try fixture.dir.statFile(iog.get(), ".append-lock", .{});
    const modified = std.math.cast(u64, @divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms)) orelse return error.InvalidFixtureTimestamp;
    var fake: ts.Fake = .{};
    defer fake.deinit();
    var domain: ts.DomainClock = .{ .monotonic = 17, .wall = modified };
    var deps = fake.deps();
    deps.clock = domain.value();
    var q = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, deps);
    defer q.deinit();
    const event_id = "00000000-0000-4000-8000-000000000101";
    const raw = try ts.event(testing.allocator, event_id, 0);
    defer testing.allocator.free(raw);
    try q.enqueue(raw);
    try q.pump();
    try testing.expectEqual(@as(usize, 1), q.status().buffered);
    domain.wall = modified -| 1000000;
    domain.monotonic = 18;
    try q.pump();
    try testing.expectEqual(@as(usize, 1), q.status().buffered);
    domain.wall = modified + 30000;
    domain.monotonic = 19;
    try q.pump();
    try testing.expectEqual(@as(usize, 1), q.status().buffered);
    const owner = try fixture.read(".append-lock");
    defer testing.allocator.free(owner);
    try testing.expectEqualStrings("external-owner", owner);
    domain.wall = modified + 30001;
    try q.pump();
    try testing.expectEqual(@as(usize, 0), q.status().buffered);
    const name = ts.filename(event_id);
    const stored = try fixture.read(&name);
    defer testing.allocator.free(stored);
    try testing.expectEqualStrings(raw, stored);
    try testing.expect(!try fixture.exists(".append-lock"));
    try testing.expectEqual(@as(usize, 0), fake.requests.items.len);
}

test "MW04CQ append timeout ignores wall jumps" {
    var fixture = try ts.Fixture.init("clock-append-jumps");
    defer fixture.deinit();
    try fixture.write(".append-lock", "external-owner");
    const stat = try fixture.dir.statFile(iog.get(), ".append-lock", .{});
    const modified = std.math.cast(u64, @divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms)) orelse return error.InvalidFixtureTimestamp;
    var fake: ts.Fake = .{};
    defer fake.deinit();
    var domain: ts.DomainClock = .{ .monotonic = 500, .wall = modified };
    var deps = fake.deps();
    deps.clock = domain.value();
    var q = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, deps);
    defer q.deinit();
    const raw = try ts.event(testing.allocator, "00000000-0000-4000-8000-000000000102", 0);
    defer testing.allocator.free(raw);
    try q.enqueue(raw);
    try q.pump();
    domain.wall = modified + 20000;
    domain.monotonic = 699;
    try q.pump();
    try testing.expectEqual(@as(usize, 1), q.status().buffered);
    domain.wall = modified -| 1000000;
    domain.monotonic = 700;
    try testing.expectError(error.LeaseUnavailable, q.pump());
    try testing.expectEqual(@as(usize, 0), q.status().buffered);
    try testing.expectEqual(@as(usize, 1), q.status().dropped);
    const owner = try fixture.read(".append-lock");
    defer testing.allocator.free(owner);
    try testing.expectEqualStrings("external-owner", owner);
    try testing.expectEqual(@as(usize, 0), fake.requests.items.len);
    try testing.expectEqual(@as(usize, 0), try fixture.countJson());
}

test "MW04CQ bounded drain ignores wall jumps" {
    var fixture = try ts.Fixture.init("clock-drain-jumps");
    defer fixture.deinit();
    var fake: ts.Fake = .{ .blocked = true };
    defer fake.deinit();
    var domain: ts.DomainClock = .{
        .monotonic = 1000,
        .advance = 1,
        .wall_jumps = &.{ 1800000000000, 1799999000000, 1800001000000, 1799998000000, 1800002000000 },
    };
    var deps = fake.deps();
    deps.clock = domain.value();
    var q = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, deps);
    defer q.deinit();
    const raw = try ts.event(testing.allocator, "00000000-0000-4000-8000-000000000103", 0);
    defer testing.allocator.free(raw);
    try q.enqueue(raw);
    const deadline = domain.monotonic + 250;
    try testing.expectError(error.DrainTimeout, q.drain(deadline));
    try testing.expect(domain.monotonic <= deadline + 1);
    try testing.expect(domain.monotonic_reads <= 252);
    try testing.expectEqual(@as(u64, 1800002000000), domain.wall);
    try testing.expectEqual(@as(usize, 1), q.status().buffered);
    try testing.expectEqual(@as(usize, 0), q.status().dropped);
    try testing.expectEqual(@as(usize, 0), fake.requests.items.len);
    try testing.expectEqual(@as(usize, 0), try fixture.countJson());
}

test "MW04CQ repeated monotonic samples permit progress" {
    var fixture = try ts.Fixture.init("clock-drain-repeated");
    defer fixture.deinit();
    var fake: ts.Fake = .{ .blocked = true };
    defer fake.deinit();
    var domain: ts.DomainClock = .{
        .monotonic = 41,
        .advance = 1,
        .monotonic_samples = &.{ 41, 41, 41, 42 },
        .wall_jumps = &.{ 1800000000000, 1799999990000, 1800000010000 },
        .release_fake = &fake,
        .release_after = 3,
    };
    var deps = fake.deps();
    deps.clock = domain.value();
    var q = try Queue.init(testing.allocator, .{ .spool_dir = fixture.path }, deps);
    defer q.deinit();
    const event_id = "00000000-0000-4000-8000-000000000104";
    const raw = try ts.event(testing.allocator, event_id, 0);
    defer testing.allocator.free(raw);
    try q.enqueue(raw);
    try q.drain(41 + 250);
    try testing.expectEqual(@as(usize, 0), q.status().buffered);
    const name = ts.filename(event_id);
    const stored = try fixture.read(&name);
    defer testing.allocator.free(stored);
    try testing.expectEqualStrings(raw, stored);
    try testing.expect(domain.monotonic_reads <= 16);
    try testing.expectEqual(@as(usize, 0), fake.requests.items.len);
}
