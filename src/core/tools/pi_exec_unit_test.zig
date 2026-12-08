//! CORE-B: the pure functions behind Pi's `read`, `write`, `edit` and `bash`, against the installed
//! Pi 0.85.1 functions.
//!
//! `pi_exec_vectors.json` is the output of `tools/pi_exec_oracle/vectors.mjs`: `normalizePath` and
//! `resolvePath` (dist/utils/paths.js), `truncateTail` (truncate.js), `OutputAccumulator` fed with
//! random byte-level chunk splits, invalid UTF-8 and limits small enough to trim its rolling tail
//! (output-accumulator.js), and `prepareArguments` of `edit` (edit.js). The vectors came from Node on
//! Windows; the path vectors are Windows-only.
const std = @import("std");
const iog = @import("iog");
const pi_exec = @import("pi_exec.zig");
const pi_shell = @import("../pi_shell.zig");
const pi_truncate = @import("truncate.zig");
const tools_mod = @import("../tools.zig");
const Final = tools_mod.Result.Final;
const bash = @import("bash.zig");
const builtin_tools = @import("builtin.zig");
const pi_noop = @import("../testutil/noop_sink.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const vectors = @embedFile("pi_exec_vectors.json");
const vectors_sha256 = "3060966f4b5eb03142a4497282b7f12e116b51d2ce5317240e21ac59cbda84f6";
const count_normalize: usize = 44;
const count_resolve: usize = 45;
const count_tail: usize = 256;
const count_acc: usize = 220;
const count_prepare_edit: usize = 31;
const count_format_size: usize = 220;

fn load(arena: Allocator) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, vectors, .{});
}

fn rows(root: Value, key: []const u8) []const Value {
    return root.object.get(key).?.array.items;
}

fn str(v: Value, key: []const u8) []const u8 {
    return v.object.get(key).?.string;
}

fn int(v: Value, key: []const u8) usize {
    return @intCast(v.object.get(key).?.integer);
}

fn boolean(v: Value, key: []const u8) bool {
    return v.object.get(key).?.bool;
}

fn b64(a: Allocator, text: []const u8) ![]u8 {
    const dec = std.base64.standard.Decoder;
    const out = try a.alloc(u8, try dec.calcSizeForSlice(text));
    try dec.decode(out, text);
    return out;
}

test "CB2 vectors: the file is the pinned one and has the pinned counts" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(vectors, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(vectors_sha256, &hex);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try load(arena.allocator());
    try std.testing.expectEqual(count_normalize, rows(root, "normalize").len);
    try std.testing.expectEqual(count_resolve, rows(root, "resolve").len);
    try std.testing.expectEqual(count_tail, rows(root, "tail").len);
    try std.testing.expectEqual(count_acc, rows(root, "acc").len);
    try std.testing.expectEqual(count_prepare_edit, rows(root, "prepareEdit").len);
    try std.testing.expectEqual(count_format_size, rows(root, "formatSize").len);
}

fn skipFileUrl(input: []const u8) bool {
    return std.mem.startsWith(u8, input, "file:");
}

