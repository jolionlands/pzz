//! Tool output truncation and size management.

const std = @import("std");

pub const Stream = enum {
    stdout,
    stderr,
};

pub const TruncMeta = struct {
    limit_bytes: usize,
    full_bytes: usize,
    kept_bytes: usize,
    dropped_bytes: usize,
};

pub const Truncated = struct {
    chunk: []const u8,
    truncated: bool,
    meta: ?TruncMeta,
};

pub fn apply(full: []const u8, limit_bytes: usize) Truncated {
    const kept_bytes = @min(full.len, limit_bytes);
    const dropped_bytes = full.len - kept_bytes;
    if (dropped_bytes == 0) {
        return .{
            .chunk = full,
            .truncated = false,
            .meta = null,
        };
    }

    return .{
        .chunk = full[0..kept_bytes],
        .truncated = true,
        .meta = .{
            .limit_bytes = limit_bytes,
            .full_bytes = full.len,
            .kept_bytes = kept_bytes,
            .dropped_bytes = dropped_bytes,
        },
    };
}

/// `truncateMiddle` of Pi 1.4.0 `dist/core/tools/truncate.js:219-245`: keep the start and the end of
/// `content`, half of `max_bytes` each (head `floor(max/2)`, tail the rest), and replace the middle with
/// a `…N chars truncated…` marker. Both cuts fall on character boundaries; `removed_chars` counts code
/// points, as JavaScript's `Array.from(string).length` does. Used by Pi's MCP result limiter; pz keeps it
/// here next to the other Pi truncation rules.
pub const Middle = struct {
    content: []u8,
    truncated: bool,
    removed_chars: usize,
    total_bytes: usize,
    total_lines: usize,
};

/// `splitLinesForCounting` (truncate.js:14-23): `content.split("\n")`, the empty tail dropped when the
/// content ends in a newline; empty content is zero lines.
pub fn countLines(content: []const u8) usize {
    if (content.len == 0) return 0;
    const newlines = std.mem.count(u8, content, "\n");
    return if (std.mem.endsWith(u8, content, "\n")) newlines else newlines + 1;
}

pub fn truncateMiddle(alloc: std.mem.Allocator, content: []const u8, max_bytes: usize) std.mem.Allocator.Error!Middle {
    const total_lines = countLines(content);
    if (content.len <= max_bytes) {
        return .{
            .content = try alloc.dupe(u8, content),
            .truncated = false,
            .removed_chars = 0,
            .total_bytes = content.len,
            .total_lines = total_lines,
        };
    }
    // A continuation byte (10xxxxxx) is not a character start.
    var head_end = max_bytes / 2;
    while (head_end > 0 and content[head_end] & 0xc0 == 0x80) head_end -= 1;
    var tail_start = content.len - (max_bytes - max_bytes / 2);
    while (tail_start < content.len and content[tail_start] & 0xc0 == 0x80) tail_start += 1;
    const removed_chars = codePoints(content[head_end..tail_start]);
    const out = try std.fmt.allocPrint(alloc, "{s}\u{2026}{d} chars truncated\u{2026}{s}", .{
        content[0..head_end], removed_chars, content[tail_start..],
    });
    return .{
        .content = out,
        .truncated = true,
        .removed_chars = removed_chars,
        .total_bytes = content.len,
        .total_lines = total_lines,
    };
}

/// Code points of `text`, the unit of JavaScript's `Array.from(text).length`. An invalid byte is one.
fn codePoints(text: []const u8) usize {
    var count: usize = 0;
    var at: usize = 0;
    while (at < text.len) : (count += 1) {
        at += std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
    }
    return count;
}

pub fn metaFor(limit_bytes: usize, full_bytes: usize) ?TruncMeta {
    const kept_bytes = @min(full_bytes, limit_bytes);
    if (full_bytes <= kept_bytes) return null;

    return .{
        .limit_bytes = limit_bytes,
        .full_bytes = full_bytes,
        .kept_bytes = kept_bytes,
        .dropped_bytes = full_bytes - kept_bytes,
    };
}

pub fn metaJsonAlloc(
    alloc: std.mem.Allocator,
    stream: Stream,
    meta: TruncMeta,
) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "{{\"type\":\"trunc\",\"stream\":\"{s}\",\"limit_bytes\":{d},\"full_bytes\":{d},\"kept_bytes\":{d},\"dropped_bytes\":{d}}}",
        .{
            streamName(stream),
            meta.limit_bytes,
            meta.full_bytes,
            meta.kept_bytes,
            meta.dropped_bytes,
        },
    );
}

fn streamName(stream: Stream) []const u8 {
    return switch (stream) {
        .stdout => "stdout",
        .stderr => "stderr",
    };
}

test "output apply keeps chunk when within limit" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const got = apply("abc", 3);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "chunk={s}\ntruncated={}\nmeta={}\n", .{
        got.chunk,
        got.truncated,
        got.meta == null,
    });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "chunk=abc
        \\truncated=false
        \\meta=true
        \\"
    ).expectEqual(snap);
}

test "output apply truncates chunk and emits metadata" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const got = apply("abcd", 3);
    const meta = got.meta orelse return error.TestUnexpectedResult;
    const snap = try std.fmt.allocPrint(std.testing.allocator, "chunk={s}\ntruncated={}\nmeta={d}|{d}|{d}|{d}\n", .{
        got.chunk,
        got.truncated,
        meta.limit_bytes,
        meta.full_bytes,
        meta.kept_bytes,
        meta.dropped_bytes,
    });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "chunk=abc
        \\truncated=true
        \\meta=3|4|3|1
        \\"
    ).expectEqual(snap);
}

test "output metadata json is stable" {
    const raw = try metaJsonAlloc(std.testing.allocator, .stderr, .{
        .limit_bytes = 3,
        .full_bytes = 8,
        .kept_bytes = 3,
        .dropped_bytes = 5,
    });
    defer std.testing.allocator.free(raw);

    try std.testing.expectEqualStrings(
        "{\"type\":\"trunc\",\"stream\":\"stderr\",\"limit_bytes\":3,\"full_bytes\":8,\"kept_bytes\":3,\"dropped_bytes\":5}",
        raw,
    );
}
