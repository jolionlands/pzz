//! Public fetch -> retained content -> next-page tests from index.ts:654-675.
const std = @import("std");
const plugin = @import("../plugin.zig");
const wa = @import("web_access.zig");
const a = std.testing.allocator;

const Http = struct {
    http: plugin.Http = .{ .vt = &.{ .fetch = fetch } },
    body: []const u8,
    calls: usize = 0,
    fn fetch(http: *plugin.Http, alloc: std.mem.Allocator, _: plugin.Http.Request, _: ?*@import("../../tools.zig").CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        const self: *@This() = @fieldParentPtr("http", http);
        self.calls += 1;
        const mime = try alloc.dupe(u8, "text/plain; charset=utf-8");
        errdefer alloc.free(mime);
        return .{ .response = .{
            .final_url = null,
            .status = 200,
            .content_type = mime,
            .body = try alloc.dupe(u8, self.body),
        } };
    }
};

fn call(ctx: *const plugin.Ctx, comptime definition: anytype, json: []const u8) !plugin.Outcome {
    var parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    return definition.handler(ctx, parsed.value);
}

fn exercise(prefix_count: usize, newline: bool, suffix_count: usize, shown_units: usize, shown_bytes: usize) !void {
    const body = try a.alloc(u8, prefix_count * 2 + @intFromBool(newline) + suffix_count);
    defer a.free(body);
    for (0..prefix_count) |i| @memcpy(body[i * 2 ..][0..2], "\xc3\xa9");
    var at = prefix_count * 2;
    if (newline) {
        body[at] = '\n';
        at += 1;
    }
    @memset(body[at..], 'z');
    var http: Http = .{ .body = body };
    var store = wa.Store.init(a);
    defer store.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .http = &http.http, .web_access = &store, .now_ms = 123 };
    const first = try call(&ctx, wa.fetch_content, "{\"url\":\"https://fixture.test/plain\",\"mode\":\"raw\"}");
    defer first.deinit(a);
    try std.testing.expect(!first.is_err);
    const separator = std.mem.indexOf(u8, first.text, "\n\n---\n") orelse return error.MissingContinuation;
    try std.testing.expectEqualStrings(body[0..shown_bytes], first.text[0..separator]);
    var details = try std.json.parseFromSlice(std.json.Value, a, first.details_json.?, .{});
    defer details.deinit();
    const id = details.value.object.get("responseId").?.string;
    const total_units = prefix_count + @intFromBool(newline) + suffix_count;
    const expected_note = try std.fmt.allocPrint(a, "\n\n---\nShowing {d} of {d} chars, {d} of {d} bytes, and {d} of {d} lines. Use get_search_content({{ responseId: \"{s}\", urlIndex: 0, offset: {d} }}) for the next slice.", .{
        shown_units,                                                   total_units,                           shown_bytes, body.len,
        @as(usize, 1) + std.mem.count(u8, body[0..shown_bytes], "\n"), @as(usize, 1) + @intFromBool(newline), id,          shown_units,
    });
    defer a.free(expected_note);
    try std.testing.expectEqualStrings(expected_note, first.text[separator..]);
    const args = try std.fmt.allocPrint(a, "{{\"responseId\":\"{s}\",\"urlIndex\":0,\"offset\":{d}}}", .{ id, shown_units });
    defer a.free(args);
    const next = try call(&ctx, wa.get_search_content, args);
    defer next.deinit(a);
    try std.testing.expect(!next.is_err);
    const expected_next = try std.fmt.allocPrint(a, "# https://fixture.test/plain\n\n{s}\n\n---\nShowing chars {d}-{d} of {d}.", .{ body[shown_bytes..], shown_units, total_units, total_units });
    defer a.free(expected_next);
    try std.testing.expectEqualStrings(expected_next, next.text);
}

test "P23 initial page UTF16 units feed get_search_content without gaps" {
    try exercise(32010, false, 0, 30000, 60000);
}

test "P23 initial page keeps the last line break after eighty percent" {
    try exercise(25000, true, 7000, 25001, 50001);
}

test "P23 initial page ignores a line break before eighty percent" {
    try exercise(23999, true, 7000, 30000, 54000 - 1);
}

