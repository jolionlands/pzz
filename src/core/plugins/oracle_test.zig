//! Corpus replay for pure P12 helpers only. HTTP/validation/loop behavior is
//! frozen by the Node oracle but is deliberately not implemented by this lane.
const std = @import("std");
const js = @import("../jsjson.zig");
const text = @import("common/text.zig");
const req = @import("reddit/request.zig");
const render = @import("reddit/render.zig");
const A = std.mem.Allocator;
const oh: @import("ohsnap") = .{};
const V = js.Value;
const reddit_ref = @embedFile("../tools/plugins/reddit_reference.json");
const json_ref = @embedFile("../jsjson_reference.json");
const helper_ref = @embedFile("common/js_helpers_reference.json");

fn field(v: V, key: []const u8) V { return js.prop(v, key).?; }
fn str(v: V, key: []const u8) []const u8 { return field(v, key).string; }
fn num(v: V, key: []const u8) f64 { return field(v, key).number; }
fn eq(s: []const u8, t: []const u8) bool { return std.mem.eql(u8, s, t); }
fn decoded(a: A, v: V, key: []const u8) !?V {
    if (js.prop(v, key)) |value| return value;
    const alt = try std.fmt.allocPrint(a, "{s}_json", .{key});
    if (js.prop(v, alt)) |value| return (try js.parse(a, value.string)).value;
    return null;
}

fn pin(bytes: []const u8, expected: []const u8) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(expected, &hex);
}

const Group = struct { name: []const u8, count: usize };
fn counts(root: V, total: usize, groups: []const Group) !void {
    const cases = field(root, "cases").array;
    try std.testing.expectEqual(total, cases.len);
    try std.testing.expectEqual(@as(f64, @floatFromInt(total)), num(field(root, "counts"), "total"));
    var sum: usize = 0;
    for (groups) |g| {
        var seen: usize = 0;
        for (cases) |c| { if (eq(str(c, "group"), g.name)) seen += 1; }
        try std.testing.expectEqual(g.count, seen);
        try std.testing.expectEqual(@as(f64, @floatFromInt(seen)), num(field(field(root, "counts"), "groups"), g.name));
        sum += seen;
    }
    try std.testing.expectEqual(total, sum);
}

fn wire(a: A, c: V) ![]const u8 {
    if (js.prop(c, "wireHex")) |hex| {
        const out = try a.alloc(u8, hex.string.len / 2);
        _ = try std.fmt.hexToBytes(out, hex.string);
        return out;
    }
    return str(c, "input");
}

test "P12 oracle JSON success bytes and malformed classification are pinned" {
    try pin(json_ref, "c06ce9a360180302909295c81a180e9db8f8136ed3371d3f16d97d3f50531099");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = (try js.parse(a, json_ref)).value;
    try counts(root, 1200, &.{
        .{ .name = "literals", .count = 48 }, .{ .name = "numbers", .count = 132 }, .{ .name = "strings", .count = 132 },
        .{ .name = "unicode", .count = 100 }, .{ .name = "objects", .count = 100 }, .{ .name = "arrays", .count = 100 },
        .{ .name = "prefixes", .count = 160 }, .{ .name = "mutations", .count = 160 }, .{ .name = "context-window", .count = 160 },
        .{ .name = "utf8", .count = 96 }, .{ .name = "deep", .count = 12 },
    });
    var valid: usize = 0;
    var invalid: usize = 0;
    var depth_limited: usize = 0;
    for (field(root, "cases").array) |c| {
        errdefer std.debug.print("P12 JSON oracle {s}\n", .{str(c, "id")});
        var case_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer case_arena.deinit();
        const ca = case_arena.allocator();
        const result = js.parse(ca, try wire(ca, c));
        if (result) |parsed| {
            try std.testing.expect(field(c, "ok").bool);
            const actual = try js.stringify(ca, parsed.value);
            try std.testing.expectEqualStrings(str(c, "stringify"), actual);
            valid += 1;
        } else |err| switch (err) {
            error.InvalidJson => { try std.testing.expect(!field(c, "ok").bool); invalid += 1; },
            error.DepthLimit => { try std.testing.expect(eq(str(c, "group"), "deep")); depth_limited += 1; },
            else => return err,
        }
    }
    const summary = try std.fmt.allocPrint(a, "exact={d} native_diagnostic={d} depth_limited={d}", .{valid, invalid, depth_limited});
    try oh.snap(@src(),
        \\[]u8
        \\  "exact=530 native_diagnostic=666 depth_limited=4"
    ).expectEqual(summary);
    std.debug.print("P12 JSON oracle: {s}\n", .{summary});
}

