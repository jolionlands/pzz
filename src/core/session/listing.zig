//! The facts a session picker shows, read from a session file without loading
//! the file.
//!
//! Pi 1.4.0's `buildSessionInfo` (`session-manager.js`) streams a session
//! file line by line and keeps: the header (`id`, `cwd`, `parentSession`,
//! `timestamp`), the latest `session_info` name, the number of `message`
//! entries, the first user message, the text of the user and assistant
//! messages (`allMessagesText`) and the last activity time. The picker shows
//! those and nothing else, so this reads those and nothing else, and every
//! byte it holds is bounded whatever the size of the file:
//!
//! - The file is read in `chunk_len` pieces. Nothing holds a whole file or a
//!   whole line; the JSON tokenizer (`std.json.Scanner`) is fed piece by piece.
//! - A line is tokenized only as far as its facts need. An entry other than a
//!   session header, a message or a `session_info` stops at its `type`; a
//!   message whose role is not `user` or `assistant` (a tool result, the
//!   usual multi-megabyte line) stops at its `role`. The rest of such a line
//!   is skipped to its newline without being tokenized, so such a line counts
//!   on the strength of its prefix, once its newline is read.
//! - A last line with no newline at the end of the file is TORN, and a torn
//!   line never counts, whatever its role and however much of it parses: it
//!   is a bad line. The session document refuses such a file the same way
//!   (`TornSessionLine`), and `index.zig` follows this rule (`Line.torn`).
//! - Kept texts are capped: the title and the name at `title_max` bytes, the
//!   search text at `search_max`, the folder at `cwd_max`, each cut back to a
//!   whole UTF-8 sequence.
//! - The scan is resumable: `step` reads at most the number of chunks it is
//!   given and returns, so a UI loop can read a 158 MB session in slices and
//!   still take keys between them.
//! - After `init` nothing allocates: the tokenizer's nesting stack lives in a
//!   fixed buffer, and a line nested deeper than it holds is a line that does
//!   not parse.
const std = @import("std");
const iog = @import("iog");
const secure = @import("../fs_secure.zig");
const pi_format = @import("pi_format.zig");

pub const chunk_len: usize = 64 * 1024;
/// The bytes of a title or a name a row keeps.
pub const title_max: usize = 512;
/// The bytes of message text the picker's search reads. pi's search reads
/// every message of a session (`allMessagesText`); a row holds this many
/// bytes of it, in the picker's memory until it closes. 16 KiB is a screen
/// of text per message for the first dozen messages: a word deeper than that
/// into a long session is not found by the picker's search. A folder of 2,400
/// sessions holds at most 40 MB of it.
pub const search_max: usize = 16 * 1024;
pub const cwd_max: usize = 4096;
pub const parent_max: usize = 4096;
/// The text one message line may contribute: enough for the rest of the
/// search text and a title.
const line_text_max: usize = search_max + title_max;
/// Nesting the tokenizer tracks: one bit per level.
const stack_bytes: usize = 256;

/// A text of at most `cap` bytes. Appending past the cap drops the excess.
pub fn Text(comptime cap: usize) type {
    return struct {
        buf: [cap]u8 = undefined,
        len: usize = 0,

        const Self = @This();

        pub fn append(self: *Self, bytes: []const u8) void {
            const n = @min(cap - self.len, bytes.len);
            @memcpy(self.buf[self.len..][0..n], bytes[0..n]);
            self.len += n;
        }

        pub fn set(self: *Self, bytes: []const u8) void {
            self.len = 0;
            self.append(bytes);
        }

        pub fn full(self: *const Self) bool {
            return self.len == cap;
        }

        /// The text, cut back to a whole UTF-8 sequence where the cap fell
        /// inside one.
        pub fn slice(self: *const Self) []const u8 {
            return wholeUtf8(self.buf[0..self.len]);
        }
    };
}

/// `s` without a UTF-8 sequence cut short at its end.
fn wholeUtf8(s: []const u8) []const u8 {
    var i = s.len;
    var back: usize = 0;
    while (i > 0 and back < 4) {
        i -= 1;
        back += 1;
        const b = s[i];
        if (b & 0xC0 == 0x80) continue;
        const need = std.unicode.utf8ByteSequenceLength(b) catch return s[0..i];
        return if (back >= need) s else s[0..i];
    }
    return s;
}

/// The first line of `text`, trimmed, the way a picker row shows a message.
fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const line = if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl| trimmed[0..nl] else trimmed;
    return std.mem.trim(u8, line, " \t\r");
}

/// What a session row shows, as the session's file reports it.
pub const Facts = struct {
    /// The first entry that parses is a session header. Pi lists only such
    /// files; a picker that lists the others shows them by their id.
    header: bool = false,
    cwd: Text(cwd_max) = .{},
    /// The header's `parentSession`: the file of the session this one was
    /// forked from.
    parent: Text(parent_max) = .{},
    /// The header's `timestamp`, in ms.
    created_ms: i64 = 0,
    /// The latest `session_info` name, its first line trimmed. Empty when
    /// there is none or the latest one cleared it (pi: `name?.trim() ||
    /// undefined`).
    name: Text(title_max) = .{},
    /// The first line of the first user message that has text.
    title: Text(title_max) = .{},
    titled: bool = false,
    /// The text of the user and assistant messages, each trimmed, joined
    /// with a space.
    search: Text(search_max) = .{},
    /// pi's `messageCount`: the `message` entries.
    msgs: u32 = 0,
    /// pi's last activity: the newest user or assistant message time
    /// (`message.timestamp`, else the entry's `timestamp`), in ms.
    last_ms: i64 = 0,
    /// The `totalTokens` of the assistant messages' usage.
    tokens: u64 = 0,
    /// The file's modification time, in ms.
    mtime_ms: i64 = 0,
    /// Lines that do not parse as JSON (pi skips them).
    bad_lines: u32 = 0,

    /// pi's `modified`: the last activity, else the header's time, else the
    /// file's modification time.
    pub fn modifiedMs(self: *const Facts) i64 {
        if (self.last_ms > 0) return self.last_ms;
        if (self.created_ms > 0) return self.created_ms;
        return self.mtime_ms;
    }

    pub fn named(self: *const Facts) bool {
        return self.name.len > 0;
    }
};

