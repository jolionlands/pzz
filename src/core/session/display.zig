//! A session document for the screen: big tool results stay on disk.
//!
//! Resuming a session shows its transcript. A tool result of several
//! megabytes is drawn as a few lines, yet `document.load` parses all of it,
//! three times over (the file, the parsed entries, their re-serialized
//! baseline), and the replay copies it twice more. A 158 MB session whose
//! bytes are mostly tool results took 101 s and 2.1 GB to open.
//!
//! `load` indexes the file (`index.zig`), then builds the document from the
//! file with each tool result line longer than `Options.cap` cut down to an
//! excerpt of its text and a line that says how many bytes stay in the file.
//! The excerpt is the start of the output's first text block, cut at a whole
//! character. The result is a document for READING: the transcript, the
//! session's selection (model, thinking level), the plan state. It is never
//! written back, and the model's context is never built from it: a turn
//! reads the session file.
//!
//! Both paths decode the complete visible document without retaining the
//! physical lines and rewrite snapshots needed by an editable document.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const pi = @import("pi_format.zig");
const json_depth = @import("json_depth.zig");
const path = @import("path.zig");
const document = @import("document.zig");
const index = @import("index.zig");
const secure = @import("../fs_secure.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// A tool result line longer than this is cut down.
    cap: usize = 64 * 1024,
    /// The bytes of the output's text a cut line keeps.
    excerpt: usize = 8 * 1024,
    /// A line longer than this is left alone (read whole it would be too
    /// much to hold): the document keeps it as `document.load` does.
    max_line: usize = 256 * 1024 * 1024,
};

pub const Stats = struct {
    /// The lines cut down, and the bytes they had.
    elided: usize = 0,
    elided_bytes: u64 = 0,
};

/// The session `sid` of `dir`, for the screen.
pub fn load(alloc: Allocator, dir: std.Io.Dir, sid: []const u8, opts: Options, stats: ?*Stats) !pi.Session {
    var local: Stats = .{};
    const st = stats orelse &local;
    st.* = .{};
    const name = try path.sidJsonlAlloc(alloc, sid);
    defer alloc.free(name);
    const file = try secure.openConfined(dir, name, .{ .mode = .read_only });
    defer file.close(iog.get());
    return readView(alloc, file, opts, st);
}

fn readView(alloc: Allocator, file: std.Io.File, opts: Options, st: *Stats) !pi.Session {
    if (try loadFile(alloc, file, opts, st)) |session| return session;
    // The index used positional reads. Read the same handle from byte zero
    // so a rename cannot substitute a different session after indexing.
    const bytes = try iog.readFileAllocHandle(alloc, file, pi.max_session_bytes);
    defer alloc.free(bytes);
    var diagnostic: pi.Diagnostic = .{};
    return pi.parseReplay(alloc, bytes, &diagnostic);
}

/// The document of the open file `file`, or null when no line of it is big
/// enough to cut. The index and every read go through this one handle: a
/// writer that replaces the file by name (pz publishes by rename) between
/// the passes leaves this handle on the file the offsets were taken from.
pub fn loadFile(alloc: Allocator, file: std.Io.File, opts: Options, st: *Stats) !?pi.Session {
    var idx = try index.buildFile(alloc, file);
    defer idx.deinit(alloc);
    var any = false;
    for (idx.lines) |line| {
        if (isBig(line, opts)) {
            any = true;
            break;
        }
    }
    if (!any) return null;
    if (idx.lines[idx.lines.len - 1].torn) return error.TornSessionLine;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var cut: std.ArrayList(u8) = .empty;
    defer cut.deinit(alloc);
    // Read candidate rows into the view itself. An ordinary large prompt
    // stays there without a second read or a separate whole-line buffer.
    var from: u64 = 0;
    for (idx.lines) |line| {
        if (!isBig(line, opts)) continue;
        try copyRange(alloc, file, from, line.off, &out);
        const start = out.items.len;
        const raw = try out.addManyAsSlice(alloc, @intCast(line.len));
        if (try file.readPositionalAll(iog.get(), raw, line.off) != raw.len) return error.ShortRead;
        from = line.off + line.len;
        if (line.kind != .tool_result and line.kind != .native_events and !mayHaveOutput(raw)) continue;
        cut.clearRetainingCapacity();
        if (!try elide(alloc, raw, opts.excerpt, &cut)) continue;
        out.shrinkRetainingCapacity(start);
        try out.appendSlice(alloc, cut.items);
        st.elided += 1;
        st.elided_bytes += line.len;
    }
    cut.clearAndFree(alloc);
    try copyRange(alloc, file, from, idx.size, &out);
    var diagnostic: pi.Diagnostic = .{};
    return try pi.parseReplay(alloc, out.items, &diagnostic);
}

