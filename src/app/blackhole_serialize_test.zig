const std = @import("std");
const oh = @import("ohsnap"){};
const core = @import("../core.zig");
const ser = @import("blackhole_serialize.zig");
const loop = @import("blackhole_loop.zig");
const pi = core.session.pi_format;

fn entry(arena: std.mem.Allocator, kind: pi.Kind, raw: []const u8) !pi.Entry {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
    return .{ .kind = kind, .obj = v.object };
}

fn one(arena: std.mem.Allocator, kind: pi.Kind, raw: []const u8) !loop.Entry {
    const e = [_]pi.Entry{try entry(arena, kind, raw)};
    const out = try ser.render(arena, &e);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    return out[0];
}

test "P17 serialize user text without timestamp uses the unknown stamp" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const e = try one(arena.allocator(), .message, "{\"id\":\"u1\",\"message\":{\"role\":\"user\",\"content\":\"hi\"}}");
    try oh.snap(@src(),
        \\[]const u8
        \\  "u1"
    ).expectEqual(e.id);
    try oh.snap(@src(),
        \\[]const u8
        \\  "[User @ ????-??-?? ??:??]: hi"
    ).expectEqual(e.content);
    try std.testing.expectEqual(@as(u64, 1), e.tokens);
}

test "P17 serialize assistant joins thinking text and tool call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const raw =
        \\{"id":"a1","message":{"role":"assistant","content":[
        \\{"type":"thinking","thinking":"hm"},{"type":"text","text":"ok"},
        \\{"type":"toolCall","name":"read","arguments":{"p":"x"}},{"type":"image"}]}}
    ;
    const e = try one(arena.allocator(), .message, raw);
    try oh.snap(@src(),
        \\[]const u8
        \\  "[Assistant @ ????-??-?? ??:??]: [thinking: hm]
        \\ok
        \\[read({"p":"x"})]
        \\[non-text content omitted]"
    ).expectEqual(e.content);
}

test "P17 serialize tool result and custom message and branch summary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try one(a, .message, "{\"id\":\"t\",\"message\":{\"role\":\"toolResult\",\"toolName\":\"ls\",\"content\":[{\"type\":\"text\",\"text\":\"a\"}]}}");
    try oh.snap(@src(),
        \\[]const u8
        \\  "[Tool result for ls @ ????-??-?? ??:??]: a"
    ).expectEqual(t.content);
    const c = try one(a, .custom_message, "{\"id\":\"c\",\"customType\":\"x\",\"content\":\"body\"}");
    try oh.snap(@src(),
        \\[]const u8
        \\  "[Custom (x) @ ????-??-?? ??:??]: body"
    ).expectEqual(c.content);
    const b = try one(a, .branch_summary, "{\"id\":\"b\",\"summary\":\"sum\"}");
    try oh.snap(@src(),
        \\[]const u8
        \\  "[Branch summary @ ????-??-?? ??:??]: sum"
    ).expectEqual(b.content);
    try std.testing.expectEqual(loop.Kind.summary, b.kind);
}

test "P17 serialize keeps full source text beyond the record limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 10005);
    @memset(big, 'z');
    const raw = try std.fmt.allocPrint(a, "{{\"id\":\"u\",\"message\":{{\"role\":\"user\",\"content\":\"{s}\"}}}}", .{big});
    const e = try one(a, .message, raw);
    try std.testing.expectEqual(@as(usize, 10005 + "[User @ ????-??-?? ??:??]: ".len), e.content.len);
    try std.testing.expect(std.mem.endsWith(u8, e.content, big));
}

test "P17 serialize formats ISO timestamps as local digits" {
    const builtin = @import("builtin");
    var buf: [16]u8 = undefined;
    const s = ser.fmtLocalIso(&buf, "2026-01-02T03:04:05.000Z");
    if (comptime builtin.os.tag != .windows and !builtin.link_libc) {
        try std.testing.expectEqualStrings(ser.unknown, s);
        return;
    }
    // Both the formatter and the unknown marker have the same separators.
    // This instant is in January 2026 in every local time zone.
    try std.testing.expectEqual(@as(usize, 16), s.len);
    try std.testing.expectEqualStrings("2026-01-", s[0..8]);
    for (s, "0000-00-00 00:00") |actual, field| {
        if (field == '0') {
            try std.testing.expect(std.ascii.isDigit(actual));
        } else {
            try std.testing.expectEqual(field, actual);
        }
    }
}