const Key = enum { other, type, timestamp, cwd, parent_session, name, message, role, content, usage, total_tokens, text };

const keys = std.StaticStringMap(Key).initComptime(.{
    .{ "type", .type },
    .{ "timestamp", .timestamp },
    .{ "cwd", .cwd },
    .{ "parentSession", .parent_session },
    .{ "name", .name },
    .{ "message", .message },
    .{ "role", .role },
    .{ "content", .content },
    .{ "usage", .usage },
    .{ "totalTokens", .total_tokens },
    .{ "text", .text },
});

const Kind = enum { other, session, message, session_info };

const kinds = std.StaticStringMap(Kind).initComptime(.{
    .{ "session", .session },
    .{ "message", .message },
    .{ "session_info", .session_info },
});

/// Where the string or number being read goes.
const Slot = enum { none, kind, ts, cwd, parent, name, role, msg_ts, text, blk_type, total };

/// Levels whose container and key the line keeps (the entry is level 1, its
/// message 2, the message's content array or usage 3, a content block 4).
const levels = 5;

/// The facts of one line, committed when the line ends or is cut short.
const Line = struct {
    kind: Text(24) = .{},
    ts: Text(40) = .{},
    role: Text(24) = .{},
    msg_ts: Text(32) = .{},
    total: Text(32) = .{},
    name: Text(title_max) = .{},
    text: Text(line_text_max) = .{},
    blk_type: Text(16) = .{},
    blk_start: usize = 0,
    blocks: u32 = 0,
    has_content: bool = false,
    /// The line holds bytes other than whitespace.
    seen: bool = false,

    depth: usize = 0,
    obj: [levels]bool = @splat(false),
    want_key: [levels]bool = @splat(false),
    key: [levels]Key = @splat(.other),
    key_buf: Text(32) = .{},
    slot: Slot = .none,
};

