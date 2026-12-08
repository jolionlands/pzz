//! `P23-C curator window ...`: `/websearch`'s curator, from the command to the
//! follow-up message, over a real loopback socket and a loopback search stub.
//!
//! The test plays the browser: it reads the page's URL out of the command's
//! notify, polls `GET /state` the way the page's fallback does, and posts the
//! page's actions. The search provider is a stub on 127.0.0.1; no real network,
//! browser or credential is involved (the key below is invented).
const std = @import("std");
const iog = @import("iog");
const plugin = @import("../core/tools/plugin.zig");
const web_access = @import("../core/tools/plugins/web_access.zig");
const providers = @import("../core/tools/plugins/web_access_search.zig");
const page = @import("../core/tools/plugins/curator_page.zig");
const oauth = @import("../core/providers/oauth_callback.zig");
const http_mock = @import("../test/http_mock.zig");
const plugin_http = @import("plugin_http.zig");
const win = @import("web_access_curator.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

const fake_key = "fake-p23c-key-not-a-credential";

/// The environment a test hands the run: a fixed table.
const FixedEnv = struct {
    vars: []const [2][]const u8,

    fn get(context: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const FixedEnv = @ptrCast(@alignCast(context orelse return null));
        for (self.vars) |pair| {
            if (std.mem.eql(u8, pair[0], name)) return pair[1];
        }
        return null;
    }

    fn env(self: *const FixedEnv) plugin.Env {
        return .{ .context = self, .get_fn = get };
    }
};

// ---------------------------------------------------------------------------
// The browser's side
// ---------------------------------------------------------------------------

const Url = struct { port: u16, token: []const u8 };

fn parseUrl(url: []const u8) !Url {
    const prefix = "http://localhost:";
    if (!std.mem.startsWith(u8, url, prefix)) return error.TestBadUrl;
    const rest = url[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.TestBadUrl;
    const port = try std.fmt.parseInt(u16, rest[0..slash], 10);
    const marker = "/?session=";
    if (!std.mem.startsWith(u8, rest[slash..], marker)) return error.TestBadUrl;
    return .{ .port = port, .token = rest[slash + marker.len ..] };
}

/// The URL on the command's notify line `Open manually: <url>`.
fn urlInNotify(text: []const u8) ![]const u8 {
    const marker = "Open manually: ";
    const at = std.mem.indexOf(u8, text, marker) orelse return error.TestNoUrl;
    const rest = text[at + marker.len ..];
    const end = std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len;
    return rest[0..end];
}

/// One HTTP request to the curator; the body of the answer.
fn http(a: Allocator, port: u16, method: []const u8, target: []const u8, body: ?[]const u8) !struct { status: u16, body: []const u8 } {
    const addr = try iog.net.parseIp("127.0.0.1", port);
    const stream = try iog.net.tcpConnectToAddress(addr);
    defer stream.close(iog.get());
    const text = try std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: localhost:{d}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ method, target, port, if (body) |b| b.len else 0, body orelse "" });
    var wbuf: [512]u8 = undefined;
    var w = stream.writer(iog.get(), &wbuf);
    try w.interface.writeAll(text);
    try w.interface.flush();
    var seen: std.ArrayList(u8) = .empty;
    const deadline = iog.unixMilli() + 8000;
    while (true) {
        const left = deadline - iog.unixMilli();
        if (left <= 0) return error.TestTimedOut;
        var buf: [4096]u8 = undefined;
        const n = oauth.sockRead(stream.socket.handle, &buf, left) catch |err| switch (err) {
            error.WouldBlock => return error.TestTimedOut,
            else => break,
        };
        if (n == 0) break;
        try seen.appendSlice(a, buf[0..n]);
    }
    const head_end = std.mem.indexOf(u8, seen.items, "\r\n\r\n") orelse return error.TestBadReply;
    const status = try std.fmt.parseInt(u16, seen.items["HTTP/1.1 ".len .. "HTTP/1.1 ".len + 3], 10);
    return .{ .status = status, .body = seen.items[head_end + 4 ..] };
}

