//! An offset index of a session file.
//!
//! The session file is the state. This reads it once, in `chunk_len` pieces,
//! and keeps one `Line` (offset, length, kind) per line: 24 bytes for a line
//! of any size, so a 158 MB session with a few thousand entries costs a few
//! hundred KiB. Nothing holds a whole file or a whole line. A view over the
//! session (the transcript, the model's context) reads the lines it needs by
//! offset (`readLine`) and leaves the rest on disk.
//!
//! A line's kind comes from the first `head_len` bytes of the line, where pi
//! writes `type`, `id`, `parentId`, `timestamp` and the message's `role`. A
//! line whose role is further in is `other`: it is read like any entry, only
//! never recognised as a tool result.
//!
//! The torn-last-line rule is the one `listing.zig` states, for the two
//! readers: a last line with no newline at the end of the file is TORN. It
//! is indexed (its offset and length are real, `Line.torn` is set) and no
//! view shows it and no count includes it, whatever its kind and however
//! much of it parses; the session document refuses such a file the same
//! way (`TornSessionLine`).
//!
//! The index is incremental: `Builder.step` reads at most the number of chunks
//! it is given, so a UI loop can build it in slices; `build` runs it to the
//! end. A file that grows while it is read is indexed up to the bytes read.
//! `buildFile` and `readLine` take the open file, so the offsets are read
//! from the very file they were taken from, also when a writer replaces the
//! name in between (pz publishes by rename).
//!
//! What is left of a single reader (batch 6, B6-F1): `Builder` has its own
//! read loop beside `listing.Scan`. The chunk size is shared.
const std = @import("std");
const iog = @import("iog");
const secure = @import("../fs_secure.zig");
const listing = @import("listing.zig");
const Allocator = std.mem.Allocator;

/// The size `listing` reads in: one chunk size for both readers.
pub const chunk_len: usize = listing.chunk_len;
/// The bytes of a line the kind is read from.
pub const head_len: usize = 512;

pub const Kind = enum(u8) {
    /// Only whitespace.
    blank,
    /// A line that is not a JSON object.
    bad,
    /// The session header.
    header,
    /// A `message` entry whose role is `user` or `assistant`.
    chat,
    /// A `message` entry whose role is `toolResult`: the lines that grow to
    /// megabytes.
    tool_result,
    /// pz's native event record (`custom`, `pz.events`): it repeats the
    /// events of the entries before it, tool outputs included, so it grows
    /// with them.
    native_events,
    /// Any other entry, or a message whose role is not in the head.
    other,
};

pub const Line = struct {
    /// The offset of the line's first byte.
    off: u64,
    /// The bytes of the line, its newline excluded (a CR before it is part of
    /// the line).
    len: u64,
    kind: Kind,
    /// The last line of a file that has no newline after it.
    torn: bool = false,
};

pub const Index = struct {
    lines: []Line,
    /// The bytes read: the end of the last line.
    size: u64,

    pub fn deinit(self: *Index, alloc: Allocator) void {
        alloc.free(self.lines);
        self.* = undefined;
    }

    /// The bytes of the lines of kind `kind`.
    pub fn bytesOf(self: *const Index, kind: Kind) u64 {
        var total: u64 = 0;
        for (self.lines) |line| {
            if (line.kind == kind) total += line.len;
        }
        return total;
    }
};

/// The kind of a line from its first bytes.
pub fn classify(head: []const u8) Kind {
    const text = std.mem.trimStart(u8, head, " \t\r");
    if (text.len == 0) return .blank;
    if (text[0] != '{') return .bad;
    const type_at = std.mem.indexOf(u8, text, "\"type\":") orelse return .other;
    var rest = std.mem.trimStart(u8, text[type_at + "\"type\":".len ..], " ");
    if (rest.len == 0 or rest[0] != '"') return .other;
    rest = rest[1..];
    if (std.mem.startsWith(u8, rest, "session\"")) return .header;
    if (std.mem.startsWith(u8, rest, "custom\"")) {
        return if (std.mem.indexOf(u8, text, "\"customType\":\"pz.events\"") != null) .native_events else .other;
    }
    if (!std.mem.startsWith(u8, rest, "message\"")) return .other;
    const role_at = std.mem.indexOf(u8, text, "\"role\":") orelse return .other;
    var role = std.mem.trimStart(u8, text[role_at + "\"role\":".len ..], " ");
    if (role.len == 0 or role[0] != '"') return .other;
    role = role[1..];
    if (std.mem.startsWith(u8, role, "toolResult\"")) return .tool_result;
    if (std.mem.startsWith(u8, role, "user\"") or std.mem.startsWith(u8, role, "assistant\"")) return .chat;
    return .other;
}