/// The scan of one session file. Reused from file to file with `open`.
pub const Scan = struct {
    file: ?std.Io.File = null,
    pos: u64 = 0,
    size: u64 = 0,
    done: bool = true,
    facts: Facts = .{},
    line: Line = .{},
    /// The rest of the current line is skipped: its facts are all in or it
    /// did not parse.
    skipping: bool = false,
    /// The current line's facts are all in and wait for its newline: they
    /// are committed when the line is terminated, dropped when the file ends
    /// inside it (a torn line).
    ready: bool = false,
    /// No line has been committed yet: the next one is the header or the
    /// file is not a session.
    header_pending: bool = true,
    stack_buf: [stack_bytes]u8 = undefined,
    fba: std.heap.FixedBufferAllocator = undefined,
    scanner: std.json.Scanner = undefined,
    chunk: [chunk_len]u8 = undefined,

    /// Start the scan of `name` in `dir`, dropping the facts of the last file.
    pub fn open(self: *Scan, dir: std.Io.Dir, name: []const u8) !void {
        self.close();
        const file = try secure.openConfined(dir, name, .{ .mode = .read_only });
        errdefer file.close(iog.get());
        const st = try file.stat(iog.get());
        self.file = file;
        self.pos = 0;
        self.size = st.size;
        self.done = false;
        self.facts = .{ .mtime_ms = @intCast(st.mtime.toMilliseconds()) };
        self.header_pending = true;
        self.resetLine();
    }

    pub fn close(self: *Scan) void {
        if (self.file) |file| file.close(iog.get());
        self.file = null;
        self.done = true;
    }

    /// Read at most `max_chunks` chunks. True when the file is done.
    pub fn step(self: *Scan, max_chunks: usize) !bool {
        var n: usize = 0;
        while (!self.done and n < max_chunks) : (n += 1) {
            const file = self.file orelse return true;
            const got = try file.readPositionalAll(iog.get(), &self.chunk, self.pos);
            if (got == 0) {
                self.endLine(false);
                self.close();
                break;
            }
            self.pos += got;
            self.feed(self.chunk[0..got]);
            // A short read is the end of the file: it ends here, without
            // another read to find that out.
            if (got < self.chunk.len and !self.done) {
                self.endLine(false);
                self.close();
            }
        }
        // A file that is not a session ends at its first entry.
        if (self.done) self.close();
        return self.done;
    }

    /// Scan the whole file.
    pub fn run(self: *Scan, dir: std.Io.Dir, name: []const u8) !void {
        try self.open(dir, name);
        defer self.close();
        while (!try self.step(16)) {}
    }

    fn resetLine(self: *Scan) void {
        self.line = .{};
        self.skipping = false;
        self.ready = false;
        self.fba = std.heap.FixedBufferAllocator.init(&self.stack_buf);
        self.scanner = std.json.Scanner.initStreaming(self.fba.allocator());
    }

    fn feed(self: *Scan, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0 and !self.done) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const piece = if (nl) |i| rest[0..i] else rest;
            if (!self.skipping) self.feedPiece(piece);
            if (nl) |i| {
                self.endLine(true);
                rest = rest[i + 1 ..];
            } else break;
        }
    }

    fn feedPiece(self: *Scan, piece: []const u8) void {
        if (!self.line.seen) {
            if (std.mem.indexOfNone(u8, piece, " \t\r") == null) return;
            self.line.seen = true;
        }
        self.scanner.feedInput(piece);
        self.tokens(false);
    }

    /// The newline closes the line (`terminated`); the end of the file closes
    /// a torn one.
    fn endLine(self: *Scan, terminated: bool) void {
        if (!self.skipping and self.line.seen) {
            self.scanner.endInput();
            self.tokens(true);
        }
        if (self.ready) {
            if (terminated) self.commit() else self.facts.bad_lines += 1;
        }
        if (!self.done) self.resetLine();
    }

    /// Read tokens until the input runs out, the line ends, or its facts are
    /// all in.
    fn tokens(self: *Scan, final: bool) void {
        while (!self.skipping) {
            const tok = self.scanner.next() catch |err| switch (err) {
                error.BufferUnderrun => {
                    // A final piece never runs out: `endInput` turns the end
                    // of the line into `UnexpectedEndOfInput`.
                    std.debug.assert(!final);
                    return;
                },
                // The stack is the fixed buffer: running out of it is a line
                // nested deeper than a session entry, not a lack of memory.
                error.OutOfMemory, error.SyntaxError, error.UnexpectedEndOfInput => {
                    self.facts.bad_lines += 1;
                    self.skipping = true;
                    // pi's header is the first entry that parses: what a
                    // broken first line wrote is not the header's.
                    if (self.header_pending) {
                        self.facts.cwd.len = 0;
                        self.facts.parent.len = 0;
                    }
                    return;
                },
            };
            if (tok == .end_of_document) {
                self.ready = true;
                self.skipping = true;
                return;
            }
            self.token(tok);
            if (self.cut()) {
                self.ready = true;
                self.skipping = true;
                return;
            }
        }
    }

    fn token(self: *Scan, tok: std.json.Token) void {
        const ln = &self.line;
        switch (tok) {
            .object_begin, .array_begin => {
                // A container is no slot's value: only the strings and numbers
                // its keys name are.
                ln.slot = .none;
                ln.depth += 1;
                if (ln.depth < levels) {
                    ln.obj[ln.depth] = tok == .object_begin;
                    ln.want_key[ln.depth] = tok == .object_begin;
                    ln.key[ln.depth] = .other;
                }
                if (self.inBlock()) {
                    ln.blk_type.len = 0;
                    ln.blk_start = ln.text.len;
                }
                if (ln.depth == 2 and ln.obj[2] and ln.key[1] == .message) ln.has_content = false;
            },
            .object_end, .array_end => {
                if (self.inBlock()) self.endBlock();
                ln.depth -|= 1;
                self.valueDone();
            },
            .string, .partial_string => |s| self.onString(s, tok == .string),
            .partial_string_escaped_1 => |b| self.onString(&b, false),
            .partial_string_escaped_2 => |b| self.onString(&b, false),
            .partial_string_escaped_3 => |b| self.onString(&b, false),
            .partial_string_escaped_4 => |b| self.onString(&b, false),
            .number, .partial_number => |s| {
                switch (ln.slot) {
                    .msg_ts => ln.msg_ts.append(s),
                    .total => ln.total.append(s),
                    else => {},
                }
                if (tok == .number) self.valueDone();
            },
            .true, .false, .null => self.valueDone(),
            // `tokens` handles the end of the line before it calls this.
            .end_of_document => {},
            // Only the `*Alloc` readers allocate; `next` never does.
            .allocated_number, .allocated_string => unreachable,
        }
    }

    /// A string piece: a key being read, or the value of a slot.
    fn onString(self: *Scan, bytes: []const u8, last: bool) void {
        const ln = &self.line;
        const d = ln.depth;
        if (d > 0 and d < levels and ln.obj[d] and ln.want_key[d]) {
            ln.key_buf.append(bytes);
            if (!last) return;
            ln.key[d] = if (ln.key_buf.full()) .other else keys.get(ln.key_buf.slice()) orelse .other;
            ln.key_buf.len = 0;
            ln.want_key[d] = false;
            ln.slot = self.slotFor();
            return;
        }
        switch (ln.slot) {
            .kind => ln.kind.append(bytes),
            .ts => ln.ts.append(bytes),
            .cwd => if (self.header_pending) self.facts.cwd.append(bytes),
            .parent => if (self.header_pending) self.facts.parent.append(bytes),
            .name => ln.name.append(bytes),
            .role => ln.role.append(bytes),
            .text => if (self.wantsText()) ln.text.append(bytes),
            .blk_type => ln.blk_type.append(bytes),
            .none, .msg_ts, .total => {},
        }
        if (last) self.valueDone();
    }

    /// Where the value after the key just read goes.
    fn slotFor(self: *Scan) Slot {
        const ln = &self.line;
        const d = ln.depth;
        const k = ln.key[d];
        if (d == 1) return switch (k) {
            .type => .kind,
            .timestamp => .ts,
            .cwd => .cwd,
            .parent_session => .parent,
            .name => .name,
            else => .none,
        };
        if (d == 2 and ln.key[1] == .message) {
            if (k == .content) {
                ln.has_content = true;
                // A string content is the text itself; an array is read block
                // by block (`inBlockAt`).
                return .text;
            }
            return switch (k) {
                .role => .role,
                .timestamp => .msg_ts,
                else => .none,
            };
        }
        if (self.inBlockAt(d)) return switch (k) {
            .type => .blk_type,
            .text => .text,
            else => .none,
        };
        if (d == 3 and ln.obj[3] and ln.key[1] == .message and ln.key[2] == .usage and k == .total_tokens) return .total;
        return .none;
    }

    /// A value ended: the object it is in wants its next key.
    fn valueDone(self: *Scan) void {
        const ln = &self.line;
        const d = ln.depth;
        if (d > 0 and d < levels and ln.obj[d]) ln.want_key[d] = true;
        ln.slot = .none;
    }

    fn inBlock(self: *const Scan) bool {
        return self.inBlockAt(self.line.depth);
    }

    /// Level `d` is an object inside the message's content array.
    fn inBlockAt(self: *const Scan, d: usize) bool {
        const ln = &self.line;
        return d == 4 and ln.obj[4] and !ln.obj[3] and ln.obj[2] and ln.key[1] == .message and ln.key[2] == .content;
    }

    /// pi's `extractTextContent` keeps the `text` blocks, joined with a
    /// space: a block of another type gives its text back.
    fn endBlock(self: *Scan) void {
        const ln = &self.line;
        if (!std.mem.eql(u8, ln.blk_type.slice(), "text")) {
            ln.text.len = ln.blk_start;
            return;
        }
        if (ln.text.len > ln.blk_start) {
            ln.blocks += 1;
            ln.text.append(" ");
        }
    }

    /// The text of this line is still needed: there is no title yet, or the
    /// search text has room.
    fn wantsText(self: *const Scan) bool {
        return !self.facts.titled or !self.facts.search.full();
    }

    /// The line's facts are all in before its end.
    fn cut(self: *const Scan) bool {
        const ln = &self.line;
        if (ln.slot != .none) return false;
        const kind = kinds.get(ln.kind.slice()) orelse (if (ln.kind.len == 0) return false else Kind.other);
        if (self.header_pending) return kind != .session;
        return switch (kind) {
            .other, .session => true,
            .session_info => false,
            .message => ln.role.len > 0 and !isChatRole(ln.role.slice()),
        };
    }

    /// The facts of the line go into the file's facts.
    fn commit(self: *Scan) void {
        const ln = &self.line;
        const kind = kinds.get(ln.kind.slice()) orelse .other;
        if (self.header_pending) {
            self.header_pending = false;
            if (kind != .session) {
                // pi's `if (entry.type !== "session") return null`: not a
                // session file. Nothing after the first entry counts.
                self.facts.cwd.len = 0;
                self.facts.parent.len = 0;
                self.done = true;
                return;
            }
            self.facts.header = true;
            self.facts.created_ms = pi_format.isoToUnixMs(ln.ts.slice()) orelse 0;
            return;
        }
        switch (kind) {
            .session_info => self.facts.name.set(firstLine(ln.name.slice())),
            .message => self.commitMessage(),
            .other, .session => {},
        }
    }

    fn commitMessage(self: *Scan) void {
        const ln = &self.line;
        const f = &self.facts;
        f.msgs +|= 1;
        const role = ln.role.slice();
        if (!isChatRole(role) or !ln.has_content) return;
        const at = parseInt(i64, ln.msg_ts.slice()) orelse pi_format.isoToUnixMs(ln.ts.slice()) orelse 0;
        if (at > f.last_ms) f.last_ms = at;
        if (std.mem.eql(u8, role, "assistant")) f.tokens +|= parseInt(u64, ln.total.slice()) orelse 0;
        const text = std.mem.trim(u8, ln.text.slice(), " \t\r\n");
        if (text.len == 0) return;
        if (!f.titled and std.mem.eql(u8, role, "user")) {
            const title = firstLine(text);
            if (title.len > 0) {
                f.title.set(title);
                f.titled = true;
            }
        }
        if (!f.search.full()) {
            if (f.search.len > 0) f.search.append(" ");
            f.search.append(text);
        }
    }
};