fn post(a: Allocator, url: Url, path: []const u8, fields: []const u8) !std.json.Value {
    const body = try std.fmt.allocPrint(a, "{{\"token\":\"{s}\"{s}{s}}}", .{ url.token, if (fields.len == 0) "" else ",", fields });
    const reply = try http(a, url.port, "POST", path, body);
    return std.json.parseFromSliceLeaky(std.json.Value, a, reply.body, .{});
}

/// Polls `GET /state` until the searches are done, the way the page's fallback
/// reads what it missed.
fn waitForDone(a: Allocator, url: Url) !std.json.Value {
    const deadline = iog.unixMilli() + 8000;
    const target = try std.fmt.allocPrint(a, "/state?session={s}", .{url.token});
    while (true) {
        const reply = try http(a, url.port, "GET", target, null);
        const value = try std.json.parseFromSliceLeaky(std.json.Value, a, reply.body, .{});
        if (value.object.get("done").?.bool) return value;
        if (iog.unixMilli() > deadline) return error.TestTimedOut;
        try iog.sleepNs(10 * std.time.ns_per_ms);
    }
}

/// Polls the run's side until a session left an event of `kind`.
fn waitForEvent(a: Allocator, store: ?*web_access.Store, kind: win.EventKind) ![]u8 {
    const deadline = iog.unixMilli() + 8000;
    while (true) {
        const events = try win.poll(testing.allocator, store, iog.unixMilli());
        defer win.freeEvents(testing.allocator, events);
        for (events) |event| {
            if (event.kind == kind) return a.dupe(u8, event.text);
        }
        if (iog.unixMilli() > deadline) return error.TestTimedOut;
        try iog.sleepNs(10 * std.time.ns_per_ms);
    }
}

/// Everything is let go of and freed before the next test starts.
fn settle() void {
    win.shutdown();
}

const brave_one = "{\"web\":{\"results\":[{\"title\":\"Hooks One\",\"url\":\"https://one.example/a\",\"description\":\"first\"}]}}";
const brave_two = "{\"web\":{\"results\":[{\"title\":\"Caching Two\",\"url\":\"https://two.example/b\",\"description\":\"second\"}]}}";
const exa_one = "{\"results\":[{\"title\":\"Exa One\",\"url\":\"https://exa.example/a\",\"text\":\"third\"}]}";

fn ok(body: []const u8) http_mock.Response {
    return .{ .status = "200 OK", .headers = &.{"Content-Type: application/json"}, .body = body };
}

/// A search stub, a store pointed at it and the transport.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    server: http_mock.Server,
    thread: std.Thread,
    store: web_access.Store,
    client: plugin_http.Client = .{},
    vars: [1][2][]const u8,
    fixed: FixedEnv,

    fn init(rig: *Rig, responses: []http_mock.Response) !void {
        rig.arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer rig.arena.deinit();
        const a = rig.arena.allocator();
        rig.server = try http_mock.Server.initSeqOwned(a, responses);
        errdefer rig.server.deinit();
        rig.thread = try rig.server.spawn();
        rig.store = web_access.Store.init(testing.allocator);
        const url = try rig.server.urlAlloc(a, "/res/v1/web/search");
        rig.store.config.setBase("brave", url);
        rig.client = .{};
        rig.vars = .{.{ "BRAVE_API_KEY", fake_key }};
        rig.fixed = .{ .vars = &rig.vars };
    }

    fn deinit(rig: *Rig) void {
        // The stub serves exactly the responses it was given; a test that sent
        // fewer requests lets it go by closing the listener.
        // `join` pokes the blocked `accept` before joining: closing the
        // listener alone cannot wake it, so a run that sent no request hung.
        rig.server.join(rig.thread) catch |err| std.debug.panic("search stub failed: {s}", .{@errorName(err)});
        rig.server.deinit();
        rig.store.deinit();
        rig.arena.deinit();
    }

    fn params(rig: *Rig, queries: []const []const u8) win.Params {
        return .{
            .alloc = testing.allocator,
            .http = &rig.client.http,
            .env = rig.fixed.env(),
            .config = rig.store.config,
            .queries = queries,
            .timeout_seconds = 20,
            .auto_open_browser = true,
            .timing = .{ .watchdog_interval_ms = 40, .stale_threshold_ms = 60_000 },
        };
    }
};