fn isBig(line: index.Line, opts: Options) bool {
    // A prefix alone cannot distinguish metadata fields from the real role.
    return line.len > opts.cap and line.len <= @min(opts.max_line, pi.max_session_bytes);
}

/// Only a complete string token can supply a Pi tool role or native tag.
/// Even unclassified rows are checked for both names, including escapes.
/// A negative result leaves the entire original line for normal validation.
fn mayHaveOutput(line: []const u8) bool {
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, line, at, '"')) |start| {
        at = skipString(line, start) orelse return false;
        const token = line[start..at];
        if (named(token, "toolResult") or named(token, "pz.events")) return true;
    }
    return false;
}

fn copyRange(alloc: Allocator, file: std.Io.File, from: u64, to: u64, out: *std.ArrayList(u8)) !void {
    if (out.items.len > pi.max_session_bytes or to - from > pi.max_session_bytes - out.items.len) return error.StreamTooLong;
    var at = from;
    while (at < to) {
        const n: usize = @intCast(@min(to - at, 1024 * 1024));
        const dest = try out.addManyAsSlice(alloc, n);
        const got = try file.readPositionalAll(iog.get(), dest, at);
        if (got != n) return error.ShortRead;
        at += n;
    }
}

/// Validate even the hidden suffix before extracting spans. Index hints and
/// nested metadata do not establish a message role or an output's location.
fn elide(alloc: Allocator, line: []const u8, excerpt: usize, out: *std.ArrayList(u8)) !bool {
    const raw = std.mem.trim(u8, line, " \t\r");
    json_depth.checkPiRaw(raw, 0) catch |err| switch (err) {
        error.InvalidSessionJson => return error.MalformedSessionLine,
        else => return err,
    };
    const kind, const message, const custom, const data = fields(raw, &.{ "type", "message", "customType", "data" });
    if (named(kind, "custom") and named(custom, "pz.events")) {
        const events = fields(data, &.{"events"})[0] orelse return false;
        return elideOutputs(alloc, line, events, excerpt, out);
    }
    if (!named(kind, "message")) return false;
    const role, const content = fields(message, &.{ "role", "content" });
    if (!named(role, "toolResult")) return false;
    const body = content orelse return false;
    if (body[0] != '"' and body[0] != '[') return false;
    const v = @intFromPtr(body.ptr) - @intFromPtr(line.ptr);
    const end = v + body.len;
    const text = firstText(body);
    const keep = safeCut(text, excerpt);
    try out.appendSlice(alloc, line[0..v]);
    try out.appendSlice(alloc, "[{\"type\":\"text\",\"text\":\"");
    try out.appendSlice(alloc, text[0..keep]);
    var note: [96]u8 = undefined;
    // The note is plain ASCII: no escape in it but the newline.
    const tail = try std.fmt.bufPrint(&note, "\\n[... {d} bytes of this output stay in the session file]\"}}]", .{end - v});
    try out.appendSlice(alloc, tail);
    try out.appendSlice(alloc, line[end..]);
    return true;
}

/// Native events use a tagged union. Also accept flat tool_result records.
fn elideOutputs(alloc: Allocator, line: []const u8, events: []const u8, excerpt: usize, out: *std.ArrayList(u8)) !bool {
    if (events[0] != '[') return false;
    var items = events[1 .. events.len - 1];
    var copied: usize = 0;
    while (takeValue(&items)) |event| {
        const data = fields(event, &.{"data"})[0];
        const tag, const result, const direct = fields(data, &.{ "type", "tool_result", "output" });
        const output = if (tag == null) fields(result, &.{"output"})[0] else if (named(tag, "tool_result")) direct else null;
        const text = stringBody(output) orelse continue;
        if (text.len <= excerpt) continue;
        const start = @intFromPtr(text.ptr) - @intFromPtr(line.ptr);
        const keep = safeCut(text, excerpt);
        try out.appendSlice(alloc, line[copied..start]);
        try out.appendSlice(alloc, text[0..keep]);
        var note: [96]u8 = undefined;
        try out.appendSlice(alloc, try std.fmt.bufPrint(&note, "\\n[... {d} bytes of this output stay in the session file]", .{text.len}));
        copied = start + text.len;
    }
    if (copied == 0) return false;
    try out.appendSlice(alloc, line[copied..]);
    return true;
}