/// The roles whose messages carry a session's title, its search text and
/// its activity (pi's `buildSessionInfo`).
const chat_roles = std.StaticStringMap(void).initComptime(.{ .{"user"}, .{"assistant"} });

fn isChatRole(role: []const u8) bool {
    return chat_roles.has(role);
}

/// A JSON number as an integer: written as one, or as a float that holds one.
fn parseInt(comptime T: type, s: []const u8) ?T {
    if (s.len == 0) return null;
    if (std.fmt.parseInt(T, s, 10)) |v| return v else |_| {}
    const f = std.fmt.parseFloat(f64, s) catch return null;
    if (!std.math.isFinite(f) or f < 0 or f > @as(f64, @floatFromInt(std.math.maxInt(i53)))) return null;
    return @intFromFloat(f);
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn scanBytes(scan: *Scan, bytes: []const u8) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = bytes });
    try scan.run(tmp.dir, "s.jsonl");
}

const fixture = @embedFile("fixtures/pi_session_v3.jsonl");

test "LISTING the real Pi fixture gives pi's session info facts" {
    const scan = try testing.allocator.create(Scan);
    defer testing.allocator.destroy(scan);
    scan.* = .{};
    try scanBytes(scan, fixture);
    const f = &scan.facts;
    try testing.expect(f.header);
    try testing.expectEqualStrings("C:\\Users\\alice\\project", f.cwd.slice());
    try testing.expectEqualStrings("", f.parent.slice());
    try testing.expectEqualStrings("greeting", f.name.slice());
    try testing.expectEqualStrings("hello", f.title.slice());
    // pi's allMessagesText: the user's hello and the assistant's text; the
    // tool call block and the tool result add none.
    try testing.expectEqualStrings("hello hi there", f.search.slice());
    // Four `message` entries: user, assistant, assistant (tool call), tool result.
    try testing.expectEqual(@as(u32, 4), f.msgs);
    try testing.expectEqual(@as(u64, 19 + 35), f.tokens);
    // The newest user or assistant message, by its entry time (no message
    // timestamp in this fixture).
    try testing.expectEqual(pi_format.isoToUnixMs("2026-08-16T00:04:16.000Z").?, f.last_ms);
    try testing.expectEqual(@as(u32, 0), f.bad_lines);
}

