//! Canonical durable Pi documents. Projection is never used to rewrite history.
const std = @import("std");
const iog = @import("iog");
const pi = @import("pi_format.zig");
const interop = @import("pi_interop.zig");
const schema = @import("schema.zig");
const path = @import("path.zig");
const secure = @import("../fs_secure.zig");
const codec = @import("pi_json.zig");
const depth = @import("json_depth.zig");
const FileLines = @import("file_lines.zig").Lines;
const append_log = @import("append_log.zig");

pub fn load(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8) !pi.Session {
    return loadWithInput(alloc, alloc, dir, sid);
}

/// Pi messages, settings and batch metadata, without nested stream deltas.
pub fn loadSummary(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8) !pi.Session {
    const name = try path.sidJsonlAlloc(alloc, sid);
    defer alloc.free(name);
    return (try readSummary(alloc, alloc, dir, name)).session;
}

const Summary = struct { session: pi.Session, size: usize };

fn readSummary(alloc: std.mem.Allocator, input: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) !Summary {
    const file = try append_log.openRead(input, dir, name);
    defer file.close(iog.get());
    var lines = try FileLines.init(input, file, pi.max_session_bytes);
    defer lines.deinit();
    var diagnostic: pi.Diagnostic = .{};
    return .{ .session = try pi.parseFile(alloc, &lines, &diagnostic, .summary), .size = lines.size };
}

/// Parsing owns the entries and original lines. Release the source bytes
/// before the writer allocates a second complete file for publication.
pub fn loadWithInput(alloc: std.mem.Allocator, input: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8) !pi.Session {
    // A session's key is the name of its file, so `--pi-profile`'s
    // `<timestamp>_<id>.jsonl` and pz's `<id>.jsonl` are opened the same way.
    const name = try path.sidJsonlAlloc(alloc, sid);
    defer alloc.free(name);
    const bytes = try read(input, dir, name);
    defer input.free(bytes);
    var session = try pi.parseSession(alloc, bytes);
    session.revision.hash = digest(bytes);
    return session;
}

pub fn init(alloc: std.mem.Allocator, sid: []const u8) !pi.Session {
    try path.validateSid(sid);
    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    // The key of a session carries its creation time and its id: the file is
    // named `<timestamp>_<id>.jsonl`, the way pi names it.
    const timestamp = if (path.sessionKeyTimestampMs(sid)) |ms|
        pi.isoFromUnixMs(ms)
    else
        pi.isoFromUnixMs(iog.unixMilli());
    const id = path.sessionIdOf(sid);
    return pi.initSession(alloc, .{
        .id = id,
        .timestamp = &timestamp,
        .cwd = cwd,
        .parent_session = null,
        .version = pi.current_version,
    });
}

/// The last physical entry is the active branch. A pz.cursor's parent is the
/// selected target; later messages parent to that cursor, preserving the tree.
pub fn leaf(session: *const pi.Session) ?[]const u8 {
    if (session.entries.items.len == 0) return null;
    return session.entries.items[session.entries.items.len - 1].id();
}

pub fn nextId(session: *pi.Session, seed: u64) ![]const u8 {
    var counter = seed;
    while (true) : (counter +%= 1) {
        const id = try pi.entryIdAlloc(session.allocator(), counter);
        if (session.findEntry(id) == null) return id;
        if (counter +% 1 == seed) return error.EntryIdExhausted;
    }
}

/// Record an explicitly created session before it has a first message.
pub fn createEmpty(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8) !void {
    var doc = try init(alloc, sid);
    defer doc.deinit();
    try publish(alloc, dir, sid, &doc, .start, null);
}

/// Make an existing selection durable without rewriting its transcript.
/// A fork at the first prompt can have a parent but no conversation yet.
/// Publish such a session with the same exclusive start as a fresh header.
pub fn startChild(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, child: *const pi.Session) !void {
    if (child.header.parent_session == null) return error.MissingParent;
    try publish(alloc, dir, sid, child, .start, null);
}

pub fn ensureStarted(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8) !void {
    const name = try path.sidJsonlAlloc(alloc, sid);
    defer alloc.free(name);
    const file = secure.openConfined(dir, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return createEmpty(alloc, dir, sid) catch |create_err| switch (create_err) {
            error.PathAlreadyExists => {},
            else => return create_err,
        },
        else => return err,
    };
    file.close(iog.get());
}

pub fn save(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, session: *const pi.Session) !void {
    try publish(alloc, dir, sid, session, .update, null);
}

pub fn saveGuarded(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, session: *const pi.Session, guard: secure.BeforeReplace) !void {
    try publish(alloc, dir, sid, session, .update, guard);
}

pub fn saveExclusive(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, session: *const pi.Session) !void {
    try publish(alloc, dir, sid, session, .exclusive, null);
}

fn publish(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, session: *const pi.Session, mode: enum { update, exclusive, start }, guard: ?secure.BeforeReplace) !void {
    if (session.replay_only) return error.ReadOnlySession;
    const exclusive = mode != .update;
    try pi.validate(session);
    const name = try path.sidJsonlAlloc(alloc, sid);
    defer alloc.free(name);
    const lock = try PublishLock.acquire(alloc, dir, name);
    defer lock.release(alloc, dir);

    const current: ?u64 = currentRevision(dir, name) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (exclusive and current != null) return error.PathAlreadyExists;
    if (!exclusive and current != session.revision.hash) return error.SessionChanged;
    if (mode != .start and current == null and !pi.hasAssistant(session)) return error.NoAssistantOutput;

    const bytes = try pi.writeSessionAlloc(alloc, session);
    defer alloc.free(bytes);
    if (exclusive) {
        try secure.atomicCreateAt(dir, name, bytes);
    } else try secure.atomicWriteAtGuarded(dir, name, bytes, guard);
    session.revision.hash = digest(bytes);
}