/// The end (exclusive) of the string that starts at `buf[i]`, a quote.
fn skipString(buf: []const u8, i: usize) ?usize {
    var j = i + 1;
    // Search long output spans with the vectorized single-byte scan.
    // A quote is escaped exactly when an odd run of backslashes precedes it.
    while (std.mem.indexOfScalarPos(u8, buf, j, '"')) |at| {
        var start = at;
        while (start > j and buf[start - 1] == '\\') start -= 1;
        if ((at - start) % 2 == 0) return at + 1;
        j = at + 1;
    }
    return null;
}

/// The end of a value in already validated Pi JSON.
fn skipValue(buf: []const u8, i: usize) ?usize {
    if (i >= buf.len) return null;
    switch (buf[i]) {
        '"' => return skipString(buf, i),
        '[', '{' => {
            var depth: usize = 0;
            var j = i;
            while (std.mem.indexOfAnyPos(u8, buf, j, "\"[]{}")) |at| {
                switch (buf[at]) {
                    '"' => j = skipString(buf, at) orelse return null,
                    '[', '{' => {
                        depth += 1;
                        j = at + 1;
                    },
                    else => {
                        depth -= 1;
                        j = at + 1;
                        if (depth == 0) return j;
                    },
                }
            }
            return null;
        },
        else => return std.mem.indexOfAnyPos(u8, buf, i, " \t\r\n,]}") orelse buf.len,
    }
}

/// Walk only immediate children. The raw Pi validator above checks punctuation,
/// nesting and strings, so the cursor needs no allocations or recursive stack.
fn takeValue(rest: *[]const u8) ?[]const u8 {
    const raw = std.mem.trimStart(u8, rest.*, " \t\r\n,:");
    const end = skipValue(raw, 0) orelse return null;
    if (end == 0) return null;
    rest.* = raw[end..];
    return raw[0..end];
}

/// Retain the last occurrence of each requested field, as Pi's decoder does.
fn fields(token: ?[]const u8, comptime names: []const []const u8) [names.len]?[]const u8 {
    var result: [names.len]?[]const u8 = @splat(null);
    const object = token orelse return result;
    if (object[0] != '{') return result;
    var rest = object[1 .. object.len - 1];
    while (takeValue(&rest)) |key| {
        const value = takeValue(&rest) orelse break;
        inline for (names, 0..) |name, i| {
            if (named(key, name)) result[i] = value;
        }
    }
    return result;
}

fn stringBody(token: ?[]const u8) ?[]const u8 {
    const value = token orelse return null;
    if (value[0] != '"') return null;
    return value[1 .. value.len - 1];
}

/// All names and tags used here are ASCII. Only a Unicode escape can
/// spell one of their bytes differently in valid JSON.
fn named(token: ?[]const u8, expected: []const u8) bool {
    const raw = stringBody(token) orelse return false;
    if (raw.len == expected.len) return std.mem.eql(u8, raw, expected);
    var i: usize = 0;
    for (expected) |byte| {
        if (i >= raw.len) return false;
        if (raw[i] == '\\') {
            if (raw.len - i < 6 or raw[i + 1] != 'u') return false;
            const code = std.fmt.parseInt(u16, raw[i + 2 .. i + 6], 16) catch return false;
            if (code != byte) return false;
            i += 6;
        } else {
            if (raw[i] != byte) return false;
            i += 1;
        }
    }
    return i == raw.len;
}

/// The escaped text of the first text in `value` (a content string, or an
/// array of blocks): the bytes between the quotes of its string.
fn firstText(value: []const u8) []const u8 {
    if (stringBody(value)) |text| return text;
    var blocks = value[1 .. value.len - 1];
    while (takeValue(&blocks)) |block| {
        const kind, const text = fields(block, &.{ "type", "text" });
        if (!named(kind, "text")) continue;
        if (stringBody(text)) |body| return body;
    }
    return "";
}