test "CB2 normalizePath: every vector equals Pi's (file: URLs are a listed divergence)" {
    if (!pi_exec.is_windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try load(a);
    const home = str(root, "home");
    var checked: usize = 0;
    for (rows(root, "normalize")) |row| {
        const input = str(row, "input");
        if (skipFileUrl(input)) continue;
        const plain = try pi_exec.normalizePath(std.testing.allocator, input, .{ .home = home });
        defer std.testing.allocator.free(plain);
        std.testing.expectEqualStrings(str(row, "plain"), plain) catch |err| {
            std.debug.print("normalizePath({s}) plain\n", .{input});
            return err;
        };
        const full = try pi_exec.normalizePath(std.testing.allocator, input, .{ .unicode_spaces = true, .strip_at = true, .home = home });
        defer std.testing.allocator.free(full);
        std.testing.expectEqualStrings(str(row, "full"), full) catch |err| {
            std.debug.print("normalizePath({s}) full\n", .{input});
            return err;
        };
        checked += 1;
    }
    try std.testing.expect(checked >= count_normalize - 2);
}

test "CB2 target: the resolved path of every vector equals Pi's resolvePath" {
    if (!pi_exec.is_windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try load(arena.allocator());
    const home = str(root, "home");
    var failures: usize = 0;
    for (rows(root, "resolve")) |row| {
        const input = str(row, "input");
        const base = if (row.object.get("base")) |b| b.string else str(root, "base");
        const target = try pi_exec.target(std.testing.allocator, input, base, home);
        defer target.deinit(std.testing.allocator);
        if (!std.mem.eql(u8, str(row, "resolved"), target.abs)) {
            failures += 1;
            std.debug.print("resolvePath({s}, {s}): pi {s}, pz {s}\n", .{ input, base, str(row, "resolved"), target.abs });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

fn expectTruncation(want: Value, got: pi_exec.Truncation) !void {
    try std.testing.expectEqualStrings(str(want, "content"), got.content);
    try std.testing.expectEqual(boolean(want, "truncated"), got.truncated);
    switch (want.object.get("truncatedBy").?) {
        .null => try std.testing.expect(got.truncated_by == null),
        .string => |by| try std.testing.expectEqualStrings(by, @tagName(got.truncated_by orelse return error.TestUnexpectedResult)),
        else => return error.TestBadVector,
    }
    try std.testing.expectEqual(int(want, "totalLines"), got.total_lines);
    try std.testing.expectEqual(int(want, "totalBytes"), got.total_bytes);
    try std.testing.expectEqual(int(want, "outputLines"), got.output_lines);
    try std.testing.expectEqual(int(want, "outputBytes"), got.output_bytes);
    try std.testing.expectEqual(boolean(want, "lastLinePartial"), got.last_line_partial);
    try std.testing.expectEqual(boolean(want, "firstLineExceedsLimit"), got.first_line_exceeds_limit);
    try std.testing.expectEqual(int(want, "maxLines"), got.max_lines);
    try std.testing.expectEqual(int(want, "maxBytes"), got.max_bytes);
}

fn expectJson(want: []const u8, got: pi_exec.Truncation) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try got.writeJson(&out.writer);
    try std.testing.expectEqualStrings(want, out.written());
}

test "CB2 truncateTail: every vector equals Pi's, fields and JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try load(arena.allocator());
    for (rows(root, "tail"), 0..) |row, i| {
        const got = pi_exec.truncateTail(str(row, "text"), int(row, "maxLines"), int(row, "maxBytes"));
        errdefer std.debug.print("tail vector {d}: {s}\n", .{ i, str(row, "text") });
        try expectTruncation(row.object.get("result").?, got);
        try expectJson(str(row, "json"), got);
    }
}

test "CB2 accumulator: chunked, damaged and long output equals Pi's snapshot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try load(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_dir = try iog.realpathAlloc(a, tmp.dir, ".");
    var used: usize = 0;
    for (rows(root, "acc"), 0..) |row, i| {
        errdefer std.debug.print("acc vector {d}\n", .{i});
        var acc: pi_exec.Accumulator = .{
            .alloc = std.testing.allocator,
            .max_lines = int(row, "maxLines"),
            .max_bytes = int(row, "maxBytes"),
            .temp_dir = temp_dir,
        };
        defer acc.deinit();
        var raw: std.ArrayList(u8) = .empty;
        for (row.object.get("chunks").?.array.items) |chunk| {
            const bytes = try b64(a, chunk.string);
            try raw.appendSlice(a, bytes);
            try acc.append(bytes);
        }
        try acc.finish();
        const snap = try acc.snapshot(false);
        const want = row.object.get("truncation").?;
        // The vectors keep `content` out of `truncation`; it is the snapshot's own.
        try std.testing.expectEqualStrings(str(row, "content"), snap.content);
        try std.testing.expectEqual(int(want, "totalLines"), snap.truncation.total_lines);
        try std.testing.expectEqual(int(want, "totalBytes"), snap.truncation.total_bytes);
        try std.testing.expectEqual(int(want, "outputLines"), snap.truncation.output_lines);
        try std.testing.expectEqual(int(want, "outputBytes"), snap.truncation.output_bytes);
        try std.testing.expectEqual(boolean(want, "truncated"), snap.truncation.truncated);
        try std.testing.expectEqual(boolean(want, "lastLinePartial"), snap.truncation.last_line_partial);
        try std.testing.expectEqual(boolean(want, "firstLineExceedsLimit"), snap.truncation.first_line_exceeds_limit);
        switch (want.object.get("truncatedBy").?) {
            .null => try std.testing.expect(snap.truncation.truncated_by == null),
            .string => |by| try std.testing.expectEqualStrings(by, @tagName(snap.truncation.truncated_by orelse return error.TestUnexpectedResult)),
            else => return error.TestBadVector,
        }
        try expectJson(str(row, "json"), snap.truncation);
        try std.testing.expectEqual(int(row, "lastLineBytes"), acc.lastLineBytes());
        try std.testing.expectEqual(boolean(row, "tempFileUsed"), acc.temp_path != null);
        if (acc.temp_path) |path| {
            used += 1;
            try acc.closeTemp();
            const file = try iog.openFileAbsolute(path, .{});
            defer file.close(iog.get());
            const spilled = try iog.readFileAllocHandle(a, file, 1 << 24);
            try std.testing.expectEqualSlices(u8, raw.items, spilled);
        }
    }
    try std.testing.expect(used > 100);
}

test "CB2 accumulator: every allocation failure unwinds" {
    const Check = struct {
        fn run(alloc: Allocator) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer scratch.deinit();
            const dir = try iog.realpathAlloc(scratch.allocator(), tmp.dir, ".");
            var acc: pi_exec.Accumulator = .{ .alloc = alloc, .max_lines = 3, .max_bytes = 16, .temp_dir = dir };
            defer acc.deinit();
            try acc.append("alpha\nbeta\n");
            try acc.append("\xe6\x97");
            try acc.append("\xa5 gamma\ndelta\nepsilon\nzeta\n");
            try acc.finish();
            _ = try acc.snapshot(true);
            try acc.closeTemp();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "CB2 prepareEditArguments: every vector equals Pi's prepareArguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try load(arena.allocator());
    for (rows(root, "prepareEdit")) |row| {
        const got = try pi_exec.prepareEditArguments(std.testing.allocator, str(row, "input"));
        defer std.testing.allocator.free(got);
        std.testing.expectEqualStrings(str(row, "output"), got) catch |err| {
            std.debug.print("prepareArguments({s})\n", .{str(row, "input")});
            return err;
        };
    }
}

test "CB2 prepareEditArguments propagates every allocation failure" {
    const Check = struct {
        fn run(raw: []const u8) !void {
            const expected = try pi_exec.prepareEditArguments(std.testing.allocator, raw);
            defer std.testing.allocator.free(expected);
            // The preparer's arena growth depends on allocation addresses, not a fixed count
            // (as in pi_args.oomPublic). Sweep failure indices with a finite upper bound.
            var failures: usize = 0;
            for (0..128) |fail_index| {
                var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
                if (pi_exec.prepareEditArguments(failing.allocator(), raw)) |prepared| {
                    {
                        defer failing.allocator().free(prepared);
                        try std.testing.expectEqualStrings(expected, prepared);
                        try std.testing.expect(prepared.len != 0);
                    }
                    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                    if (failing.has_induced_failure) continue;
                    try std.testing.expect(failures > 0);
                    return;
                } else |err| {
                    try std.testing.expectEqual(error.OutOfMemory, err);
                    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                    failures += 1;
                }
            }
            return error.TestUnexpectedResult;
        }
    };
    const cases = [_][]const u8{
        "{",
        "[]",
        "{\"path\":\"a\",\"edits\":\"not json\"}",
        "{\"path\":\"a\",\"edits\":{\"oldText\":\"a\",\"newText\":\"b\"}}",
        "{\"path\":\"a\",\"edits\":\"[{\\\"oldText\\\":\\\"a\\\",\\\"newText\\\":\\\"b\\\"}]\"}",
        "{\"path\":\"a\",\"edits\":\"{\\\"oldText\\\":\\\"a\\\",\\\"newText\\\":\\\"b\\\"}\",\"oldText\":\"b\",\"newText\":\"c\"}",
        "{\"path\":\"a\",\"edits\":\"0\",\"oldText\":\"a\",\"newText\":\"b\"}",
    };
    for (cases) |raw| try Check.run(raw);
    const bounded = try nested(std.testing.allocator, "{\"path\":\"a\",\"edits\":\"", 40, "\"}");
    defer std.testing.allocator.free(bounded);
    try Check.run(bounded);
}

test "CB2 formatSize: every vector equals Pi's, ties included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try load(arena.allocator());
    var buf: [32]u8 = undefined;
    for (rows(root, "formatSize")) |row| {
        const bytes = int(row, "bytes");
        std.testing.expectEqualStrings(str(row, "text"), pi_exec.formatSize(&buf, bytes)) catch |err| {
            std.debug.print("formatSize({d})\n", .{bytes});
            return err;
        };
    }
}

test "CB2 target: inside the working directory the path policy gets a relative path, outside it the absolute one" {
    if (!pi_exec.is_windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const Case = struct { cwd: []const u8, raw: []const u8, open: []const u8, root: bool = false };
    const cases = [_]Case{
        .{ .cwd = "C:\\work\\proj", .raw = "a.txt", .open = "a.txt" },
        .{ .cwd = "C:\\work\\proj", .raw = "sub\\..\\a.txt", .open = "a.txt" },
        // Inside the working directory the separators are `/`, the form the policy's patterns split on.
        .{ .cwd = "C:\\work\\proj", .raw = "sub/deep/a.txt", .open = "sub/deep/a.txt" },
        .{ .cwd = "C:\\work\\proj", .raw = "sub\\deep\\.pz\\config", .open = "sub/deep/.pz/config" },
        .{ .cwd = "C:\\work\\proj", .raw = "..\\x", .open = "C:\\work\\x" },
        .{ .cwd = "C:\\work\\proj", .raw = "C:\\work\\proj\\q", .open = "q" },
        .{ .cwd = "C:\\work\\proj", .raw = "c:\\WORK\\Proj\\q", .open = "q" },
        .{ .cwd = "C:\\work\\proj", .raw = "C:\\work\\project\\q", .open = "C:\\work\\project\\q" },
        .{ .cwd = "C:\\work\\proj", .raw = "D:\\work\\proj\\q", .open = "D:\\work\\proj\\q" },
        .{ .cwd = "C:\\work\\proj", .raw = "/c/work/proj/q", .open = "q" },
        .{ .cwd = "C:\\work\\proj", .raw = ".", .open = ".", .root = true },
        .{ .cwd = "C:\\work\\proj", .raw = "", .open = ".", .root = true },
        .{ .cwd = "C:\\work\\proj", .raw = "a/..", .open = ".", .root = true },
        .{ .cwd = "C:\\work\\proj\\", .raw = "a.txt", .open = "a.txt" },
        .{ .cwd = "C:\\", .raw = "x", .open = "x" },
        .{ .cwd = "C:\\", .raw = "..\\x", .open = "x" },
        .{ .cwd = "C:\\", .raw = "D:\\x", .open = "D:\\x" },
    };
    for (cases) |case| {
        const target = try pi_exec.target(alloc, case.raw, case.cwd, null);
        defer target.deinit(alloc);
        std.testing.expectEqualStrings(case.open, target.open) catch |err| {
            std.debug.print("target({s}, {s})\n", .{ case.raw, case.cwd });
            return err;
        };
        try std.testing.expectEqual(case.root, target.is_root);
    }
}

test "CB2 a BMP header whose offsets overflow 32 bits is not an image" {
    // A file the model can write: "BM", then a pixel offset and a DIB size whose sum does not
    // fit in 32 bits. The image check must reject it, not overflow.
    var head: [30]u8 = @splat(0);
    head[0] = 'B';
    head[1] = 'M';
    std.mem.writeInt(u32, head[10..14], 0xFFFF_FFF0, .little);
    std.mem.writeInt(u32, head[14..18], 0xFFFF_FFFF, .little);
    try std.testing.expect(pi_exec.detectImageMime(&head) == null);
}

test "CB2 a JPEG segment length near 64 KiB does not overflow the parser" {
    // A real JPEG may carry a 0xFFFF-byte segment (a full ICC chunk); the walk must not wrap.
    const max_seg = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE1, 0xFF, 0xFF };
    const near_max = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE2, 0xFF, 0xFE };
    try std.testing.expect(pi_exec.imageDimensions("image/jpeg", &max_seg) == null);
    try std.testing.expect(pi_exec.imageDimensions("image/jpeg", &near_max) == null);
}

fn nested(alloc: std.mem.Allocator, prefix: []const u8, depth: usize, suffix: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, prefix);
    try out.appendNTimes(alloc, '[', depth);
    try out.appendNTimes(alloc, ']', depth);
    try out.appendSlice(alloc, suffix);
    return out.toOwnedSlice(alloc);
}