const PublishLock = struct {
    name: []const u8,
    file: ?std.Io.File,
    journal_managed: bool = false,

    fn acquire(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) !PublishLock {
        const sentinel = try std.fmt.allocPrint(alloc, "{s}.lock", .{name});
        errdefer alloc.free(sentinel);
        const file = secure.createConfined(dir, sentinel, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => return error.SessionBusy,
            else => return err,
        };
        return .{ .name = sentinel, .file = file };
    }

    fn close(self: *PublishLock) void {
        if (self.file) |file| file.close(iog.get());
        self.file = null;
    }

    fn release(self: PublishLock, alloc: std.mem.Allocator, dir: std.Io.Dir) void {
        defer alloc.free(self.name);
        if (self.file) |file| file.close(iog.get());
        if (self.journal_managed) return;
        dir.deleteFile(iog.get(), self.name) catch {}; // Cleanup cannot replace the publication error.
    }
};

/// Only a pending assistant can change in the old graph. Keep its canonical
/// value for comparison so even a no-op completion preserves foreign formatting.
const Edit = struct {
    original_count: usize,
    index: ?usize = null,
    before: []const u8 = "",

    fn watch(self: *Edit, session: *pi.Session, id: []const u8) !void {
        const index = session.by_id.get(id) orelse return error.MalformedSessionMetadata;
        if (index >= self.original_count or index == self.index) return;
        if (self.index != null) return error.MalformedSessionMetadata;
        self.index = index;
        self.before = try encodeLines(session.allocator(), session.entries.items[index..][0..1], pi.max_session_bytes);
    }
};

fn encodeLines(alloc: std.mem.Allocator, entries: []const pi.Entry, limit: usize) ![]u8 {
    var remaining = limit;
    for (entries) |entry| {
        if (entry.packed_events != null) return error.ReadOnlySession;
        if (remaining == 0) return error.SessionTooLarge;
        remaining -= 1 + try entry.jsonSize(remaining - 1);
    }
    const bytes = try alloc.alloc(u8, limit - remaining);
    errdefer alloc.free(bytes);
    var w = std.Io.Writer.fixed(bytes);
    for (entries) |entry| {
        try codec.write(&w, .{ .object = entry.obj }, depth.max_depth);
        try w.writeByte('\n');
    }
    return bytes;
}

/// Reuse the original bytes on both sides of a changed assistant. In
/// particular the native records after it can span many earlier flushes.
const Update = struct {
    dir: std.Io.Dir,
    name: []const u8,
    size: usize,
    revision: u64,
    start: usize,
    end: usize,
    replacement: []const u8 = "",
    appended: []const u8 = "",

    fn prepare(dir: std.Io.Dir, name: []const u8, summary: *Summary, edit: Edit) !Update {
        const session = &summary.session;
        const entries = session.entries.items;
        const arena = session.allocator();
        var update = Update{
            .dir = dir,
            .name = name,
            .revision = session.revision.hash orelse return error.SessionChanged,
            .size = summary.size,
            .start = summary.size,
            .end = summary.size,
        };
        if (edit.index) |index| {
            const changed = try encodeLines(arena, entries[index..][0..1], pi.max_session_bytes);
            if (!std.mem.eql(u8, edit.before, changed)) {
                update.start = entries[index].source_start;
                update.end = update.start + entries[index].source_len;
                if (update.start >= update.end or update.end > update.size) return error.SessionChanged;
                update.replacement = changed;
            }
        }
        const kept = update.size - (update.end - update.start) + update.replacement.len;
        if (kept > pi.max_session_bytes) return error.SessionTooLarge;
        update.appended = try encodeLines(arena, entries[edit.original_count..], pi.max_session_bytes - kept);
        return update;
    }

    fn fitsJournal(self: Update) bool {
        const tail = self.size - self.end;
        const delta = self.replacement.len + tail + self.appended.len;
        return append_log.fits(self.size, self.size - self.start, delta);
    }

    /// Rebuild the changed row and preserve every byte between it and EOF,
    /// including earlier native batches and foreign formatting. The data
    /// lock protects the capture and the complete revision check in commit.
    fn journal(self: Update, alloc: std.mem.Allocator, file: std.Io.File, lock: *PublishLock) !void {
        const original = try alloc.alloc(u8, self.size - self.start);
        defer alloc.free(original);
        if (original.len != 0 and try file.readPositionalAll(iog.get(), original, self.start) != original.len)
            return error.SessionChanged;
        const delta = if (original.len == 0) self.appended else try std.mem.concat(alloc, u8, &.{
            self.replacement, original[self.end - self.start ..], self.appended,
        });
        defer if (original.len != 0) alloc.free(delta);
        // Keep the empty sentinel in place while closing its old handle so
        // Windows can atomically replace it with the synced undo record.
        lock.close();
        try append_log.commit(self.dir, self.name, file, lock.name, &lock.journal_managed, self.size, self.revision, original, delta);
    }

    fn write(self: Update, file: std.Io.File) anyerror!void {
        const io = iog.get();
        const source = secure.openConfined(self.dir, self.name, .{ .mode = .read_only }) catch |err| switch (err) {
            error.FileNotFound => return error.SessionChanged,
            else => return err,
        };
        defer source.close(io);
        if (try source.length(io) != self.size) return error.SessionChanged;
        // Recheck the entire revision under the publish lock, including the
        // old assistant. Only the unpublished temporary file is writable here.
        var hash = std.hash.Wyhash.init(0);
        var buffer: [@import("listing.zig").chunk_len]u8 = undefined;
        var pos: usize = 0;
        while (pos < self.size) {
            const buf = buffer[0..@min(buffer.len, self.size - pos)];
            if (try source.readPositionalAll(io, buf, pos) != buf.len) return error.SessionChanged;
            hash.update(buf);
            const end = pos + buf.len;
            if (pos < self.start) try file.writeStreamingAll(io, buf[0..@min(buf.len, self.start - pos)]);
            if (pos <= self.start and self.start < end) try file.writeStreamingAll(io, self.replacement);
            if (end > self.end) try file.writeStreamingAll(io, buf[self.end -| pos..]);
            pos = end;
        }
        if (hash.final() != self.revision or try source.length(io) != self.size) return error.SessionChanged;
        try file.writeStreamingAll(io, self.appended);
    }
};