/// How many of the bytes of `raw` (the inside of a JSON string) to keep so
/// that at most `max` are kept and no escape, UTF-8 sequence or surrogate
/// pair is cut.
fn safeCut(raw: []const u8, max: usize) usize {
    if (raw.len <= max) return raw.len;
    var i: usize = 0;
    // Where the last `\ud8xx`-`\udbxx` escape (a high surrogate) that the walk
    // took whole began.
    var high_at: ?usize = null;
    while (i < max) {
        const c = raw[i];
        const len: usize = if (c == '\\')
            (if (i + 1 < raw.len and raw[i + 1] == 'u') 6 else 2)
        else if (c < 0x80)
            1
        else
            std.unicode.utf8ByteSequenceLength(c) catch 1;
        if (i + len > max) break;
        high_at = null;
        if (c == '\\' and len == 6 and std.ascii.toLower(raw[i + 2]) == 'd' and
            std.mem.indexOfScalar(u8, "89abAB", raw[i + 3]) != null) high_at = i;
        i += len;
    }
    // A high surrogate escape without its low half is not JSON text. The walk
    // found it, so a `\\ud83d` (an escaped backslash, then text) is not taken
    // for one.
    if (high_at) |at| {
        if (at + 6 == i) i = at;
    }
    return i;
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const interop = @import("pi_interop.zig");
const schema = @import("schema.zig");

const header = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}\n";

/// Whether two events are the same event: their encoded forms are equal.
fn sameEvent(alloc: Allocator, a: schema.Event, b: schema.Event) !bool {
    const x = try schema.encodeAlloc(alloc, a);
    defer alloc.free(x);
    const y = try schema.encodeAlloc(alloc, b);
    defer alloc.free(y);
    return std.mem.eql(u8, x, y);
}

fn userLine(alloc: Allocator, out: *std.ArrayList(u8), n: usize, parent: ?usize) !void {
    if (parent) |p| {
        try out.print(alloc, "{{\"type\":\"message\",\"id\":\"u{d}\",\"parentId\":\"t{d}\",", .{ n, p });
    } else try out.print(alloc, "{{\"type\":\"message\",\"id\":\"u{d}\",\"parentId\":null,", .{n});
    try out.print(alloc, "\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"question {d}\"}}],\"timestamp\":1767225601000}}}}\n", .{n});
}

/// A tool result entry `n` with `body_len` bytes of text (plain letters
/// except for an escape and a two-byte character near the cut).
fn toolLine(alloc: Allocator, out: *std.ArrayList(u8), n: usize, body_len: usize) !void {
    try out.print(alloc, "{{\"type\":\"message\",\"id\":\"t{d}\",\"parentId\":\"u{d}\",\"timestamp\":\"2026-01-01T00:00:02.000Z\",\"message\":{{\"role\":\"toolResult\",\"toolCallId\":\"c{d}\",\"toolName\":\"bash\",\"content\":[{{\"type\":\"text\",\"text\":\"line\\n", .{ n, n, n });
    var i: usize = 0;
    while (i < body_len) : (i += 1) {
        const piece: []const u8 = switch (i % 997) {
            0 => "\\u00e9",
            1 => "\xc3\xa9",
            2 => "\\\"q\\\"",
            else => "x",
        };
        try out.appendSlice(alloc, piece);
    }
    try out.appendSlice(alloc, "\"}],\"isError\":false,\"timestamp\":1767225602000}}\n");
}

fn writeFile(tmp: *testing.TmpDir, bytes: []const u8) !void {
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = bytes });
}

test "DISPLAY a session with no big tool result loads exactly as document.load does" {
    const alloc = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, header);
    try userLine(alloc, &raw, 0, null);
    try toolLine(alloc, &raw, 0, 4000);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, raw.items);
    var stats: Stats = .{};
    var shown = try load(alloc, tmp.dir, "s", .{}, &stats);
    defer shown.deinit();
    var full = try document.load(alloc, tmp.dir, "s");
    defer full.deinit();
    try testing.expectEqual(@as(usize, 0), stats.elided);
    const a = try interop.importEvents(alloc, &shown);
    defer interop.freeEvents(alloc, a);
    const b = try interop.importEvents(alloc, &full);
    defer interop.freeEvents(alloc, b);
    try testing.expectEqual(b.len, a.len);
    for (a, b) |x, y| try testing.expect(try sameEvent(alloc, x, y));
}