test "CB2 edit argument preparation refuses nesting it would recurse on" {
    const alloc = std.testing.allocator;
    // Deep brackets inside a string-valued `edits`: prepared arguments must not recurse per level.
    const in_string = try nested(alloc, "{\"path\":\"a\",\"edits\":\"", 100_000, "\"}");
    defer alloc.free(in_string);
    const out1 = try pi_exec.prepareEditArguments(alloc, in_string);
    defer alloc.free(out1);
    try std.testing.expectEqualStrings(in_string, out1);
    // Deep raw `edits` with the legacy oldText/newText shape, which re-serializes the arguments.
    const in_raw = try nested(alloc, "{\"path\":\"a\",\"oldText\":\"x\",\"newText\":\"y\",\"edits\":", 100_000, "}");
    defer alloc.free(in_raw);
    const out2 = try pi_exec.prepareEditArguments(alloc, in_raw);
    defer alloc.free(out2);
    try std.testing.expectEqualStrings(in_raw, out2);
    // A deep array-valued `edits` string next to a legacy pair: Pi parses this array, then
    // refuses its invalid items. If the top level were neither an array nor an edit object, Pi
    // would drop it and apply the legacy pair; pz refuses all over-bound strings unchanged.
    const in_legacy = try nested(alloc, "{\"path\":\"a\",\"oldText\":\"x\",\"newText\":\"y\",\"edits\":\"", 100_000, "\"}");
    defer alloc.free(in_legacy);
    const out3 = try pi_exec.prepareEditArguments(alloc, in_legacy);
    defer alloc.free(out3);
    try std.testing.expectEqualStrings(in_legacy, out3);
}