/// Return false for a new session whose first assistant is still outstanding.
/// Only the private update plan can splice a metadata view into its exact source.
pub fn publishEvents(alloc: std.mem.Allocator, input: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, events: []const schema.Event) !bool {
    if (events.len == 0) return true;
    const name = try path.sidJsonlAlloc(alloc, sid);
    defer alloc.free(name);
    var summary = readSummary(alloc, input, dir, name) catch |err| switch (err) {
        error.FileNotFound => {
            const last = events[events.len - 1];
            if (last.steering_prompt or last.publish_existing) return error.SessionChanged;
            var session = try init(alloc, sid);
            defer session.deinit();
            try appendEvents(&session, events);
            if (!pi.hasAssistant(&session)) return false;
            try save(alloc, dir, sid, &session);
            return true;
        },
        else => return err,
    };
    const session = &summary.session;
    defer session.deinit();
    // A migration rewrites existing entries and a parent change edits the
    // header. Both require the general editable document serializer.
    const header_change = for (events) |event| {
        if (event.parent != null) break true;
    } else false;
    if (session.migrated or header_change) {
        var editable = try loadWithInput(alloc, input, dir, sid);
        defer editable.deinit();
        if (editable.revision.hash != session.revision.hash) return error.SessionChanged;
        try appendEvents(&editable, events);
        try save(alloc, dir, sid, &editable);
        return true;
    }
    var edit = Edit{ .original_count = session.entries.items.len };
    try appendTracked(session, events, &edit);
    try pi.validate(session);
    const update = try Update.prepare(dir, name, &summary, edit);
    // The data lock must outlive the sentinel, including its removal. A
    // concurrently open long-running view can keep the previous inode when
    // we publish by rename. Never modify a range visible to such a reader.
    var data: ?std.Io.File = null;
    defer if (data) |handle| handle.close(iog.get());
    var lock = try PublishLock.acquire(alloc, dir, name);
    defer lock.release(alloc, dir);
    if (update.fitsJournal()) {
        const file = secure.openConfined(dir, name, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => return error.SessionChanged,
            else => return err,
        };
        data = file;
        if (try file.tryLock(iog.get(), .exclusive)) {
            try update.journal(input, file, &lock);
            return true;
        }
        file.close(iog.get());
        data = null;
    }
    try secure.atomicWriteAtFn(dir, name, update, Update.write);
    return true;
}

fn read(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const file = try append_log.openRead(alloc, dir, name);
    defer file.close(iog.get());
    return iog.readFileAllocHandle(alloc, file, pi.max_session_bytes);
}

fn digest(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

// While holding the publish lock, check the complete file on one handle.
// Only the hash is needed here. Keep the same reader and size limit as load.
fn currentRevision(dir: std.Io.Dir, name: []const u8) !u64 {
    const file = try secure.openConfined(dir, name, .{ .mode = .read_only });
    defer file.close(iog.get());
    var reader = file.reader(iog.get(), &.{});
    return digestReader(&reader.interface, pi.max_session_bytes);
}

fn digestReader(reader: *std.Io.Reader, limit: usize) !u64 {
    var hash = std.hash.Wyhash.init(0);
    var buffer: [8192]u8 = undefined;
    var remaining = limit;
    while (true) {
        // Probe one byte past the limit to distinguish an exact fit from
        // a longer stream, including files that grow during the read.
        const chunk = buffer[0..@min(buffer.len, remaining +| 1)];
        const n = try reader.readSliceShort(chunk);
        if (n > remaining) return error.StreamTooLong;
        hash.update(chunk[0..n]);
        if (n < chunk.len) return hash.final();
        remaining -= n;
    }
}

/// Append only newly emitted events. Existing raw entries never pass through
/// the lossy model projection. The custom record preserves precise pz event
/// boundaries, timestamps and metadata while the ordinary Pi messages stay
/// readable by Pi and other consumers.
pub fn appendEvents(session: *pi.Session, events: []const schema.Event) !void {
    return appendTracked(session, events, null);
}

fn appendTracked(session: *pi.Session, events: []const schema.Event, edit: ?*Edit) !void {
    if (events.len == 0) return;
    try pi.validateJson(session);
    var start: usize = 0;
    for (events, 0..) |event, i| {
        // A user shell execution is one complete Pi message. Publish it
        // separately so there is only one copy of its exclusion flag.
        if (event.isBashExecution()) {
            if (i > start) try appendBatch(session, events[start..i], edit);
            try appendBatch(session, events[i .. i + 1], edit);
            start = i + 1;
            continue;
        }
        if (event.state != null and i > start) {
            try appendBatch(session, events[start..i], edit);
            start = i;
        }
        if (event.pi_assistant != null or event.pi_assistant_end) {
            try appendBatch(session, events[start .. i + 1], edit);
            start = i + 1;
        }
    }
    if (start < events.len) try appendBatch(session, events[start..], edit);
}

fn appendBatch(session: *pi.Session, incoming: []const schema.Event, edit: ?*Edit) !void {
    // Normalize new event text once before it enters ordinary Pi fields. The
    // JSON writer otherwise serializes invalid UTF-8 byte slices as arrays.
    var clean = std.heap.ArenaAllocator.init(session.owner);
    defer clean.deinit();
    const events = try clean.allocator().alloc(schema.Event, incoming.len);
    for (incoming, events) |event, *normalized| {
        const raw = try schema.encodeAlloc(clean.allocator(), event);
        normalized.* = try std.json.parseFromSliceLeaky(schema.Event, clean.allocator(), raw, .{ .allocate = .alloc_always });
        normalized.pi_assistant = event.pi_assistant;
        normalized.pi_response_pending = event.pi_response_pending;
        normalized.pi_message_time = event.pi_message_time;
        normalized.pi_entry_epoch = event.pi_entry_epoch;
        normalized.pi_assistant_end = event.pi_assistant_end;
    }
    const arena = session.allocator();
    var current_state = stateAtLeaf(session);
    for (events) |event| {
        if (event.state) |state| {
            if (current_state == null or !std.mem.eql(u8, current_state.?.provider, state.provider) or !std.mem.eql(u8, current_state.?.model, state.model)) {
                const id = try nextId(session, session.entries.items.len);
                const time = pi.isoFromUnixMs(event.at_ms);
                try pi.appendEntry(session, try pi.newModelChange(arena, id, leaf(session), try arena.dupe(u8, &time), try arena.dupe(u8, state.provider), try arena.dupe(u8, state.model)));
            }
            if (current_state == null or !std.mem.eql(u8, current_state.?.thinking, state.thinking)) {
                const id = try nextId(session, session.entries.items.len);
                const time = pi.isoFromUnixMs(event.at_ms);
                try pi.appendEntry(session, try pi.newThinkingLevelChange(arena, id, leaf(session), try arena.dupe(u8, &time), try arena.dupe(u8, state.thinking)));
            }
            current_state = state;
        }
        if (event.parent) |parent| session.header.parent_session = try arena.dupe(u8, parent);
    }
    var added = try interop.exportSession(session.owner, events, .{
        .session_id = session.header.id,
        .cwd = session.header.cwd,
        .timestamp = session.header.timestamp,
        .provider = if (current_state) |s| s.provider else "",
        .model = if (current_state) |s| s.model else "",
    });
    defer added.deinit();

    var ids: std.json.Array = .init(arena);
    var open_assistant = try pendingAssistant(session);
    const complete = events[events.len - 1].pi_assistant != null;
    const response_pending = !complete and events[events.len - 1].pi_response_pending;
    var assistant_id: ?[]const u8 = null;
    for (added.entries.items) |entry| {
        const raw = try session.owner.alloc(u8, try depth.valueSize(.{ .object = entry.obj }, 0, depth.max_bytes));
        defer session.owner.free(raw);
        var writer = std.Io.Writer.fixed(raw);
        try codec.write(&writer, .{ .object = entry.obj }, depth.max_depth);
        const cloned = try codec.parseLeaky(arena, writer.buffered(), depth.piLimits(writer.buffered().len, 0));
        var copy = pi.Entry{ .kind = entry.kind, .obj = cloned.object };
        if (copy.messageRole()) |role| {
            if (std.mem.eql(u8, role, "user")) open_assistant = null;
            if (std.mem.eql(u8, role, "assistant")) {
                if (open_assistant) |existing| {
                    if (edit) |change| try change.watch(session, existing);
                    try mergeAssistant(session, existing, &copy, complete);
                    try ids.append(.{ .string = existing });
                    assistant_id = existing;
                    if (!response_pending and copy.messageObject().?.contains("stopReason")) open_assistant = null;
                    continue;
                }
            }
            if (std.mem.eql(u8, role, "toolResult")) {
                const message = copy.obj.getPtr("message").?;
                const call_id = message.object.get("toolCallId").?.string;
                try message.object.put(arena, "toolName", .{ .string = try toolName(session, call_id) });
            }
        }
        const id = try nextId(session, session.entries.items.len);
        try copy.obj.put(arena, "id", .{ .string = id });
        try copy.obj.put(arena, "parentId", if (leaf(session)) |p| .{ .string = p } else .null);
        try pi.appendEntry(session, copy);
        try ids.append(.{ .string = id });
        if (copy.messageRole()) |role| {
            if (std.mem.eql(u8, role, "assistant")) {
                assistant_id = id;
                open_assistant = if (!response_pending and copy.messageObject().?.contains("stopReason")) null else id;
            }
        }
    }
    if (events.len == 1 and events[0].isBashExecution()) return;
    var values: std.json.Array = .init(arena);
    for (events) |event| {
        const raw = try schema.encodeAlloc(session.owner, event);
        defer session.owner.free(raw);
        try values.append(try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{ .parse_numbers = false }));
    }
    if (events[events.len - 1].pi_assistant_end) open_assistant = null;
    var payload = try pi.newObjectMap(arena);
    try payload.put(arena, "version", .{ .integer = 1 });
    try payload.put(arena, "entryIds", .{ .array = ids });
    try payload.put(arena, "events", .{ .array = values });
    try payload.put(arena, "openAssistantId", if (open_assistant) |id| .{ .string = id } else .null);
    if (response_pending) try payload.put(arena, "responsePending", .{ .bool = true });
    if (complete) try payload.put(arena, "piAssistantId", .{ .string = assistant_id orelse return error.MalformedSessionMetadata });
    const id = try nextId(session, session.entries.items.len);
    try pi.appendEntry(session, try pi.newCustom(arena, id, leaf(session), session.header.timestamp, "pz.events", .{ .object = payload }));
}