test "DISPLAY a big tool result keeps its start and says what stays in the file; the rest of the conversation is unchanged" {
    const alloc = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, header);
    try userLine(alloc, &raw, 0, null);
    try toolLine(alloc, &raw, 0, 300_000);
    try userLine(alloc, &raw, 1, 0);
    try toolLine(alloc, &raw, 1, 2000);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, raw.items);
    var stats: Stats = .{};
    var shown = try load(alloc, tmp.dir, "s", .{}, &stats);
    defer shown.deinit();
    var full = try document.load(alloc, tmp.dir, "s");
    defer full.deinit();
    try testing.expectEqual(@as(usize, 1), stats.elided);
    try testing.expect(stats.elided_bytes > 300_000);
    const a = try interop.importEvents(alloc, &shown);
    defer interop.freeEvents(alloc, a);
    const b = try interop.importEvents(alloc, &full);
    defer interop.freeEvents(alloc, b);
    try testing.expectEqual(b.len, a.len);
    var cut: usize = 0;
    for (a, b) |x, y| {
        if (x.data == .tool_result and !try sameEvent(alloc, x, y)) {
            cut += 1;
            const out = x.data.tool_result.output;
            // The start of the output is the start of the real one, whole
            // characters only, and the note follows.
            try testing.expect(out.len < 9 * 1024);
            const marker = std.mem.indexOf(u8, out, "\n[... ") orelse return error.TestUnexpectedResult;
            try testing.expect(std.unicode.utf8ValidateSlice(out));
            try testing.expect(std.mem.startsWith(u8, y.data.tool_result.output, out[0..marker]));
            try testing.expect(std.mem.indexOf(u8, out[marker..], "bytes of this output stay in the session file]") != null);
        } else try testing.expect(try sameEvent(alloc, x, y));
    }
    try testing.expectEqual(@as(usize, 1), cut);
}

test "DISPLAY-STRUCT spaced Pi text blocks keep the first real text with bounded scratch" {
    const alloc = testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    try line.appendSlice(alloc, "{\"type\":\"message\",\"message\":{\"role\":\"toolResult\",\"content\": [" ++
        "{\"type\": \"text\", \"text\": \"start");
    try line.appendNTimes(alloc, 'x', 256 * 1024);
    try line.appendSlice(alloc, "\"}]}}");
    var space: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&space);
    var cut: std.ArrayList(u8) = .empty;
    try testing.expect(try elide(fixed.allocator(), line.items, 5, &cut));
    try testing.expect(std.mem.indexOf(u8, cut.items, "\"text\":\"start\\n[... ") != null);
}

test "DISPLAY-STRUCT Pi excerpts resolve actual paths, last keys and escaped names" {
    const alloc = testing.allocator;
    const raw = header ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"meta\":{\"content\":\"other\"}," ++
        "\"message\":{\"role\":\"toolResult\",\"content\":\"old\",\"cont\\u0065nt\" \t: [" ++
        "{\"type\":\"image\",\"text\":\"image\"},{\"type\":\"t\\u0065xt\",\"nested\":{\"text\":\"wrong\"}," ++
        "\"text\":\"early\",\"te\\u0078t\" : \"right side\"},{\"type\":\"text\",\"text\":\"later\"}]}}\r\n" ++
        "{\"t\\u0079pe\" : \"message\",\"id\":\"b\",\"parentId\":\"a\",\"m\\u0065ssage\":{" ++
        "\"role\" : \"toolResult\", \"content\" : \"third line\"}}\n" ++
        "{\"type\":\"message\",\"id\":\"c\",\"parentId\":\"b\",\"meta\":{\"role\":\"toolResult\"}," ++
        "\"message\":{\"role\":\"user\",\"content\":\"unchanged\"}}\n";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, raw);
    var stats: Stats = .{};
    var doc = try load(alloc, tmp.dir, "s", .{ .cap = 1, .excerpt = 5 }, &stats);
    defer doc.deinit();
    const a = doc.findEntry("a").?;
    const meta = a.obj.get("meta").?.object.get("content").?;
    try testing.expect(meta == .string);
    try testing.expectEqualStrings("other", meta.string);
    const first = a.messageContent().?.items[0].object.get("text").?.string;
    try testing.expect(std.mem.startsWith(u8, first, "right\n[... "));
    const second = doc.findEntry("b").?.messageContent().?.items[0].object.get("text").?.string;
    try testing.expect(std.mem.startsWith(u8, second, "third\n[... "));
    try testing.expectEqualStrings("unchanged", doc.findEntry("c").?.messageObject().?.get("content").?.string);
    try testing.expectEqual(@as(usize, 2), stats.elided);
}