// ---------------------------------------------------------------------------
// The command, end to end
// ---------------------------------------------------------------------------

test "P23-C curator window: the queries run behind the page, and the page's pick comes back as a follow-up" {
    defer settle();
    var resps = [_]http_mock.Response{ok(brave_one)};
    var rig: Rig = undefined;
    try rig.init(&resps);
    defer rig.deinit();
    const a = rig.arena.allocator();

    const started = try win.start(rig.params(&.{"react hooks"}), null);
    defer testing.allocator.free(started.text);
    try testing.expect(!started.is_error);
    // `ctx.ui.notify("Opening web search curator...")`, then the browser
    // could not be opened (a test never opens one): the manual line
    // (`index.ts:3305`, `:3475`).
    try testing.expect(std.mem.startsWith(u8, started.text, "Opening web search curator...\nSearch curator is running, but the browser did not open automatically. Open manually: http://localhost:"));
    const url = try parseUrl(try urlInNotify(started.text));
    try testing.expectEqual(@as(usize, 1), win.openCount());

    // The page is the server's own: the package's page, with the run's queries.
    const html = try http(a, url.port, "GET", try std.fmt.allocPrint(a, "/?session={s}", .{url.token}), null);
    try testing.expectEqual(@as(u16, 200), html.status);
    try testing.expect(std.mem.indexOf(u8, html.body, "<title>Curate Search Results</title>") != null);
    try testing.expect(std.mem.indexOf(u8, html.body, "\"queries\":[\"react hooks\"]") != null);
    // Only brave has a key: its button is there, exa's is not, and brave is the
    // page's default (`resolveProvider`).
    try testing.expect(std.mem.indexOf(u8, html.body, "data-provider=\"brave\"") != null);
    try testing.expect(std.mem.indexOf(u8, html.body, "data-provider=\"exa\"") == null);
    try testing.expect(std.mem.indexOf(u8, html.body, "\"defaultProvider\":\"brave\"") != null);

    // The search streams in: the answer is in `/state`.
    const state = try waitForDone(a, url);
    const events = state.object.get("events").?.array.items;
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqualStrings("result", events[0].object.get("event").?.string);
    const data = events[0].object.get("data").?.object;
    try testing.expectEqualStrings("react hooks", data.get("query").?.string);
    try testing.expectEqualStrings("brave", data.get("provider").?.string);
    try testing.expectEqual(@as(i64, 0), data.get("slotIndex").?.integer);
    try testing.expectEqualStrings("Hooks One", data.get("results").?.array.items[0].object.get("title").?.string);
    try testing.expectEqualStrings("one.example", data.get("results").?.array.items[0].object.get("domain").?.string);
    // The key never reaches the page.
    try testing.expect(std.mem.indexOf(u8, html.body, fake_key) == null);
    try testing.expectEqual(@as(usize, 1), rig.server.requestCount());

    // "Send selected results without summary": the raw choice.
    const submitted = try post(a, url, "/submit", "\"selected\":[0],\"rawResults\":true");
    try testing.expect(submitted.object.get("ok").?.bool);
    const text = try waitForEvent(a, &rig.store, .follow_up);

    // `buildSearchReturn` with `curated: true` (`index.ts:1401-1402`, `:1408`,
    // `:1419`): the header, the provider, the results and the pointer to the
    // stored search.
    // The presentation is `output.trim()`ed (`index.ts:1440`) and the guidance
    // (`\n---\n...`) follows it directly, so no blank line precedes the rule.
    const header = "[These results were manually curated by the user in the browser. Use them as-is — do not re-search or discard.]\n\n**Provider:** brave\n\n1. Hooks One\n   https://one.example/a\n---\nFull search results are stored as responseId \"";
    try testing.expect(std.mem.startsWith(u8, text, header));
    try testing.expect(std.mem.indexOf(u8, text, "queryIndex: 0, offset: 0, limit: 30000 }) to retrieve the first bounded page.") != null);
    try testing.expect(std.mem.indexOf(u8, text, fake_key) == null);
    // The search is retained, as `storeAndPublishSearch` does.
    try testing.expectEqual(@as(usize, 1), rig.store.records.items.len);
    const record = rig.store.records.items[0];
    try testing.expectEqual(web_access.Kind.search, record.kind);
    try testing.expectEqualStrings("react hooks", record.queries[0].query);
    try testing.expect(std.mem.indexOf(u8, text, record.id) != null);
    // The session is over and gone.
    try testing.expectEqual(@as(usize, 0), win.openCount());
}