// ---------------------------------------------------------------------------------------------
// Pi 1.4.0 additions: `truncateMiddle`, `OutputAccumulator.readFullOutput`, and the exit-code
// semantics of `bash.js` (128+signal, a null code, `wall_time_seconds`).
// ---------------------------------------------------------------------------------------------

test "PI140 truncateMiddle: half the budget at each end, character boundary, code-point count" {
    // Pi 1.4.0 truncate.js:219-245. `headEnd = Math.floor(maxBytes / 2)`, stepped back over a
    // continuation byte; `tailStart = buf.length - (maxBytes - Math.floor(maxBytes / 2))`, stepped
    // forward; `removedChars = Array.from(middle).length` (code points);
    // `content: `${head}…${removedChars} chars truncated…${tail}``.
    const a = std.testing.allocator;
    const cases = [_]struct { text: []const u8, max: usize, want: []const u8, removed: usize, lines: usize }{
        .{ .text = "abcdef", .max = 4, .want = "ab\u{2026}2 chars truncated\u{2026}ef", .removed = 2, .lines = 1 },
        // [61 C3 A9 62 63] with max 4: the head cut steps back to 1, the tail starts on 3.
        .{ .text = "a\u{e9}bc", .max = 4, .want = "a\u{2026}1 chars truncated\u{2026}bc", .removed = 1, .lines = 1 },
        .{ .text = "ab", .max = 2, .want = "ab", .removed = 0, .lines = 1 },
        // splitLinesForCounting drops the empty piece a trailing newline leaves.
        .{ .text = "a\nb\n", .max = 2, .want = "a\u{2026}2 chars truncated\u{2026}\n", .removed = 2, .lines = 2 },
    };
    for (cases) |case| {
        const got = try pi_truncate.truncateMiddle(a, case.text, case.max);
        defer a.free(got.content);
        try std.testing.expectEqualStrings(case.want, got.content);
        try std.testing.expectEqual(case.max < case.text.len, got.truncated);
        try std.testing.expectEqual(case.removed, got.removed_chars);
        try std.testing.expectEqual(case.text.len, got.total_bytes);
        try std.testing.expectEqual(case.lines, got.total_lines);
    }
}