test "DISPLAY-HINT user metadata, a nested session tag and a blank prefix cannot hide a tool result" {
    const alloc = testing.allocator;
    const padding: [index.head_len + 1]u8 = @splat(' ');
    const raw = header ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"metadata\":{\"role\":\"user\",\"content\":\"shadow\"}," ++
        "\"message\":{\"role\":\"toolResult\",\"content\":\"first answer\"}}\n" ++
        "{\"metadata\":{\"type\":\"session\"},\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\"," ++
        "\"message\":{\"role\":\"toolResult\",\"content\":\"other answer\"}}\n" ++ &padding ++
        "{\"type\" : \"message\", \"id\" : \"c\", \"parentId\" : \"b\"," ++
        "\"message\" : { \"role\" : \"tool\\u0052esult\", \"content\" : \"third answer\" }}\n" ++
        "{\"type\":\"message\",\"id\":\"u\",\"parentId\":\"c\",\"message\":{\"role\":\"user\",\"content\":\"toolResult \\u0061\"}}\n";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, raw);
    var stats: Stats = .{};
    var doc = try load(alloc, tmp.dir, "s", .{ .cap = 64, .excerpt = 5 }, &stats);
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 3), stats.elided);
    for ([_][]const u8{ "a", "b", "c" }, [_][]const u8{ "first", "other", "third" }) |id, expected| {
        const body = doc.findEntry(id).?.messageContent().?.items[0].object.get("text").?.string;
        try testing.expectEqualStrings(expected, body[0..5]);
        try testing.expect(std.mem.startsWith(u8, body[5..], "\n[... "));
    }
    try testing.expectEqualStrings("toolResult a", doc.findEntry("u").?.messageObject().?.get("content").?.string);
    var whole = try load(alloc, tmp.dir, "s", .{ .cap = 64, .max_line = 65 }, &stats);
    defer whole.deinit();
    try testing.expectEqual(@as(usize, 0), stats.elided);
    try testing.expectEqualStrings("third answer", whole.findEntry("c").?.messageObject().?.get("content").?.string);
}

test "DISPLAY-STRUCT a malformed or too deep hidden suffix cannot be clipped into valid Pi" {
    const prefix = header ++ "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{" ++
        "\"role\":\"toolResult\",\"content\":[{\"type\":\"text\",\"text\":\"visible";
    const suffix = "\"}]}}\n";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const opts: Options = .{ .cap = 1, .excerpt = 3 };
    for ([_][]const u8{ prefix ++ "\\uZZZZ" ++ suffix, prefix ++ "\xff" ++ suffix, prefix ++ "\"},]}}\n" }) |raw| {
        try writeFile(&tmp, raw);
        if (load(testing.allocator, tmp.dir, "s", opts, null)) |shown| {
            var doc = shown;
            doc.deinit();
            return error.TestExpectedError;
        } else |err| try testing.expectEqual(error.MalformedSessionLine, err);
    }
    const opens: [65]u8 = @splat('[');
    const closes: [65]u8 = @splat(']');
    try writeFile(&tmp, prefix ++ "\"}," ++ &opens ++ "0" ++ &closes ++ "]}}\n");
    try testing.expectError(error.SessionJsonDepthExceeded, load(testing.allocator, tmp.dir, "s", opts, null));
    try writeFile(&tmp, prefix ++ "\\uZZZZ\"}]}}");
    try testing.expectError(error.TornSessionLine, load(testing.allocator, tmp.dir, "s", opts, null));
}