fn pendingAssistant(session: *const pi.Session) !?[]const u8 {
    if (session.entries.items.len == 0) return null;
    const entry = &session.entries.items[session.entries.items.len - 1];
    if (entry.kind != .custom or !std.mem.eql(u8, entry.customType() orelse "", "pz.events")) return null;
    const data = entry.field("data") orelse return error.MalformedSessionMetadata;
    if (data != .object) return error.MalformedSessionMetadata;
    const value = data.object.get("openAssistantId") orelse return null;
    const id = switch (value) {
        .null => return null,
        .string => |s| s,
        else => return error.MalformedSessionMetadata,
    };
    const target = session.findEntry(id) orelse return error.MalformedSessionMetadata;
    if (!std.mem.eql(u8, target.messageRole() orelse "", "assistant")) return error.MalformedSessionMetadata;
    const pending = data.object.get("responsePending");
    if (pending != null and pending.? != .bool) return error.MalformedSessionMetadata;
    if (target.messageObject().?.contains("stopReason") and !(pending != null and pending.?.bool)) return error.MalformedSessionMetadata;
    // Native metadata is input too. Only an unfinished assistant on the active
    // parent chain may be extended; an arbitrary ID must not mutate a sibling.
    var ancestor = entry.parentId();
    var n: usize = 0;
    while (ancestor) |ancestor_id| : (n += 1) {
        if (n >= session.entries.items.len) return error.CyclicParentGraph;
        if (std.mem.eql(u8, ancestor_id, id)) return id;
        const parent = session.findEntry(ancestor_id) orelse return error.MissingParent;
        if (parent.messageRole()) |role| {
            if (std.mem.eql(u8, role, "user") or std.mem.eql(u8, role, "assistant")) return error.MalformedSessionMetadata;
        }
        ancestor = parent.parentId();
    }
    return error.MalformedSessionMetadata;
}