fn readFullOutputCase(a: Allocator, text: []const u8, max_bytes: usize) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(dir);
    var acc: pi_exec.Accumulator = .{ .alloc = a, .max_bytes = 16, .temp_dir = dir };
    defer acc.deinit();
    try acc.append(text);
    try acc.finish();
    _ = try acc.snapshot(true);
    try acc.closeTemp();
    const full = try acc.readFullOutput(max_bytes);
    try std.testing.expectEqual(max_bytes < text.len and acc.temp_path != null, full.truncated);
    return full.content;
}

test "PI140 readFullOutput: the whole output while it fits, else head and tail around Pi's marker" {
    // Pi 1.4.0 output-accumulator.js:115-147: with no spill file the decoded raw chunks and
    // `truncated: false`; a spill file not longer than maxBytes whole; otherwise
    // `headBytes = Math.floor(maxBytes/2)`, `tailBytes = maxBytes - headBytes`, and
    // `${headText}\n\n[... ${omitted} bytes omitted ...]\n\n${tailText}` with `omitted = size - headBytes - tailBytes`.
    const a = std.testing.allocator;
    const whole = try readFullOutputCase(a, "hello\n", 1024);
    defer a.free(whole);
    try std.testing.expectEqualStrings("hello\n", whole);
    const letters = "abcdefghijklmnopqrstuvwxyz0123456789";
    const big = try readFullOutputCase(a, letters, 20);
    defer a.free(big);
    // 36 bytes, 10 kept at each end, 16 omitted.
    try std.testing.expectEqualStrings("abcdefghij\n\n[... 16 bytes omitted ...]\n\n0123456789", big);
}

