//! Pi targeted edit batches, matched atomically against the original file.
const std = @import("std");
const iog = @import("iog");
const path_guard = @import("path_guard.zig");
const tools = @import("../tools.zig");
const shared = @import("shared.zig");
const read = @import("read.zig");
const pi_exec = @import("pi_exec.zig");
const nfkc = @import("../unicode_nfkc.zig");
const noop = @import("../testutil/noop_sink.zig");
pub const Err = error{ KindMismatch, InvalidArgs, NotFound, Ambiguous, Overlap, NoChange, Denied, TooLarge, Io, OutOfMemory, InvalidUtf8, Cancelled, ReplacementRange, LineCountMismatch, UnsupportedFileUrlAuthority };
pub const Opts = struct { alloc: std.mem.Allocator, max_bytes: usize, now_ms: i64 = 0 };
pub const Handler = struct {
    alloc: std.mem.Allocator,
    max_bytes: usize,
    now_ms: i64,
    pub fn init(opts: Opts) Handler { return .{ .alloc = opts.alloc, .max_bytes = opts.max_bytes, .now_ms = opts.now_ms }; }
    pub fn run(self: Handler, call: tools.Call, sink: *tools.Sink) Err!tools.Result {
        return self.runInternal(call, sink) catch |e| switch (e) {
            error.WriteFailed => error.OutOfMemory,
            error.Cancelled => if (call.context != null and call.context.?.pi != null) read.abortedResult(self.alloc, call, self.now_ms, self.max_bytes) else error.Cancelled,
            else => |other| other,
        };
    }
    fn runInternal(self: Handler, call: tools.Call, _: *tools.Sink) (Err || error{WriteFailed})!tools.Result {
        if (call.kind != .edit or std.meta.activeTag(call.args) != .edit) return error.KindMismatch;
        const args = call.args.edit;
        // The path as the model wrote it is what Pi names in its texts.
        const shown = if (args.pi) |resolved| resolved.shown else args.path;
        // A Pi profile run resolves the path as Pi's `edit` does and words what Node would report.
        const pi = if (call.context) |context| context.pi else null;
        if (pi != null and call.hasPiRootNaN()) return read.failedResult(self.alloc, call, self.now_ms, self.max_bytes, .invalid_args, try self.alloc.dupe(u8, "Edit tool input is invalid. edits must contain at least one replacement."));
        var target: ?pi_exec.Target = null;
        defer if (target) |t| t.deinit(self.alloc);
        if (pi) |p| {
            target = pi_exec.targetOf(self.alloc, args.path, if (args.pi) |resolved| resolved.abs else null, call.context.?.cwd, p.home) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoCwd => return error.Io,
                error.UnsupportedFileUrlAuthority => return error.UnsupportedFileUrlAuthority,
            };
        } else if (args.path.len == 0) return error.InvalidArgs;
        if (target) |t| if (std.mem.indexOfScalar(u8, t.abs, 0) != null) return read.failedResult(self.alloc, call, self.now_ms, self.max_bytes, .invalid_args, try pi_exec.nulError(self.alloc, "path", t.abs));
        if (args.edits.len == 0) return read.failedResult(self.alloc, call, self.now_ms, self.max_bytes, .invalid_args, try self.alloc.dupe(u8, "Edit tool input is invalid. edits must contain at least one replacement."));
        try checkCancel(call);
        // The working directory itself: Node's access succeeds and the read fails.
        if (target) |t| if (t.is_root) return try read.failedResult(self.alloc, call, self.now_ms, self.max_bytes, .io, try pi_exec.nodeError(self.alloc, "EISDIR", "read", null));
        const host_path = if (target) |t| try pi_exec.hostPath(self.alloc, t.abs) else null;
        defer if (host_path) |p| self.alloc.free(p);
        // Keep the leaf AND all Windows ancestor/link pins through publication.
        var op = path_guard.openFileOpMode(self.alloc, host_path orelse args.path, .{ .mode = .read_write }, call.cancel, pi == null) catch |e| {
            if (e == error.Cancelled) return error.Cancelled;
            if (pi != null) if (try self.piOpenFailure(call, e, shown)) |res| return res;
            return shared.mapFsErr(e);
        };
        defer op.deinit();
        const file = op.file;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        // Pi reads any file; pz keeps its limit on the text it holds in memory.
        const read_cap = if (pi != null) pi_exec.max_file_bytes else self.max_bytes;
        const raw = iog.readFileAllocHandle(a, file, read_cap) catch |e| switch (e) {
            error.StreamTooLong => return error.TooLarge,
            else => return shared.mapFsErr(e),
        };
        const decoded = try read.decodeText(a, raw);
        const bom = std.mem.startsWith(u8, decoded, "\xef\xbb\xbf");
        const content = decoded[(if (bom) @as(usize, 3) else 0)..];
        const first_lf = std.mem.indexOfScalar(u8, content, '\n');
        const crlf = if (first_lf) |i| i > 0 and content[i - 1] == '\r' else false;
        const base = try normalizeLF(a, content);
        var diagnostic: Diagnostic = .{};
        const updated = applyEdits(a, base, args.edits, call, &diagnostic) catch |e| switch (e) {
            error.InvalidArgs, error.NotFound, error.Ambiguous, error.Overlap, error.NoChange, error.ReplacementRange, error.LineCountMismatch => return read.failedResult(self.alloc, call, self.now_ms, self.max_bytes, if (e == error.NotFound) .not_found else .invalid_args, try editError(self.alloc, e, shown, args.edits.len, diagnostic)),
            else => |other| return other,
        };
        const ending = if (crlf) try std.mem.replaceOwned(u8, a, updated, "\n", "\r\n") else updated;
        const final = if (bom) try std.mem.concat(a, u8, &.{"\xef\xbb\xbf", ending}) else ending;
        const encoded = if (pi != null) try pi_exec.hostText(a, final) else final;
        // Diff and all owned result allocations precede filesystem mutation.
        const details_value = try makeDiff(a, shown, base, updated, call);
        const details = if (pi != null) try diffJson(self.alloc, details_value) else try std.json.Stringify.valueAlloc(self.alloc, details_value, .{});
        errdefer self.alloc.free(details);
        const message = try std.fmt.allocPrint(self.alloc, "Successfully replaced {d} block(s) in {s}.", .{args.edits.len, shown});
        errdefer self.alloc.free(message);
        const chunk = message[0..read.cappedLength(message, self.max_bytes)];
        var res = try shared.buildResult(self.alloc, call.id, self.now_ms, chunk, std.math.maxInt(usize), chunk.len);
        errdefer self.alloc.free(res.out);
        @constCast(res.out)[0].backing = message;
        @constCast(res.out)[0].truncated = chunk.len < message.len;
        res.details_json = details;
        res.details_owned = true;
        try checkCancel(call);
        // Recheck identities and exact reparse bytes after edit computation too.
        op.beforeWrite() catch |e| return if (e == error.Cancelled) error.Cancelled else shared.mapFsErr(e);
        file.writePositionalAll(iog.get(), encoded, 0) catch |e| return shared.mapFsErr(e);
        file.setLength(iog.get(), encoded.len) catch |e| return shared.mapFsErr(e);
        if (call.cancel) |cancel| {
            if (cancel.isCanceled()) {
                if (pi != null) return error.Cancelled;
                res.final = .{ .cancelled = .{ .reason = .user } };
            }
        }
        return res;
    }
    pub fn deinitResult(self: Handler, res: tools.Result) void { shared.deinitResult(self.alloc, res); }

    /// Pi's `edit` checks the file with `access` first: `Could not edit file: <path>. Error code: <code>.`
    /// A directory opens for access and fails to read. Null keeps pz's reading of the error.
    fn piOpenFailure(self: Handler, call: tools.Call, err: anyerror, path: []const u8) (Err || error{WriteFailed})!?tools.Result {
        const text = switch (err) {
            error.FileNotFound, error.NotDir => try std.fmt.allocPrint(self.alloc, "Could not edit file: {s}. Error code: ENOENT.", .{path}),
            error.IsDir => try pi_exec.nodeError(self.alloc, "EISDIR", "read", null),
            else => return null,
        };
        return try read.failedResult(self.alloc, call, self.now_ms, self.max_bytes, if (err == error.IsDir) .io else .not_found, text);
    }
};

