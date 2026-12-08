//! The rows of pi's `/resume` picker, read in slices of the UI loop.
//!
//! A row's facts come from `core.session.listing`, which reads them without
//! loading the session. `Load` lists the session files of the folders the
//! picker shows (names only, a directory walk), then reads them one after the
//! other, at most `units` files or chunks per `step`. The picker draws its
//! first frame at once, shows pi's `Loading N/M` while the rest is read
//! (`session-selector.js` `loadScope`), and takes keys between the slices.
//! Closing the picker frees the load: there is no thread to stop and nothing
//! keeps reading.
//!
//! Memory: the rows read so far, each with the capped texts `listing` keeps,
//! and one scan's fixed buffers, whatever the size of the store. They live in
//! the load's own arena over the allocator `start` is given, so closing the
//! picker gives them back even when the run's allocator is an arena that
//! frees nothing until the run ends.
const std = @import("std");
const iog = @import("iog");
const listing = @import("../../core/session/listing.zig");
const Overlay = @import("overlay.zig").Overlay;
pub const SessionRow = Overlay.SessionRow;
const Allocator = std.mem.Allocator;

/// The list order of the rows: the current folder's rows oldest first, the
/// way pz has always listed them; every folder's newest first (pi's
/// `sortSessionInfos` over a session id that starts with its creation time).
pub const Order = enum { ascending, descending };

/// The files or chunks one `step` reads.
pub const step_units: usize = 32;

const Entry = struct {
    dir: usize,
    /// The file name; its session id is the name without `.jsonl`.
    name: []const u8,

    fn sid(self: Entry) []const u8 {
        return self.name[0 .. self.name.len - ".jsonl".len];
    }
};

/// A session id from a file name: the name without `.jsonl`.
pub fn sidFromName(name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, ".jsonl") or name.len <= ".jsonl".len) return null;
    return name[0 .. name.len - ".jsonl".len];
}

pub const Load = struct {
    arena: std.heap.ArenaAllocator,
    dirs: []const []const u8,
    entries: []Entry,
    rows: []SessionRow,
    filled: usize = 0,
    scan: *listing.Scan,
    scanning: bool = false,
    now_ms: i64,
    /// Steps since the selector last drew, and the rows it had read then:
    /// `Loading N/M` follows the files read a frame every few slices.
    since_draw: usize = 0,
    drawn: usize = 0,
    progress_buf: [64]u8 = undefined,
    progress_len: usize = 0,
    /// The sessions whose file could not be read. Each still has a row (its
    /// id, marked `unreadable_mark`); the first error names the cause.
    failed: usize = 0,
    first_error: ?anyerror = null,
    /// The picker has said so (once).
    reported: bool = false,

    /// List the session files of `dirs`. A folder in `optional` that cannot
    /// be opened lists nothing (a project folder removed meanwhile); one in
    /// `dirs` is an error.
    pub fn start(backing: Allocator, dirs: []const []const u8, optional: []const []const u8, order: Order) !*Load {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();
        const all = try a.alloc([]const u8, dirs.len + optional.len);
        for (dirs, 0..) |d, i| all[i] = try a.dupe(u8, d);
        for (optional, 0..) |d, i| all[dirs.len + i] = try a.dupe(u8, d);
        var entries: std.ArrayList(Entry) = .empty;
        for (all, 0..) |path, i| {
            listDir(a, &entries, path, i) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => if (i < dirs.len) return err,
            };
        }
        const items = entries.items;
        switch (order) {
            .ascending => std.mem.sort(Entry, items, {}, struct {
                fn less(_: void, x: Entry, y: Entry) bool {
                    return std.mem.order(u8, x.sid(), y.sid()) == .lt;
                }
            }.less),
            .descending => std.mem.sort(Entry, items, {}, struct {
                fn less(_: void, x: Entry, y: Entry) bool {
                    return std.mem.order(u8, x.sid(), y.sid()) == .gt;
                }
            }.less),
        }
        const scan = try a.create(listing.Scan);
        scan.* = .{};
        const rows = try a.alloc(SessionRow, items.len);
        const self = try a.create(Load);
        self.* = .{
            .arena = undefined,
            .dirs = all,
            .entries = items,
            .rows = rows,
            .scan = scan,
            .now_ms = iog.unixMilli(),
        };
        self.setProgress();
        // The arena moves into the load it allocated.
        self.arena = arena;
        return self;
    }

    pub fn destroy(self: *Load) void {
        self.scan.close();
        var arena = self.arena;
        arena.deinit();
    }

    pub fn total(self: *const Load) usize {
        return self.entries.len;
    }

    pub fn done(self: *const Load) bool {
        return self.filled == self.entries.len;
    }

    /// The rows read so far, in list order.
    pub fn loaded(self: *const Load) []SessionRow {
        return self.rows[0..self.filled];
    }

    /// pi's progress label, `Loading <loaded>/<total>`.
    pub fn progressLabel(self: *const Load) []const u8 {
        return self.progress_buf[0..self.progress_len];
    }

    fn setProgress(self: *Load) void {
        // "Loading " and two 20-digit numbers fit the buffer.
        const text = std.fmt.bufPrint(&self.progress_buf, "Loading {d}/{d}", .{ self.filled, self.entries.len }) catch unreachable;
        self.progress_len = text.len;
    }

    /// Read at most `units` files or chunks. True when rows were added.
    pub fn step(self: *Load, units: usize) !bool {
        const before = self.filled;
        var left = units;
        while (left > 0 and self.filled < self.entries.len) {
            left -= 1;
            const entry = self.entries[self.filled];
            if (!self.scanning) {
                self.openEntry(entry) catch |err| {
                    // The open's error set depends on the platform (the
                    // Windows walk allocates); a lack of memory is the run's.
                    const any: anyerror = err;
                    if (any == error.OutOfMemory) return error.OutOfMemory;
                    if (any == error.Canceled) return error.Canceled;
                    // A file gone or refused since the listing still gets the
                    // row of its id, marked: one unreadable session must not
                    // empty the picker, and must not pass for an empty one.
                    try self.finishRow(null, err);
                    continue;
                };
                self.scanning = true;
                continue;
            }
            const finished = self.scan.step(1) catch |err| {
                const any: anyerror = err;
                if (any == error.Canceled) return error.Canceled;
                // A read that failed part way gives the row of its id, as a
                // file that cannot be opened does: the scan holds no facts
                // the rest of the file could still change.
                try self.finishRow(null, err);
                continue;
            };
            if (finished) try self.finishRow(&self.scan.facts, null);
        }
        if (self.filled != before) self.setProgress();
        self.since_draw += 1;
        return self.filled != before;
    }

    fn openEntry(self: *Load, entry: Entry) !void {
        var dir = try iog.cwd().openDir(iog.get(), self.dirs[entry.dir], .{});
        defer dir.close(iog.get());
        try self.scan.open(dir, entry.name);
    }

    fn finishRow(self: *Load, facts: ?*const listing.Facts, err: ?anyerror) !void {
        self.scan.close();
        self.scanning = false;
        if (facts == null) {
            self.failed += 1;
            if (self.first_error == null) self.first_error = err;
        }
        const entry = self.entries[self.filled];
        self.rows[self.filled] = try rowFromFacts(self.arena.allocator(), facts, self.dirs[entry.dir], entry.sid(), self.now_ms);
        self.filled += 1;
    }
};