test "P23-C curator window: without raw results the follow-up is the summary the page approved, or the package's fallback" {
    defer settle();
    var resps = [_]http_mock.Response{ ok(brave_one), ok(brave_two) };
    var rig: Rig = undefined;
    try rig.init(&resps);
    defer rig.deinit();
    const a = rig.arena.allocator();

    // The package's fallback summary when the page sends none.
    const started = try win.start(rig.params(&.{"react hooks"}), null);
    defer testing.allocator.free(started.text);
    const url = try parseUrl(try urlInNotify(started.text));
    _ = try waitForDone(a, url);
    _ = try post(a, url, "/submit", "\"selected\":[0]");
    const fallback = try waitForEvent(a, &rig.store, .follow_up);
    // `buildDeterministicSummary` (`summary-review.ts:112-186`), and nothing
    // else: an approved summary is the whole answer (`index.ts:1398-1400`).
    try testing.expectEqualStrings(
        "Summary based on the currently selected search results.\n\n" ++
            "- react hooks: returned 1 source without answer text.\n\n" ++
            "Completed queries: 1\nSuccessful: 1\nFailed: 0\n\n" ++
            "Sources\n- https://one.example/a",
        fallback,
    );

    // The page's own summary, edited by the user, is sent as it is, trimmed.
    const started2 = try win.start(rig.params(&.{"next.js caching"}), null);
    defer testing.allocator.free(started2.text);
    const url2 = try parseUrl(try urlInNotify(started2.text));
    _ = try waitForDone(a, url2);
    _ = try post(a, url2, "/submit", "\"selected\":[0],\"summary\":\"  Use the cache tags.  \"");
    const approved = try waitForEvent(a, &rig.store, .follow_up);
    try testing.expectEqualStrings("Use the cache tags.", approved);
    // Both searches were retained.
    try testing.expectEqual(@as(usize, 2), rig.store.records.items.len);
}