test "LISTING message timestamps, string content, clears and broken lines" {
    const raw =
        \\{"type":"session","version":3,"id":"s","timestamp":"2026-01-01T00:00:00.000Z","cwd":"/w","parentSession":"/x/2026_parent.jsonl"}
        \\
        \\{"type":"session_info","id":"n1","parentId":null,"timestamp":"2026-01-01T00:00:00.500Z","name":"  first name \n second line"}
        \\not json at all
        \\{"type":"message","id":"a","parentId":null,"timestamp":"2026-01-01T00:00:01.000Z","message":{"role":"user","content":"  \n  multi\nline \"quoted\" é","timestamp":1767225605000}}
        \\{"type":"message","id":"b","parentId":"a","timestamp":"2026-01-01T00:00:09.000Z","message":{"role":"toolResult","toolCallId":"c","content":[{"type":"text","text":"never read"}],"timestamp":1767229999000}}
        \\{"type":"message","id":"c","parentId":"b","timestamp":"2026-01-01T00:00:03.000Z","message":{"content":[{"text":"before type","type":"text"},{"type":"image","data":"QUJD"},{"type":"text","text":"after"}],"role":"assistant","usage":{"totalTokens":7.0}}}
        \\{"type":"session_info","id":"n2","parentId":"c","timestamp":"2026-01-01T00:00:04.000Z"}
        \\{"type":"message","id":"d","parentId":"c","timestamp":"2026-01-01T00:00:05.000Z","message":{"role":"user","content":[{"type":"text","text":"torn
    ;
    const scan = try testing.allocator.create(Scan);
    defer testing.allocator.destroy(scan);
    scan.* = .{};
    try scanBytes(scan, raw);
    const f = &scan.facts;
    try testing.expect(f.header);
    try testing.expectEqualStrings("/x/2026_parent.jsonl", f.parent.slice());
    // The later session_info has no name: pi clears it.
    try testing.expectEqualStrings("", f.name.slice());
    try testing.expect(!f.named());
    try testing.expectEqualStrings("multi", f.title.slice());
    try testing.expectEqualStrings("multi\nline \"quoted\" é before type after", f.search.slice());
    // a, b, c count; the torn last line and the garbage line do not.
    try testing.expectEqual(@as(u32, 3), f.msgs);
    try testing.expectEqual(@as(u32, 2), f.bad_lines);
    try testing.expectEqual(@as(u64, 7), f.tokens);
    // The user message's own timestamp wins over its entry's; the tool
    // result's does not count; the assistant has none and uses its entry's.
    try testing.expectEqual(@as(i64, 1767225605000), f.last_ms);
}

test "LISTING a file whose first entry is not a session header is not a session" {
    const raw =
        \\{"type":"message","id":"a","parentId":null,"timestamp":"2026-01-01T00:00:01.000Z","message":{"role":"user","content":"hi"}}
        \\{"type":"session","version":3,"id":"s","timestamp":"2026-01-01T00:00:00.000Z","cwd":"/w"}
        \\
    ;
    const scan = try testing.allocator.create(Scan);
    defer testing.allocator.destroy(scan);
    scan.* = .{};
    try scanBytes(scan, raw);
    try testing.expect(!scan.facts.header);
    try testing.expectEqual(@as(u32, 0), scan.facts.msgs);
    try testing.expectEqualStrings("", scan.facts.cwd.slice());
}

test "LISTING caps every text and cuts at a whole UTF-8 sequence" {
    const alloc = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}\n");
    // A first line of 3000 two-byte characters, then 6000 more bytes.
    try raw.appendSlice(alloc, "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{\"role\":\"user\",\"content\":\"x");
    for (0..3000) |_| try raw.appendSlice(alloc, "\xc3\xa9");
    try raw.appendSlice(alloc, "\\n");
    try raw.appendNTimes(alloc, 'y', 6000);
    try raw.appendSlice(alloc, "\"}}\n");
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    scan.* = .{};
    try scanBytes(scan, raw.items);
    const f = &scan.facts;
    try testing.expect(f.title.slice().len <= title_max);
    try testing.expect(std.unicode.utf8ValidateSlice(f.title.slice()));
    try testing.expect(f.search.slice().len <= search_max);
    try testing.expect(std.unicode.utf8ValidateSlice(f.search.slice()));
    try testing.expectEqual(@as(u32, 1), f.msgs);
}

test "LISTING reads a file in bounded steps and skips a tool result line it never tokenizes" {
    const alloc = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}\n");
    try raw.appendSlice(alloc, "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{\"role\":\"user\",\"content\":\"go\"}}\n");
    // A 5 MB tool result whose body is not JSON at all: a scan that
    // tokenized it would call the line bad and not count it.
    try raw.appendSlice(alloc, "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\",\"timestamp\":\"2026-01-01T00:00:02.000Z\",\"message\":{\"role\":\"toolResult\",\"content\":");
    try raw.appendNTimes(alloc, '#', 5 * 1024 * 1024);
    try raw.appendSlice(alloc, "\n");
    try raw.appendSlice(alloc, "{\"type\":\"message\",\"id\":\"c\",\"parentId\":\"b\",\"timestamp\":\"2026-01-01T00:00:03.000Z\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}}\n");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw.items });
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    scan.* = .{};
    try scan.open(tmp.dir, "s.jsonl");
    defer scan.close();
    var steps: usize = 0;
    while (!try scan.step(1)) steps += 1;
    // One chunk per step: the file took as many steps as it has chunks.
    try testing.expect(steps + 1 >= raw.items.len / chunk_len);
    try testing.expectEqual(@as(u32, 3), scan.facts.msgs);
    try testing.expectEqual(@as(u32, 0), scan.facts.bad_lines);
    try testing.expectEqualStrings("go done", scan.facts.search.slice());
}

