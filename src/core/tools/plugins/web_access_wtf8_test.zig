//! Canonical WTF-8 must survive the public retained-content paths.
const std = @import("std");
const wa = @import("web_access.zig");
const f = @import("web_access_find_tool_test.zig");
const strings = @import("../pi_args.zig");
const oh = @import("ohsnap"){};
const a = std.testing.allocator;

fn textJson(text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try strings.writeProjected(&js, text);
    return out.toOwnedSlice();
}

test "P23-WTF8 fetched first page preserves a high surrogate" {
    var store = wa.Store.init(a);
    defer store.deinit();
    try f.keepFetched(&store, "wtf", "https://fixture.test", "", "😀Z");
    const out = try f.call(&store, "{\"responseId\":\"wtf\",\"urlIndex\":0,\"offset\":0,\"limit\":1}");
    defer out.deinit(a);
    const prefix = "# https://fixture.test\n\n";
    try std.testing.expect(std.mem.startsWith(u8, out.text, prefix));
    const json = try textJson(out.text[prefix.len..][0..3]);
    defer a.free(json);
    try oh.snap(@src(),
        \\[]u8
        \\  ""\ud83d""
    ).expectEqual(json);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"url":"https://fixture.test","title":"","contentLength":3,"offset":0,"limit":1,"returnedChars":1,"nextOffset":1,"truncated":true}"
    ).expectEqual(out.details_json.?);
}

test "P23-WTF8 fetched continuation preserves a low surrogate" {
    var store = wa.Store.init(a);
    defer store.deinit();
    try f.keepFetched(&store, "wtf", "https://fixture.test", "", "😀Z");
    const out = try f.call(&store, "{\"responseId\":\"wtf\",\"urlIndex\":0,\"offset\":1,\"limit\":1}");
    defer out.deinit(a);
    const prefix = "# https://fixture.test\n\n";
    try std.testing.expect(std.mem.startsWith(u8, out.text, prefix));
    const json = try textJson(out.text[prefix.len..][0..3]);
    defer a.free(json);
    try oh.snap(@src(),
        \\[]u8
        \\  ""\ude00""
    ).expectEqual(json);
}

test "P23-WTF8 fetched retained lone units keep their length and details strings" {
    var store = wa.Store.init(a);
    defer store.deinit();
    try f.keepFetched(&store, "wtf", "https://fixture.test", "x\xed\xa0\x80", "A\xed\xa0\x80Z");
    const out = try f.call(&store, "{\"responseId\":\"wtf\",\"urlIndex\":0}");
    defer out.deinit(a);
    const json = try textJson(out.text);
    defer a.free(json);
    try oh.snap(@src(),
        \\[]u8
        \\  ""# x\ud800\n\nA\ud800Z""
    ).expectEqual(json);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"url":"https://fixture.test","title":"x\ud800","contentLength":3,"offset":0,"limit":30000,"returnedChars":3,"nextOffset":null,"truncated":false}"
    ).expectEqual(out.details_json.?);
}

test "P23-WTF8 research JSON decoding preserves an escaped lone unit" {
    var store = wa.Store.init(a);
    defer store.deinit();
    try f.keepResearch(&store, "wtf", "{\"text\":\"\\ud800\"}");
    const out = try f.call(&store, "{\"responseId\":\"wtf\",\"offset\":0}");
    defer out.deinit(a);
    const json = try textJson(out.text);
    defer a.free(json);
    try oh.snap(@src(),
        \\[]u8
        \\  ""{\n  \"text\": \"\\ud800\"\n}""
    ).expectEqual(json);
}

test "P23-WTF8 research slicing preserves the half of a supplementary scalar" {
    var store = wa.Store.init(a);
    defer store.deinit();
    try f.keepResearch(&store, "wtf", "{\"text\":\"😀\"}");
    // JSON.stringify(..., null, 2) prefix: {\n  "text": "
    const out = try f.call(&store, "{\"responseId\":\"wtf\",\"offset\":13,\"limit\":1}");
    defer out.deinit(a);
    const json = try textJson(out.text);
    defer a.free(json);
    try oh.snap(@src(),
        \\[]u8
        \\  ""\ud83d""
    ).expectEqual(json);
}

test "P23-WTF8 shared typed projection keeps strings in a dynamic JSON value" {
    var fields: std.json.ObjectMap = .{};
    defer fields.deinit(a);
    try fields.put(a, "key\xed\xa0\x80", .{ .string = "value\xed\xb0\x80" });
    const value: std.json.Value = .{ .object = fields };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try strings.writeProjected(&js, .{ .details = value });
    const json = try out.toOwnedSlice();
    defer a.free(json);
    const Json = struct {
        text: []const u8,
        pub fn format(self: @This(), writer: *std.Io.Writer) !void {
            try writer.writeAll(self.text);
        }
    };
    try oh.snap(@src(),
        \\{
        \\  "details": {
        \\    "key\ud800": "value\udc00"
        \\  }
        \\}
    ).expectEqualFmt(Json{ .text = json });
}

test "P23-WTF8-FOLLOW exact find distinguishes lone surrogate from replacement" {
    const find = @import("web_access_find.zig");
    var r = try find.findContent(a, "A\xed\xa0\x80B\xef\xbf\xbdC", &.{"\xed\xa0\x80"}, .exact);
    defer r.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), r.match_count);
    try std.testing.expectEqualStrings("\xed\xa0\x80", r.query_results[0].query);
    const json = try textJson(r.text);
    defer a.free(json);
    try oh.snap(@src(),
        \\"Text matches (exact)\n\n1. \"\ud800\" ×1\nA\ud800B�C"
    ).expectEqualFmt(FollowJson{ .text = json });
}

test "P23-WTF8-FOLLOW find excerpt start preserves a low surrogate" {
    const find = @import("web_access_find.zig");
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.appendSlice(a, "😀");
    try text.appendNTimes(a, 'a', 399);
    try text.append(a, 'X');
    var r = try find.findContent(a, text.items, &.{"X"}, .exact);
    defer r.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), r.match_count);
    try std.testing.expect(std.mem.startsWith(u8, r.text, "Text matches (exact)\n\n1. \"X\" ×1\n…\xed\xb8\x80"));
}

test "P23-WTF8-FOLLOW find excerpt end preserves a high surrogate" {
    const find = @import("web_access_find.zig");
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.append(a, 'X');
    try text.appendNTimes(a, 'a', 399);
    try text.appendSlice(a, "😀");
    var r = try find.findContent(a, text.items, &.{"X"}, .exact);
    defer r.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), r.match_count);
    try std.testing.expect(std.mem.endsWith(u8, r.text, "\xed\xa0\xbd…"));
}

const FollowJson = struct {
    text: []const u8,
    pub fn format(self: @This(), writer: *std.Io.Writer) !void {
        try writer.writeAll(self.text);
    }
};