test "DISPLAY-STRUCT native excerpts leave unrelated output fields alone" {
    const alloc = testing.allocator;
    const raw = "{\"type\":\"custom\",\"customType\":\"pz.events\",\"metadata\":{\"output\":\"unchanged\"}," ++
        "\"data\":{\"events\":[{\"data\":{\"tool_result\":{\"output\" : \"result body\"}}}," ++
        "{\"data\":{\"type\":\"text\",\"output\":\"unrelated\"}}]}}";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try testing.expect(try elide(alloc, raw, 6, &out));
    try testing.expect(std.mem.indexOf(u8, out.items, "\"output\":\"unchanged\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"output\":\"unrelated\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"result\\n[... 11 bytes") != null);
}

test "DISPLAY-STRUCT escaped delimiters survive the cut and allocation errors propagate" {
    const Case = struct {
        fn run(alloc: Allocator) !void {
            const visible =
                \\A\\\"B\u00e9
            ;
            const message =
                \\{"type":"message","extra":[null,true,-2.5e-4,{"text":"} [ \" \\"}],"message":{"role":"toolResult","content":[{"type":"text","text":"A\\\"B\u00e9hidden"}]}}
            ;
            const native =
                \\{"type":"custom","customType":"pz.events","data":{"events":[{"data":{"tool_result":{"id":"x","output":"A\\\"B\u00e9hidden","is_err":false}}}]}}
            ;
            for ([_][]const u8{ message, native }) |line| {
                var cut: std.ArrayList(u8) = .empty;
                defer cut.deinit(alloc);
                try testing.expect(try elide(alloc, line, visible.len, &cut));
                try testing.expect(std.mem.indexOf(u8, cut.items, visible ++ "\\n[... ") != null);
                try testing.expect(std.mem.indexOf(u8, cut.items, "hidden") == null);
                try json_depth.checkPiRaw(cut.items, 0);
            }
        }
    };
    var stable = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(stable.allocator(), Case.run, .{});
}

test "DISPLAY the cut never splits an escape, a character or a surrogate pair" {
    const alloc = testing.allocator;
    const seeds = [_][]const u8{
        "ab\\u00e9cd",
        "\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80",
        "\\ud83d\\ude00x",
        "\\\\\\\"\\n",
    };
    var texts: [seeds.len][]u8 = undefined;
    for (seeds, &texts) |seed, *slot| {
        var list: std.ArrayList(u8) = .empty;
        for (0..20) |_| try list.appendSlice(alloc, seed);
        slot.* = try list.toOwnedSlice(alloc);
    }
    defer for (texts) |text| alloc.free(text);
    for (texts) |text| {
        for (1..40) |max| {
            const keep = safeCut(text, max);
            try testing.expect(keep <= max);
            // The kept text is a JSON string body: it parses back.
            const doc = try std.fmt.allocPrint(alloc, "\"{s}\"", .{text[0..keep]});
            defer alloc.free(doc);
            const parsed = try std.json.parseFromSlice([]const u8, alloc, doc, .{});
            defer parsed.deinit();
            try testing.expect(std.unicode.utf8ValidateSlice(parsed.value));
        }
    }
}

test "DISPLAY resuming a session of big tool results holds a small part of the file" {
    const alloc = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, header);
    for (0..12) |n| {
        try userLine(alloc, &raw, n, if (n == 0) null else n - 1);
        try toolLine(alloc, &raw, n, 1_000_000);
    }
    try testing.expect(raw.items.len > 11 * 1024 * 1024);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, raw.items);

    const Peak = struct {
        child: Allocator,
        live: usize = 0,
        peak: usize = 0,

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc_, .resize = resize, .remap = remap, .free = free_ } };
        }
        fn note(self: *@This(), up: usize) void {
            self.live += up;
            self.peak = @max(self.peak, self.live);
        }
        fn alloc_(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const p = self.child.rawAlloc(len, a, ra) orelse return null;
            self.note(len);
            return p;
        }
        fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.child.rawResize(m, a, n, ra)) return false;
            self.live -|= m.len;
            self.note(n);
            return true;
        }
        fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const p = self.child.rawRemap(m, a, n, ra) orelse return null;
            self.live -|= m.len;
            self.note(n);
            return p;
        }
        fn free_(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.live -|= m.len;
            self.child.rawFree(m, a, ra);
        }
    };
    // The screen's document and the events the transcript is built from.
    var shown_peak = Peak{ .child = alloc };
    {
        var shown = try load(shown_peak.allocator(), tmp.dir, "s", .{}, null);
        defer shown.deinit();
        const events = try interop.importEvents(shown_peak.allocator(), &shown);
        interop.freeEvents(shown_peak.allocator(), events);
    }
    // The old path.
    var full_peak = Peak{ .child = alloc };
    {
        var full = try document.load(full_peak.allocator(), tmp.dir, "s");
        defer full.deinit();
        const events = try interop.importEvents(full_peak.allocator(), &full);
        interop.freeEvents(full_peak.allocator(), events);
    }
    // The largest line is read whole (a megabyte here): the rest is a few
    // hundred KiB.
    if (shown_peak.peak * 4 >= raw.items.len) {
        std.debug.print("DISPLAY: peak {d} bytes for a {d} byte file\n", .{ shown_peak.peak, raw.items.len });
        return error.TestUnexpectedResult;
    }
    // The old path held several times the file.
    try testing.expect(full_peak.peak > 2 * raw.items.len);
}