test "LISTING a line nested deeper than the stack is a bad line, not an error" {
    const alloc = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}\n");
    try raw.appendSlice(alloc, "{\"type\":\"session_info\",\"id\":\"n\",\"parentId\":null,\"timestamp\":\"t\",\"x\":");
    try raw.appendNTimes(alloc, '[', 100_000);
    try raw.appendNTimes(alloc, ']', 100_000);
    try raw.appendSlice(alloc, "}\n");
    try raw.appendSlice(alloc, "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{\"role\":\"user\",\"content\":\"after\"}}\n");
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    scan.* = .{};
    try scanBytes(scan, raw.items);
    try testing.expectEqual(@as(u32, 1), scan.facts.bad_lines);
    try testing.expectEqual(@as(u32, 1), scan.facts.msgs);
    try testing.expectEqualStrings("after", scan.facts.title.slice());
}

// ---------------------------------------------------------------------------
// tokens across the chunk boundary (batch 5d)
// ---------------------------------------------------------------------------

const straddle_head = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\",\"pad\":\"";
const straddle_mid = "\"}\n";

/// A session file whose second line is `before ++ marker ++ after` with the
/// chunk boundary `split` bytes into `marker`: the header's `pad` is as long
/// as that takes.
fn straddleFile(alloc: std.mem.Allocator, before: []const u8, marker: []const u8, after: []const u8, split: usize) ![]u8 {
    std.debug.assert(split > 0 and split < marker.len);
    const marker_at = chunk_len - split;
    const fixed = straddle_head.len + straddle_mid.len + before.len;
    std.debug.assert(marker_at >= fixed);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, straddle_head);
    try out.appendNTimes(alloc, 'p', marker_at - fixed);
    try out.appendSlice(alloc, straddle_mid);
    try out.appendSlice(alloc, before);
    try out.appendSlice(alloc, marker);
    try out.appendSlice(alloc, after);
    // The marker really straddles the boundary.
    std.debug.assert(std.mem.eql(u8, out.items[marker_at..][0..marker.len], marker));
    return out.toOwnedSlice(alloc);
}

fn scanStraddle(scan: *Scan, alloc: std.mem.Allocator, before: []const u8, marker: []const u8, after: []const u8, split: usize) !void {
    const bytes = try straddleFile(alloc, before, marker, after, split);
    defer alloc.free(bytes);
    scan.* = .{};
    try scanBytes(scan, bytes);
}

const user_line = "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{\"role\":\"user\",\"content\":\"";

test "LISTING-SPLIT a string escape and a raw UTF-8 character cut by the chunk boundary read whole" {
    const alloc = testing.allocator;
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    // `é` cut after every byte of it, and the two bytes of a raw `é`.
    for ([_][]const u8{ "\\u00e9", "\xc3\xa9" }) |marker| {
        for (1..marker.len) |split| {
            try scanStraddle(scan, alloc, user_line ++ "caf", marker, " au lait\",\"timestamp\":1767225605000}}\n", split);
            errdefer std.debug.print("LISTING-SPLIT: marker {s} split {d}\n", .{ marker, split });
            try testing.expectEqualStrings("caf\xc3\xa9 au lait", scan.facts.title.slice());
            try testing.expectEqual(@as(u32, 1), scan.facts.msgs);
            try testing.expectEqual(@as(u32, 0), scan.facts.bad_lines);
            try testing.expectEqual(@as(i64, 1767225605000), scan.facts.last_ms);
        }
    }
}

test "LISTING-SPLIT a surrogate pair escape cut by the chunk boundary reads as one character" {
    const alloc = testing.allocator;
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    for (1..12) |split| {
        try scanStraddle(scan, alloc, user_line ++ "go ", "\\ud83d\\ude00", " now\"}}\n", split);
        errdefer std.debug.print("LISTING-SPLIT: pair split {d}\n", .{split});
        try testing.expectEqualStrings("go \xf0\x9f\x98\x80 now", scan.facts.title.slice());
        try testing.expectEqual(@as(u32, 0), scan.facts.bad_lines);
    }
}