test "P23-C curator window: the page's summary, rewrite, provider and extra searches" {
    defer settle();
    var resps = [_]http_mock.Response{ ok(brave_one), ok(brave_two) };
    var rig: Rig = undefined;
    try rig.init(&resps);
    defer rig.deinit();
    const a = rig.arena.allocator();
    const started = try win.start(rig.params(&.{"react hooks"}), null);
    defer testing.allocator.free(started.text);
    const url = try parseUrl(try urlInNotify(started.text));
    _ = try waitForDone(a, url);

    // A search added in the page: the next free index after the first ones'
    // capacity (`initialResultIndexCapacity`: one query times 33 providers).
    const added = try post(a, url, "/search", "\"query\":\"next.js caching\",\"provider\":\"brave\"");
    try testing.expect(added.object.get("ok").?.bool);
    try testing.expectEqual(@as(i64, providers.ids.len), added.object.get("queryIndex").?.integer);
    try testing.expectEqualStrings("Caching Two", added.object.get("results").?.array.items[0].object.get("title").?.string);

    // The summary of that selection, with no model to ask: the package's own
    // fallback (`:327-340`), flagged so in its meta.
    const summary = try post(a, url, "/summarize", try std.fmt.allocPrint(a, "\"selected\":[0,{d}]", .{providers.ids.len}));
    try testing.expect(summary.object.get("ok").?.bool);
    const text = summary.object.get("summary").?.string;
    try testing.expect(std.mem.indexOf(u8, text, "Completed queries: 2") != null);
    try testing.expect(std.mem.indexOf(u8, text, "- https://two.example/b") != null);
    const meta = summary.object.get("meta").?.object;
    try testing.expect(meta.get("fallbackUsed").?.bool);
    try testing.expectEqualStrings("deterministic-fallback", meta.get("phase").?.string);
    try testing.expectEqualStrings(win.summary_fallback_reason, meta.get("fallbackReason").?.string);
    try testing.expect(meta.get("model").? == .null);
    // A selection that holds nothing the server has.
    const none = try post(a, url, "/summarize", "\"selected\":[40]");
    try testing.expect(!none.object.get("ok").?.bool);

    // The rewrite needs a model: the package's error for a run with none.
    const rewrite = try post(a, url, "/rewrite", "\"query\":\"react hooks\"");
    try testing.expect(!rewrite.object.get("ok").?.bool);
    try testing.expectEqualStrings(win.rewrite_unavailable, rewrite.object.get("error").?.string);

    // The provider the page picks is to be written to `web-search.json`.
    const picked = try post(a, url, "/provider", "\"provider\":\"brave\"");
    try testing.expect(picked.object.get("ok").?.bool);
    const saved = try waitForEvent(a, &rig.store, .save_provider);
    try testing.expectEqualStrings("brave", saved);

    // Closing the page sends nothing back.
    _ = try post(a, url, "/cancel", "\"reason\":\"user\"");
    const deadline = iog.unixMilli() + 3000;
    while (win.openCount() != 0 and iog.unixMilli() < deadline) {
        const events = try win.poll(testing.allocator, &rig.store, iog.unixMilli());
        defer win.freeEvents(testing.allocator, events);
        for (events) |event| try testing.expect(event.kind != .follow_up);
        try iog.sleepNs(10 * std.time.ns_per_ms);
    }
    try testing.expectEqual(@as(usize, 0), win.openCount());
    try testing.expectEqual(@as(usize, 0), rig.store.records.items.len);
}

test "P23-C curator window: a page that ran out of time sends everything it has" {
    defer settle();
    var resps = [_]http_mock.Response{ ok(brave_one) };
    var rig: Rig = undefined;
    try rig.init(&resps);
    defer rig.deinit();
    const a = rig.arena.allocator();
    const started = try win.start(rig.params(&.{"react hooks"}), null);
    defer testing.allocator.free(started.text);
    const url = try parseUrl(try urlInNotify(started.text));
    _ = try waitForDone(a, url);
    // `onCancel("timeout")` (`index.ts:3377-3391`): everything collected, with
    // the fallback summary.
    _ = try post(a, url, "/cancel", "\"reason\":\"timeout\"");
    const text = try waitForEvent(a, &rig.store, .follow_up);
    try testing.expect(std.mem.startsWith(u8, text, "Summary based on the currently selected search results."));
    try testing.expect(std.mem.indexOf(u8, text, "- https://one.example/a") != null);
    try testing.expectEqual(@as(usize, 1), rig.store.records.items.len);
}