fn checkCancel(call: tools.Call) error{Cancelled}!void { if (call.cancel) |cancel| if (cancel.isCanceled()) return error.Cancelled; }
fn normalizeLF(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\r') {
            try out.append(a, '\n');
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
        } else try out.append(a, text[i]);
    }
    return out.toOwnedSlice(a);
}
fn whitespace(cp: u21) bool {
    return switch (cp) { 0x9...0xd, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true, else => false };
}
// JS NFKC leaves lone UTF-16 units intact. They are normalization starters,
// so scalar spans on either side normalize independently. The native path
// retains its existing strict UTF-8 contract.
fn fuzzyFor(a: std.mem.Allocator, text: []const u8, call: tools.Call) ![]u8 {
    if (call.context == null or call.context.?.pi == null or std.unicode.utf8ValidateSlice(text)) return fuzzy(a, text);
    if (!std.unicode.wtf8ValidateSlice(text)) return error.InvalidUtf8;
    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(a);
    var start: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[at]) catch return error.InvalidUtf8;
        const cp = std.unicode.wtf8Decode(text[at..][0..n]) catch return error.InvalidUtf8;
        if (cp >= 0xd800 and cp <= 0xdfff) {
            const span = nfkc.normalize(a, text[start..at]) catch |err| switch (err) {
                error.CodepointTooLarge, error.Utf8CannotEncodeSurrogateHalf => return error.InvalidUtf8,
                else => |other| return other,
            };
            defer a.free(span);
            try normalized.appendSlice(a, span);
            try normalized.appendSlice(a, text[at..][0..n]);
            start = at + n;
        }
        at += n;
    }
    const tail = nfkc.normalize(a, text[start..]) catch |err| switch (err) {
        error.CodepointTooLarge, error.Utf8CannotEncodeSurrogateHalf => return error.InvalidUtf8,
        else => |other| return other,
    };
    defer a.free(tail);
    try normalized.appendSlice(a, tail);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(a);
    var lines = std.mem.splitScalar(u8, normalized.items, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try output.append(a, '\n');
        first = false;
        var i: usize = 0;
        var keep: usize = output.items.len;
        while (i < line.len) {
            const n = std.unicode.utf8ByteSequenceLength(line[i]) catch return error.InvalidUtf8;
            const cp = std.unicode.wtf8Decode(line[i..][0..n]) catch return error.InvalidUtf8;
            const mapped: u21 = switch (cp) {
                0x2018...0x201b => '\'', 0x201c...0x201f => '"',
                0x2010...0x2015, 0x2212 => '-',
                0xa0, 0x2002...0x200a, 0x202f, 0x205f, 0x3000 => ' ',
                else => cp,
            };
            if (mapped >= 0xd800 and mapped <= 0xdfff) try output.appendSlice(a, line[i..][0..n]) else {
                var bytes: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(mapped, &bytes) catch return error.InvalidUtf8;
                try output.appendSlice(a, bytes[0..len]);
            }
            i += n;
            if (!whitespace(cp)) keep = output.items.len;
        }
        // Only trailing whitespace of this line is trimmed. Leading whitespace
        // and the opaque lone units retain their original positions.
        output.shrinkRetainingCapacity(keep);
    }
    return output.toOwnedSlice(a);
}