test "LISTING-SPLIT a number cut by the chunk boundary reads whole" {
    const alloc = testing.allocator;
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    for (1..13) |split| {
        try scanStraddle(scan, alloc, user_line ++ "hi\",\"timestamp\":", "1767225605000", "}}\n", split);
        errdefer std.debug.print("LISTING-SPLIT: timestamp split {d}\n", .{split});
        try testing.expectEqual(@as(i64, 1767225605000), scan.facts.last_ms);
        try testing.expectEqual(@as(u32, 0), scan.facts.bad_lines);
    }
    const assistant = "{\"type\":\"message\",\"id\":\"b\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{\"role\":\"assistant\",\"content\":\"ok\",\"usage\":{\"totalTokens\":";
    for (1..5) |split| {
        try scanStraddle(scan, alloc, assistant, "12345", "}}}\n", split);
        errdefer std.debug.print("LISTING-SPLIT: tokens split {d}\n", .{split});
        try testing.expectEqual(@as(u64, 12345), scan.facts.tokens);
        try testing.expectEqual(@as(u32, 0), scan.facts.bad_lines);
    }
}

test "LISTING-SPLIT a key cut by the chunk boundary is still that key" {
    const alloc = testing.allocator;
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    // `content`, `role` and `type` each cut at every byte.
    const cases = [_]struct { before: []const u8, marker: []const u8, after: []const u8, title: []const u8 }{
        .{ .before = "{\"type\":\"message\",\"id\":\"a\",\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{\"role\":\"user\",", .marker = "\"content\"", .after = ":\"via content\"}}\n", .title = "via content" },
        .{ .before = "{\"type\":\"message\",\"id\":\"a\",\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{", .marker = "\"role\"", .after = ":\"user\",\"content\":\"via role\"}}\n", .title = "via role" },
        .{ .before = "{", .marker = "\"type\"", .after = ":\"message\",\"id\":\"a\",\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{\"role\":\"user\",\"content\":\"via type\"}}\n", .title = "via type" },
    };
    for (cases) |case| {
        for (1..case.marker.len) |split| {
            try scanStraddle(scan, alloc, case.before, case.marker, case.after, split);
            errdefer std.debug.print("LISTING-SPLIT: key {s} split {d}\n", .{ case.marker, split });
            try testing.expectEqualStrings(case.title, scan.facts.title.slice());
            try testing.expectEqual(@as(u32, 1), scan.facts.msgs);
            try testing.expectEqual(@as(u32, 0), scan.facts.bad_lines);
        }
    }
}

test "LISTING-SPLIT CRLF line ends read like LF ones, also at the boundary" {
    const alloc = testing.allocator;
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    scan.* = .{};
    const raw = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}\r\n" ++
        user_line ++ "crlf title\"}}\r\n" ++
        "{\"type\":\"session_info\",\"id\":\"n\",\"timestamp\":\"2026-01-01T00:00:02.000Z\",\"name\":\"named\"}\r\n";
    try scanBytes(scan, raw);
    try testing.expectEqualStrings("crlf title", scan.facts.title.slice());
    try testing.expectEqualStrings("named", scan.facts.name.slice());
    try testing.expectEqual(@as(u32, 0), scan.facts.bad_lines);
    // The LF is the last byte of the chunk (extra 0), then the CR is the last
    // byte of the chunk and the LF the first of the next (extra 1).
    for ([_]usize{ 0, 1 }) |extra| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try out.appendSlice(alloc, straddle_head);
        const closing = "\"}\r\n";
        try out.appendNTimes(alloc, 'p', chunk_len - 1 + extra - straddle_head.len - closing.len + 1);
        try out.appendSlice(alloc, closing);
        try testing.expectEqual(chunk_len + extra, out.items.len);
        try out.appendSlice(alloc, user_line ++ "after crlf\"}}\r\n");
        scan.* = .{};
        try scanBytes(scan, out.items);
        errdefer std.debug.print("LISTING-SPLIT: crlf extra {d}\n", .{extra});
        try testing.expectEqualStrings("after crlf", scan.facts.title.slice());
        try testing.expectEqual(@as(u32, 0), scan.facts.bad_lines);
    }
}

test "LISTING a type key after a huge message still makes it a message" {
    const alloc = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}\n");
    // A tool result whose `type` comes after 200 KB of content.
    try raw.appendSlice(alloc, "{\"id\":\"t\",\"message\":{\"role\":\"toolResult\",\"content\":[{\"type\":\"text\",\"text\":\"");
    try raw.appendNTimes(alloc, 'q', 200 * 1024);
    try raw.appendSlice(alloc, "\"}]},\"type\":\"message\"}\n");
    // A user message with more text than the search holds, `type` last.
    try raw.appendSlice(alloc, "{\"id\":\"u\",\"message\":{\"role\":\"user\",\"content\":\"first line\\n");
    try raw.appendNTimes(alloc, 'u', 3 * search_max);
    try raw.appendSlice(alloc, "\"},\"type\":\"message\"}\n");
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    scan.* = .{};
    try scanBytes(scan, raw.items);
    try testing.expectEqual(@as(u32, 2), scan.facts.msgs);
    try testing.expectEqual(@as(u32, 0), scan.facts.bad_lines);
    try testing.expectEqualStrings("first line", scan.facts.title.slice());
    try testing.expect(scan.facts.search.len <= search_max);
    // The tool result's text never reaches the search.
    try testing.expect(std.mem.indexOfScalar(u8, scan.facts.search.slice(), 'q') == null);
}