/// The mark a row carries when its file could not be read.
pub const unreadable_mark = "(unreadable) ";

/// The one line a picker says when rows could not be read, or null.
pub fn failureLine(alloc: Allocator, failed: usize, first: ?anyerror) !?[]u8 {
    if (failed == 0) return null;
    const cause = if (first) |err| @errorName(err) else "unknown";
    return try std.fmt.allocPrint(
        alloc,
        "{d} session{s} could not be read ({s}); listed by id and marked {s}.",
        .{ failed, if (failed == 1) "" else "s", cause, std.mem.trim(u8, unreadable_mark, " ") },
    );
}

/// Free a row the run's allocator holds (a row of a picker without a load):
/// the texts `rowFromFacts` allocates. An empty text was never allocated.
pub fn freeRow(alloc: Allocator, row: SessionRow) void {
    alloc.free(row.sid);
    alloc.free(row.title);
    alloc.free(row.time);
    alloc.free(row.tokens);
    if (row.cwd.len > 0) alloc.free(row.cwd);
    if (row.path.len > 0) alloc.free(row.path);
    if (row.parent.len > 0) alloc.free(row.parent);
    if (row.messages.len > 0) alloc.free(row.messages);
}

/// The session files of `path`, appended to `out`.
fn listDir(a: Allocator, out: *std.ArrayList(Entry), path: []const u8, index: usize) !void {
    var dir = try iog.cwd().openDir(iog.get(), path, .{ .iterate = true });
    defer dir.close(iog.get());
    var it = dir.iterate();
    while (try it.next(iog.get())) |ent| {
        if (ent.kind != .file) continue;
        if (sidFromName(ent.name) == null) continue;
        try out.append(a, .{ .dir = index, .name = try a.dupe(u8, ent.name) });
    }
}