test "DISPLAY-NATIVE a native event record keeps its small outputs and shortens the big ones, and stays JSON" {
    const alloc = testing.allocator;
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(alloc);
    try big.appendNTimes(alloc, 'x', 50_000);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    try line.appendSlice(alloc, "{\"type\":\"custom\",\"customType\":\"pz.events\",\"data\":{\"events\":[");
    try line.appendSlice(alloc, "{\"data\":{\"type\":\"tool_result\",\"id\":\"a\",\"output\":\"small\"}},");
    try line.appendSlice(alloc, "{\"data\":{\"type\":\"tool_result\",\"id\":\"b\",\"output\":\"");
    try line.appendSlice(alloc, big.items);
    try line.appendSlice(alloc, "\"}},{\"data\":{\"type\":\"text\",\"text\":\"said \\\"output\\\":\\\"not one\"}}]}}");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try testing.expect(try elide(alloc, line.items, 1024, &out));
    try testing.expect(out.items.len < 3000);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.items, .{});
    defer parsed.deinit();
    const events = parsed.value.object.get("data").?.object.get("events").?.array.items;
    try testing.expectEqualStrings("small", events[0].object.get("data").?.object.get("output").?.string);
    const cut = events[1].object.get("data").?.object.get("output").?.string;
    try testing.expect(std.mem.indexOf(u8, cut, "50000 bytes of this output stay in the session file]") != null);
    // A record with nothing to cut is left alone.
    out.clearRetainingCapacity();
    try testing.expect(!try elide(alloc, "{\"output\":\"short\"}", 1024, &out));
}

test "DISPLAY-CUT an escaped backslash before u... is text, not a surrogate escape" {
    // `\\ud83d` is a backslash, then the text `ud83d`: nothing to hold back.
    const raw = "ab\\\\ud83dZ";
    try testing.expectEqual(@as(usize, 9), safeCut(raw, 9));
    // A real high surrogate escape at the cut is held back with its pair.
    const pair = "ab\\ud83d\\ude00";
    try testing.expectEqual(@as(usize, 2), safeCut(pair, 8));
    try testing.expectEqual(pair.len, safeCut(pair, 20));
}

test "DISPLAY-HANDLE a file replaced by rename after it was opened is still read from the file the offsets came from" {
    const alloc = testing.allocator;
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(alloc);
    try a.appendSlice(alloc, header);
    try userLine(alloc, &a, 0, null);
    try toolLine(alloc, &a, 0, 200_000);
    try userLine(alloc, &a, 1, 0);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try b.appendSlice(alloc, header);
    try userLine(alloc, &b, 7, null);
    try toolLine(alloc, &b, 7, 400_000);
    try userLine(alloc, &b, 8, 7);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, a.items);
    const file = try secure.openConfined(tmp.dir, "s.jsonl", .{ .mode = .read_only });
    defer file.close(iog.get());
    // pz publishes by rename. On POSIX the name now holds a longer, different file, and the open handle
    // keeps the first. On Windows the secure open denies delete sharing (path_guard_win.zig), so the name
    // cannot move while the handle is held: the rename is refused. Either way the handle reads one file.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "t.jsonl", .data = b.items });
    if (builtin.os.tag == .windows) {
        try testing.expect(std.meta.isError(tmp.dir.rename("t.jsonl", tmp.dir, "s.jsonl", iog.get())));
    } else {
        try tmp.dir.rename("t.jsonl", tmp.dir, "s.jsonl", iog.get());
    }

    var st: Stats = .{};
    var doc = (try loadFile(alloc, file, .{}, &st)) orelse return error.TestUnexpectedResult;
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 1), st.elided);
    // Even when nothing needs cutting, do not reopen the replaced name.
    var uncut_stats: Stats = .{};
    var uncut = try readView(alloc, file, .{ .cap = 500_000 }, &uncut_stats);
    defer uncut.deinit();
    try testing.expectEqual(@as(usize, 0), uncut_stats.elided);
    try testing.expect(uncut.findEntry("u0") != null and uncut.findEntry("u7") == null);
    const events = try interop.importEvents(alloc, &doc);
    defer interop.freeEvents(alloc, events);
    // The document is the first file whole: its own turns, none of the second's.
    var turns: usize = 0;
    for (events) |ev| {
        if (ev.data != .prompt) continue;
        turns += 1;
        try testing.expect(std.mem.startsWith(u8, ev.data.prompt.text, "question "));
        try testing.expect(ev.data.prompt.text[9] == '0' or ev.data.prompt.text[9] == '1');
    }
    try testing.expectEqual(@as(usize, 2), turns);
}