test "LISTING invalid UTF-8 and a lone surrogate in a message do not stop the scan" {
    const alloc = testing.allocator;
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    const tail = "{\"type\":\"message\",\"id\":\"z\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:09.000Z\",\"message\":{\"role\":\"assistant\",\"content\":\"last\"}}\n";
    for ([_][]const u8{ "bad \xff\xfe bytes", "cut \xc3", "lone \\ud800 high", "lone \\udc00 low" }) |text| {
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(alloc);
        try raw.appendSlice(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}\n");
        try raw.appendSlice(alloc, user_line);
        try raw.appendSlice(alloc, text);
        try raw.appendSlice(alloc, "\"}}\n");
        try raw.appendSlice(alloc, tail);
        scan.* = .{};
        try scanBytes(scan, raw.items);
        errdefer std.debug.print("LISTING-UTF8: {s}\n", .{text});
        // The next line is read, and the scan never hands out text that is
        // not UTF-8 (a bad line is dropped, a good one is cleaned).
        try testing.expect(std.mem.indexOf(u8, scan.facts.search.slice(), "last") != null);
        try testing.expect(std.unicode.utf8ValidateSlice(scan.facts.title.slice()));
        try testing.expect(std.unicode.utf8ValidateSlice(scan.facts.search.slice()));
    }
}

test "LISTING a last line torn inside a chat message is not a message, at any cut" {
    const alloc = testing.allocator;
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    const head = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}\n";
    const first = user_line ++ "kept\"}}\n";
    const torn = user_line ++ "never counted\"}}";
    for (0..torn.len) |cut| {
        scan.* = .{};
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(alloc);
        try bytes.appendSlice(alloc, head ++ first);
        try bytes.appendSlice(alloc, torn[0..cut]);
        try scanBytes(scan, bytes.items);
        errdefer std.debug.print("LISTING-TORN: cut {d}\n", .{cut});
        // A cut inside the line leaves a line that does not parse; a cut at
        // its very start leaves nothing.
        try testing.expectEqual(@as(u32, 1), scan.facts.msgs);
        try testing.expectEqualStrings("kept", scan.facts.search.slice());
    }
    // The file ends exactly at a chunk boundary, inside the torn line.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, straddle_head);
    const tail = user_line ++ "tor";
    const fixed = straddle_head.len + straddle_mid.len + first.len + tail.len;
    try out.appendNTimes(alloc, 'p', chunk_len - fixed);
    try out.appendSlice(alloc, straddle_mid ++ first ++ tail);
    try testing.expectEqual(chunk_len, out.items.len);
    scan.* = .{};
    try scanBytes(scan, out.items);
    try testing.expectEqual(@as(u32, 1), scan.facts.msgs);
    try testing.expectEqual(@as(u32, 1), scan.facts.bad_lines);
}

test "LISTING-SEARCH the search text reaches deep into a session's messages, to a documented cap" {
    const alloc = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}\n");
    // 9000 bytes of text, a word at its end: Pi's search finds it; a cap of
    // 4 KiB lost it.
    try raw.appendSlice(alloc, user_line);
    try raw.appendNTimes(alloc, 'a', 9000);
    try raw.appendSlice(alloc, " NEEDLE\"}}\n");
    // And a session far past the cap keeps the search text at the cap.
    try raw.appendSlice(alloc, user_line);
    try raw.appendNTimes(alloc, 'b', 3 * search_max);
    try raw.appendSlice(alloc, "\"}}\n");
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    scan.* = .{};
    try scanBytes(scan, raw.items);
    try testing.expect(std.mem.indexOf(u8, scan.facts.search.slice(), "NEEDLE") != null);
    try testing.expect(scan.facts.search.len <= search_max);
    try testing.expect(search_max >= 16 * 1024);
}

test "LISTING-TORN a last line without its newline is torn and never counts, whatever its role, also at a chunk boundary" {
    const alloc = testing.allocator;
    const scan = try alloc.create(Scan);
    defer alloc.destroy(scan);
    const first = user_line ++ "kept\"}}\n";
    const tool = "{\"type\":\"message\",\"id\":\"t\",\"parentId\":\"a\",\"timestamp\":\"2026-01-01T00:00:02.000Z\",\"message\":{\"role\":\"toolResult\",\"toolCallId\":\"c\",\"content\":[{\"type\":\"text\",\"text\":\"";
    // The tool result is cut at the chunk boundary: its role is known long
    // before the cut, and the line is still torn.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, straddle_head);
    const fixed = straddle_head.len + straddle_mid.len + first.len + tool.len;
    try out.appendNTimes(alloc, 'p', chunk_len - fixed - 100);
    try out.appendSlice(alloc, straddle_mid ++ first ++ tool);
    try out.appendNTimes(alloc, 'q', 100);
    try testing.expectEqual(chunk_len, out.items.len);
    scan.* = .{};
    try scanBytes(scan, out.items);
    try testing.expectEqual(@as(u32, 1), scan.facts.msgs);
    try testing.expectEqual(@as(u32, 1), scan.facts.bad_lines);
    // The same line, complete and terminated, counts.
    try out.appendSlice(alloc, "\"}]}}\n");
    scan.* = .{};
    try scanBytes(scan, out.items);
    try testing.expectEqual(@as(u32, 2), scan.facts.msgs);
    try testing.expectEqual(@as(u32, 0), scan.facts.bad_lines);
    // A last line that is complete JSON but has no newline is torn too (the
    // session document refuses such a file the same way).
    scan.* = .{};
    try scanBytes(scan, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}\n" ++ user_line ++ "x\"}}");
    try testing.expectEqual(@as(u32, 0), scan.facts.msgs);
}
