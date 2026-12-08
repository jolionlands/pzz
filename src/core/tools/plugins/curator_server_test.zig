//! `P23-C curator ...`: the `pi-web-access` curator server
//! (`curator_server.zig`) answered over a real loopback socket.
//!
//! Each test starts the server on an OS-picked port, plays the page's part with
//! a raw HTTP client, and records what the server told the caller through its
//! callbacks. No browser, no network beyond 127.0.0.1, no credential.
const std = @import("std");
const iog = @import("iog");
const oauth = @import("../../providers/oauth_callback.zig");
const page = @import("curator_page.zig");
const srv = @import("curator_server.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

const token = "11111111-2222-4333-8444-555555555555";

// ---------------------------------------------------------------------------
// A client that talks HTTP/1.1 to the server
// ---------------------------------------------------------------------------

const Client = struct {
    stream: std.Io.net.Stream,

    fn connect(port: u16) !Client {
        const addr = try iog.net.parseIp("127.0.0.1", port);
        return .{ .stream = try iog.net.tcpConnectToAddress(addr) };
    }

    fn close(self: *Client) void {
        self.stream.close(iog.get());
    }

    fn send(self: *Client, bytes: []const u8) !void {
        var wbuf: [512]u8 = undefined;
        var w = self.stream.writer(iog.get(), &wbuf);
        try w.interface.writeAll(bytes);
        try w.interface.flush();
    }

    /// 0 is the end of the stream; `error.WouldBlock` is a quiet connection.
    fn readSome(self: *Client, buf: []u8, timeout_ms: i64) !usize {
        return oauth.sockRead(self.stream.socket.handle, buf, timeout_ms);
    }

    /// Everything read so far plus more, until `needle` shows up in it.
    fn readUntil(self: *Client, a: Allocator, seen: *std.ArrayList(u8), needle: []const u8, timeout_ms: i64) !void {
        const deadline = iog.unixMilli() + timeout_ms;
        while (std.mem.indexOf(u8, seen.items, needle) == null) {
            const left = deadline - iog.unixMilli();
            if (left <= 0) return error.TestTimedOut;
            var buf: [2048]u8 = undefined;
            const n = try self.readSome(&buf, left);
            if (n == 0) return error.TestStreamEnded;
            try seen.appendSlice(a, buf[0..n]);
        }
    }

    /// True when the server ended the stream within `timeout_ms`.
    fn endsWithin(self: *Client, timeout_ms: i64) !bool {
        const deadline = iog.unixMilli() + timeout_ms;
        while (true) {
            const left = deadline - iog.unixMilli();
            if (left <= 0) return false;
            var buf: [2048]u8 = undefined;
            const n = self.readSome(&buf, left) catch |err| switch (err) {
                error.WouldBlock => return false,
                else => return true,
            };
            if (n == 0) return true;
        }
    }
};

const Reply = struct {
    status: u16,
    head: []const u8,
    body: []const u8,

    fn header(self: Reply, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.head, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
        return null;
    }

    fn json(self: Reply, a: Allocator) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, a, self.body, .{});
    }
};

/// One request, one answer: the server closes the connection after it.
fn request(a: Allocator, port: u16, method: []const u8, target: []const u8, body: ?[]const u8) !Reply {
    var client = try Client.connect(port);
    defer client.close();
    const text = try std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: localhost:{d}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ method, target, port, if (body) |b| b.len else 0, body orelse "" });
    try client.send(text);
    var seen: std.ArrayList(u8) = .empty;
    const deadline = iog.unixMilli() + 8000;
    while (true) {
        const left = deadline - iog.unixMilli();
        if (left <= 0) return error.TestTimedOut;
        var buf: [4096]u8 = undefined;
        const n = client.readSome(&buf, left) catch |err| switch (err) {
            error.WouldBlock => return error.TestTimedOut,
            else => break,
        };
        if (n == 0) break;
        try seen.appendSlice(a, buf[0..n]);
    }
    const head_end = std.mem.indexOf(u8, seen.items, "\r\n\r\n") orelse return error.TestBadReply;
    const head = seen.items[0..head_end];
    const status = try std.fmt.parseInt(u16, head["HTTP/1.1 ".len .. "HTTP/1.1 ".len + 3], 10);
    return .{ .status = status, .head = head, .body = seen.items[head_end + 4 ..] };
}

/// A JSON POST with the session token added to the object.
fn post(a: Allocator, port: u16, path: []const u8, fields: []const u8) !Reply {
    const body = try std.fmt.allocPrint(a, "{{\"token\":\"{s}\"{s}{s}}}", .{ token, if (fields.len == 0) "" else ",", fields });
    return request(a, port, "POST", path, body);
}

fn expectFailure(a: Allocator, reply: Reply, status: u16, message: []const u8) !void {
    try testing.expectEqual(status, reply.status);
    try testing.expectEqualStrings("application/json", reply.header("Content-Type").?);
    try testing.expectEqualStrings("no-store", reply.header("Cache-Control").?);
    const value = try reply.json(a);
    try testing.expect(!value.object.get("ok").?.bool);
    try testing.expectEqualStrings(message, value.object.get("error").?.string);
}

// ---------------------------------------------------------------------------
// The caller: what the package's callbacks would be
// ---------------------------------------------------------------------------