const Op = enum { encodeURIComponent, urlSearchParams, normalizeRedditUrl, collapseWhitespace, utf16Slice };
fn helperCase(a: A, c: V) !void {
    const input = (try js.parse(a, str(c, "input"))).value.array;
    const ops = std.StaticStringMap(Op).initComptime(.{
        .{ "encodeURIComponent", .encodeURIComponent }, .{ "urlSearchParams", .urlSearchParams }, .{ "normalizeRedditUrl", .normalizeRedditUrl },
        .{ "collapseWhitespace", .collapseWhitespace }, .{ "utf16Slice", .utf16Slice },
    });
    const op = ops.get(str(c, "op")) orelse return error.TestUnexpectedResult;
    if (helperValue(a, op, input)) |actual| {
        try std.testing.expect(js.prop(c, "error") == null);
        try std.testing.expectEqualStrings(str(c, "output"), try js.stringify(a, actual));
    } else |err| {
        const expected = field(c, "error");
        switch (err) {
            error.UriMalformed => {
                try std.testing.expectEqualStrings("URIError", str(expected, "name"));
                try std.testing.expectEqualStrings("URI malformed", str(expected, "message"));
            },
            error.CannotConvertToPrimitive => {
                try std.testing.expectEqualStrings("TypeError", str(expected, "name"));
                try std.testing.expectEqualStrings("Cannot convert object to primitive value", str(expected, "message"));
            },
            else => return err,
        }
    }
}

fn helperValue(a: A, op: Op, input: []const V) !V {
    return switch (op) {
        .encodeURIComponent => blk: {
            const raw = try js.toStr(a, input[0]);
            const enc = text.encodeURIComponent(a, raw) catch |err| break :blk err;
            break :blk .{ .string = enc };
        },
        .urlSearchParams => blk: {
            var form: text.FormBuilder = .{};
            for (input[0].array) |pair| try form.set(a, try js.toStr(a, pair.array[0]), try js.toStr(a, pair.array[1]));
            break :blk .{ .string = try form.finish(a) };
        },
        .normalizeRedditUrl => blk: {
            const url = req.subredditUrl(a, try js.toStr(a, input[0])) catch |err| break :blk err;
            break :blk .{ .string = url };
        },
        .collapseWhitespace => .{ .string = @import("../jstext.zig").trim(try text.collapseWs(a, input[0].string)) },
        .utf16Slice => blk: {
            const slice = try text.sliceRange(a, input[0].string, input[1].number, input[2].number);
            break :blk .{ .object = try a.dupe(js.Property, &.{
                .{ .key = "length", .value = .{ .number = @floatFromInt(try text.utf16Len(input[0].string)) } },
                .{ .key = "text", .value = .{ .string = slice } },
            }) };
        },
    };
}

test "P12 oracle text and URL helpers replay every builtin vector" {
    try pin(helper_ref, "544c48703ce1a058652f66a478bc40de6f0c0ae38b503feb2b8e0803902fb274");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = (try js.parse(arena.allocator(), helper_ref)).value;
    try counts(root, 440, &.{
        .{ .name = "encodeURIComponent", .count = 150 }, .{ .name = "urlSearchParams", .count = 150 },
        .{ .name = "normalizeRedditUrl", .count = 60 }, .{ .name = "collapseWhitespace", .count = 40 }, .{ .name = "utf16Slice", .count = 40 },
    });
    for (field(root, "cases").array) |c| {
        errdefer std.debug.print("P12 helper oracle {s}\n", .{str(c, "id")});
        var case_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer case_arena.deinit();
        try helperCase(case_arena.allocator(), c);
    }
}

const Clock = struct {
    epoch: f64, step: f64, calls: usize = 0,
    fn now(context: ?*anyopaque) f64 {
        const self: *Clock = @ptrCast(@alignCast(context.?));
        const result = self.epoch + self.step * @as(f64, @floatFromInt(self.calls));
        self.calls += 1;
        return result;
    }
};
const Stats = struct { requests: usize = 0, renders: usize = 0, validation_only: usize = 0, http_only: usize = 0, invalid_json: usize = 0, uri_errors: usize = 0 };
fn requestUrl(a: A, params: V) !?[]u8 {
    if (eq(str(params, "action"), "search")) return try req.searchUrl(a, params);
    const id = req.resolveId(params) orelse return null;
    return try req.threadUrl(a, id, try req.cap(params, "comment_limit", 30, 200));
}