fn mergeAssistant(session: *pi.Session, id: []const u8, extra: *const pi.Entry, complete: bool) !void {
    const arena = session.allocator();
    const entry = session.findEntryMut(id) orelse return error.MalformedSessionMetadata;
    const target = entry.obj.getPtr("message") orelse return error.MalformedSessionMetadata;
    if (target.* != .object) return error.MalformedSessionMetadata;
    const added = extra.messageObject() orelse return error.MalformedSessionMetadata;
    // Later batches update the response, preserving its original role and time.
    var fields = added.iterator();
    while (fields.next()) |kv| {
        const key = kv.key_ptr.*;
        const value = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "content")) {
            if (value != .array) return error.MalformedSessionMetadata;
            const content = target.object.getPtr("content") orelse return error.MalformedSessionMetadata;
            if (content.* != .array) return error.MalformedSessionMetadata;
            // Session is movable by value. Parsed managed arrays may retain
            // the allocator context of the original parse stack frame.
            content.array.allocator = arena;
            if (complete) content.* = value else try content.array.appendSlice(value.array.items);
        } else if (!std.mem.eql(u8, key, "role") and !std.mem.eql(u8, key, "timestamp")) {
            if (!complete and value == .string and value.string.len == 0 and target.object.contains(key)) continue;
            try target.object.put(arena, key, value);
        }
    }
}

/// Resolve a result's name from the active raw chain, including calls committed
/// by an earlier batch. Never match an unrelated abandoned branch's call ID.
fn toolName(session: *const pi.Session, call_id: []const u8) ![]const u8 {
    var id = leaf(session);
    var n: usize = 0;
    while (id) |value| : (n += 1) {
        if (n >= session.entries.items.len) return error.CyclicParentGraph;
        const entry = session.findEntry(value) orelse return error.MissingParent;
        if (entry.messageContent()) |content| {
            for (content.items) |block| {
                if (block != .object) continue;
                const kind = block.object.get("type") orelse continue;
                if (kind != .string or !std.mem.eql(u8, kind.string, "toolCall")) continue;
                const tool_id = block.object.get("id") orelse continue;
                if (tool_id != .string or !std.mem.eql(u8, tool_id.string, call_id)) continue;
                const name = block.object.get("name") orelse return error.MalformedSessionMetadata;
                if (name != .string) return error.MalformedSessionMetadata;
                return name.string;
            }
        }
        id = entry.parentId();
    }
    return ""; // A synthetic standalone result may have no originating call.
}

fn stateAtLeaf(session: *const pi.Session) ?schema.Event.State {
    var provider: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var thinking: ?[]const u8 = null;
    var id = leaf(session);
    var n: usize = 0;
    while (id) |value| : (n += 1) {
        if (n >= session.entries.items.len) break; // validate() rejects cycles before publication.
        const entry = session.findEntry(value) orelse break;
        if (entry.kind == .model_change and model == null) {
            provider = entry.modelProvider();
            model = entry.modelId();
        }
        if (entry.kind == .thinking_level_change and thinking == null) thinking = entry.thinkingLevel();
        if (provider != null and model != null and thinking != null) break;
        id = entry.parentId();
    }
    if (provider == null or model == null) return null;
    return .{ .provider = provider.?, .model = model.?, .thinking = thinking orelse "" };
}

test "RAM-28 streamed updates match full publication across chunk boundaries and merge only the open assistant" {
    const a = std.testing.allocator;
    const io = iog.get();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const chunk = @import("listing.zig").chunk_len;
    const header = " { \"type\": \"session\", \"version\":3,\"id\":\"s\",\"extension\":1.200 } \r\n";
    const before = "{\"type\":\"unknown\",\"id\":\"a\",\"parentId\":null,\"vendor\":\"";
    const between = "\"}\r\n \t\r\n";
    const assistant = " {\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"";
    const after = "\"}]},\"extra\":true} \r\n";
    const batch = "{\"type\":\"custom\",\"id\":\"c\",\"parentId\":\"b\",\"customType\":\"pz.events\",\"data\":{\"version\":1,\"entryIds\":[\"b\"],\"openAssistantId\":\"b\",\"events\":[{\"version\":1,\"at_ms\":1,\"data\":{\"text\":{\"text\":\"old\"}}}]}}\r\n \n";
    const pad = try a.alloc(u8, chunk * 2);
    defer a.free(pad);
    @memset(pad, 'x');
    const to_edge = chunk - header.len - before.len - between.len;
    for ([_]usize{ to_edge - 1, to_edge, to_edge + 1 }) |len| {
        const raw = try std.mem.concat(a, u8, &.{ header, before, pad[0..len], between, assistant, pad, after, batch });
        defer a.free(raw);
        try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = raw });
        const events = [_]schema.Event{.{ .at_ms = 2, .data = .{ .text = .{ .text = "continued" } } }};
        var expected = try pi.parseSession(a, raw);
        defer expected.deinit();
        try appendEvents(&expected, &events);
        const canonical = try pi.writeSessionAlloc(a, &expected);
        defer a.free(canonical);
        try std.testing.expect(try publishEvents(a, a, tmp.dir, "s", &events));
        const actual = try read(a, tmp.dir, "s.jsonl");
        defer a.free(actual);
        try std.testing.expectEqualStrings(canonical, actual);
    }
}

test "IO-29 update an open assistant repeatedly without copying the large history" {
    const io = iog.get();
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = "s.jsonl";
    const header = " {\"type\":\"session\",\"version\":3,\"id\":\"s\",\"extra\":1.00} \r\n";
    const pad = try a.alloc(u8, append_log.min_size + 11);
    defer a.free(pad);
    @memset(pad, 'x');
    const raw = try std.mem.concat(a, u8, &.{
        header,
        "{\"type\":\"unknown\",\"id\":\"a\",\"parentId\":null,\"note\":\"",
        pad,
        "\"}\r\n",
        "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"start\"}]},\"keep\":42}\r\n",
        " {\"type\":\"custom\",\"id\":\"c\",\"parentId\":\"b\",\"customType\":\"pz.events\",\"data\":{\"version\":1,\"entryIds\":[\"b\"],\"openAssistantId\":\"b\",\"events\":[{\"version\":1,\"at_ms\":1,\"data\":{\"text\":{\"text\":\"start\"}}}]}} \r\n \n",
    });
    defer a.free(raw);
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = raw });
    var expected = try pi.parseSession(a, raw);
    defer expected.deinit();
    for ([_][]const u8{ " part two", " part three", " shared", pad }, 0..) |text, i| {
        const initial = try tmp.dir.statFile(io, name, .{});
        const events = [_]schema.Event{.{ .at_ms = 2, .data = .{ .text = .{ .text = text } }, .pi_assistant_end = i == 3 }};
        const old = try pi.writeSessionAlloc(a, &expected);
        defer a.free(old);
        try appendEvents(&expected, &events);
        const canonical = try pi.writeSessionAlloc(a, &expected);
        defer a.free(canonical);

        // Keep an open snapshot on the third update. On the last, the
        // journal would cost more than a new file even without a reader.
        const reader = if (i == 2) try append_log.openView(tmp.dir, name) else null;
        defer if (reader) |held| held.close(io);
        try std.testing.expect(try publishEvents(a, a, tmp.dir, "s", &events));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, name ++ ".lock", .{}));
        const actual = try read(a, tmp.dir, name);
        defer a.free(actual);
        try std.testing.expectEqualStrings(canonical, actual);
        const stat = try tmp.dir.statFile(io, name, .{});
        if (reader) |held| {
            try std.testing.expect(stat.inode != initial.inode);
            const snapshot = try iog.readFileAllocHandle(a, held, pi.max_session_bytes);
            defer a.free(snapshot);
            try std.testing.expectEqualStrings(old, snapshot);
        } else if (i == 3) {
            try std.testing.expect(stat.inode != initial.inode);
        } else try std.testing.expectEqual(initial.inode, stat.inode);
    }
}