fn fuzzy(a: std.mem.Allocator, text: []const u8) ![]u8 {
    const normalized = nfkc.normalize(a, text) catch |err| switch (err) {
        error.CodepointTooLarge, error.Utf8CannotEncodeSurrogateHalf => return error.InvalidUtf8,
        else => |other| return other,
    };
    defer a.free(normalized);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, normalized, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(a, '\n');
        first = false;
        const view = std.unicode.Utf8View.init(line) catch return error.InvalidUtf8;
        var it = view.iterator();
        var keep: usize = 0;
        while (it.nextCodepoint()) |cp| if (!whitespace(cp)) { keep = it.i; };
        var trimmed = (std.unicode.Utf8View.init(line[0..keep]) catch return error.InvalidUtf8).iterator();
        while (trimmed.nextCodepoint()) |cp| {
            const mapped: u21 = switch (cp) {
                0x2018...0x201b => '\'', 0x201c...0x201f => '"',
                0x2010...0x2015, 0x2212 => '-',
                0xa0, 0x2002...0x200a, 0x202f, 0x205f, 0x3000 => ' ',
                else => cp,
            };
            var bytes: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(mapped, &bytes) catch return error.InvalidUtf8;
            try out.appendSlice(a, bytes[0..n]);
        }
    }
    return out.toOwnedSlice(a);
}
const Diagnostic = struct { index: usize = 0, previous: usize = 0, occurrences: usize = 0 };
const Match = struct { at: usize, len: usize, text: []const u8, index: usize };
fn lessMatch(_: void, x: Match, y: Match) bool { return x.at < y.at or (x.at == y.at and x.index < y.index); }
fn utf16Len(text: []const u8) usize {
    const view = std.unicode.Utf8View.init(text) catch return text.len;
    var it = view.iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |cp| { n += if (cp > 0xffff) @as(usize, 2) else 1; }
    return n;
}
fn applyEdits(a: std.mem.Allocator, original: []const u8, edits: []const tools.Call.EditArgs.Replacement, call: tools.Call, diagnostic: *Diagnostic) Err![]u8 {
    const normalized = try a.alloc(tools.Call.EditArgs.Replacement, edits.len);
    const fuzzy_old = try a.alloc([]const u8, edits.len);
    const fuzzy_original = try fuzzyFor(a, original, call);
    var use_fuzzy = false;
    for (edits, normalized, fuzzy_old, 0..) |edit, *norm, *f, index| {
        diagnostic.index = index;
        norm.* = .{ .oldText = try normalizeLF(a, edit.oldText), .newText = try normalizeLF(a, edit.newText) };
        if (norm.oldText.len == 0) return error.InvalidArgs;
        f.* = try fuzzyFor(a, norm.oldText, call);
        if (std.mem.indexOf(u8, original, norm.oldText) == null and std.mem.indexOf(u8, fuzzy_original, f.*) != null) use_fuzzy = true;
    }
    const base = if (use_fuzzy) fuzzy_original else original;
    const matches = try a.alloc(Match, edits.len);
    for (normalized, fuzzy_old, matches, 0..) |edit, f, *match, index| {
        diagnostic.index = index;
        try checkCancel(call);
        const at = std.mem.indexOf(u8, base, edit.oldText);
        const found = at orelse (std.mem.indexOf(u8, base, f) orelse return error.NotFound);
        const count = if (f.len == 0) utf16Len(fuzzy_original) > 2 else std.mem.count(u8, fuzzy_original, f) > 1;
        if (count) { diagnostic.occurrences = if (f.len == 0) utf16Len(fuzzy_original) - 1 else std.mem.count(u8, fuzzy_original, f); return error.Ambiguous; }
        match.* = .{ .at = found, .len = if (at != null) edit.oldText.len else f.len, .text = edit.newText, .index = index };
    }
    std.mem.sort(Match, matches, {}, lessMatch);
    for (matches[1..], matches[0 .. matches.len - 1]) |current, previous| if (previous.at + previous.len > current.at) {
        diagnostic.index = current.index;
        diagnostic.previous = previous.index;
        return error.Overlap;
    };
    const updated = if (use_fuzzy) try preserveLines(a, original, base, matches) else try replaceMatches(a, base, matches, 0);
    if (std.mem.eql(u8, original, updated)) return error.NoChange;
    return updated;
}
fn replaceMatches(a: std.mem.Allocator, base: []const u8, matches: []const Match, offset: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    var cursor: usize = 0;
    for (matches) |m| {
        const at = m.at - offset;
        try out.appendSlice(a, base[cursor..at]);
        try out.appendSlice(a, m.text);
        cursor = at + m.len;
    }
    try out.appendSlice(a, base[cursor..]);
    return out.toOwnedSlice(a);
}
const Line = struct { start: usize, end: usize };
fn spans(a: std.mem.Allocator, text: []const u8) ![]Line {
    var out: std.ArrayListUnmanaged(Line) = .empty;
    var start: usize = 0;
    while (start < text.len) {
        const end = if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |i| i + 1 else text.len;
        try out.append(a, .{ .start = start, .end = end });
        start = end;
    }
    return out.toOwnedSlice(a);
}
fn preserveLines(a: std.mem.Allocator, original: []const u8, base: []const u8, matches: []const Match) Err![]u8 {
    const old_lines = try spans(a, original);
    const new_lines = try spans(a, base);
    if (old_lines.len != new_lines.len) return error.LineCountMismatch;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var cursor: usize = 0;
    var i: usize = 0;
    while (i < matches.len) {
        const first = i;
        const start_line = blk: {
            for (new_lines, 0..) |line, n| if (matches[i].at >= line.start and matches[i].at < line.end) break :blk n;
            return error.ReplacementRange;
        };
        var end_line = start_line;
        while (new_lines[end_line].end < matches[i].at + matches[i].len) {
            end_line += 1;
            if (end_line >= new_lines.len) return error.ReplacementRange;
        }
        i += 1;
        while (i < matches.len and matches[i].at < new_lines[end_line].end) : (i += 1) {
            while (new_lines[end_line].end < matches[i].at + matches[i].len) {
                end_line += 1;
                if (end_line >= new_lines.len) return error.ReplacementRange;
            }
        }
        try out.appendSlice(a, original[cursor..old_lines[start_line].start]);
        const replaced = try replaceMatches(a, base[new_lines[start_line].start..new_lines[end_line].end], matches[first..i], new_lines[start_line].start);
        try out.appendSlice(a, replaced);
        cursor = old_lines[end_line].end;
    }
    try out.appendSlice(a, original[cursor..]);
    return out.toOwnedSlice(a);
}