/// The index of a file, built a few chunks at a time.
pub const Builder = struct {
    alloc: Allocator,
    file: std.Io.File,
    /// `deinit` closes the file (opened by `open`).
    owned: bool = false,
    pos: u64 = 0,
    lines: std.ArrayList(Line) = .empty,
    /// The line being read.
    line_off: u64 = 0,
    head: [head_len]u8 = undefined,
    head_n: usize = 0,
    done: bool = false,
    chunk: [chunk_len]u8 = undefined,

    pub fn open(alloc: Allocator, dir: std.Io.Dir, name: []const u8) !*Builder {
        const file = try secure.openConfined(dir, name, .{ .mode = .read_only });
        errdefer file.close(iog.get());
        const self = try Builder.start(alloc, file);
        self.owned = true;
        return self;
    }

    /// Index an open file. The caller keeps the file open and closes it.
    pub fn start(alloc: Allocator, file: std.Io.File) !*Builder {
        const self = try alloc.create(Builder);
        self.* = .{ .alloc = alloc, .file = file };
        return self;
    }

    pub fn deinit(self: *Builder) void {
        if (self.owned) self.file.close(iog.get());
        self.lines.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    /// Read at most `max_chunks` chunks. True when the file is done.
    pub fn step(self: *Builder, max_chunks: usize) !bool {
        var n: usize = 0;
        while (!self.done and n < max_chunks) : (n += 1) {
            const got = try self.file.readPositionalAll(iog.get(), &self.chunk, self.pos);
            try self.feed(self.chunk[0..got], self.pos);
            self.pos += got;
            // A short read is the end of the file.
            if (got < self.chunk.len) {
                try self.endFile();
                self.done = true;
            }
        }
        return self.done;
    }

    fn feed(self: *Builder, bytes: []const u8, base: u64) !void {
        var at: usize = 0;
        while (at < bytes.len) {
            const nl = std.mem.indexOfScalarPos(u8, bytes, at, '\n');
            const end = nl orelse bytes.len;
            self.takeHead(bytes[at..end]);
            if (nl) |i| {
                try self.endLine(base + i, false);
                at = i + 1;
                self.line_off = base + at;
            } else break;
        }
    }

    /// The part of the line in `piece`.
    fn takeHead(self: *Builder, piece: []const u8) void {
        if (self.head_n >= head_len) return;
        const n = @min(head_len - self.head_n, piece.len);
        @memcpy(self.head[self.head_n..][0..n], piece[0..n]);
        self.head_n += n;
    }

    /// The line ends at file offset `end`: at its newline, or, `torn`, at the
    /// end of the file.
    fn endLine(self: *Builder, end: u64, torn: bool) !void {
        const len = end - self.line_off;
        const kind = classify(self.head[0..self.head_n]);
        try self.lines.append(self.alloc, .{ .off = self.line_off, .len = len, .kind = kind, .torn = torn });
        self.head_n = 0;
    }

    /// The file ends: a last line without its newline is torn.
    fn endFile(self: *Builder) !void {
        if (self.pos > self.line_off) try self.endLine(self.pos, true);
    }

    /// The index so far; the builder keeps nothing of it.
    pub fn finish(self: *Builder) !Index {
        std.debug.assert(self.done);
        return .{ .lines = try self.lines.toOwnedSlice(self.alloc), .size = self.pos };
    }
};

/// Index the whole of `name` in `dir`.
pub fn build(alloc: Allocator, dir: std.Io.Dir, name: []const u8) !Index {
    const builder = try Builder.open(alloc, dir, name);
    defer builder.deinit();
    while (!try builder.step(64)) {}
    return builder.finish();
}

/// Index the whole of an open file (the caller closes it). A view that reads
/// lines by these offsets reads them from the same handle.
pub fn buildFile(alloc: Allocator, file: std.Io.File) !Index {
    const builder = try Builder.start(alloc, file);
    defer builder.deinit();
    while (!try builder.step(64)) {}
    return builder.finish();
}

/// Read line `line` of the file into `out` (replaced). The caller bounds
/// `line.len`.
pub fn readLine(alloc: Allocator, file: std.Io.File, line: Line, out: *std.ArrayList(u8)) !void {
    out.clearRetainingCapacity();
    const len = std.math.cast(usize, line.len) orelse return error.OutOfMemory;
    try out.resize(alloc, len);
    const got = try file.readPositionalAll(iog.get(), out.items, line.off);
    if (got != len) return error.ShortRead;
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn indexBytes(bytes: []const u8) !Index {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = bytes });
    return build(testing.allocator, tmp.dir, "s.jsonl");
}