test "RAM-28 stale same-length source cannot replace the winning revision or leave partial data" {
    const a = std.testing.allocator;
    const io = iog.get();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"extension\":1}\n";
    const newer = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"extension\":2}\n";
    const name = "s.jsonl";
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = first });
    var summary = try readSummary(a, a, tmp.dir, name);
    defer summary.session.deinit();
    const events = [_]schema.Event{.{ .at_ms = 1, .data = .{ .text = .{ .text = "loser" } } }};
    var edit = Edit{ .original_count = 0 };
    try appendTracked(&summary.session, &events, &edit);
    const update = try Update.prepare(tmp.dir, name, &summary, edit);
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = newer });
    try std.testing.expectError(error.SessionChanged, secure.atomicWriteAtFn(tmp.dir, name, update, Update.write));
    const lock = try PublishLock.acquire(a, tmp.dir, name);
    defer lock.release(a, tmp.dir);
    try std.testing.expectError(error.SessionBusy, publishEvents(a, a, tmp.dir, "s", &events));
    const actual = try read(a, tmp.dir, name);
    defer a.free(actual);
    try std.testing.expectEqualStrings(newer, actual);
}

test "canonical document appends without flattening unknown fields or branches" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw =
        "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"/\",\"plugin\":{\"key\":42}}\n" ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"old\"}]},\"extra\":{\"keep\":true}}\n" ++
        "{\"type\":\"custom\",\"id\":\"b\",\"parentId\":null,\"customType\":\"pz.cursor\",\"data\":{\"version\":1}}\n";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
    var session = try load(alloc, tmp.dir, "s");
    defer session.deinit();
    try appendEvents(&session, &.{
        .{ .at_ms = 2, .data = .{ .prompt = .{ .text = "new" } } },
        .{ .at_ms = 3, .data = .{ .text = .{ .text = "reply" } } },
    });
    try save(alloc, tmp.dir, "s", &session);
    const bytes = try read(alloc, tmp.dir, "s.jsonl");
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.startsWith(u8, bytes, raw));
    const events = try interop.importEvents(alloc, &session);
    defer interop.freeEvents(alloc, events);
    try std.testing.expectEqual(@as(usize, 3), events.len);
    const cursor = events[0].custom orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), cursor.len);
    const metadata = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ cursor[0].custom_type, cursor[0].data_json });
    defer alloc.free(metadata);
    try @import("../../test/helpers.zig").expectSnapText(@src(), "pz.cursor:{\"version\":1}", metadata);
    try std.testing.expectEqualStrings("new", events[1].data.prompt.text);
    try std.testing.expectEqualStrings("reply", events[2].data.text.text);
    try std.testing.expectEqual(@as(i64, 3), events[2].at_ms);
}

test "B6-F4 revision digest matches the loader at hash and read boundaries and propagates read failures" {
    var bytes: [3 * 8192 + 64]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i ^ (i >> 8));
    for ([_]usize{ 0, 1, 15, 16, 17, 47, 48, 49, 8191, 8192, 8193, 24576, 24577, 24591, 24624, 24625 }) |len| {
        var exact = std.Io.Reader.fixed(bytes[0..len]);
        try std.testing.expectEqual(digest(bytes[0..len]), try digestReader(&exact, len));
        var over = std.Io.Reader.fixed(bytes[0 .. len + 1]);
        try std.testing.expectError(error.StreamTooLong, digestReader(&over, len));
    }
    var failed = std.Io.Reader.failing;
    failed.buffer = bytes[0..8192];
    failed.end = failed.buffer.len;
    try std.testing.expectError(error.ReadFailed, digestReader(&failed, bytes.len));
}

test "canonical publication rejects stale writers without replacing source" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session = try init(alloc, "s");
    defer session.deinit();
    try appendEvents(&session, &.{.{ .data = .{ .text = .{ .text = "original" } } }});
    try saveExclusive(alloc, tmp.dir, "s", &session);
    var stale = try load(alloc, tmp.dir, "s");
    defer stale.deinit();
    try appendEvents(&session, &.{.{ .data = .{ .text = .{ .text = "newer" } } }});
    try save(alloc, tmp.dir, "s", &session);
    const before = try read(alloc, tmp.dir, "s.jsonl");
    defer alloc.free(before);
    try appendEvents(&stale, &.{.{ .data = .{ .text = .{ .text = "stale" } } }});
    try std.testing.expectError(error.SessionChanged, save(alloc, tmp.dir, "s", &stale));
    try std.testing.expectError(error.PathAlreadyExists, saveExclusive(alloc, tmp.dir, "s", &session));
    const after = try read(alloc, tmp.dir, "s.jsonl");
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "canonical new file is withheld and exclusive lock prevents publication" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session = try init(alloc, "s");
    defer session.deinit();
    // Pi 1.4.0 `_hasConversation`: no user/assistant message, no file.
    try appendEvents(&session, &.{.{ .at_ms = 1, .name = "n", .data = .{ .noop = {} } }});
    try std.testing.expectError(error.NoAssistantOutput, saveExclusive(alloc, tmp.dir, "s", &session));
    try std.testing.expectError(error.FileNotFound, load(alloc, tmp.dir, "s"));
    try appendEvents(&session, &.{.{ .data = .{ .prompt = .{ .text = "unanswered" } } }});
    try appendEvents(&session, &.{.{ .data = .{ .text = .{ .text = "answer" } } }});
    const lock = try tmp.dir.createFile(iog.get(), "s.jsonl.lock", .{ .exclusive = true });
    lock.close(iog.get());
    try std.testing.expectError(error.SessionBusy, save(alloc, tmp.dir, "s", &session));
    try std.testing.expectError(error.FileNotFound, load(alloc, tmp.dir, "s"));
}

