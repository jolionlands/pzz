const std = @import("std");
const js = @import("../../jsjson.zig");
const r = @import("render.zig");
const a = std.testing.allocator;
const oh: @import("ohsnap") = .{};
fn now(_: ?*anyopaque) f64 { return 1760000000000; }
const clock: r.Clock = .{ .now_fn = now };

test "P12 render missing fields and whitespace selftext suppresses link" {
    var params = try js.parse(a, "{\"action\":\"search\"}");
    defer params.deinit();
    var body = try js.parse(a, "{\"data\":{\"children\":[{\"data\":{\"selftext\":\"  \",\"url\":\"https://external.invalid\"}}]}}");
    defer body.deinit();
    const out = try r.render(a, params.value, body.value, clock);
    defer out.deinit(a);
    try oh.snap(@src(),
        \\[]u8
        \\  "Query: undefined
        \\Sort: relevance · Time: year · Results: 1
        \\
        \\1. undefined
        \\   r/undefined · u/undefined · score undefined · undefined comments · 
        \\   https://www.reddit.comundefined"
    ).expectEqual(out.text);
    try std.testing.expectEqualStrings("{\"action\":\"search\",\"count\":1}", out.details_json orelse return error.TestUnexpectedResult);
    try std.testing.expect(!out.is_error);
}

test "P12 render deleted parent replies survive and fractional cap rounds up" {
    var params = try js.parse(a, "{\"action\":\"thread\",\"id\":\"abc\",\"comment_limit\":2.5}");
    defer params.deinit();
    var body = try js.parse(a,
        \\[{"data":{"children":[{"data":{"title":"T","subreddit":"z","author":"a","score":3,"num_comments":5,"permalink":"/comments/abc/"}}]}},{"data":{"children":[{"kind":"t1","data":{"body":"deleted","author":"[deleted]","replies":{"data":{"children":[{"kind":"t1","data":{"body":" a\n\n\nb ","author":"child"}}]}}}},{"kind":"more","data":{"children":["not-fetched"]}},{"kind":"t1","data":{"body":7}},{"kind":"t1","data":{"body":"last","score":-1}},{"kind":"t1","data":{"body":"over-cap"}}]}}]
    );
    defer body.deinit();
    const out = try r.render(a, params.value, body.value, clock);
    defer out.deinit(a);
    try oh.snap(@src(),
        \\[]u8
        \\  "# T
        \\r/z · u/a · score 3 · 5 comments · 
        \\https://www.reddit.com/comments/abc/
        \\
        \\---  3 comments  ---
        \\
        \\  • u/child · 0
        \\    a
        \\    
        \\    b
        \\
        \\• u/(unknown) · 0
        \\  7
        \\
        \\• u/(unknown) · -1
        \\  last"
    ).expectEqual(out.text);
    try std.testing.expectEqualStrings("{\"action\":\"thread\",\"id\":\"abc\",\"title\":\"T\",\"comments\":3}", out.details_json orelse return error.TestUnexpectedResult);
}

fn allocationCase(alloc: std.mem.Allocator, params: js.Value, body: js.Value) !void {
    const out = try r.render(alloc, params, body, clock);
    out.deinit(alloc);
}

test "P12 render allocation failures propagate from every ownership transfer" {
    var params = try js.parse(a, "{\"action\":\"thread\",\"id\":\"abc\"}");
    defer params.deinit();
    var body = try js.parse(a,
        \\[{"data":{"children":[{"data":{"title":"T","created_utc":1759999999,"selftext":" text "}}]}},{"data":{"children":[{"kind":"t1","data":{"body":"x\n\n\ny"}}]}}]
    );
    defer body.deinit();
    // Arena growth is address-dependent; sweep actual failure indices while
    // retaining both induced-failure and byte-balance assertions.
    var index: usize = 0;
    while (index < 512) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = index });
        if (allocationCase(failing.allocator(), params.value, body.value)) |_| {
            try std.testing.expect(!failing.has_induced_failure);
            try std.testing.expect(index > 0);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
    try std.testing.expect(index < 512);
}

test "P12 render decoded body expansion does not reapply the raw byte cap" {
    const prefix = "{\"data\":{\"children\":[{\"data\":{\"selftext\":\"";
    const suffix = "\"}}]}}";
    const size = 3 * 1024 * 1024;
    const wire = try a.alloc(u8, prefix.len + size + suffix.len);
    defer a.free(wire);
    @memcpy(wire[0..prefix.len], prefix);
    @memset(wire[prefix.len..][0..size], 0xff);
    @memcpy(wire[prefix.len + size ..], suffix);
    var body = try js.parse(a, wire);
    defer body.deinit();
    var params = try js.parse(a, "{\"action\":\"search\"}");
    defer params.deinit();
    const out = try r.render(a, params.value, body.value, clock);
    defer out.deinit(a);
    const line = std.mem.lastIndexOf(u8, out.text, "\n   ") orelse return error.TestUnexpectedResult;
    const preview = out.text[line + 4 ..];
    try std.testing.expectEqual(@as(usize, 903), preview.len);
    for (0..300) |i| try std.testing.expectEqualStrings("�", preview[i * 3 ..][0..3]);
    try std.testing.expectEqualStrings("…", preview[900..]);
    try std.testing.expect(!out.is_error);
    try std.testing.expectEqualStrings("{\"action\":\"search\",\"count\":1}", out.details_json orelse return error.TestUnexpectedResult);
}

test "P12 render shadowed primitive conversion returns the installed TypeError" {
    const bodies = [_][]const u8{
        "{\"data\":{\"children\":[{\"data\":{\"selftext\":{\"toString\":null}}}]}}",
        "{\"data\":{\"children\":[{\"data\":{\"created_utc\":{\"toString\":0}}}]}}",
        "{\"data\":{\"children\":[{\"data\":{\"title\":[{\"toString\":{}}]}}]}}",
    };
    var params = try js.parse(a, "{\"action\":\"search\"}");
    defer params.deinit();
    for (bodies) |raw| {
        var body = try js.parse(a, raw);
        defer body.deinit();
        const out = try r.render(a, params.value, body.value, clock);
        defer out.deinit(a);
        try std.testing.expectEqualStrings("reddit search failed: Cannot convert object to primitive value", out.text);
        try std.testing.expect(out.is_error);
        try std.testing.expect(out.details_json == null);
    }
}

test "P12 render no id error is returned without sampling the clock" {
    const C = struct { fn fail(_: ?*anyopaque) f64 { @panic("unexpected clock sample"); } };
    var params = try js.parse(a, "{\"action\":\"thread\"}");
    defer params.deinit();
    const out = try r.render(a, params.value, .null, .{ .now_fn = C.fail });
    defer out.deinit(a);
    try std.testing.expectEqualStrings("Provide either a Reddit thread `url` or a post `id`.", out.text);
    try std.testing.expect(out.is_error);
    try std.testing.expect(out.details_json == null);
}