const hdr = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}";
const usr = "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{\"role\":\"user\",\"content\":\"hi\"}}";
const tool = "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\",\"timestamp\":\"2026-01-01T00:00:02.000Z\",\"message\":{\"role\":\"toolResult\",\"toolCallId\":\"c\",\"content\":[{\"type\":\"text\",\"text\":\"out\"}]}}";

test "INDEX offsets, lengths and kinds of a small file, CRLF, blank lines and a last line without a newline" {
    const raw = hdr ++ "\r\n" ++ usr ++ "\n\n" ++ tool ++ "\nnot json\n{\"type\":\"label\",\"id\":\"l\"}";
    var idx = try indexBytes(raw);
    defer idx.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 6), idx.lines.len);
    const want = [_]Kind{ .header, .chat, .blank, .tool_result, .bad, .other };
    var off: u64 = 0;
    for (idx.lines, want) |line, kind| {
        try testing.expectEqual(kind, line.kind);
        try testing.expectEqual(off, line.off);
        // Each line's bytes are what the file holds there.
        const text = raw[@intCast(line.off)..][0..@intCast(line.len)];
        try testing.expect(std.mem.indexOfScalar(u8, text, '\n') == null);
        off = line.off + line.len + 1;
    }
    try testing.expectEqual(@as(u64, raw.len), idx.size);
    // The CR of the first line is part of it.
    try testing.expectEqual(@as(u64, hdr.len + 1), idx.lines[0].len);
}

test "INDEX lines that straddle the chunk boundary keep their offsets and kinds" {
    const alloc = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, hdr ++ "\n");
    // A tool result of 3 chunks, then lines that begin just before and just
    // after the boundaries.
    try raw.appendSlice(alloc, tool[0 .. tool.len - 4]);
    try raw.appendNTimes(alloc, 'x', 3 * chunk_len);
    try raw.appendSlice(alloc, "\"}]}}\n");
    var want_offs: std.ArrayList(u64) = .empty;
    defer want_offs.deinit(alloc);
    const prefix = "{\"type\":\"label\",\"id\":\"";
    // A chat line that starts 7 bytes before a boundary, exactly at one, and
    // 3 bytes before the next.
    for ([_]usize{ 7, 0, 3 }) |back| {
        var boundary = (raw.items.len / chunk_len + 1) * chunk_len;
        while (boundary < raw.items.len + prefix.len + 3 + back) boundary += chunk_len;
        const target = boundary - back;
        try raw.appendSlice(alloc, prefix);
        try raw.appendNTimes(alloc, 'f', target - raw.items.len - 3);
        try raw.appendSlice(alloc, "\"}\n");
        try testing.expectEqual(target, raw.items.len);
        try want_offs.append(alloc, raw.items.len);
        try raw.appendSlice(alloc, usr ++ "\n");
    }
    var idx = try indexBytes(raw.items);
    defer idx.deinit(alloc);
    try testing.expectEqual(Kind.tool_result, idx.lines[1].kind);
    try testing.expect(idx.lines[1].len > 3 * chunk_len);
    var chat: usize = 0;
    for (idx.lines) |line| {
        if (line.kind != .chat) continue;
        try testing.expectEqual(want_offs.items[chat], line.off);
        try testing.expectEqualStrings(usr, raw.items[@intCast(line.off)..][0..@intCast(line.len)]);
        chat += 1;
    }
    try testing.expectEqual(@as(usize, 3), chat);
}