const Change = enum { same, add, remove };
const Component = struct { kind: Change, count: usize, previous: ?*const Component };
const Path = struct { old: isize = -1, last: ?*const Component = null };
const Token = struct { kind: Change, text: []const u8, old: usize, new: usize };
fn addComponent(a: std.mem.Allocator, path: *Path, kind: Change, count: usize) !void {
    const c = try a.create(Component);
    const prior = path.last;
    c.* = if (prior != null and prior.?.kind == kind) .{ .kind = kind, .count = prior.?.count + count, .previous = prior.?.previous } else .{ .kind = kind, .count = count, .previous = prior };
    path.last = c;
}
fn extract(a: std.mem.Allocator, path: *Path, diagonal: isize, old: []const Line, new: []const Line, before: []const u8, after: []const u8) !isize {
    var new_pos = path.old - diagonal;
    var count: usize = 0;
    while (path.old + 1 < @as(isize, @intCast(old.len)) and new_pos + 1 < @as(isize, @intCast(new.len))) {
        const o = old[@intCast(path.old + 1)];
        const n = new[@intCast(new_pos + 1)];
        if (!std.mem.eql(u8, before[o.start..o.end], after[n.start..n.end])) break;
        path.old += 1; new_pos += 1; count += 1;
    }
    if (count > 0) try addComponent(a, path, .same, count);
    return new_pos;
}
fn diffTokens(a: std.mem.Allocator, before: []const u8, after: []const u8, call: tools.Call) Err![]Token {
    const old = try spans(a, before);
    const new = try spans(a, after);
    const max: isize = @intCast(old.len + new.len);
    const paths = try a.alloc(?Path, @intCast(2 * max + 3));
    @memset(paths, null);
    const center = max + 1;
    var seed: Path = .{};
    _ = try extract(a, &seed, 0, old, new, before, after);
    paths[@intCast(center)] = seed;
    var final = seed;
    var low = -max;
    var high = max;
    var d: isize = 1;
    outer: while (d <= max) : (d += 1) {
        try checkCancel(call);
        var k = @max(low, -d);
        while (k <= @min(high, d)) : (k += 2) {
            const idx: usize = @intCast(center + k);
            const remove = paths[idx - 1];
            const add = paths[idx + 1];
            paths[idx - 1] = null;
            const can_add = if (add) |p| p.old - k >= 0 and p.old - k < @as(isize, @intCast(new.len)) else false;
            const can_remove = if (remove) |p| p.old + 1 < @as(isize, @intCast(old.len)) else false;
            if (!can_add and !can_remove) { paths[idx] = null; continue; }
            var base = if (!can_remove or (can_add and remove.?.old < add.?.old)) add.? else remove.?;
            const adding = !can_remove or (can_add and remove.?.old < add.?.old);
            try addComponent(a, &base, if (adding) .add else .remove, 1);
            if (!adding) base.old += 1;
            const n = try extract(a, &base, k, old, new, before, after);
            if (base.old + 1 >= @as(isize, @intCast(old.len)) and n + 1 >= @as(isize, @intCast(new.len))) { final = base; break :outer; }
            paths[idx] = base;
            if (base.old + 1 >= @as(isize, @intCast(old.len))) high = @min(high, k - 1);
            if (n + 1 >= @as(isize, @intCast(new.len))) low = @max(low, k + 1);
        }
    }
    var reverse: std.ArrayListUnmanaged(*const Component) = .empty;
    var last = final.last;
    while (last) |c| { try reverse.append(a, c); last = c.previous; }
    std.mem.reverse(*const Component, reverse.items);
    var out: std.ArrayListUnmanaged(Token) = .empty;
    var o: usize = 0;
    var n: usize = 0;
    for (reverse.items) |c| {
        var j: usize = 0;
        while (j < c.count) : (j += 1) {
            const line = if (c.kind == .remove) old[o] else new[n];
            const source = if (c.kind == .remove) before else after;
            try out.append(a, .{ .kind = c.kind, .text = source[line.start..line.end], .old = o + 1, .new = n + 1 });
            if (c.kind != .add) o += 1;
            if (c.kind != .remove) n += 1;
        }
    }
    return out.toOwnedSlice(a);
}
const Diff = struct { diff: []const u8, patch: []const u8, firstChangedLine: usize };
fn diffJson(a: std.mem.Allocator, value: Diff) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try out.writer.writeAll("{\"diff\":");
    try @import("pi_args.zig").writeJsonString(&out.writer, value.diff);
    try out.writer.writeAll(",\"patch\":");
    try @import("pi_args.zig").writeJsonString(&out.writer, value.patch);
    try out.writer.print(",\"firstChangedLine\":{d}}}", .{value.firstChangedLine});
    return out.toOwnedSlice();
}