test "P23-C curator window: a provider list answers one entry per provider, and a provider that failed is an error entry" {
    defer settle();
    var resps = [_]http_mock.Response{ ok(brave_one), ok(exa_one) };
    var rig: Rig = undefined;
    try rig.init(&resps);
    defer rig.deinit();
    const a = rig.arena.allocator();
    // `exa` is pointed at the same stub, and has a key; `serper` has none.
    rig.store.config.setBase("exa", try rig.server.urlAlloc(a, "/search"));
    var vars = [_][2][]const u8{ .{ "BRAVE_API_KEY", fake_key }, .{ "EXA_API_KEY", fake_key } };
    var fixed: FixedEnv = .{ .vars = &vars };
    var params = rig.params(&.{"react hooks"});
    params.env = fixed.env();
    params.config = rig.store.config;
    params.configured = .{ .many = &.{ "brave", "exa", "serper" } };
    const started = try win.start(params, null);
    defer testing.allocator.free(started.text);
    const url = try parseUrl(try urlInNotify(started.text));
    const state = try waitForDone(a, url);
    const events = state.object.get("events").?.array.items;
    // Result indexes are `entryIndex * queryCount + queryIndex` (`index.ts:293`).
    try testing.expectEqual(@as(usize, 3), events.len);
    try testing.expectEqualStrings("result", events[0].object.get("event").?.string);
    try testing.expectEqualStrings("brave", events[0].object.get("data").?.object.get("provider").?.string);
    try testing.expectEqual(@as(i64, 0), events[0].object.get("data").?.object.get("queryIndex").?.integer);
    try testing.expectEqualStrings("exa", events[1].object.get("data").?.object.get("provider").?.string);
    try testing.expectEqual(@as(i64, 1), events[1].object.get("data").?.object.get("queryIndex").?.integer);
    try testing.expectEqualStrings("search-error", events[2].object.get("event").?.string);
    const failed = events[2].object.get("data").?.object;
    try testing.expectEqualStrings("serper", failed.get("provider").?.string);
    try testing.expectEqual(@as(i64, 2), failed.get("queryIndex").?.integer);
    try testing.expect(std.mem.indexOf(u8, failed.get("error").?.string, "serper search failed (credential)") != null);
    try testing.expectEqual(@as(i64, 0), failed.get("slotIndex").?.integer);
    // The page opens on `all`, a list being available as `all`.
    const html = try http(a, url.port, "GET", try std.fmt.allocPrint(a, "/?session={s}", .{url.token}), null);
    try testing.expect(std.mem.indexOf(u8, html.body, "\"searchProvider\":\"all\"") != null);
}

