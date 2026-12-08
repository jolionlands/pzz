//! P16 oracle replay for the native web_fetch port. Expectations come only from the
//! recorded oracle (web_fetch_reference.json, p16-web-fetch-oracle-r2): the unmodified
//! installed web.ts run under Node with a stubbed fetch or, for undici's own
//! pre-dispatch refusals, the real fetch with a stub dispatcher.
const std = @import("std");
const tools = @import("../../tools.zig");
const plugin = @import("../plugin.zig");
const web_fetch = @import("web_fetch.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const reference = @embedFile("web_fetch_reference.json");

const Fixture = struct {
    http: plugin.Http = .{ .vt = &plugin.Http.Bind(@This(), fetchStub).vt },
    /// The oracle's stub description for this case (null for real-undici cases).
    stub: ?Value,
    real: bool,
    raw_url: []const u8,
    calls: usize = 0,
    /// The request URL is arena memory that is gone when the handler returns: copy it.
    url_buf: [4096]u8 = undefined,
    url_len: usize = 0,
    headers_ok: bool = false,
    max_redirects: u8 = 0,
    max_body: usize = 0,

    fn fetchStub(self: *@This(), alloc: Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        self.calls += 1;
        std.debug.assert(req.url.len <= self.url_buf.len);
        @memcpy(self.url_buf[0..req.url.len], req.url);
        self.url_len = req.url.len;
        self.max_redirects = req.max_redirects;
        self.max_body = req.max_body;
        self.headers_ok = req.headers.len == 2 and
            std.mem.eql(u8, req.headers[0].name, "User-Agent") and std.mem.eql(u8, req.headers[0].value, web_fetch.user_agent) and
            std.mem.eql(u8, req.headers[1].name, "Accept") and std.mem.eql(u8, req.headers[1].value, web_fetch.accept);
        if (self.real) return failed(alloc, .fetch, "fetch failed");
        // The oracle's default stub: 200, text/plain, "ok", final URL = the URL passed to fetch.
        const stub_value = self.stub orelse return defaultReply(alloc, self.raw_url);
        const stub = stub_value.object;
        const kind = stub.get("kind").?.string;
        if (std.mem.eql(u8, kind, "throw")) return failed(alloc, .fetch, thrownMessage(stub.get("thrown").?));
        if (std.mem.eql(u8, kind, "bodyError")) return failed(alloc, .body, thrownMessage(stub.get("thrown").?));
        // Response bodies of these statuses are null in the Fetch standard.
        const status: i64 = if (stub.get("status")) |s| s.integer else 200;
        const null_body = status == 101 or status == 103 or status == 204 or status == 205 or status == 304;
        const body_full = bodyBytes(alloc, if (null_body) null else stub.get("body")) catch return error.OutOfMemory;
        defer alloc.free(body_full);
        const body = try alloc.dupe(u8, body_full[0..@min(body_full.len, req.max_body)]);
        errdefer alloc.free(body);
        var final_url: ?[]u8 = null;
        errdefer if (final_url) |u| alloc.free(u);
        if (stub.get("url")) |u| {
            if (!std.mem.eql(u8, u.string, "__undefined__")) final_url = try alloc.dupe(u8, u.string);
        } else final_url = try alloc.dupe(u8, self.raw_url);
        var content_type: ?[]u8 = null;
        errdefer if (content_type) |c| alloc.free(c);
        if (stub.get("headers")) |list| for (list.array.items) |pair| {
            if (!std.ascii.eqlIgnoreCase(pair.array.items[0].string, "content-type")) continue;
            const value = std.mem.trim(u8, pair.array.items[1].string, " \t\r\n");
            if (content_type) |old| {
                const joined = try std.fmt.allocPrint(alloc, "{s}, {s}", .{ old, value });
                alloc.free(old);
                content_type = joined;
            } else content_type = try alloc.dupe(u8, value);
        };
        return .{ .response = .{
            .final_url = final_url,
            .status = @intCast(status),
            .content_type = content_type,
            .body = body,
        } };
    }

    fn defaultReply(alloc: Allocator, raw_url: []const u8) error{OutOfMemory}!plugin.Http.Reply {
        const final_url = try alloc.dupe(u8, raw_url);
        errdefer alloc.free(final_url);
        const content_type = try alloc.dupe(u8, "text/plain");
        errdefer alloc.free(content_type);
        return .{ .response = .{ .final_url = final_url, .status = 200, .content_type = content_type, .body = try alloc.dupe(u8, "ok") } };
    }

    fn failed(alloc: Allocator, phase: plugin.Http.Phase, message: []const u8) error{OutOfMemory}!plugin.Http.Reply {
        return .{ .failed = .{ .phase = phase, .message = try alloc.dupe(u8, message) } };
    }
};

/// `err?.message ?? String(err)` for the thrown values the oracle uses.
fn thrownMessage(thrown: Value) []const u8 {
    const t = thrown.object.get("type").?.string;
    if (std.mem.eql(u8, t, "null")) return "null";
    if (std.mem.eql(u8, t, "undefined")) return "undefined";
    if (std.mem.eql(u8, t, "object")) return "[object Object]";
    if (std.mem.eql(u8, t, "number")) return "42";
    return thrown.object.get("message").?.string;
}

fn bodyBytes(alloc: Allocator, spec_value: ?Value) ![]u8 {
    const v = spec_value orelse return alloc.alloc(u8, 0);
    if (v.object.get("hex")) |hex| return hexDecode(alloc, hex.string);
    const repeat = v.object.get("repeat").?.object;
    const unit = try hexDecode(alloc, repeat.get("hex").?.string);
    defer alloc.free(unit);
    const count: usize = @intCast(repeat.get("count").?.integer);
    const out = try alloc.alloc(u8, unit.len * count);
    for (0..count) |i| @memcpy(out[i * unit.len ..][0..unit.len], unit);
    return out;
}

fn hexDecode(alloc: Allocator, hex: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, hex.len / 2);
    errdefer alloc.free(out);
    _ = try std.fmt.hexToBytes(out, hex);
    return out;
}