test "P17 native message times survive streaming and completion" {
    const alloc = std.testing.allocator;
    var session = try init(alloc, "clock");
    defer session.deinit();
    const first: i64 = 1767323045123;
    try appendEvents(&session, &.{
        .{ .at_ms = first, .data = .{ .prompt = .{ .text = "check" } } },
        .{ .at_ms = first + 1, .data = .{ .text = .{ .text = "looking" } }, .pi_response_pending = true },
    });
    try appendEvents(&session, &.{
        .{ .at_ms = first + 2, .data = .{ .tool_call = .{ .id = "c", .name = "read", .args = "{}" } } },
        .{ .at_ms = first + 3, .data = .{ .stop = .{ .reason = .tool } } },
        .{ .at_ms = first + 4, .data = .{ .tool_result = .{ .id = "c", .output = "ok" } } },
    });
    try appendEvents(&session, &.{
        .{ .at_ms = first + 5, .data = .{ .text = .{ .text = "part" } }, .pi_response_pending = true },
    });
    const final: @import("../providers/api.zig").PiAssistant = .{
        .api = "api",
        .provider = "provider",
        .model = "model",
        .content = &.{.{ .text = "complete" }},
        .stop_reason = .done,
    };
    try appendEvents(&session, &.{
        .{ .at_ms = first + 6, .data = .{ .stop = .{ .reason = .done } }, .pi_assistant = &final },
    });

    try appendEvents(&session, &.{
        .{ .at_ms = first + 7, .data = .{ .prompt = .{ .text = "again" } } },
        .{ .at_ms = first + 8, .data = .{ .stop = .{ .reason = .done } }, .pi_assistant = &final },
    });
    const bytes = try pi.writeSessionAlloc(alloc, &session);
    defer alloc.free(bytes);
    var saved = try pi.parseSession(alloc, bytes);
    defer saved.deinit();
    const roles = [_][]const u8{ "user", "assistant", "toolResult", "assistant", "user", "assistant" };
    const times = [_]i64{ first, first + 1, first + 4, first + 5, first + 7, first + 8 };
    var i: usize = 0;
    for (saved.entries.items) |entry| {
        const msg = entry.messageObject() orelse continue;
        try std.testing.expect(i < roles.len);
        try std.testing.expectEqualStrings(roles[i], entry.messageRole().?);
        try std.testing.expectEqual(times[i], pi.isoToUnixMs(entry.timestamp().?).?);
        const stamp = msg.get("timestamp") orelse return error.MissingMessageTimestamp;
        const ms = switch (stamp) {
            .integer => |n| n,
            .number_string => |s| try std.fmt.parseInt(i64, s, 10),
            else => return error.InvalidMessageTimestamp,
        };
        try std.testing.expectEqual(times[i], ms);
        i += 1;
    }
    try std.testing.expectEqual(roles.len, i);
}

test "P17 native message times leave undated events undated" {
    var session = try init(std.testing.allocator, "undated");
    defer session.deinit();
    try appendEvents(&session, &.{
        .{ .data = .{ .prompt = .{ .text = "check" } } },
        .{ .data = .{ .text = .{ .text = "done" } }, .pi_response_pending = true },
    });
    try appendEvents(&session, &.{
        .{ .at_ms = 42, .data = .{ .stop = .{ .reason = .done } } },
    });
    for (session.entries.items[0..2]) |entry| {
        try std.testing.expect(!entry.messageObject().?.contains("timestamp"));
    }
}

test "canonical native state images and usage remain readable as Pi messages" {
    const alloc = std.testing.allocator;
    var session = try init(alloc, "state");
    defer session.deinit();
    const images = [_]schema.ImagePart{.{ .mime_type = "image/png", .data = "aW1hZ2U=" }};
    try appendEvents(&session, &.{
        .{ .state = .{ .provider = "hub", .model = "deepseek", .thinking = "high" }, .data = .{ .prompt = .{ .text = "look", .images = &images } } },
        .{ .data = .{ .text = .{ .text = "seen" } } },
        .{ .data = .{ .usage = .{ .in_tok = 12, .out_tok = 3, .tot_tok = 15 } } },
        .{ .data = .{ .stop = .{ .reason = .done } } },
    });
    try std.testing.expectEqualStrings("hub", session.entries.items[0].modelProvider().?);
    try std.testing.expectEqualStrings("high", session.entries.items[1].thinkingLevel().?);
    try std.testing.expectEqualStrings("aW1hZ2U=", session.entries.items[2].messageContent().?.items[1].object.get("data").?.string);
    const assistant = session.entries.items[3].messageObject().?;
    try std.testing.expectEqualStrings("hub", assistant.get("provider").?.string);
    try std.testing.expectEqualStrings("deepseek", assistant.get("model").?.string);
    const events = try interop.importEvents(alloc, &session);
    defer interop.freeEvents(alloc, events);
    try std.testing.expectEqualStrings("high", events[0].state.?.thinking);
    try std.testing.expectEqualStrings("aW1hZ2U=", events[0].data.prompt.images.?[0].data);
    try std.testing.expectEqual(@as(u64, 15), events[2].data.usage.tot_tok);
    const duplicate_seed = try nextId(&session, 0);
    try pi.appendEntry(&session, try pi.newCustom(session.allocator(), duplicate_seed, leaf(&session), session.header.timestamp, "test", null));
    try std.testing.expect(!std.mem.eql(u8, duplicate_seed, try nextId(&session, 0)));
}