test "PI140 readFullOutput: the head keeps no partial sequence and the tail starts on a character" {
    // `decode(head, {stream: true})` holds an incomplete trailing sequence back; the tail skips leading
    // continuation bytes before decoding (output-accumulator.js:131-139).
    const a = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.append(a, 'a');
    for (0..19) |_| try text.appendSlice(a, "\u{e9}");
    // 39 bytes: the head is 10 bytes, ending inside the fifth 'é' (1 + 4*2 + 1).
    const got = try readFullOutputCase(a, text.items, 20);
    defer a.free(got);
    try std.testing.expectEqualStrings("a\u{e9}\u{e9}\u{e9}\u{e9}\n\n[... 19 bytes omitted ...]\n\n\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}", got);
}

test "PI140 tools.Result: a structured payload is freed by the result teardown" {
    // `structured_json` is the carrier for Pi 1.4.0's `structuredContent`; whoever reads it must not have
    // to free it separately.
    const tools = @import("../tools.zig");
    const data = try std.testing.allocator.dupe(u8, "ok");
    const structured = try std.testing.allocator.dupe(u8, "{\"exit_code\":0}");
    var res = try tools.shared.buildResult(std.testing.allocator, "s1", 0, data, 100, 2);
    res.structured_json = structured;
    res.structured_owned = true;
    tools.shared.deinitResult(std.testing.allocator, res);
}