fn makeDiff(a: std.mem.Allocator, path: []const u8, before: []const u8, after: []const u8, call: tools.Call) (Err || error{WriteFailed})!Diff {
    const tokens = try diffTokens(a, before, after, call);
    var display: std.Io.Writer.Allocating = .init(a);
    var patch: std.Io.Writer.Allocating = .init(a);
    try patch.writer.print("--- {s}\n+++ {s}\n", .{path, path});
    const max_lines = @max(std.mem.count(u8, before, "\n"), std.mem.count(u8, after, "\n")) + 1;
    const width = std.fmt.count("{d}", .{max_lines});
    var first: ?usize = null;
    var last_display = false;
    var i: usize = 0;
    while (i < tokens.len) {
        if (tokens[i].kind != .same) {
            if (first == null) first = tokens[i].new;
            try displayLine(&display.writer, tokens[i], width, &last_display);
            i += 1;
            continue;
        }
        const start = i;
        while (i < tokens.len and tokens[i].kind == .same) : (i += 1) {}
        const leading = start > 0;
        const trailing = i < tokens.len;
        const count = i - start;
        const all = leading and trailing and count <= 8;
        const head = if (all) count else if (leading) @min(count, 4) else 0;
        const tail = if (!all and trailing) @min(count - head, 4) else 0;
        for (tokens[start..][0..head]) |t| try displayLine(&display.writer, t, width, &last_display);
        if (head + tail < count) {
            if (last_display) try display.writer.writeByte('\n');
            try display.writer.writeByte(' ');
            try display.writer.splatByteAll(' ', width);
            try display.writer.writeAll(" ...");
            last_display = true;
        }
        for (tokens[i - tail..i]) |t| try displayLine(&display.writer, t, width, &last_display);
    }
    i = 0;
    while (i < tokens.len) {
        while (i < tokens.len and tokens[i].kind == .same) : (i += 1) {}
        if (i == tokens.len) break;
        const start = i - @min(i, 4);
        var last_change = i;
        var scan = i + 1;
        while (scan < tokens.len) : (scan += 1) if (tokens[scan].kind != .same) {
            if (scan - last_change > 9) break;
            last_change = scan;
        };
        const end = @min(last_change + 5, tokens.len);
        var old_count: usize = 0;
        var new_count: usize = 0;
        for (tokens[start..end]) |t| { if (t.kind != .add) old_count += 1; if (t.kind != .remove) new_count += 1; }
        try patch.writer.print("@@ -{d},{d} +{d},{d} @@\n", .{tokens[start].old - @as(usize, @intFromBool(old_count == 0)), old_count, tokens[start].new - @as(usize, @intFromBool(new_count == 0)), new_count});
        for (tokens[start..end]) |t| {
            try patch.writer.writeByte(switch (t.kind) { .same => ' ', .add => '+', .remove => '-' });
            try patch.writer.writeAll(t.text);
            if (!std.mem.endsWith(u8, t.text, "\n")) try patch.writer.writeAll("\n\\ No newline at end of file\n");
        }
        i = end;
    }
    return .{ .diff = try a.dupe(u8, display.written()), .patch = try a.dupe(u8, patch.written()), .firstChangedLine = first orelse 1 };
}
fn displayLine(w: *std.Io.Writer, t: Token, width: usize, written: *bool) !void {
    if (written.*) try w.writeByte('\n');
    written.* = true;
    const n = if (t.kind == .add) t.new else t.old;
    try w.writeByte(switch (t.kind) { .same => ' ', .add => '+', .remove => '-' });
    try w.splatByteAll(' ', width - std.fmt.count("{d}", .{n}));
    try w.print("{d} {s}", .{n, std.mem.trimEnd(u8, t.text, "\n")});
}