test "canonical continuation rejects abandoned or stopped assistant without mutation" {
    const alloc = std.testing.allocator;
    const header = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"/\"}\n";
    const fixtures = [_][]const u8{
        header ++
            "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"abandoned\"}]}}\n" ++
            "{\"type\":\"message\",\"id\":\"b\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"selected\"}}\n" ++
            "{\"type\":\"custom\",\"id\":\"c\",\"parentId\":\"b\",\"customType\":\"pz.events\",\"data\":{\"version\":1,\"entryIds\":[],\"events\":[],\"openAssistantId\":\"a\"}}\n",
        header ++
            "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"finished\"}],\"stopReason\":\"stop\"}}\n" ++
            "{\"type\":\"custom\",\"id\":\"c\",\"parentId\":\"a\",\"customType\":\"pz.events\",\"data\":{\"version\":1,\"entryIds\":[],\"events\":[],\"openAssistantId\":\"a\"}}\n",
        header ++
            "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"previous turn\"}]}}\n" ++
            "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\",\"message\":{\"role\":\"user\",\"content\":\"new turn\"}}\n" ++
            "{\"type\":\"custom\",\"id\":\"c\",\"parentId\":\"b\",\"customType\":\"pz.events\",\"data\":{\"version\":1,\"entryIds\":[],\"events\":[],\"openAssistantId\":\"a\"}}\n",
        header ++
            "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"old assistant\"}]}}\n" ++
            "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"new assistant\"}]}}\n" ++
            "{\"type\":\"custom\",\"id\":\"c\",\"parentId\":\"b\",\"customType\":\"pz.events\",\"data\":{\"version\":1,\"entryIds\":[],\"events\":[],\"openAssistantId\":\"a\"}}\n",
    };
    for (fixtures) |raw| {
        var session = try pi.parseSession(alloc, raw);
        defer session.deinit();
        const before = try pi.writeSessionAlloc(alloc, &session);
        defer alloc.free(before);
        try std.testing.expectError(error.MalformedSessionMetadata, appendEvents(&session, &.{
            .{ .data = .{ .text = .{ .text = "must not replace old branch" } } },
        }));
        const after = try pi.writeSessionAlloc(alloc, &session);
        defer alloc.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
}

test "canonical append sanitizes new Pi text before serialization" {
    const alloc = std.testing.allocator;
    const utf8_case = @import("../../test/utf8_case.zig");
    var session = try init(alloc, "utf8");
    defer session.deinit();
    try appendEvents(&session, &.{.{ .data = .{ .text = .{ .text = "first reply" } } }});
    try appendEvents(&session, &.{.{ .data = .{ .tool_result = .{
        .id = "call-bad",
        .output = utf8_case.bad_tool_out[0..],
    } } }});
    const bytes = try pi.writeSessionAlloc(alloc, &session);
    defer alloc.free(bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(bytes));
    var reread = try pi.parseSession(alloc, bytes);
    defer reread.deinit();
    for (reread.entries.items) |entry| {
        if (!std.mem.eql(u8, entry.messageRole() orelse "", "toolResult")) continue;
        const text = entry.messageContent().?.items[0].object.get("text").?;
        try std.testing.expect(text == .string);
        try std.testing.expectEqualStrings(utf8_case.lossy_tool_out, text.string);
    }
    const events = try interop.importEvents(alloc, &reread);
    defer interop.freeEvents(alloc, events);
    try std.testing.expectEqualStrings(utf8_case.lossy_tool_out, events[1].data.tool_result.output);
}

test "same-folder explicit sessions retain an empty header and preserve existing history" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try ensureStarted(a, tmp.dir, "original");
    var prior = try load(a, tmp.dir, "original");
    defer prior.deinit();
    try std.testing.expectEqual(@as(usize, 0), prior.entries.items.len);
    try appendEvents(&prior, &.{schema.nameEvent("Keep my name")});
    try save(a, tmp.dir, "original", &prior);
    const saved = try read(a, tmp.dir, "original.jsonl");
    defer a.free(saved);
    try ensureStarted(a, tmp.dir, "original");
    try std.testing.expectError(error.PathAlreadyExists, createEmpty(a, tmp.dir, "original"));
    try createEmpty(a, tmp.dir, "sibling");
    const after = try read(a, tmp.dir, "original.jsonl");
    defer a.free(after);
    try std.testing.expectEqualStrings(saved, after);
    var next = try load(a, tmp.dir, "sibling");
    defer next.deinit();
    try std.testing.expectEqualStrings("sibling", next.header.id);
    try std.testing.expectEqualStrings(prior.header.cwd, next.header.cwd);
}

test "PZZ Pi shell history stores a single canonical command with owned metadata" {
    const a = std.testing.allocator;
    var doc = try init(a, "command");
    defer doc.deinit();
    const ev: schema.Event = .{ .at_ms = 243, .data = .{ .tool_result = .{
        .id = "",
        .output = "printed",
        .bash = .{ .command = "printf printed", .exit_code = 7, .truncated = true, .full_output_path = "output.log", .exclude_from_context = true },
    } } };
    try appendEvents(&doc, &.{ev});
    try std.testing.expectEqual(@as(usize, 1), doc.entries.items.len);
    const message = doc.entries.items[0].messageObject().?;
    try std.testing.expectEqualStrings("bashExecution", message.get("role").?.string);
    try std.testing.expectEqualStrings("243", message.get("timestamp").?.number_string);
    try std.testing.expectEqualStrings("printed", message.get("output").?.string);
    try std.testing.expect(message.get("excludeFromContext").?.bool);
    try std.testing.expect(message.get("toolCallId") == null);
    const owned = blk: {
        const replay = try interop.importEvents(a, &doc);
        defer interop.freeEvents(a, replay);
        try std.testing.expectEqual(@as(usize, 1), replay.len);
        break :blk try replay[0].dupe(a);
    };
    defer owned.free(a);
    const meta = owned.data.tool_result.bash.?;
    try std.testing.expect(meta.exclude_from_context and meta.truncated);
    try std.testing.expectEqualStrings("printf printed", meta.command);
    try std.testing.expectEqualStrings("output.log", meta.full_output_path.?);
    try std.testing.expectEqual(@as(i64, 7), meta.exit_code.?);
    try std.testing.expectEqual(@as(i64, 243), owned.at_ms);
}