test "P17 serialize reads numeric message times from a saved Pi session" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"s","timestamp":"2025-06-02T00:00:00.000Z","cwd":"/work"}
        \\{"type":"message","id":"a","parentId":null,"timestamp":"2025-06-02T00:00:00.000Z","message":{"role":"user","content":"hello","timestamp":1767323045123}}
        \\{"type":"message","id":"b","parentId":"a","timestamp":"2025-06-02T00:00:01.000Z","message":{"role":"assistant","content":[{"type":"text","text":"hi"}],"timestamp":1.767323045123e12}}
        \\{"type":"message","id":"c","parentId":"b","timestamp":"2025-06-02T00:00:02.000Z","message":{"role":"user","content":"later","timestamp":1e300}}
        \\
    ;
    var session = try pi.parseSession(alloc, raw);
    defer session.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const entries = try ser.render(arena.allocator(), session.entries.items);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    var buf: [16]u8 = undefined;
    const expected = ser.fmtLocalMs(&buf, 1767323045123);
    for (entries[0..2]) |e| {
        try std.testing.expectEqualStrings(expected, e.timestamp);
        try std.testing.expect(std.mem.indexOf(u8, e.content, expected) != null);
    }
    try std.testing.expectEqualStrings(ser.unknown, entries[2].timestamp);
}

test "P17 serialize keeps blank source messages and marks observations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const es = [_]pi.Entry{
        try entry(a, .message, "{\"id\":\"u\",\"message\":{\"role\":\"user\",\"content\":\"  \"}}"),
        try entry(a, .custom, "{\"id\":\"o\",\"customType\":\"om.observations.recorded\"}"),
    };
    const out = try ser.render(a, &es);
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try oh.snap(@src(),
        \\[]const u8
        \\  "[User @ ????-??-?? ??:??]:   "
    ).expectEqual(out[0].content);
    try std.testing.expectEqual(loop.Kind.om_custom, out[1].kind);
}

test "P17 serialize custom without a type retains its content and per-block tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const e = try one(arena.allocator(), .custom_message,
        \\{"id":"c","content":[{"type":"text","text":"a"},{"type":"text","text":"b"}]}
    );
    try oh.snap(@src(),
        \\[]const u8
        \\  "[Custom @ ????-??-?? ??:??]: a
        \\b"
    ).expectEqual(e.content);
    try std.testing.expectEqual(@as(u64, 2), e.tokens);
}

test "P17 serialize message timestamp never falls back to entry metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const e = try one(arena.allocator(), .message,
        \\{"id":"u","timestamp":"2026-01-02T03:04:05.000Z","message":{"role":"user","content":"hi"}}
    );
    try oh.snap(@src(),
        \\[]const u8
        \\  "[User @ ????-??-?? ??:??]: hi"
    ).expectEqual(e.content);
}

test "P17 serialize ISO offsets fractions and invalid timestamps" {
    try std.testing.expectEqual(@as(?i64, 1767323045123), ser.isoMs("2026-01-02T03:04:05.123Z"));
    try std.testing.expectEqual(@as(?i64, 0), ser.isoMs("1969-12-31T19:00:00-0500"));
    try std.testing.expectEqual(@as(?i64, 951782400000), ser.isoMs("2000-02-29T00:00:00Z"));
    try std.testing.expectEqual(ser.isoMs("2026-01-02T03:04:05Z"), ser.isoMs("2026-01-02T05:34:05+02:30"));
    for ([_][]const u8{
        "2026-01-02_03:04:05Z", "2026-01-02T03:04_05Z", "2026-01-02T25:04:05Z",
        "2026-01-02T03:60:05Z", "2026-01-02T03:04:60Z", "2026-01-02T03:04:05junk",
        "1900-02-29T00:00:00Z", "2026-04-31T00:00:00Z", "1970-01-01T00:00:00.Z",
        "2026-13-02T03:04:05Z", "2026-01-00T03:04:05Z", "2026-01-02T03:04:05+25:00",
    }) |raw| {
        try std.testing.expectEqual(@as(?i64, null), ser.isoMs(raw));
    }
}