fn redditCase(a: A, c: V, stats: *Stats) !void {
    const validation = (try decoded(a, c, "validation")).?;
    if (!field(validation, "ok").bool and !field(c, "direct").bool) { stats.validation_only += 1; return; }
    const params = if (field(c, "direct").bool) (try decoded(a, c, "params")).? else field(validation, "value");
    const calls = field(c, "requests").array;
    const url = requestUrl(a, params) catch |err| {
        try std.testing.expectEqual(error.UriMalformed, err);
        try std.testing.expectEqual(@as(usize, 0), calls.len);
        const expected = field(field(c, "sanitized"), "content").array[0];
        try std.testing.expect(std.mem.endsWith(u8, str(expected, "text"), "failed: URI malformed"));
        stats.uri_errors += 1;
        return;
    };
    if (url) |u| {
        try std.testing.expectEqual(@as(usize, 1), calls.len);
        try std.testing.expectEqualStrings(str(calls[0], "url"), u);
        try std.testing.expectEqualStrings(str(calls[0], "requestHref"), u);
        stats.requests += 1;
    } else try std.testing.expectEqual(@as(usize, 0), calls.len);
    var body: V = .null;
    if (calls.len != 0) {
        const response = field(c, "responses").array[0];
        const status = if (js.prop(response, "status")) |s| s.number else 200;
        if (status < 200 or status >= 300 or js.prop(response, "reject") != null or js.prop(response, "bodyError") != null or eq(str(c, "signal"), "aborted")) {
            stats.http_only += 1;
            return;
        }
        var raw: []const u8 = if (js.prop(response, "text")) |s| s.string else "";
        if (js.prop(response, "bytes")) |bytes| {
            const owned = try a.alloc(u8, bytes.array.len);
            for (bytes.array, owned) |v, *b| b.* = @intFromFloat(v.number);
            raw = owned;
        }
        if (status == 204 or status == 205) raw = "";
        const parsed = js.parse(a, raw) catch |err| {
            try std.testing.expectEqual(error.InvalidJson, err);
            try std.testing.expect(field(c, "isError").bool);
            stats.invalid_json += 1;
            return;
        };
        body = parsed.value;
    }
    const expected_clock = field(c, "clock");
    var clk: Clock = .{ .epoch = num(expected_clock, "epoch_ms"), .step = num(expected_clock, "step_ms") };
    const out = try render.render(a, params, body, .{ .context = &clk, .now_fn = Clock.now });
    const expected = (try decoded(a, c, "result")).?;
    const expected_text = try text.sanitize(a, str(field(expected, "content").array[0], "text"));
    try std.testing.expectEqualStrings(expected_text, out.text);
    try std.testing.expectEqual(field(c, "isError").bool, out.is_error);
    if (js.prop(expected, "details")) |d| try std.testing.expectEqualStrings(try js.stringify(a, d), out.details_json orelse return error.TestUnexpectedResult)
    else try std.testing.expect(out.details_json == null);
    try std.testing.expectEqual(num(c, "clockCalls"), @as(f64, @floatFromInt(clk.calls)));
    stats.renders += 1;
}

test "P12 oracle Reddit requests and pure renderings match installed code byte for byte" {
    try pin(reddit_ref, "029a71bab605da1a38a2b40556a886a062a91f58615fd11a6962c8385b84ed24");
    try pin(@embedFile("../tools/plugins/reddit_installed_source.txt"), "f086f6c26e420550c5e0573842752c33f42e0af6d236180baaa3904fea965880");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = (try js.parse(arena.allocator(), reddit_ref)).value;
    try counts(root, 807, &.{
        .{ .name = "surface", .count = 1 }, .{ .name = "args", .count = 40 }, .{ .name = "url-search", .count = 160 },
        .{ .name = "thread-id", .count = 96 }, .{ .name = "thread-request", .count = 24 }, .{ .name = "search-format", .count = 120 },
        .{ .name = "age", .count = 60 }, .{ .name = "thread-format", .count = 96 }, .{ .name = "tree", .count = 72 },
        .{ .name = "http-status", .count = 36 }, .{ .name = "net-error", .count = 12 }, .{ .name = "json-wire", .count = 24 },
        .{ .name = "abort", .count = 8 }, .{ .name = "lone-surrogate", .count = 10 }, .{ .name = "stepclock", .count = 10 },
        .{ .name = "hostile", .count = 30 }, .{ .name = "loop-probe", .count = 8 },
    });
    var stats: Stats = .{};
    var relaxed: usize = 0;
    for (field(root, "cases").array) |c| {
        if (!field(c, "exact").bool) relaxed += 1;
        errdefer std.debug.print("P12 Reddit oracle {s}\n", .{str(c, "id")});
        var case_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer case_arena.deinit();
        try redditCase(case_arena.allocator(), c, &stats);
    }
    try std.testing.expectEqual(@as(usize, 66), relaxed);
    const summary = try std.fmt.allocPrint(arena.allocator(), "requests={d} renders={d} validation_only={d} http_only={d} invalid_json={d} uri_errors={d}", .{stats.requests, stats.renders, stats.validation_only, stats.http_only, stats.invalid_json, stats.uri_errors});
    try oh.snap(@src(),
        \\[]u8
        \\  "requests=748 renders=729 validation_only=16 http_only=44 invalid_json=14 uri_errors=4"
    ).expectEqual(summary);
    std.debug.print("P12 Reddit replay: {s}\n", .{summary});
}