test "P23 initial page includes a line break at the exact unit limit" {
    try exercise(30000, true, 4, 30001, 60001);
}

test "P23 initial page retain failure releases every fetched allocation" {
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var store = wa.Store.init(failing.allocator());
    defer store.deinit();
    var http: Http = .{ .body = "public raw body" };
    const ctx: plugin.Ctx = .{ .alloc = a, .http = &http.http, .web_access = &store };
    try std.testing.expectError(error.OutOfMemory, call(&ctx, wa.fetch_content, "{\"url\":\"https://fixture.test/plain\",\"mode\":\"raw\"}"));
    try std.testing.expectEqual(@as(usize, 1), http.calls);
}

const ReviewEdgeJson = struct {
    text: []const u8,
    pub fn format(self: @This(), writer: *std.Io.Writer) !void {
        try writer.writeAll(self.text);
    }
};

test "P23-EDGE single fetch details count UTF16 units" {
    var http: Http = .{ .body = "é😀" };
    var store = wa.Store.init(a);
    defer store.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .http = &http.http, .web_access = &store };
    const result = try call(&ctx, wa.fetch_content, "{\"url\":\"https://fixture.test/one\",\"mode\":\"raw\"}");
    defer result.deinit(a);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, result.details_json.?, .{});
    defer parsed.deinit();
    const json = try @import("../pi_args.zig").projectedAlloc(a, .{
        .text = result.text,
        .totalChars = parsed.value.object.get("totalChars") orelse .null,
    }, .{});
    defer a.free(json);
    try review_edge_oh.snap(@src(),
        \\{"text":"é😀","totalChars":3}
    ).expectEqualFmt(ReviewEdgeJson{ .text = json });
}

test "P23-EDGE multi fetch summary counts UTF16 units" {
    var http: Http = .{ .body = "é😀" };
    var store = wa.Store.init(a);
    defer store.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .http = &http.http, .web_access = &store };
    const result = try call(&ctx, wa.fetch_content, "{\"urls\":[\"https://fixture.test/one\",\"https://fixture.test/two\"],\"mode\":\"raw\"}");
    defer result.deinit(a);
    const end = std.mem.indexOf(u8, result.text, "\n---\n") orelse return error.MissingSummary;
    try review_edge_oh.snap(@src(),
        \\## Fetched URLs
        \\
        \\- https://fixture.test/one (3 chars)
        \\- https://fixture.test/two (3 chars)
        \\
    ).expectEqualFmt(ReviewEdgeJson{ .text = result.text[0..end] });
}

fn reviewFrames(raw: []const u8, direct_zero: bool, blocked: bool) !void {
    var http: Http = .{ .body = "ok" };
    var store = wa.Store.init(a);
    defer store.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .http = &http.http, .web_access = &store };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const json = try std.fmt.allocPrint(arena.allocator(), "{{\"url\":\"https://fixture.test/one\",\"mode\":\"raw\",\"frames\":{s}}}", .{raw});
    var args = try @import("../../session/pi_json.zig").parseLeaky(arena.allocator(), json, .{});
    if (direct_zero) try args.object.put(arena.allocator(), "frames", .{ .float = 0 });
    const result = try wa.fetch_content.handler(&ctx, args);
    defer result.deinit(a);
    try std.testing.expectEqual(blocked, result.is_err);
    try std.testing.expectEqual(@as(usize, if (blocked) 0 else 1), http.calls);
    if (blocked) {
        try review_edge_oh.snap(@src(),
            \\{"error":"Incompatible raw mode options"}
        ).expectEqualFmt(ReviewEdgeJson{ .text = result.details_json.? });
    } else try std.testing.expectEqualStrings("ok", result.text);
}

test "P23-EDGE canonical numeric frames conflict before transport" {
    try reviewFrames("2", false, true);
    try reviewFrames("0.5", false, true);
    try reviewFrames("1e500", false, true);
}

test "P23-EDGE numeric zero frames follows JS falsiness" {
    try reviewFrames("0", false, false);
    try reviewFrames("0", true, false);
}

const review_edge_oh = @import("ohsnap"){};