test "P17 serialize local dates handle pre-epoch invalid and unknown values" {
    var buf: [16]u8 = undefined;
    const huge = ser.fmtLocalMs(&buf, std.math.maxInt(i64));
    try oh.snap(@src(),
        \\[]const u8
        \\  "????-??-?? ??:??"
    ).expectEqual(huge);
    const bad = ser.fmtLocalIso(&buf, "not a timestamp");
    try oh.snap(@src(),
        \\[]const u8
        \\  "????-??-?? ??:??"
    ).expectEqual(bad);
    const before_epoch = ser.fmtLocalMs(&buf, -1);
    // Actual local conversion may be unavailable, but it must not overflow.
    try std.testing.expectEqual(@as(usize, 16), before_epoch.len);
    try std.testing.expect(before_epoch[4] == '-' and before_epoch[13] == ':');
}

test "P17 serialize ISO parser resists garbage and timestamp mutations" {
    var random = std.Random.DefaultPrng.init(0x17b1ac);
    var raw: [64]u8 = undefined;
    var buf: [16]u8 = undefined;
    for (0..256) |i| {
        random.random().bytes(&raw);
        const text = raw[0 .. i % (raw.len + 1)];
        if (ser.isoMs(text)) |ms| {
            const formatted = ser.fmtLocalMs(&buf, ms);
            try std.testing.expectEqual(@as(usize, 16), formatted.len);
        }
    }
    const valid = "2026-01-02T03:04:05.123Z";
    var changed: [valid.len]u8 = undefined;
    for (0..valid.len) |at| {
        @memcpy(&changed, valid);
        changed[at] = 0xff;
        try std.testing.expectEqual(@as(?i64, null), ser.isoMs(&changed));
    }
}

test "P17 serialize skips empty source IDs and excludes redacted thinking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const es = [_]pi.Entry{
        try entry(a, .message,
            \\{"id":"","message":{"role":"user","content":"not addressed"}}
        ),
        try entry(a, .message,
            \\{"id":"a","message":{"role":"assistant","content":[{"type":"thinking","thinking":"secret","redacted":true},{"type":"text","text":"answer"}]}}
        ),
    };
    const out = try ser.render(a, &es);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try oh.snap(@src(),
        \\[]const u8
        \\  "[Assistant @ ????-??-?? ??:??]: answer"
    ).expectEqual(out[0].content);
}

test "P17 serialize invalid numeric timestamps use the unknown marker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const e = try one(arena.allocator(), .message,
        \\{"id":"bad-time","message":{"role":"user","timestamp":1e300,"content":"hi"}}
    );
    try oh.snap(@src(),
        \\[]const u8
        \\  "[User @ ????-??-?? ??:??]: hi"
    ).expectEqual(e.content);
}

test "PZZ Pi shell history excludes private messages from the live observer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = [_]pi.Entry{
        try entry(a, .message,
            \\{"id":"private","message":{"role":"bashExecution","command":"printf private","output":"private","content":[{"type":"text","text":"private"}],"toolName":"private","excludeFromContext":true}}
        ),
        try entry(a, .message,
            \\{"id":"ordinary","message":{"role":"user","content":[{"type":"text","text":"visible"}]}}
        ),
    };
    const visible = try ser.render(a, &entries);
    try std.testing.expectEqual(@as(usize, 1), visible.len);
    try std.testing.expectEqualStrings("ordinary", visible[0].id);
    try std.testing.expectEqual(@as(usize, 0), (try ser.render(a, entries[0..1])).len);
}