const Recorder = struct {
    mu: std.Io.Mutex = .init,
    submits: usize = 0,
    cancels: usize = 0,
    last_cancel: ?srv.CancelReason = null,
    last_selected: [8]usize = @splat(0),
    last_selected_len: usize = 0,
    last_summary: [128]u8 = undefined,
    last_summary_len: usize = 0,
    last_summary_set: bool = false,
    last_raw: bool = false,
    last_auto: bool = false,
    last_meta_edited: ?bool = null,
    provider_changes: usize = 0,
    last_provider: [32]u8 = undefined,
    last_provider_len: usize = 0,
    added: usize = 0,
    added_first_index: usize = 0,
    add_calls: usize = 0,
    last_query: [128]u8 = undefined,
    last_query_len: usize = 0,
    last_requested: [32]u8 = undefined,
    last_requested_len: usize = 0,
    last_requested_set: bool = false,
    summarize_calls: usize = 0,
    last_model: [64]u8 = undefined,
    last_model_len: usize = 0,
    last_model_set: bool = false,
    last_feedback_set: bool = false,
    // What the callbacks answer.
    search_entries: []const srv.Entry = &.{},
    search_failure: ?[]const u8 = null,
    summary_failure: ?[]const u8 = null,
    rewrite_failure: ?[]const u8 = null,
    summarize_delay_ms: u64 = 0,

    fn lock(self: *Recorder) void {
        self.mu.lockUncancelable(iog.get());
    }
    fn unlock(self: *Recorder) void {
        self.mu.unlock(iog.get());
    }

    fn from(ctx: ?*anyopaque) *Recorder {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn onSubmit(ctx: ?*anyopaque, submit: srv.Submit) void {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        self.submits += 1;
        self.last_selected_len = @min(submit.selected.len, self.last_selected.len);
        @memcpy(self.last_selected[0..self.last_selected_len], submit.selected[0..self.last_selected_len]);
        self.last_summary_set = submit.summary != null;
        if (submit.summary) |text| {
            self.last_summary_len = @min(text.len, self.last_summary.len);
            @memcpy(self.last_summary[0..self.last_summary_len], text[0..self.last_summary_len]);
        }
        self.last_raw = submit.raw_results;
        self.last_auto = submit.auto_approve_remaining_searches;
        self.last_meta_edited = if (submit.summary_meta) |meta| meta.edited else null;
    }

    fn onCancel(ctx: ?*anyopaque, reason: srv.CancelReason) void {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        self.cancels += 1;
        self.last_cancel = reason;
    }

    fn onProvider(ctx: ?*anyopaque, provider: []const u8) void {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        self.provider_changes += 1;
        self.last_provider_len = @min(provider.len, self.last_provider.len);
        @memcpy(self.last_provider[0..self.last_provider_len], provider[0..self.last_provider_len]);
    }

    fn onAddSearch(ctx: ?*anyopaque, alloc: Allocator, query: []const u8, requested: ?[]const u8) Allocator.Error!srv.Outcome([]const srv.Entry) {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        self.add_calls += 1;
        self.last_query_len = @min(query.len, self.last_query.len);
        @memcpy(self.last_query[0..self.last_query_len], query[0..self.last_query_len]);
        self.last_requested_set = requested != null;
        if (requested) |text| {
            self.last_requested_len = @min(text.len, self.last_requested.len);
            @memcpy(self.last_requested[0..self.last_requested_len], text[0..self.last_requested_len]);
        }
        if (self.search_failure) |message| return .{ .fail = try alloc.dupe(u8, message) };
        return .{ .ok = try alloc.dupe(srv.Entry, self.search_entries) };
    }

    fn onAddResults(ctx: ?*anyopaque, entries: []const srv.IndexedEntry) void {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        self.added += entries.len;
        if (entries.len != 0) self.added_first_index = entries[0].query_index;
    }

    fn onSummarize(ctx: ?*anyopaque, alloc: Allocator, selected: []const usize, model: ?[]const u8, feedback: ?[]const u8, aborted: *const std.atomic.Value(bool)) Allocator.Error!srv.Outcome(srv.Summary) {
        _ = aborted;
        const self = from(ctx);
        self.lock();
        self.summarize_calls += 1;
        self.last_model_set = model != null;
        if (model) |text| {
            self.last_model_len = @min(text.len, self.last_model.len);
            @memcpy(self.last_model[0..self.last_model_len], text[0..self.last_model_len]);
        }
        self.last_feedback_set = feedback != null;
        const failure = self.summary_failure;
        const delay = self.summarize_delay_ms;
        self.unlock();
        if (delay != 0) iog.sleepNs(delay * std.time.ns_per_ms) catch {};
        if (failure) |message| return .{ .fail = try alloc.dupe(u8, message) };
        return .{ .ok = .{
            .summary = try std.fmt.allocPrint(alloc, "summary of {d} results", .{selected.len}),
            .meta = .{ .model = null, .duration_ms = 0, .token_estimate = 6, .fallback_used = true, .fallback_reason = "test", .phase = .@"deterministic-fallback", .edited = false },
        } };
    }

    fn onRewrite(ctx: ?*anyopaque, alloc: Allocator, query: []const u8) Allocator.Error!srv.Outcome([]const u8) {
        const self = from(ctx);
        self.lock();
        const failure = self.rewrite_failure;
        self.unlock();
        if (failure) |message| return .{ .fail = try alloc.dupe(u8, message) };
        return .{ .ok = try std.fmt.allocPrint(alloc, "{s} 2026", .{query}) };
    }

    fn callbacks(self: *Recorder) srv.Callbacks {
        return .{
            .context = self,
            .on_submit = onSubmit,
            .on_cancel = onCancel,
            .on_provider_change = onProvider,
            .on_add_search = onAddSearch,
            .on_add_search_results = onAddResults,
            .on_summarize = onSummarize,
            .on_rewrite_query = onRewrite,
        };
    }

    /// Waits until `counter(self)` reaches `want`, the callbacks being async.
    fn waitFor(self: *Recorder, comptime field: []const u8, want: usize) !void {
        const deadline = iog.unixMilli() + 5000;
        while (true) {
            self.lock();
            const have = @field(self, field);
            self.unlock();
            if (have >= want) return;
            if (iog.unixMilli() > deadline) return error.TestTimedOut;
            try iog.sleepNs(5 * std.time.ns_per_ms);
        }
    }

    fn count(self: *Recorder, comptime field: []const u8) usize {
        self.lock();
        defer self.unlock();
        return @field(self, field);
    }
};

const sources = [_]srv.Source{
    .{ .title = "React docs", .url = "https://react.dev/learn", .domain = "react.dev", .snippet = "Learn React" },
    .{ .title = "Blog", .url = "https://example.com/a?b=1&c=2", .domain = "example.com", .snippet = "a <b> post" },
};
const entry_one: srv.Entry = .{ .answer = "Hooks let you use state.", .results = &sources, .provider = "brave" };
const entry_two: srv.Entry = .{ .answer = "", .results = &.{}, .provider = "exa" };
const entry_failed: srv.Entry = .{ .answer = "", .results = &.{}, .provider = "serper", .@"error" = "serper search failed (credential): no key" };

fn everythingAvailable() srv.Availability {
    var available: srv.Availability = .{};
    for (page.availability_keys) |key| available.set(key, true);
    return available;
}

/// A started server and the recorder behind it.
const Fixture = struct {
    server: *srv.Server,
    recorder: *Recorder,
    arena: std.heap.ArenaAllocator,

    fn init(queries: []const []const u8, timing: srv.Timing, available: srv.Availability) !Fixture {
        return initTimeout(queries, timing, available, 20);
    }

    fn initTimeout(queries: []const []const u8, timing: srv.Timing, available: srv.Availability, timeout: u32) !Fixture {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const recorder = try arena.allocator().create(Recorder);
        recorder.* = .{};
        const server = try srv.start(testing.allocator, .{
            .queries = queries,
            .session_token = token,
            .timeout = timeout,
            .available = available,
            .default_provider = "brave",
            .search_provider = "auto",
            .timing = timing,
        }, recorder.callbacks());
        return .{ .server = server, .recorder = recorder, .arena = arena };
    }

    fn a(self: *Fixture) Allocator {
        return self.arena.allocator();
    }

    fn port(self: *Fixture) u16 {
        return self.server.port();
    }

    fn deinit(self: *Fixture) void {
        self.server.close();
        const deadline = iog.unixMilli() + 10_000;
        while (!self.server.destroyWhenIdle()) {
            if (iog.unixMilli() > deadline) @panic("the curator server did not go idle");
            iog.sleepNs(5 * std.time.ns_per_ms) catch {};
        }
        self.arena.deinit();
    }
};

fn expectOk(a: Allocator, reply: Reply) !std.json.Value {
    try testing.expectEqual(@as(u16, 200), reply.status);
    const value = try reply.json(a);
    try testing.expect(value.object.get("ok").?.bool);
    return value;
}

// ---------------------------------------------------------------------------
// GET /
// ---------------------------------------------------------------------------

test "P23-C curator server: it binds 127.0.0.1 only and serves the package's page behind the session token" {
    var fx = try Fixture.init(&.{ "react hooks", "next.js caching" }, .{}, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    const port = fx.port();

    // `http://localhost:<port>/?session=<token>` (`curator-server.ts:698`,
    // `utils.ts:133`).
    const want_url = try std.fmt.allocPrint(a, "http://localhost:{d}/?session={s}", .{ port, token });
    try testing.expectEqualStrings(want_url, fx.server.url);
    try testing.expectEqualStrings("127.0.0.1", srv.bind_address);

    // Another loopback address does not reach it: the listener is bound to
    // 127.0.0.1 itself, not to every interface.
    const other = try iog.net.parseIp("127.0.0.2", port);
    if (iog.net.tcpConnectToAddress(other)) |stream| {
        stream.close(iog.get());
        return error.TestListenerReachableOnAnotherAddress;
    } else |_| {}

    // `GET /` without the token, and with a wrong one: 403, plain text.
    for ([_][]const u8{ "/", "/?session=wrong", "/?session=" ++ token ++ "x", "/?other=" ++ token }) |target| {
        const reply = try request(a, port, "GET", target, null);
        try testing.expectEqual(@as(u16, 403), reply.status);
        try testing.expectEqualStrings("text/plain", reply.header("Content-Type").?);
        try testing.expectEqualStrings("Invalid session", reply.body);
    }

    // With it: the page, byte for byte what `generateCuratorPage` makes.
    const reply = try request(a, port, "GET", "/?session=" ++ token, null);
    try testing.expectEqual(@as(u16, 200), reply.status);
    try testing.expectEqualStrings("text/html; charset=utf-8", reply.header("Content-Type").?);
    try testing.expectEqualStrings("no-store", reply.header("Cache-Control").?);
    const expected = try page.render(a, .{
        .queries = &.{ "react hooks", "next.js caching" },
        .session_token = token,
        .timeout = 20,
        .available = everythingAvailable(),
        .default_provider = "brave",
        .search_provider = "auto",
        .summary_models = &.{},
        .default_summary_model = null,
    });
    try testing.expectEqualStrings(expected, reply.body);
    // The page reached the browser: the watchdog's "browser connected" is true.
    try testing.expect(fx.server.connectionState().browser_connected);

    // Anything else is `Not found`, whatever the method.
    for ([_][2][]const u8{ .{ "GET", "/nope" }, .{ "POST", "/" }, .{ "GET", "/search" }, .{ "GET", "/submit" }, .{ "PUT", "/search" }, .{ "DELETE", "/" } }) |case| {
        const missing = try request(a, port, case[0], case[1], null);
        try testing.expectEqual(@as(u16, 404), missing.status);
        try testing.expectEqualStrings("Not found", missing.body);
    }
}

// ---------------------------------------------------------------------------
// GET /state and GET /events
// ---------------------------------------------------------------------------

test "P23-C curator server: /state answers the retained results and whether the searches are done" {
    var fx = try Fixture.init(&.{ "one", "two" }, .{}, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    const port = fx.port();

    // The token is checked as a JSON failure here (`curator-server.ts:414-417`).
    try expectFailure(a, try request(a, port, "GET", "/state?session=nope", null), 403, "Invalid session");

    const before = try expectOk(a, try request(a, port, "GET", "/state?session=" ++ token, null));
    try testing.expectEqual(@as(usize, 0), before.object.get("events").?.array.items.len);
    try testing.expect(!before.object.get("done").?.bool);

    try fx.server.pushResult(0, entry_one, null, 0);
    try fx.server.pushError(1, "brave search failed (network): down", "brave", "two", 1);
    // A later result with an index the server holds replaces it in place.
    try fx.server.pushResult(0, entry_two, "one", 0);
    try fx.server.searchesDone();
    const state = try expectOk(a, try request(a, port, "GET", "/state?session=" ++ token, null));
    const events = state.object.get("events").?.array.items;
    try testing.expectEqual(@as(usize, 2), events.len);
    try testing.expect(state.object.get("done").?.bool);
    try testing.expectEqualStrings("result", events[0].object.get("event").?.string);
    const first = events[0].object.get("data").?.object;
    // The query of an event with none is the one the server started with
    // (`queries[queryIndex]`), and the replacement kept the first place.
    try testing.expectEqualStrings("one", first.get("query").?.string);
    try testing.expectEqualStrings("exa", first.get("provider").?.string);
    try testing.expectEqual(@as(i64, 0), first.get("queryIndex").?.integer);
    try testing.expectEqualStrings("search-error", events[1].object.get("event").?.string);
    const second = events[1].object.get("data").?.object;
    try testing.expectEqualStrings("brave search failed (network): down", second.get("error").?.string);
    try testing.expectEqualStrings("brave", second.get("provider").?.string);
    try testing.expectEqual(@as(i64, 1), second.get("slotIndex").?.integer);
    // The page chooses now.
    try testing.expectEqual(srv.State.result_selection, fx.server.currentState());
}

test "P23-C curator server: /events replays what was retained, streams what follows and ends with the session" {
    var fx = try Fixture.init(&.{"one"}, .{ .keepalive_ms = 150 }, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    const port = fx.port();

    // `GET /events` answers a wrong token as plain text, like `GET /` does
    // (`curator-server.ts:379-383`).
    const refused = try request(a, port, "GET", "/events?session=nope", null);
    try testing.expectEqual(@as(u16, 403), refused.status);
    try testing.expectEqualStrings("text/plain", refused.header("Content-Type").?);
    try testing.expectEqualStrings("Invalid session", refused.body);
    try fx.server.pushResult(0, entry_one, null, 0);

    var stream = try Client.connect(port);
    defer stream.close();
    try stream.send("GET /events?session=" ++ token ++ " HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var seen: std.ArrayList(u8) = .empty;
    try stream.readUntil(a, &seen, "event: result\ndata: ", 3000);
    try testing.expect(std.mem.startsWith(u8, seen.items, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.indexOf(u8, seen.items, "Content-Type: text/event-stream") != null);
    try testing.expect(std.mem.indexOf(u8, seen.items, "Cache-Control: no-cache") != null);
    try testing.expect(std.mem.indexOf(u8, seen.items, "X-Accel-Buffering: no") != null);
    // The data is the entry, the query of the page and the index, on one line.
    try stream.readUntil(a, &seen, "\"queryIndex\":0}\n\n", 3000);
    try testing.expect(std.mem.indexOf(u8, seen.items, "\"domain\":\"react.dev\"") != null);
    try testing.expect(std.mem.indexOf(u8, seen.items, "event: done") == null);

    // A result that arrives while the page is connected follows at once, and
    // so does `done`.
    try fx.server.pushResult(1, entry_two, "two", null);
    try stream.readUntil(a, &seen, "\"queryIndex\":1}\n\n", 3000);
    try fx.server.searchesDone();
    try stream.readUntil(a, &seen, "event: done\ndata: {}\n\n", 3000);
    // Quiet for longer than the keepalive: a comment line keeps it open.
    try stream.readUntil(a, &seen, ":keepalive\n\n", 3000);

    // A second page takes the stream over: the first one is ended.
    var second = try Client.connect(port);
    defer second.close();
    try second.send("GET /events?session=" ++ token ++ " HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var replay: std.ArrayList(u8) = .empty;
    try second.readUntil(a, &replay, "event: done\ndata: {}\n\n", 3000);
    // Replay: the two results, in index order, then `done` (`replaySSE`).
    const r0 = std.mem.indexOf(u8, replay.items, "\"queryIndex\":0}").?;
    const r1 = std.mem.indexOf(u8, replay.items, "\"queryIndex\":1}").?;
    try testing.expect(r0 < r1);
    try testing.expect(try stream.endsWithin(3000));

    // The session ends: the stream ends, and a new one is refused.
    const cancel = try post(a, port, "/cancel", "");
    _ = try expectOk(a, cancel);
    try testing.expect(try second.endsWithin(3000));
    try expectFailure(a, try request(a, port, "GET", "/events?session=" ++ token, null), 409, "No events available");
}

// ---------------------------------------------------------------------------
// The POST routes
// ---------------------------------------------------------------------------

test "P23-C curator server: a POST needs a JSON object that carries the session token" {
    var fx = try Fixture.init(&.{"one"}, .{}, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    const port = fx.port();
    // `parseJSONBody` (`curator-server.ts:78-101`), `validateToken` (`:265-275`).
    const cases = [_]struct { body: []const u8, status: u16, message: []const u8 }{
        .{ .body = "{\"token\":\"nope\"}", .status = 403, .message = "Invalid session" },
        .{ .body = "{}", .status = 403, .message = "Invalid session" },
        .{ .body = "{\"token\":5}", .status = 403, .message = "Invalid session" },
        .{ .body = "[1]", .status = 400, .message = "Invalid body" },
        .{ .body = "\"text\"", .status = 400, .message = "Invalid body" },
        .{ .body = "5", .status = 400, .message = "Invalid body" },
        // The package never answers `null` (a falsy body returns before it
        // validates); the answer here is the same as for the other bodies.
        .{ .body = "null", .status = 400, .message = "Invalid body" },
    };
    for ([_][]const u8{ "/heartbeat", "/provider", "/search", "/summarize", "/rewrite", "/submit", "/cancel" }) |path| {
        for (cases) |case| {
            try expectFailure(a, try request(a, port, "POST", path, case.body), case.status, case.message);
        }
        const broken = try request(a, port, "POST", path, "{\"token\":");
        try testing.expectEqual(@as(u16, 400), broken.status);
        const value = try broken.json(a);
        try testing.expect(std.mem.startsWith(u8, value.object.get("error").?.string, "Invalid JSON: "));
        const empty = try request(a, port, "POST", path, null);
        try testing.expectEqual(@as(u16, 400), empty.status);
    }
    // Nothing above reached a callback.
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("submits"));
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("cancels"));
    try testing.expectEqual(srv.State.searching, fx.server.currentState());
}

test "P23-C curator server: a body over 64 KiB is refused with 413" {
    var fx = try Fixture.init(&.{"one"}, .{}, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    const big = try a.alloc(u8, srv.max_body_size + 1);
    @memset(big, 'x');
    // The 413 of `parseBodyOrSend` (`:107-109`); in Node the request is
    // destroyed first, here the answer arrives.
    const reply = try request(a, fx.port(), "POST", "/search", big);
    try expectFailure(a, reply, 413, "Request body too large");
    // A body at the limit is read (and is not JSON).
    const edge = try a.alloc(u8, srv.max_body_size);
    @memset(edge, ' ');
    const accepted = try request(a, fx.port(), "POST", "/search", edge);
    try testing.expectEqual(@as(u16, 400), accepted.status);
}

test "P23-C curator server: /heartbeat reports the page's idle time and ends the session when it ran out" {
    var fx = try Fixture.init(&.{"one"}, .{}, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    const port = fx.port();
    try testing.expect(!fx.server.connectionState().browser_connected);
    _ = try expectOk(a, try post(a, port, "/heartbeat", "\"idleMs\":0,\"timeoutSec\":20"));
    try testing.expect(fx.server.connectionState().browser_connected);

    // Still searching: an idle page is not timed out (`state === "RESULT_SELECTION"`).
    _ = try expectOk(a, try post(a, port, "/heartbeat", "\"idleMs\":99999,\"timeoutSec\":5"));
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("cancels"));
    try fx.server.searchesDone();
    // Idle for less than the page's timeout: fine.
    _ = try expectOk(a, try post(a, port, "/heartbeat", "\"idleMs\":4000,\"timeoutSec\":5"));
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("cancels"));
    // Values the package ignores: a negative idle time, a zero timeout.
    _ = try expectOk(a, try post(a, port, "/heartbeat", "\"idleMs\":-1,\"timeoutSec\":0"));
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("cancels"));
    // Idle for the whole timeout: the answer is sent, then `onCancel("timeout")`.
    _ = try expectOk(a, try post(a, port, "/heartbeat", "\"idleMs\":5000,\"timeoutSec\":5"));
    try fx.recorder.waitFor("cancels", 1);
    try testing.expectEqual(srv.CancelReason.timeout, fx.recorder.last_cancel.?);
    try testing.expectEqual(srv.State.completed, fx.server.currentState());
}

test "P23-C curator server: /provider takes the providers the run can search with, and not serpapi" {
    var available: srv.Availability = .{};
    available.set("brave", true);
    available.set("serpapi", true);
    available.set("all", true);
    var fx = try Fixture.init(&.{}, .{}, available);
    defer fx.deinit();
    const a = fx.a();
    const port = fx.port();
    try expectFailure(a, try post(a, port, "/provider", ""), 400, "Invalid provider");
    try expectFailure(a, try post(a, port, "/provider", "\"provider\":7"), 400, "Invalid provider");
    try expectFailure(a, try post(a, port, "/provider", "\"provider\":\"\""), 400, "Invalid provider");
    try expectFailure(a, try post(a, port, "/provider", "\"provider\":\"exa\""), 400, "Provider unavailable: exa");
    try expectFailure(a, try post(a, port, "/provider", "\"provider\":\"made-up\""), 400, "Provider unavailable: made-up");
    // `isAvailableProvider` has no `serpapi` (`curator-server.ts:277-312`).
    try expectFailure(a, try post(a, port, "/provider", "\"provider\":\"serpapi\""), 400, "Provider unavailable: serpapi");
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("provider_changes"));
    _ = try expectOk(a, try post(a, port, "/provider", "\"provider\":\"brave\""));
    try fx.recorder.waitFor("provider_changes", 1);
    try testing.expectEqualStrings("brave", fx.recorder.last_provider[0..fx.recorder.last_provider_len]);
    _ = try expectOk(a, try post(a, port, "/provider", "\"provider\":\"all\""));
    try fx.recorder.waitFor("provider_changes", 2);
    try testing.expectEqualStrings("all", fx.recorder.last_provider[0..fx.recorder.last_provider_len]);
}

test "P23-C curator server: /search runs the callback and numbers the entries after the first searches" {
    var fx = try Fixture.init(&.{ "one", "two" }, .{}, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    const port = fx.port();
    try expectFailure(a, try post(a, port, "/search", ""), 400, "Invalid query");
    try expectFailure(a, try post(a, port, "/search", "\"query\":\"   \""), 400, "Invalid query");
    try expectFailure(a, try post(a, port, "/search", "\"query\":4"), 400, "Invalid query");
    try expectFailure(a, try post(a, port, "/search", "\"query\":\"x\",\"provider\":\"\""), 400, "Invalid provider");
    try expectFailure(a, try post(a, port, "/search", "\"query\":\"x\",\"provider\":3"), 400, "Invalid provider");
    try expectFailure(a, try post(a, port, "/search", "\"query\":\"x\",\"provider\":\"made-up\""), 400, "Provider unavailable: made-up");
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("add_calls"));

    // One answering provider: `{ ok, ...entries[0], entries }`, the query
    // trimmed, the index the next free one (`nextQueryIndex++`).
    fx.recorder.search_entries = &.{entry_one};
    const reply = try post(a, port, "/search", "\"query\":\"  react hooks  \",\"provider\":\"brave\"");
    const one = try expectOk(a, reply);
    try testing.expectEqual(@as(i64, 2), one.object.get("queryIndex").?.integer);
    try testing.expectEqualStrings("react hooks", one.object.get("query").?.string);
    try testing.expectEqualStrings("brave", one.object.get("provider").?.string);
    try testing.expectEqualStrings("Hooks let you use state.", one.object.get("answer").?.string);
    try testing.expectEqual(@as(usize, 2), one.object.get("results").?.array.items.len);
    try testing.expectEqualStrings("react.dev", one.object.get("results").?.array.items[0].object.get("domain").?.string);
    try testing.expectEqual(@as(usize, 1), one.object.get("entries").?.array.items.len);
    try testing.expectEqualStrings("react hooks", fx.recorder.last_query[0..fx.recorder.last_query_len]);
    try testing.expect(fx.recorder.last_requested_set);
    try testing.expectEqualStrings("brave", fx.recorder.last_requested[0..fx.recorder.last_requested_len]);
    try testing.expectEqual(@as(usize, 1), fx.recorder.count("added"));
    try testing.expectEqual(@as(usize, 2), fx.recorder.count("added_first_index"));

    // `provider: "all"`: several entries, one index each, in answer order.
    fx.recorder.search_entries = &.{ entry_one, entry_failed, entry_two };
    const many = try expectOk(a, try post(a, port, "/search", "\"query\":\"next.js\""));
    try testing.expect(!fx.recorder.last_requested_set);
    const entries = many.object.get("entries").?.array.items;
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expectEqual(@as(i64, 3), entries[0].object.get("queryIndex").?.integer);
    try testing.expectEqual(@as(i64, 4), entries[1].object.get("queryIndex").?.integer);
    try testing.expectEqual(@as(i64, 5), entries[2].object.get("queryIndex").?.integer);
    try testing.expectEqualStrings("serper search failed (credential): no key", entries[1].object.get("error").?.string);
    try testing.expectEqual(@as(i64, 3), many.object.get("queryIndex").?.integer);

    // A callback that throws, and one that answers nothing, are `ok: true`
    // with an error entry (`:498-510`), under the page's provider.
    fx.recorder.search_failure = "Curator session is no longer active.";
    const failed = try expectOk(a, try post(a, port, "/search", "\"query\":\"x\",\"provider\":\"exa\""));
    try testing.expectEqual(@as(i64, 6), failed.object.get("queryIndex").?.integer);
    try testing.expectEqualStrings("Curator session is no longer active.", failed.object.get("error").?.string);
    try testing.expectEqualStrings("exa", failed.object.get("provider").?.string);
    try testing.expectEqual(@as(usize, 0), failed.object.get("results").?.array.items.len);
    try testing.expectEqual(@as(usize, 1), failed.object.get("entries").?.array.items.len);
    fx.recorder.search_failure = null;
    fx.recorder.search_entries = &.{};
    const none = try expectOk(a, try post(a, port, "/search", "\"query\":\"x\""));
    try testing.expectEqualStrings("Search returned no provider results", none.object.get("error").?.string);
    try testing.expectEqualStrings("brave", none.object.get("provider").?.string);
    try testing.expectEqual(@as(i64, 7), none.object.get("queryIndex").?.integer);

    // The page may now choose any index it was given, and nothing past them.
    _ = try expectOk(a, try post(a, port, "/submit", "\"selected\":[0,7]"));
}

test "P23-C curator server: /search leaves room for the first searches still streaming" {
    // `initialResultIndexCapacity`: a search the page adds while the first ones
    // are still running does not take an index they will need.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var recorder: Recorder = .{};
    recorder.search_entries = &.{entry_one};
    const server = try srv.start(testing.allocator, .{
        .queries = &.{ "one", "two" },
        .initial_result_index_capacity = 68,
        .session_token = token,
        .timeout = 20,
        .available = everythingAvailable(),
        .default_provider = "brave",
        .search_provider = "auto",
    }, recorder.callbacks());
    defer {
        server.close();
        while (!server.destroyWhenIdle()) iog.sleepNs(5 * std.time.ns_per_ms) catch {};
    }
    const reply = try post(a, server.port(), "/search", "\"query\":\"late\"");
    const value = try expectOk(a, reply);
    try testing.expectEqual(@as(i64, 68), value.object.get("queryIndex").?.integer);
}

test "P23-C curator server: /summarize hands the selection to the callback and answers its summary" {
    var fx = try Fixture.init(&.{ "one", "two" }, .{}, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    const port = fx.port();
    try expectFailure(a, try post(a, port, "/summarize", ""), 400, "Invalid selection");
    try expectFailure(a, try post(a, port, "/summarize", "\"selected\":[]"), 400, "Invalid selection");
    try expectFailure(a, try post(a, port, "/summarize", "\"selected\":\"0\""), 400, "Invalid selection");
    try expectFailure(a, try post(a, port, "/summarize", "\"selected\":[0.5]"), 400, "Invalid selection");
    try expectFailure(a, try post(a, port, "/summarize", "\"selected\":[-1]"), 400, "Invalid selection");
    try expectFailure(a, try post(a, port, "/summarize", "\"selected\":[\"0\"]"), 400, "Invalid selection");
    // An index the server never issued.
    try expectFailure(a, try post(a, port, "/summarize", "\"selected\":[2]"), 400, "Invalid selection");
    try expectFailure(a, try post(a, port, "/summarize", "\"selected\":[0],\"model\":3"), 400, "Invalid model");
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("summarize_calls"));

    // Duplicates collapse; a blank model and blank feedback are not passed.
    const ok = try expectOk(a, try post(a, port, "/summarize", "\"selected\":[1,0,1],\"model\":\"  \",\"feedback\":\"   \""));
    try testing.expectEqualStrings("summary of 2 results", ok.object.get("summary").?.string);
    const meta = ok.object.get("meta").?.object;
    try testing.expect(meta.get("model").? == .null);
    try testing.expect(meta.get("fallbackUsed").?.bool);
    try testing.expectEqualStrings("deterministic-fallback", meta.get("phase").?.string);
    try testing.expectEqualStrings("test", meta.get("fallbackReason").?.string);
    try testing.expect(!meta.get("edited").?.bool);
    try testing.expect(!fx.recorder.last_model_set);
    try testing.expect(!fx.recorder.last_feedback_set);
    _ = try expectOk(a, try post(a, port, "/summarize", "\"selected\":[0],\"model\":\" anthropic/claude-haiku-4-5 \",\"feedback\":\"shorter\""));
    try testing.expect(fx.recorder.last_model_set);
    try testing.expectEqualStrings("anthropic/claude-haiku-4-5", fx.recorder.last_model[0..fx.recorder.last_model_len]);
    try testing.expect(fx.recorder.last_feedback_set);

    // A callback that fails is a 500 with its message.
    fx.recorder.summary_failure = "Summary generation context unavailable";
    try expectFailure(a, try post(a, port, "/summarize", "\"selected\":[0]"), 500, "Summary generation context unavailable");
    fx.recorder.summary_failure = null;

    // A finished session answers 409 (`:518-521`).
    _ = try expectOk(a, try post(a, port, "/cancel", ""));
    try expectFailure(a, try post(a, port, "/summarize", "\"selected\":[0]"), 409, "Session closed");
}

test "P23-C curator server: a summary that is still running when the session ends is superseded" {
    var fx = try Fixture.init(&.{"one"}, .{}, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    const port = fx.port();
    fx.recorder.summarize_delay_ms = 400;
    const Worker = struct {
        fn run(p: u16, out: *?Reply, alloc: Allocator) void {
            out.* = post(alloc, p, "/summarize", "\"selected\":[0]") catch null;
        }
    };
    var slow: ?Reply = null;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ port, &slow, a });
    try fx.recorder.waitFor("summarize_calls", 1);
    // The page cancels while the summary is being made: `abortInFlightSummarize`
    // and a reply that is `Summarize request superseded` (`:555-558`).
    _ = try expectOk(a, try post(a, port, "/cancel", ""));
    thread.join();
    try expectFailure(a, slow.?, 409, "Summarize request superseded");
}

test "P23-C curator server: /rewrite answers the callback's query" {
    var fx = try Fixture.init(&.{"one"}, .{}, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    const port = fx.port();
    try expectFailure(a, try post(a, port, "/rewrite", ""), 400, "Invalid query");
    try expectFailure(a, try post(a, port, "/rewrite", "\"query\":\"  \""), 400, "Invalid query");
    const ok = try expectOk(a, try post(a, port, "/rewrite", "\"query\":\" react hooks \""));
    try testing.expectEqualStrings("react hooks 2026", ok.object.get("query").?.string);
    fx.recorder.rewrite_failure = "No API key available";
    try expectFailure(a, try post(a, port, "/rewrite", "\"query\":\"x\""), 500, "No API key available");
    _ = try expectOk(a, try post(a, port, "/cancel", ""));
    try expectFailure(a, try post(a, port, "/rewrite", "\"query\":\"x\""), 409, "Session closed");
}

test "P23-C curator server: /submit validates, ends the session once and tells the caller what was chosen" {
    var fx = try Fixture.init(&.{ "one", "two" }, .{}, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    const port = fx.port();
    try expectFailure(a, try post(a, port, "/submit", ""), 400, "Invalid selection");
    try expectFailure(a, try post(a, port, "/submit", "\"selected\":[5]"), 400, "Invalid selection");
    try expectFailure(a, try post(a, port, "/submit", "\"selected\":[0],\"summary\":7"), 400, "Invalid summary");
    try expectFailure(a, try post(a, port, "/submit", "\"selected\":[0],\"summary\":null"), 400, "Invalid summary");
    // `normalizeSummaryMeta` (`:149-191`).
    const bad_meta = [_][]const u8{
        "null",
        "5",
        "{}",
        "{\"model\":3,\"durationMs\":1,\"tokenEstimate\":1,\"fallbackUsed\":false}",
        "{\"model\":null,\"durationMs\":-1,\"tokenEstimate\":1,\"fallbackUsed\":false}",
        "{\"model\":null,\"durationMs\":1,\"tokenEstimate\":\"1\",\"fallbackUsed\":false}",
        "{\"model\":null,\"durationMs\":1,\"tokenEstimate\":1,\"fallbackUsed\":\"no\"}",
        "{\"model\":null,\"durationMs\":1,\"tokenEstimate\":1,\"fallbackUsed\":false,\"fallbackReason\":4}",
        "{\"model\":null,\"durationMs\":1,\"tokenEstimate\":1,\"fallbackUsed\":false,\"phase\":\"other\"}",
        "{\"model\":null,\"durationMs\":1,\"tokenEstimate\":1,\"fallbackUsed\":false,\"phase\":\"deterministic-fallback\"}",
        "{\"model\":null,\"durationMs\":1,\"tokenEstimate\":1,\"fallbackUsed\":true,\"phase\":\"summary-model\"}",
        "{\"model\":null,\"durationMs\":1,\"tokenEstimate\":1,\"fallbackUsed\":false,\"edited\":\"yes\"}",
    };
    for (bad_meta) |meta| {
        const fields = try std.fmt.allocPrint(a, "\"selected\":[0],\"summaryMeta\":{s}", .{meta});
        try expectFailure(a, try post(a, port, "/submit", fields), 400, "Invalid summaryMeta");
    }
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("submits"));
    try testing.expectEqual(srv.State.searching, fx.server.currentState());

    // The good one: the page may submit before the searches are done.
    _ = try expectOk(a, try post(a, port, "/submit",
        "\"selected\":[1,0,1],\"summary\":\"  the summary  \",\"rawResults\":false,\"autoApproveRemainingSearches\":true," ++
            "\"summaryMeta\":{\"model\":\"a/b\",\"durationMs\":12,\"tokenEstimate\":3,\"fallbackUsed\":false,\"phase\":\"summary-model\",\"edited\":true}"));
    try fx.recorder.waitFor("submits", 1);
    try testing.expectEqual(@as(usize, 2), fx.recorder.last_selected_len);
    try testing.expectEqual(@as(usize, 1), fx.recorder.last_selected[0]);
    try testing.expectEqual(@as(usize, 0), fx.recorder.last_selected[1]);
    try testing.expect(fx.recorder.last_summary_set);
    try testing.expectEqualStrings("the summary", fx.recorder.last_summary[0..fx.recorder.last_summary_len]);
    try testing.expect(!fx.recorder.last_raw);
    try testing.expect(fx.recorder.last_auto);
    try testing.expectEqual(@as(?bool, true), fx.recorder.last_meta_edited);
    try testing.expectEqual(srv.State.completed, fx.server.currentState());

    // Once. The session is over: a second submit and the actions that need a
    // live session are refused (`:639-646`).
    try expectFailure(a, try post(a, port, "/submit", "\"selected\":[0]"), 409, "Cannot submit in current state");
    try expectFailure(a, try post(a, port, "/search", "\"query\":\"x\""), 409, "Session closed");
    try testing.expectEqual(@as(usize, 1), fx.recorder.count("submits"));
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("cancels"));
}

test "P23-C curator server: /submit with no selection and raw results" {
    var fx = try Fixture.init(&.{"one"}, .{}, everythingAvailable());
    defer fx.deinit();
    const a = fx.a();
    _ = try expectOk(a, try post(a, fx.port(), "/submit", "\"selected\":[],\"rawResults\":true,\"summary\":\"   \""));
    try fx.recorder.waitFor("submits", 1);
    try testing.expectEqual(@as(usize, 0), fx.recorder.last_selected_len);
    try testing.expect(fx.recorder.last_raw);
    // A blank summary is no summary.
    try testing.expect(!fx.recorder.last_summary_set);
    try testing.expect(!fx.recorder.last_auto);
}

test "P23-C curator server: /cancel ends the session once, with the page's reason" {
    {
        var fx = try Fixture.init(&.{"one"}, .{}, everythingAvailable());
        defer fx.deinit();
        const a = fx.a();
        _ = try expectOk(a, try post(a, fx.port(), "/cancel", "\"reason\":\"user\""));
        try fx.recorder.waitFor("cancels", 1);
        try testing.expectEqual(srv.CancelReason.user, fx.recorder.last_cancel.?);
        // The second cancel is `{ ok: true }` and tells nobody (`:664-667`).
        _ = try expectOk(a, try post(a, fx.port(), "/cancel", "\"reason\":\"timeout\""));
        try iog.sleepNs(50 * std.time.ns_per_ms);
        try testing.expectEqual(@as(usize, 1), fx.recorder.count("cancels"));
    }
    {
        var fx = try Fixture.init(&.{"one"}, .{}, everythingAvailable());
        defer fx.deinit();
        const a = fx.a();
        _ = try expectOk(a, try post(a, fx.port(), "/cancel", "\"reason\":\"timeout\""));
        try fx.recorder.waitFor("cancels", 1);
        try testing.expectEqual(srv.CancelReason.timeout, fx.recorder.last_cancel.?);
    }
    {
        // Any other reason is the user's.
        var fx = try Fixture.init(&.{"one"}, .{}, everythingAvailable());
        defer fx.deinit();
        const a = fx.a();
        _ = try expectOk(a, try post(a, fx.port(), "/cancel", "\"reason\":\"because\""));
        try fx.recorder.waitFor("cancels", 1);
        try testing.expectEqual(srv.CancelReason.user, fx.recorder.last_cancel.?);
    }
}

// ---------------------------------------------------------------------------
// The watchdog and close
// ---------------------------------------------------------------------------

test "P23-C curator server: a page that stops sending heartbeats ends the session" {
    // The package waits 30 s (`STALE_THRESHOLD_MS`); the test shortens it.
    const timing: srv.Timing = .{ .stale_threshold_ms = 250, .watchdog_interval_ms = 40 };
    {
        // Still searching: `stale`.
        var fx = try Fixture.init(&.{"one"}, timing, everythingAvailable());
        defer fx.deinit();
        const a = fx.a();
        _ = try request(a, fx.port(), "GET", "/?session=" ++ token, null);
        try fx.recorder.waitFor("cancels", 1);
        try testing.expectEqual(srv.CancelReason.stale, fx.recorder.last_cancel.?);
        try testing.expectEqual(srv.State.completed, fx.server.currentState());
    }
    {
        // Choosing: `timeout`.
        var fx = try Fixture.init(&.{"one"}, timing, everythingAvailable());
        defer fx.deinit();
        const a = fx.a();
        _ = try request(a, fx.port(), "GET", "/?session=" ++ token, null);
        try fx.server.searchesDone();
        try fx.recorder.waitFor("cancels", 1);
        try testing.expectEqual(srv.CancelReason.timeout, fx.recorder.last_cancel.?);
    }
    {
        // A page that keeps sending them is left alone.
        var fx = try Fixture.init(&.{"one"}, timing, everythingAvailable());
        defer fx.deinit();
        const a = fx.a();
        var round: usize = 0;
        while (round < 12) : (round += 1) {
            _ = try expectOk(a, try post(a, fx.port(), "/heartbeat", "\"idleMs\":0,\"timeoutSec\":20"));
            try iog.sleepNs(50 * std.time.ns_per_ms);
        }
        try testing.expectEqual(@as(usize, 0), fx.recorder.count("cancels"));
    }
}

test "P23-C curator server: a page that never opened is waited for, then the session times out" {
    // `Math.max(5000, getEffectiveTimeoutMs())` (`:703`), with the 5 s floor
    // shortened for the test and a page timeout of one second (the effective
    // timeout is never below `Math.max(1000, ...)`).
    var fx = try Fixture.initTimeout(&.{"one"}, .{ .watchdog_interval_ms = 40, .no_browser_min_ms = 120 }, everythingAvailable(), 1);
    defer fx.deinit();
    // Searching, nobody connected: nothing happens however long it takes.
    try iog.sleepNs(300 * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("cancels"));
    try fx.server.searchesDone();
    // Choosing with nobody there: not before the wait is over...
    try iog.sleepNs(500 * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 0), fx.recorder.count("cancels"));
    // ...and `timeout` after it.
    try fx.recorder.waitFor("cancels", 1);
    try testing.expectEqual(srv.CancelReason.timeout, fx.recorder.last_cancel.?);
}

test "P23-C curator server: close reports stale only for a session that was still open" {
    {
        var fx = try Fixture.init(&.{"one"}, .{}, everythingAvailable());
        defer fx.deinit();
        fx.server.close();
        try fx.recorder.waitFor("cancels", 1);
        try testing.expectEqual(srv.CancelReason.stale, fx.recorder.last_cancel.?);
        // Closed twice: nothing more.
        fx.server.close();
        try testing.expectEqual(@as(usize, 1), fx.recorder.count("cancels"));
    }
    {
        var fx = try Fixture.init(&.{"one"}, .{}, everythingAvailable());
        defer fx.deinit();
        const a = fx.a();
        _ = try expectOk(a, try post(a, fx.port(), "/submit", "\"selected\":[]"));
        try fx.recorder.waitFor("submits", 1);
        fx.server.close();
        try testing.expectEqual(@as(usize, 0), fx.recorder.count("cancels"));
    }
}
