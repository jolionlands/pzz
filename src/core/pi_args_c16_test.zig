//! C.1.6: expected values produced by running Pi 1.4.0
//! pi-ai/dist/utils/json-parse.js parseToolCallArguments under node v24.14.1.
const std = @import("std");
const pj = @import("pi_stream_json.zig");

test "C16 parseToolCallArguments follows Pi 1.4.0 json-parse.js" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "", "  " }) |blank| {
        var r = try pj.parseToolCallArguments(a, blank, .{});
        defer r.deinit(a);
        try std.testing.expect(r.error_message == null);
        try std.testing.expectEqual(@as(usize, 0), r.parsed.value.object.keys().len);
    }
    for ([_][]const u8{ "[1]", "5", "null" }) |bad| {
        var r = try pj.parseToolCallArguments(a, bad, .{});
        defer r.deinit(a);
        const want = try std.fmt.allocPrint(a, "Tool arguments must be a JSON object\n\nReceived arguments:\n{s}", .{bad});
        defer a.free(want);
        try std.testing.expectEqualStrings(want, r.error_message.?);
        try std.testing.expectEqual(@as(usize, 0), r.parsed.value.object.keys().len);
    }
    {
        // No prefix parsing: truncated object is an error, not {a:1}.
        var r = try pj.parseToolCallArguments(a, "{\"a\":1", .{});
        defer r.deinit(a);
        try std.testing.expect(std.mem.endsWith(u8, r.error_message.?, "\n\nReceived arguments:\n{\"a\":1"));
        try std.testing.expectEqual(@as(usize, 0), r.parsed.value.object.keys().len);
    }
    {
        var r = try pj.parseToolCallArguments(a, "{\"a\":\"x\ty\"}", .{});
        defer r.deinit(a);
        try std.testing.expect(r.error_message == null);
        try std.testing.expectEqualStrings("x\ty", r.parsed.value.object.get("a").?.string);
    }
    {
        var r = try pj.parseToolCallArguments(a, "{\"a\":\"\\q\"}", .{});
        defer r.deinit(a);
        try std.testing.expect(r.error_message == null);
        try std.testing.expectEqualStrings("\\q", r.parsed.value.object.get("a").?.string);
    }
}