const EnvFixture = struct {
    value: ?[]const u8,
    fn get(context: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const EnvFixture = @ptrCast(@alignCast(context.?));
        return if (std.mem.eql(u8, name, "PI_WEB_ALLOW_PRIVATE")) self.value else null;
    }
};

const AbortedSource = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), isCanceled).vt },
    fn isCanceled(_: *@This()) bool {
        return true;
    }
};

/// The oracle executed the parameters after pi-ai validation, so numbers are the
/// JSON lexemes the case recorded.
fn paramsValue(arena: Allocator, params: Value) !Value {
    const text = try std.json.Stringify.valueAlloc(arena, params, .{});
    return (try std.json.parseFromSlice(Value, arena, text, .{})).value;
}

fn runCase(alloc: Allocator, case: Value) !plugin.Outcome {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const obj = case.object;
    const params = obj.get("params").?;
    var fixture: Fixture = .{
        .stub = obj.get("fetch").?,
        .real = obj.get("real").?.bool,
        .raw_url = params.object.get("url").?.string,
    };
    if (fixture.stub.? == .null) fixture.stub = null;
    var env: EnvFixture = .{ .value = if (obj.get("allow").? == .null) null else obj.get("allow").?.string };
    var aborted: AbortedSource = .{};
    const ctx: plugin.Ctx = .{
        .alloc = alloc,
        .http = &fixture.http,
        .env = .{ .context = &env, .get_fn = EnvFixture.get },
        .cancel = if (std.mem.eql(u8, obj.get("signal").?.string, "aborted")) &aborted.cancel_src else null,
    };
    const outcome = try web_fetch.spec.handler(&ctx, try paramsValue(arena, params));
    errdefer outcome.deinit(alloc);
    const calls = obj.get("fetchCalls").?.array.items;
    const group = obj.get("group").?.string;
    if (std.mem.eql(u8, group, "idn")) {
        // Documented divergence: no IDNA tables, so these hosts are refused as invalid.
        try std.testing.expect(outcome.is_err);
        const expected = try std.fmt.allocPrint(arena, "Invalid URL: {s}", .{fixture.raw_url});
        try std.testing.expectEqualStrings(expected, outcome.text);
        try std.testing.expectEqual(@as(usize, 0), fixture.calls);
        return outcome;
    }
    // An already aborted signal makes Pi's stub throw after being called; the native
    // handler refuses before it calls the transport. Both end in the same message.
    const pre_aborted = std.mem.eql(u8, obj.get("signal").?.string, "aborted");
    try std.testing.expectEqual(if (pre_aborted) 0 else calls.len, fixture.calls);
    if (calls.len == 1 and fixture.calls == 1) {
        try std.testing.expectEqualStrings(calls[0].object.get("requestHref").?.string, fixture.url_buf[0..fixture.url_len]);
        try std.testing.expect(calls[0].object.get("headersExact").?.bool);
        try std.testing.expect(fixture.headers_ok);
        try std.testing.expectEqual(@as(u8, 20), fixture.max_redirects);
        try std.testing.expectEqualStrings("follow", calls[0].object.get("redirect").?.string);
    }
    return outcome;
}