test "PI140 bash exit semantics: a null code is an error, a signal is 128+signal, abort is aborted" {
    const failed_signal: Final = .{ .failed = .{ .kind = .exec, .msg = "signal" } };
    // bash.js:288-290 `if (exitCode === null) throw ... "Command terminated without an exit code"`.
    try std.testing.expect(pi_shell.outcomeOf(failed_signal, true) == .no_exit_code);
    // bash.js:110-113: the built-in backend leaves no null code; it reports 1 instead.
    try std.testing.expectEqual(@as(i32, 1), pi_shell.outcomeOf(failed_signal, false).exited);
    try std.testing.expect(pi_shell.outcomeOf(.{ .cancelled = .{ .reason = .user } }, false) == .aborted);
    try std.testing.expect(pi_shell.outcomeOf(.{ .timed_out = .{ .limit_ms = 100 } }, false) == .timed_out);
    try std.testing.expectEqual(@as(i32, 7), pi_shell.outcomeOf(.{ .failed = .{ .code = 7, .kind = .exec, .msg = "" } }, true).exited);
    try std.testing.expectEqual(@as(i32, 0), pi_shell.outcomeOf(.{ .ok = .{ .code = 0 } }, true).exited);
    // `Math.round((performance.now() - startedAt) / 100) / 10` in tenths (bash.js:287).
    try std.testing.expectEqual(@as(u64, 0), pi_shell.wallTenths(0));
    try std.testing.expectEqual(@as(u64, 0), pi_shell.wallTenths(49 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(u64, 1), pi_shell.wallTenths(50 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(u64, 2), pi_shell.wallTenths(150 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(u64, 23), pi_shell.wallTenths(2300 * std.time.ns_per_ms));
    if (pi_exec.is_windows) return error.SkipZigTest;
    // IFSIGNALED(SIGTERM) is 15; the core-dump bit does not change the signal number.
    for ([_]u32{ 15, 15 | 0x80 }) |raw| {
        const final = pi_shell.localFinal(raw);
        try std.testing.expect(final == .failed);
        try std.testing.expectEqual(@as(?i32, 143), final.failed.code);
    }
    try std.testing.expectEqual(@as(?i32, 137), pi_shell.localFinal(9).failed.code);
    try std.testing.expect(pi_shell.localFinal(0) == .ok);
    try std.testing.expectEqual(@as(?i32, 3), pi_shell.localFinal(3 << 8).failed.code);
    try std.testing.expectEqual(@as(?i32, 1), pi_shell.localFinal(null).failed.code);
}

// ---------------------------------------------------------------------------------------------
// P-02: `bash` declares Pi 1.4.0's `bashOutputSchema`, and its `structuredContent` plus `isError`
// reach the tool result (`dist/core/tools/bash.js:40-48`, `:170`, `:294-300`).
// ---------------------------------------------------------------------------------------------

fn bashPiCall(id: []const u8, cmd: []const u8, cwd: []const u8) tools_mod.Call {
    return .{
        .id = id,
        .kind = .bash,
        .args = .{ .bash = .{ .cmd = cmd } },
        .src = .model,
        .at_ms = 0,
        .context = .{ .cwd = cwd, .session_id = "pi140", .pi = .{} },
    };
}

fn frozenClockNs() u64 {
    return 0;
}

fn requiredHas(items: []const Value, key: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item.string, key)) return true;
    return false;
}

test "PI140-P02-bash-output-schema" {
    // bash.js:40-48 `const bashOutputSchema = Type.Object({...})`, byte for byte, and
    // bash.js:170 `outputSchema: bashOutputSchema`; `tool-definition-wrapper.js:8` publishes it as
    // `outputSchema: definition.outputSchema`. TypeBox emits `type`, the `required` list in
    // insertion order (every key the definition did not wrap in `Type.Optional`) and `properties`,
    // exactly as pi_defs.zig already carries the parameter schemas.
    const a = std.testing.allocator;
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = &.{ "bash", "read" } } });
    defer rt.deinit();
    const declared = rt.registry().byName("bash").?.spec.output_schema_json orelse return error.TestMissingOutputSchema;
    const schema = try std.json.parseFromSlice(Value, a, declared, .{});
    defer schema.deinit();
    try std.testing.expectEqualStrings("object", schema.value.object.get("type").?.string);
    const props = schema.value.object.get("properties").?.object;
    try std.testing.expectEqual(@as(usize, 5), props.count());
    for ([_][]const u8{ "output", "truncated", "full_output_path", "exit_code", "wall_time_seconds" }) |key| {
        try std.testing.expect(props.get(key) != null);
    }
    try std.testing.expectEqualStrings("string", props.get("output").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("Combined stdout and stderr, possibly truncated", props.get("output").?.object.get("description").?.string);
    try std.testing.expectEqualStrings("boolean", props.get("truncated").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("string", props.get("full_output_path").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("Full output, when truncated", props.get("full_output_path").?.object.get("description").?.string);
    try std.testing.expectEqualStrings("number", props.get("exit_code").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("number", props.get("wall_time_seconds").?.object.get("type").?.string);
    // `Type.Optional(full_output_path)` is the single key outside `required`.
    const required = schema.value.object.get("required").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), required.len);
    for ([_][]const u8{ "output", "truncated", "exit_code", "wall_time_seconds" }) |key| try std.testing.expect(requiredHas(required, key));
    try std.testing.expect(!requiredHas(required, "full_output_path"));
    // The field is opt-in: `read` declares its own schema (P-03, read.js:25-28), and the tools
    // that declare none publish null.
    try std.testing.expect(rt.registry().byName("read").?.spec.output_schema_json != null);
    if (pi_exec.is_windows) return error.SkipZigTest;
    // The declared schema describes what the tool actually returns: the real exit code, and Pi's
    // field order (`output`, `truncated`, [`full_output_path`,] `exit_code`, `wall_time_seconds`).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const handler = bash.Handler.init(.{ .alloc = a, .max_bytes = 4096, .clock_ns = frozenClockNs });
    const res = try handler.run(bashPiCall("p02-schema", "printf 'out'; exit 7", cwd), pi_noop.sink());
    defer handler.deinitResult(res);
    try std.testing.expectEqualStrings(
        "{\"output\":\"out\",\"truncated\":false,\"exit_code\":7,\"wall_time_seconds\":0}",
        res.structured_json orelse return error.TestMissingStructuredContent,
    );
    const payload = try std.json.parseFromSlice(Value, a, res.structured_json.?, .{});
    defer payload.deinit();
    try std.testing.expectEqual(@as(i64, 7), payload.value.object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings("out", payload.value.object.get("output").?.string);
    try std.testing.expect(!payload.value.object.get("truncated").?.bool);
    try std.testing.expect(payload.value.object.get("wall_time_seconds") != null);
    // A truncated run adds `full_output_path` — the one key the schema marks optional — and keeps
    // the same shape otherwise (pi_exec_guard_test.zig pins the truncation case).
}

test "PI140-P02-bash-nonzero-is-error-result" {
    // bash.js:294-300: a non-zero exit is *returned*, not thrown — `{ content: [... appendStatus(
    // outputText, `Command exited with code ${exitCode}`)], details, structuredContent, isError: true }`.
    // The model-visible text is 0.85.1's; only the transport (an error result) and `isError` are new.
    if (pi_exec.is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const handler = bash.Handler.init(.{ .alloc = a, .max_bytes = 4096, .clock_ns = frozenClockNs });
    // `Handler.run` returns: Pi would have thrown in 0.85.1.
    const res = try handler.run(bashPiCall("p02-exit", "printf 'out'; exit 3", cwd), pi_noop.sink());
    defer handler.deinitResult(res);
    try std.testing.expect(res.final == .failed);
    try std.testing.expectEqual(@as(?i32, 3), res.final.failed.code);
    try std.testing.expectEqualStrings("out\n\nCommand exited with code 3", res.out[0].chunk);
    // `isError: true`, with the structured payload beside it.
    try std.testing.expect(res.is_error);
    try std.testing.expect(res.structured_json != null);
    // The exit code in that payload is the exit code the shell reported, not pz's own status.
    const payload = try std.json.parseFromSlice(Value, a, res.structured_json.?, .{});
    defer payload.deinit();
    try std.testing.expectEqual(@as(i64, 3), payload.value.object.get("exit_code").?.integer);
    // A successful command is not an error result.
    const ok = try handler.run(bashPiCall("p02-ok", "printf 'out'", cwd), pi_noop.sink());
    defer handler.deinitResult(ok);
    try std.testing.expect(!ok.is_error);
    try std.testing.expect(ok.final == .ok);
}