/// The row of a session from its facts; `null` facts is the row of its id
/// (a file that could not be read).
pub fn rowFromFacts(alloc: Allocator, facts: ?*const listing.Facts, session_dir: []const u8, sid: []const u8, now_ms: i64) !SessionRow {
    const sid_dup = try alloc.dupe(u8, sid);
    errdefer alloc.free(sid_dup);
    const f = facts orelse {
        const title = try std.fmt.allocPrint(alloc, "{s}{s}", .{ unreadable_mark, sid });
        errdefer alloc.free(title);
        const time = try formatAgeAlloc(alloc, now_ms, 0);
        errdefer alloc.free(time);
        const tokens = try formatTokensAlloc(alloc, 0);
        errdefer alloc.free(tokens);
        const path = try std.fmt.allocPrint(alloc, "{s}{c}{s}.jsonl", .{ session_dir, std.fs.path.sep, sid });
        return .{ .sid = sid_dup, .title = title, .time = time, .tokens = tokens, .path = path };
    };
    // A named session shows its name; otherwise its first message, else its
    // id.
    const title = try dupeLossy(alloc, if (f.named()) f.name.slice() else if (f.titled) f.title.slice() else sid);
    errdefer alloc.free(title);
    const time = try formatAgeAlloc(alloc, now_ms, f.modifiedMs());
    errdefer alloc.free(time);
    const tokens = try formatTokensAlloc(alloc, f.tokens);
    errdefer alloc.free(tokens);
    const cwd = try dupeOrEmpty(alloc, f.cwd.slice());  // lossy below
    errdefer if (cwd.len > 0) alloc.free(cwd);
    // pi's `ctrl+p` shows the session file's path (`shortenPath(session.path)`).
    const path = try std.fmt.allocPrint(alloc, "{s}{c}{s}.jsonl", .{ session_dir, std.fs.path.sep, sid });
    errdefer alloc.free(path);
    // pi's `buildSessionTree` nests a fork under the session its header's
    // `parentSession` names: the row keeps that session's id.
    const parent_path = f.parent.slice();
    const parent = try dupeOrEmpty(alloc, if (parent_path.len == 0) "" else sidFromName(std.fs.path.basename(parent_path)) orelse parent_path);
    errdefer if (parent.len > 0) alloc.free(parent);
    const messages = try dupeOrEmpty(alloc, f.search.slice());
    return .{
        .sid = sid_dup,
        .title = title,
        .time = time,
        .tokens = tokens,
        .msgs = f.msgs,
        .cwd = cwd,
        .path = path,
        .named = f.named(),
        .parent = parent,
        .messages = messages,
    };
}

fn dupeOrEmpty(alloc: Allocator, text: []const u8) ![]u8 {
    if (text.len == 0) return &.{};
    return dupeLossy(alloc, text);
}

/// A copy of `text` that is UTF-8: each byte that does not start or continue
/// a valid sequence becomes U+FFFD, the way Pi's utf8 decode of the file
/// reads it. A picker row is drawn and searched as text, and a draw refuses
/// bytes that are not.
fn dupeLossy(alloc: Allocator, text: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(text)) return alloc.dupe(u8, text);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, text.len + 8);
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (len != 0 and i + len <= text.len and std.unicode.utf8ValidateSlice(text[i..][0..len])) {
            try out.appendSlice(alloc, text[i..][0..len]);
            i += len;
        } else {
            try out.appendSlice(alloc, "\u{fffd}");
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

pub fn formatAgeAlloc(alloc: Allocator, now_ms: i64, last_ms: i64) ![]u8 {
    if (last_ms <= 0 or last_ms >= now_ms) return alloc.dupe(u8, "now");

    const diff_ms: u64 = @intCast(now_ms - last_ms);
    const diff_min = diff_ms / (60 * std.time.ms_per_s);
    const diff_hour = diff_ms / (60 * 60 * std.time.ms_per_s);
    const diff_day = diff_ms / (24 * 60 * 60 * std.time.ms_per_s);

    if (diff_min < 1) return alloc.dupe(u8, "now");
    if (diff_min < 60) return std.fmt.allocPrint(alloc, "{d}m", .{diff_min});
    if (diff_hour < 24) return std.fmt.allocPrint(alloc, "{d}h", .{diff_hour});
    if (diff_day < 7) return std.fmt.allocPrint(alloc, "{d}d", .{diff_day});
    if (diff_day < 30) return std.fmt.allocPrint(alloc, "{d}w", .{diff_day / 7});
    if (diff_day < 365) return std.fmt.allocPrint(alloc, "{d}mo", .{diff_day / 30});
    return std.fmt.allocPrint(alloc, "{d}y", .{diff_day / 365});
}

pub fn formatTokensAlloc(alloc: Allocator, tot_tok: u64) ![]u8 {
    if (tot_tok >= 1_000_000) {
        return std.fmt.allocPrint(alloc, "{d}.{d}M tok", .{ tot_tok / 1_000_000, (tot_tok % 1_000_000) / 100_000 });
    }
    if (tot_tok >= 1000) {
        return std.fmt.allocPrint(alloc, "{d}.{d}k tok", .{ tot_tok / 1000, (tot_tok % 1000) / 100 });
    }
    return std.fmt.allocPrint(alloc, "{d} tok", .{tot_tok});
}

test "SESS-UTF8 a row never carries bytes that are not UTF-8" {
    const alloc = std.testing.allocator;
    const facts = try alloc.create(listing.Facts);
    defer alloc.destroy(facts);
    facts.* = .{};
    facts.header = true;
    facts.title.set("bad \xff\xfe title");
    facts.titled = true;
    facts.cwd.set("/w/\xc3");
    facts.search.set("search \x80 text");
    const row = try rowFromFacts(alloc, facts, "/s", "id", 0);
    defer freeRow(alloc, row);
    try std.testing.expect(std.unicode.utf8ValidateSlice(row.title));
    try std.testing.expect(std.unicode.utf8ValidateSlice(row.cwd));
    try std.testing.expect(std.unicode.utf8ValidateSlice(row.messages));
    try std.testing.expectEqualStrings("bad \u{fffd}\u{fffd} title", row.title);
}