test "INDEX memory does not grow with the bytes of the lines" {
    const alloc = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, hdr ++ "\n");
    for (0..20) |_| {
        try raw.appendSlice(alloc, usr ++ "\n");
        try raw.appendSlice(alloc, tool[0 .. tool.len - 4]);
        try raw.appendNTimes(alloc, 'x', 512 * 1024);
        try raw.appendSlice(alloc, "\"}]}}\n");
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw.items });
    var counting = testing.FailingAllocator.init(alloc, .{});
    var idx = try build(counting.allocator(), tmp.dir, "s.jsonl");
    defer idx.deinit(counting.allocator());
    try testing.expectEqual(@as(usize, 41), idx.lines.len);
    // 10 MB of file, a few KiB of index (the builder's own buffers are the
    // chunk and the head).
    try testing.expect(counting.allocated_bytes < 256 * 1024);
    try testing.expectEqual(@as(u64, raw.items.len), idx.size);
    try testing.expect(idx.bytesOf(.tool_result) > 10 * 1024 * 1024);
}

test "INDEX is incremental: a step reads at most the chunks it is given" {
    const alloc = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    for (0..400) |_| try raw.appendSlice(alloc, usr ++ "\n");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw.items });
    const builder = try Builder.open(alloc, tmp.dir, "s.jsonl");
    defer builder.deinit();
    var steps: usize = 0;
    var last: usize = 0;
    while (!try builder.step(1)) : (steps += 1) {
        try testing.expect(builder.lines.items.len >= last);
        last = builder.lines.items.len;
    }
    try testing.expect(steps >= raw.items.len / chunk_len);
    try testing.expectEqual(@as(usize, 400), builder.lines.items.len);
}

test "INDEX pz's native event records are their own kind" {
    const raw = hdr ++ "\n" ++
        "{\"type\":\"custom\",\"id\":\"c\",\"parentId\":\"b\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"customType\":\"pz.events\",\"data\":{\"version\":1,\"events\":[]}}\n" ++
        "{\"type\":\"custom\",\"id\":\"d\",\"parentId\":\"c\",\"customType\":\"web-search-results\",\"data\":{}}\n";
    var idx = try indexBytes(raw);
    defer idx.deinit(testing.allocator);
    try testing.expectEqual(Kind.native_events, idx.lines[1].kind);
    try testing.expectEqual(Kind.other, idx.lines[2].kind);
}

test "INDEX one chunk size for both readers" {
    try testing.expectEqual(listing.chunk_len, chunk_len);
}

test "INDEX a last line without its newline is torn, a tool result cut at the chunk boundary too" {
    const alloc = testing.allocator;
    // Terminated lines are not torn.
    var whole = try indexBytes(hdr ++ "\n" ++ usr ++ "\n");
    defer whole.deinit(alloc);
    try testing.expect(!whole.lines[0].torn and !whole.lines[1].torn);

    // The last line, a tool result, ends exactly at the chunk boundary.
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, hdr ++ "\n" ++ usr ++ "\n");
    const start = raw.items.len;
    try raw.appendSlice(alloc, tool[0 .. tool.len - 4]);
    try raw.appendNTimes(alloc, 'x', chunk_len - raw.items.len);
    try testing.expectEqual(chunk_len, raw.items.len);
    var cut = try indexBytes(raw.items);
    defer cut.deinit(alloc);
    try testing.expectEqual(@as(usize, 3), cut.lines.len);
    const last = cut.lines[2];
    try testing.expectEqual(Kind.tool_result, last.kind);
    try testing.expect(last.torn);
    try testing.expectEqual(@as(u64, start), last.off);
    try testing.expectEqual(@as(u64, chunk_len - start), last.len);
    try testing.expect(!cut.lines[1].torn);
    // Terminated, the same line is not torn.
    try raw.appendSlice(alloc, "\"}]}}\n");
    var done = try indexBytes(raw.items);
    defer done.deinit(alloc);
    try testing.expect(!done.lines[2].torn);
}