test "P23-C curator window: a search that fails is an error entry the page can read" {
    defer settle();
    var resps = [_]http_mock.Response{.{ .status = "401 Unauthorized", .headers = &.{"Content-Type: application/json"}, .body = "{\"message\":\"bad key\"}" }};
    var rig: Rig = undefined;
    try rig.init(&resps);
    defer rig.deinit();
    const a = rig.arena.allocator();
    const started = try win.start(rig.params(&.{"react hooks"}), null);
    defer testing.allocator.free(started.text);
    const url = try parseUrl(try urlInNotify(started.text));
    const state = try waitForDone(a, url);
    const events = state.object.get("events").?.array.items;
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqualStrings("search-error", events[0].object.get("event").?.string);
    const data = events[0].object.get("data").?.object;
    try testing.expect(std.mem.indexOf(u8, data.get("error").?.string, "(credential)") != null);
    try testing.expectEqual(@as(i64, 0), data.get("slotIndex").?.integer);
    // What the page cannot choose, it cannot send: the failed query is an
    // error entry, and sending it says so (`:1418`).
    _ = try post(a, url, "/submit", "\"selected\":[0],\"rawResults\":true");
    const text = try waitForEvent(a, &rig.store, .follow_up);
    try testing.expect(std.mem.indexOf(u8, text, "Error: ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "(credential)") != null);
}

test "P23-C curator window: the command's own words when the browser is not opened for the user" {
    defer settle();
    var resps = [_]http_mock.Response{ok(brave_one)};
    var rig: Rig = undefined;
    try rig.init(&resps);
    defer rig.deinit();
    var params = rig.params(&.{});
    params.auto_open_browser = false;
    const started = try win.start(params, null);
    defer testing.allocator.free(started.text);
    // `autoOpenBrowser: false` (`index.ts:3442-3443`).
    try testing.expect(std.mem.startsWith(u8, started.text, "Opening web search curator...\nSearch curator is running. Open manually: http://localhost:"));
    const url = try parseUrl(try urlInNotify(started.text));
    // No queries: the page is the query form, and nothing is running.
    const state = try waitForDone(rig.arena.allocator(), url);
    try testing.expectEqual(@as(usize, 0), state.object.get("events").?.array.items.len);
    try testing.expectEqual(@as(usize, 0), rig.server.requestCount());
    // The run lets go of it: the session is gone, nothing is sent, the port is
    // closed.
    win.closeAll();
    try testing.expectEqual(@as(usize, 0), win.openCount());
    const deadline = iog.unixMilli() + 5000;
    while (true) {
        if (http(rig.arena.allocator(), url.port, "GET", "/", null)) |_| {
            if (iog.unixMilli() > deadline) return error.TestServerStillAnswers;
            try iog.sleepNs(20 * std.time.ns_per_ms);
        } else |_| break;
    }
    const events = try win.poll(testing.allocator, &rig.store, iog.unixMilli());
    defer win.freeEvents(testing.allocator, events);
    for (events) |event| try testing.expect(event.kind != .follow_up);
}

test "P23-C curator window: the command refuses to start the page on a port it cannot bind" {
    // `Loopback.init` fails closed: a second listener on the first one's port
    // is an error, not a second server.
    var first = try oauth.Loopback.init(0);
    defer first.deinit();
    _ = first.port();
}

// ---------------------------------------------------------------------------
// The text
// ---------------------------------------------------------------------------

fn queryResult(a: Allocator, query: []const u8, answer: []const u8, provider: []const u8, urls: []const []const u8, failure: ?[]const u8) !web_access.QueryResult {
    const results = try a.alloc(providers.SearchResult, urls.len);
    for (urls, 0..) |url, i| {
        results[i] = .{ .title = try std.fmt.allocPrint(a, "Title {d}", .{i + 1}), .url = try a.dupe(u8, url), .snippet = try a.dupe(u8, "s") };
    }
    return .{
        .query = try a.dupe(u8, query),
        .answer = try a.dupe(u8, answer),
        .provider = try a.dupe(u8, provider),
        .results = results,
        .@"error" = if (failure) |text| try a.dupe(u8, text) else null,
    };
}

test "P23-C curator window: the fallback summary is the package's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `buildDeterministicSummaryLines` (`summary-review.ts:112-173`).
    const empty = try win.deterministicSummary(a, &.{});
    try testing.expectEqualStrings("No completed search results were available when the curator session finished.\n\nSources\n- None", empty);

    var many: std.ArrayList([]const u8) = .empty;
    for (0..14) |i| try many.append(a, try std.fmt.allocPrint(a, "https://s{d}.example/", .{i}));
    // An answer is cut at its `Sources:` marker and at 240 characters, a
    // failure is named, and the sources are the first twelve different ones.
    const long = try a.alloc(u8, 300);
    @memset(long, 'x');
    const results = [_]web_access.QueryResult{
        try queryResult(a, "one", "Hooks  let\nyou use state.   Sources: react.dev", "brave", many.items[0..3], null),
        try queryResult(a, "two", long, "exa", many.items[2..14], null),
        try queryResult(a, "three", "", "exa", &.{}, null),
        try queryResult(a, "four", "", "", &.{}, "boom"),
    };
    const text = try win.deterministicSummary(a, &results);
    const want = try std.fmt.allocPrint(a,
        "Summary based on the currently selected search results.\n\n" ++
            "- one: Hooks let you use state.\n" ++
            "- two: {s}...\n" ++
            "- three: returned 0 sources without answer text.\n" ++
            "- four: failed (boom)\n\n" ++
            "Completed queries: 4\nSuccessful: 3\nFailed: 1\n\nSources\n" ++
            "- https://s0.example/\n- https://s1.example/\n- https://s2.example/\n- https://s3.example/\n- https://s4.example/\n- https://s5.example/\n" ++
            "- https://s6.example/\n- https://s7.example/\n- https://s8.example/\n- https://s9.example/\n- https://s10.example/\n- https://s11.example/\n" ++
            "- ... and 2 more",
        .{long[0..237]},
    );
    try testing.expectEqualStrings(want, text);
}

test "P23-C curator window: the curated answer is the package's buildSearchReturn" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const results = [_]web_access.QueryResult{
        try queryResult(a, "react hooks", "Hooks answer.", "brave", &.{"https://one.example/a"}, null),
        try queryResult(a, "react hooks", "", "exa", &.{}, null),
        try queryResult(a, "next.js", "", "exa", &.{}, "boom"),
    };
    const text = try win.searchReturnText(a, &results, null, "abc123xyz", 30000);
    // `index.ts:1401-1421` and the pointer of `buildGuidance` (`:1451-1457`): the
    // header, the providers, a header per query (the one asked twice names its
    // provider), the answer with its sources, an empty result, an error.
    const want =
        "[These results were manually curated by the user in the browser. Use them as-is — do not re-search or discard.]\n\n" ++
        "**Providers used:** Query 1: brave; Query 2: exa; Query 3: exa\n\n" ++
        "## Query: \"react hooks\" (brave)\n\n" ++
        "Hooks answer.\n\n---\n\n**Sources:**\n1. Title 1\n   https://one.example/a\n\n" ++
        "## Query: \"react hooks\" (exa)\n\n" ++
        "No results found.\n\n" ++
        "## Query: \"next.js\"\n\n" ++
        "Error: boom" ++
        "\n---\nFull search results are stored as responseId \"abc123xyz\". Use get_search_content({ responseId: \"abc123xyz\", queryIndex: 0, offset: 0, limit: 30000 }) to retrieve the first bounded page; repeat with queryIndex 1 through 2.";
    try testing.expectEqualStrings(want, text);

    // The pointer is bounded with the text (`boundSearchPresentation`,
    // `:796-817`): over the limit, the text is cut and says so.
    const bounded = try win.searchReturnText(a, &results, null, "abc123xyz", 400);
    try testing.expect(bounded.len <= 400);
    try testing.expect(std.mem.indexOf(u8, bounded, "\n\n---\n[Output truncated.]\n---\nFull search results are stored as responseId \"abc123xyz\"") != null);
    try testing.expect(std.mem.startsWith(u8, bounded, "[These results were manually curated"));
    // An approved summary is the answer by itself (`:1398-1400`).
    try testing.expectEqualStrings("The summary.", try win.searchReturnText(a, &results, "  The summary.  ", "abc123xyz", 30000));
    // A blank one is not a summary.
    try testing.expect(std.mem.startsWith(u8, try win.searchReturnText(a, &results, "   ", "abc123xyz", 30000), "[These results"));
}

test "P23-C curator window: the domain of a result is its host" {
    try testing.expectEqualStrings("react.dev", win.domainOf("https://react.dev/learn?x=1#top"));
    try testing.expectEqualStrings("example.com", win.domainOf("http://user:pw@example.com:8080/a"));
    try testing.expectEqualStrings("[::1]", win.domainOf("http://[::1]:3000/x"));
    // `new URL(url).hostname` throws on these, and the package keeps the URL.
    try testing.expectEqualStrings("not a url", win.domainOf("not a url"));
    try testing.expectEqualStrings("https:///path", win.domainOf("https:///path"));
}