fn expectCase(alloc: Allocator, case: Value) !void {
    const outcome = try runCase(alloc, case);
    defer outcome.deinit(alloc);
    const obj = case.object;
    if (std.mem.eql(u8, obj.get("group").?.string, "idn")) return;
    const result = obj.get("result").?.object;
    try std.testing.expectEqual(result.get("isError").?.bool, outcome.is_err);
    const text = result.get("text").?.object;
    if (text.get("text")) |expected| {
        try std.testing.expectEqualStrings(expected.string, outcome.text);
    } else {
        try std.testing.expectEqual(@as(usize, @intCast(text.get("cleanLength").?.integer)), outcome.text.len);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(outcome.text, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        try std.testing.expectEqualStrings(text.get("cleanSha256").?.string, &hex);
    }
    const details = result.get("details").?;
    if (details == .null) {
        try std.testing.expect(outcome.details_json == null);
    } else {
        try std.testing.expectEqualStrings(details.string, outcome.details_json.?);
    }
}

test "P16 web_fetch surface matches the installed registration exactly" {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(Value, alloc, reference, .{});
    defer parsed.deinit();
    const spec = web_fetch.spec;
    const surface = parsed.value.object.get("surface").?.object;
    try std.testing.expectEqualStrings(surface.get("name").?.string, spec.name);
    try std.testing.expectEqualStrings(surface.get("label").?.string, spec.label);
    try std.testing.expectEqualStrings(surface.get("description").?.string, spec.description);
    try std.testing.expectEqualStrings(surface.get("parameters").?.string, spec.schema_json);
    // The observations name the source they were taken from; the pin is that source under
    // Pi's current package scope (`web_fetch.oracle_source_sha256`).
    try std.testing.expectEqualStrings(parsed.value.object.get("webTsSha256").?.string, web_fetch.oracle_source_sha256);
    try std.testing.expect(!spec.plan and spec.network);
}

test "P16 web_fetch replays every recorded oracle case" {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(Value, alloc, reference, .{});
    defer parsed.deinit();
    const cases = parsed.value.object.get("cases").?.array.items;
    try std.testing.expectEqual(@as(i64, @intCast(cases.len)), parsed.value.object.get("total").?.integer);
    // Pinned here, not taken from the fixture, so a truncated fixture fails.
    try std.testing.expectEqual(@as(usize, 2234), cases.len);
    const pinned = [_]struct { []const u8, usize }{
        .{ "mode", 950 },     .{ "trunc", 559 },       .{ "bad-port", 200 },      .{ "strip", 103 },
        .{ "private", 95 },   .{ "private-allow", 95 }, .{ "utf8", 66 },           .{ "status", 23 },
        .{ "normalize", 22 }, .{ "private-env", 22 },   .{ "invalid-url", 20 },    .{ "scheme", 16 },
        .{ "fetch-error", 12 }, .{ "body-error", 12 },  .{ "credentials", 11 },    .{ "header", 11 },
        .{ "private-forms", 9 }, .{ "idn", 5 },         .{ "abort", 3 },
    };
    var pinned_total: usize = 0;
    for (pinned) |entry| {
        var seen: usize = 0;
        for (cases) |case| {
            if (std.mem.eql(u8, case.object.get("group").?.string, entry[0])) seen += 1;
        }
        try std.testing.expectEqual(entry[1], seen);
        pinned_total += seen;
    }
    try std.testing.expectEqual(cases.len, pinned_total);
    var failures: usize = 0;
    for (cases) |case| {
        expectCase(alloc, case) catch |err| {
            failures += 1;
            if (failures <= 20) std.debug.print("P16 case {s}: {s}\n", .{ case.object.get("name").?.string, @errorName(err) });
        };
    }
    std.debug.print("P16 replayed {d} oracle cases, {d} failures\n", .{ cases.len, failures });
    try std.testing.expectEqual(@as(usize, 0), failures);
}

fn allocationCase(alloc: Allocator, case: Value) !void {
    const outcome = try runCase(alloc, case);
    outcome.deinit(alloc);
}

/// Fails allocation number 0, 1, 2, ... in turn. `checkAllAllocationFailures` is not
/// used: it reports the arena and in-place growth paths as nondeterministic.
fn sweepAllocationFailures(case: Value) !void {
    var index: usize = 0;
    while (index < 20000) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        if (allocationCase(failing.allocator(), case)) |_| {
            try std.testing.expect(!failing.has_induced_failure);
            try std.testing.expect(index > 0);
            return;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
    return error.TestUnexpectedResult;
}

test "P16 web_fetch allocation failures propagate as OutOfMemory without leaks" {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(Value, alloc, reference, .{});
    defer parsed.deinit();
    const wanted = [_][]const u8{
        "mode-page-ct2-auto", "strip-mixed",    "trunc-astral-2-text", "trunc-htmlAstralWs-5-html", "header-redirect-url", "fetch-error-0",
        "body-error-0",       "private-0",      "invalid-0",           "utf8-mixInvalid",           "credentials-0",       "bad-port-1-blocked",
        "status-404",
    };
    var swept: usize = 0;
    for (parsed.value.object.get("cases").?.array.items) |case| {
        for (wanted) |name| {
            if (!std.mem.eql(u8, case.object.get("name").?.string, name)) continue;
            try sweepAllocationFailures(case);
            swept += 1;
        }
    }
    try std.testing.expectEqual(wanted.len, swept);
}