test "edit handler denies hardlinked file" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "base.txt", .data = "alpha\n" });
    try tmp.dir.hardLink("base.txt", tmp.dir, "alias.txt", iog.get(), .{});

    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 64,
    });
    try std.testing.expectError(error.Denied, handler.run(.{
        .id = "e-link",
        .kind = .edit,
        .args = .{
            .edit = .{
                .path = "alias.txt",
                .edits = &.{.{ .oldText = "alpha", .newText = "beta" }},
            },
        },
        .src = .model,
        .at_ms = 0,
    }, sink));
}

fn editError(a: std.mem.Allocator, err: Err, path: []const u8, count: usize, d: Diagnostic) ![]u8 {
    return switch (err) {
        error.InvalidArgs => if (count == 1) std.fmt.allocPrint(a, "oldText must not be empty in {s}.", .{path}) else std.fmt.allocPrint(a, "edits[{d}].oldText must not be empty in {s}.", .{d.index, path}),
        error.NotFound => if (count == 1) std.fmt.allocPrint(a, "Could not find the exact text in {s}. The old text must match exactly including all whitespace and newlines.", .{path}) else std.fmt.allocPrint(a, "Could not find edits[{d}] in {s}. The oldText must match exactly including all whitespace and newlines.", .{d.index, path}),
        error.Ambiguous => if (count == 1) std.fmt.allocPrint(a, "Found {d} occurrences of the text in {s}. The text must be unique. Please provide more context to make it unique.", .{d.occurrences, path}) else std.fmt.allocPrint(a, "Found {d} occurrences of edits[{d}] in {s}. Each oldText must be unique. Please provide more context to make it unique.", .{d.occurrences, d.index, path}),
        error.Overlap => std.fmt.allocPrint(a, "edits[{d}] and edits[{d}] overlap in {s}. Merge them into one edit or target disjoint regions.", .{d.previous, d.index, path}),
        error.NoChange => if (count == 1) std.fmt.allocPrint(a, "No changes made to {s}. The replacement produced identical content. This might indicate an issue with special characters or the text not existing as expected.", .{path}) else std.fmt.allocPrint(a, "No changes made to {s}. The replacements produced identical content.", .{path}),
        error.ReplacementRange => a.dupe(u8, "Replacement range is outside the base content."),
        error.LineCountMismatch => a.dupe(u8, "Cannot preserve unchanged lines because the base content has a different line count."),
        else => error.InvalidArgs,
    };
}

fn allocationFixture(alloc: std.mem.Allocator) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "in.txt", .data = "abc\n" });
    const h = Handler.init(.{ .alloc = alloc, .max_bytes = 1024 });
    const result = h.run(.{ .id = "oom", .kind = .edit, .args = .{ .edit = .{ .path = "in.txt", .edits = &.{.{ .oldText = "abc", .newText = "xyz" }} } }, .src = .system, .at_ms = 1 }, noop.sink()) catch |e| {
        const got = try tmp.dir.readFileAlloc(iog.get(), "in.txt", std.testing.allocator, .limited(32));
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings("abc\n", got);
        return e;
    };
    defer h.deinitResult(result);
    const got = try tmp.dir.readFileAlloc(iog.get(), "in.txt", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("xyz\n", got);
}

test "TC01 edit alloc failures preserve original file and release owned result" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationFixture, .{});
}
