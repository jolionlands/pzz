const std = @import("std");
const req = @import("request.zig");
const js = @import("../../jsjson.zig");
const a = std.testing.allocator;

test "P12 request parseThreadId follows ASCII insensitive regex not URL parsing" {
    const cases = [_]struct { input: []const u8, want: ?[]const u8 }{
        .{ .input = "anything/COMMENTS/Ab9/title", .want = "Ab9" },
        .{ .input = "/comments/a?x=1", .want = null }, .{ .input = "/comments/a.json", .want = null },
        .{ .input = "https://redd.it/a", .want = null }, .{ .input = "/comments/a\n", .want = null },
        .{ .input = "/comments/a_b/comments/Z", .want = "Z" },
        .{ .input = "/comments/a/../comments/b", .want = "a" }, .{ .input = "/comments/é/", .want = null },
    };
    for (cases) |c| {
        if (c.want) |want| try std.testing.expectEqualStrings(want, req.parseThreadId(c.input) orelse return error.TestUnexpectedResult)
        else try std.testing.expect(req.parseThreadId(c.input) == null);
    }
}

test "P12 request search encodes ordered query and normalizes only dot segments" {
    const params: js.Value = .{ .object = &.{
        .{ .key = "query", .value = .{ .string = "zig + ~" } },
        .{ .key = "subreddit", .value = .{ .string = ".." } },
        .{ .key = "limit", .value = .{ .number = 2.5 } },
    } };
    const url = try req.searchUrl(a, params);
    defer a.free(url);
    try std.testing.expectEqualStrings("https://www.reddit.com/search.json?q=zig+%2B+%7E&limit=2.5&sort=relevance&t=year&restrict_sr=1", url);
}

test "P12 request explicit id wins and thread uses component encoding" {
    const params: js.Value = .{ .object = &.{
        .{ .key = "id", .value = .{ .string = "x/y!'" } },
        .{ .key = "url", .value = .{ .string = "/comments/other" } },
    } };
    const id = req.resolveId(params) orelse return error.TestUnexpectedResult;
    const url = try req.threadUrl(a, id, 2.5);
    defer a.free(url);
    try std.testing.expectEqualStrings("https://www.reddit.com/comments/x%2Fy!'.json?limit=2.5", url);
}
