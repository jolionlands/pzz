//! The `pi-web-access` 0.33.0 curator server (`curator-server.ts`), native.
//!
//! The package's curator is a small HTTP server on a port the OS picks, bound to
//! 127.0.0.1: it serves the curator page (`GET /`), streams the searches to it
//! (`GET /events`, server-sent events, and `GET /state` for a page that
//! reconnects), and answers the page's actions (`POST /heartbeat`, `/provider`,
//! `/search`, `/summarize`, `/rewrite`, `/submit`, `/cancel`). Every route needs
//! the session token the page was opened with; the server is one browser's, for
//! one `/websearch` or one `web_search` call, and ends when the page submits,
//! cancels or goes quiet (`startCuratorServer`, `curator-server.ts:193-759`).
//!
//! This is that server on pz's loopback listener (`providers/oauth_callback.zig`,
//! which is the raw WinSock one on Windows). A connection is one thread; the
//! state the routes share is under one mutex; the package's callbacks
//! (`CuratorServerCallbacks`, `:43-56`) are function pointers the caller fills.
//! The package's `setImmediate(() => callbacks.onX(...))` is "after the answer
//! was sent", which is where this calls them.
//!
//! Where a Node quirk has no sensible Zig twin it is noted at the place:
//! the 413 of an oversized body, and the falsy JSON bodies (`null`, `0`, `false`,
//! `""`) that leave the package's request unanswered.
const std = @import("std");
const iog = @import("iog");
const oauth = @import("../../providers/oauth_callback.zig");
const page = @import("curator_page.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Availability = page.Availability;

/// `STALE_THRESHOLD_MS`, `WATCHDOG_INTERVAL_MS`, `MAX_BODY_SIZE`
/// (`curator-server.ts:7-9`) and the SSE keepalive (`:402-406`).
pub const Timing = struct {
    stale_threshold_ms: i64 = 30_000,
    watchdog_interval_ms: i64 = 1_000,
    keepalive_ms: i64 = 15_000,
    /// How long one request may take to arrive.
    read_ms: i64 = 10_000,
    /// The least time a page that never connected is waited for
    /// (`Math.max(5000, ...)`, `curator-server.ts:703`).
    no_browser_min_ms: i64 = 5_000,
};

pub const max_body_size: usize = 64 * 1024;
const max_head_size: usize = 16 * 1024;
const max_handlers: usize = 64;

pub const State = enum { searching, result_selection, completed };

pub const CancelReason = enum { user, timeout, stale };

/// `CuratorSearchEntry` (`curator-server.ts:31-36`). `domain` of each source is
/// the host of its URL.
pub const Source = struct {
    title: []const u8,
    url: []const u8,
    domain: []const u8,
    snippet: ?[]const u8 = null,
};

pub const Entry = struct {
    answer: []const u8,
    results: []const Source,
    provider: []const u8,
    @"error": ?[]const u8 = null,
};

pub const IndexedEntry = struct {
    entry: Entry,
    query_index: usize,
    query: []const u8,
};

/// `SummaryMeta` (`summary-review.ts:24-32`). A null `model` is JSON `null`.
pub const SummaryMeta = struct {
    model: ?[]const u8,
    duration_ms: f64,
    token_estimate: f64,
    fallback_used: bool,
    fallback_reason: ?[]const u8 = null,
    phase: ?Phase = null,
    edited: ?bool = null,

    pub const Phase = enum { @"summary-model", @"deterministic-fallback" };
};

pub const Summary = struct { summary: []const u8, meta: SummaryMeta };

/// The payload of `onSubmit` (`curator-server.ts:44`). The slices live as long
/// as the callback runs.
pub const Submit = struct {
    selected: []const usize,
    summary: ?[]const u8,
    summary_meta: ?SummaryMeta,
    raw_results: bool,
    auto_approve_remaining_searches: bool,
};

/// What a callback that can fail answers: the value, or the message the
/// package's `err.message` would carry.
pub fn Outcome(comptime T: type) type {
    return union(enum) { ok: T, fail: []const u8 };
}

/// `CuratorServerCallbacks` (`curator-server.ts:43-56`). Strings a callback
/// returns are allocated with the allocator it was handed (a request arena the
/// server frees).
pub const Callbacks = struct {
    context: ?*anyopaque = null,
    on_submit: *const fn (ctx: ?*anyopaque, submit: Submit) void,
    on_cancel: *const fn (ctx: ?*anyopaque, reason: CancelReason) void,
    on_provider_change: *const fn (ctx: ?*anyopaque, provider: []const u8) void,
    on_add_search: *const fn (ctx: ?*anyopaque, alloc: Allocator, query: []const u8, provider: ?[]const u8) Allocator.Error!Outcome([]const Entry),
    on_add_search_results: *const fn (ctx: ?*anyopaque, entries: []const IndexedEntry) void,
    on_summarize: *const fn (ctx: ?*anyopaque, alloc: Allocator, selected: []const usize, model: ?[]const u8, feedback: ?[]const u8, aborted: *const std.atomic.Value(bool)) Allocator.Error!Outcome(Summary),
    on_rewrite_query: *const fn (ctx: ?*anyopaque, alloc: Allocator, query: []const u8) Allocator.Error!Outcome([]const u8),
};

/// `CuratorServerOptions` (`curator-server.ts:18-29`).
pub const Options = struct {
    queries: []const []const u8,
    /// First index a search added while the first ones still stream gets.
    initial_result_index_capacity: ?usize = null,
    session_token: []const u8,
    /// Seconds of idle time before the page sends what it has.
    timeout: u32,
    available: Availability,
    default_provider: []const u8,
    search_provider: []const u8,
    summary_models: []const page.SummaryModel = &.{},
    default_summary_model: ?[]const u8 = null,
    timing: Timing = .{},
};

/// The URL host and the address the listener binds (`LOCAL_CURATOR_NETWORK_DEFAULTS`,
/// `utils.ts:133`). pz binds loopback only: `curatorRemote` is not honoured.
pub const url_host = "localhost";
pub const bind_address = "127.0.0.1";

const Stored = struct {
    index: usize,
    /// `result` or `search-error`.
    name: []const u8,
    /// The event's `data`, JSON.
    json: []u8,
};

/// One page's event stream: payloads waiting to be written, oldest first.
const Sse = struct {
    queue: std.ArrayList([]u8) = .empty,
};

/// The flag a `/summarize` request hands its callback; a newer request, a
/// completed session or the page going away sets it.
const Abort = struct {
    flag: std.atomic.Value(bool) = .init(false),
};

pub const ConnectionState = struct { browser_connected: bool, last_heartbeat_age_ms: i64 };

pub const Server = struct {
    alloc: Allocator,
    loop: oauth.Loopback,
    /// `http://localhost:<port>/?session=<token>`.
    url: []u8,
    token: []u8,
    default_provider: []u8,
    available: Availability,
    page_html: []u8,
    callbacks: Callbacks,
    timing: Timing,
    timeout_s: u32,

    mu: std.Io.Mutex = .init,
    // Everything below is guarded by `mu`.
    browser_connected: bool = false,
    last_heartbeat_ms: i64,
    state_changed_ms: i64,
    client_idle_ms: ?i64 = null,
    client_timeout_s: u32,
    completed: bool = false,
    state: State = .searching,
    events: std.ArrayList(Stored) = .empty,
    initial_queries: std.ArrayList([]u8) = .empty,
    search_stream_done: bool,
    next_query_index: usize,
    summarize_abort: ?*Abort = null,
    summarize_seq: u64 = 0,
    sse: ?*Sse = null,

    stop: std.atomic.Value(bool) = .init(false),
    active: std.atomic.Value(usize) = .init(0),
    accept_thread: ?std.Thread = null,
    watchdog_thread: ?std.Thread = null,

    // ----- the package's handle (`CuratorServerHandle`, :58-68) -----

    pub fn port(self: *const Server) u16 {
        return self.loop.port();
    }

    /// `handle.close()` (`:724-730`): the session ends; if it was still open the
    /// package reports `stale`.
    pub fn close(self: *Server) void {
        self.lock();
        const was_open = self.markCompletedLocked();
        self.unlock();
        self.stop.store(true, .release);
        if (was_open) self.callbacks.on_cancel(self.callbacks.context, .stale);
    }

    /// Frees the server once nothing runs in it any more: `close` first. False
    /// while a request is still being answered (a slow search); call again.
    pub fn destroyWhenIdle(self: *Server) bool {
        self.stop.store(true, .release);
        if (self.active.load(.acquire) != 0) return false;
        if (self.accept_thread) |thread| {
            thread.join();
            self.accept_thread = null;
        }
        if (self.watchdog_thread) |thread| {
            thread.join();
            self.watchdog_thread = null;
        }
        // The accept loop was the only spawner: with it joined, no handler can
        // start, and the ones that ran have finished.
        if (self.active.load(.acquire) != 0) return false;
        self.loop.deinit();
        for (self.events.items) |item| {
            self.alloc.free(item.json);
            self.alloc.free(item.name);
        }
        self.events.deinit(self.alloc);
        for (self.initial_queries.items) |query| self.alloc.free(query);
        self.initial_queries.deinit(self.alloc);
        if (self.summarize_abort) |abort| self.alloc.destroy(abort);
        self.alloc.free(self.url);
        self.alloc.free(self.token);
        self.alloc.free(self.default_provider);
        self.alloc.free(self.page_html);
        const alloc = self.alloc;
        alloc.destroy(self);
        return true;
    }

    /// `pushResult` (`:731-737`).
    pub fn pushResult(self: *Server, query_index: usize, entry: Entry, query: ?[]const u8, slot_index: ?usize) Allocator.Error!void {
        var json: std.Io.Writer.Allocating = .init(self.alloc);
        defer json.deinit();
        self.lock();
        defer self.unlock();
        if (self.completed) return;
        self.next_query_index = @max(self.next_query_index, query_index + 1);
        const text = query orelse self.initialQuery(query_index);
        writeResultData(&json.writer, entry, query_index, text, slot_index) catch return error.OutOfMemory;
        try self.retainLocked(query_index, "result", json.written());
    }

    /// `pushError` (`:738-744`).
    pub fn pushError(self: *Server, query_index: usize, message: []const u8, provider: ?[]const u8, query: ?[]const u8, slot_index: ?usize) Allocator.Error!void {
        var json: std.Io.Writer.Allocating = .init(self.alloc);
        defer json.deinit();
        self.lock();
        defer self.unlock();
        if (self.completed) return;
        self.next_query_index = @max(self.next_query_index, query_index + 1);
        const text = query orelse self.initialQuery(query_index);
        writeErrorData(&json.writer, query_index, text, message, provider, slot_index) catch return error.OutOfMemory;
        try self.retainLocked(query_index, "search-error", json.written());
    }

    /// `searchesDone` (`:745-751`): the first searches are in; the page chooses.
    pub fn searchesDone(self: *Server) Allocator.Error!void {
        self.lock();
        defer self.unlock();
        if (self.completed) return;
        self.search_stream_done = true;
        try self.queueLocked("event: done\ndata: {}\n\n");
        self.state = .result_selection;
        self.state_changed_ms = iog.unixMilli();
    }

    /// `getConnectionState` (`:752-755`).
    pub fn connectionState(self: *Server) ConnectionState {
        self.lock();
        defer self.unlock();
        return .{ .browser_connected = self.browser_connected, .last_heartbeat_age_ms = iog.unixMilli() - self.last_heartbeat_ms };
    }

    /// The state the routes see, for the caller's tests and logs.
    pub fn currentState(self: *Server) State {
        self.lock();
        defer self.unlock();
        return self.state;
    }

    // ----- the shared state -----

    fn lock(self: *Server) void {
        self.mu.lockUncancelable(iog.get());
    }

    fn unlock(self: *Server) void {
        self.mu.unlock(iog.get());
    }

    fn initialQuery(self: *const Server, index: usize) []const u8 {
        if (index < self.initial_queries.items.len) return self.initial_queries.items[index];
        return "";
    }

    /// `markCompleted` (`:231-250`). The event stream ends when its thread sees
    /// `completed`; a summary in flight is told to stop.
    fn markCompletedLocked(self: *Server) bool {
        if (self.completed) return false;
        self.completed = true;
        self.state = .completed;
        self.state_changed_ms = iog.unixMilli();
        if (self.summarize_abort) |abort| {
            abort.flag.store(true, .release);
            self.summarize_abort = null;
        }
        return true;
    }

    fn touchHeartbeatLocked(self: *Server) void {
        self.last_heartbeat_ms = iog.unixMilli();
        self.browser_connected = true;
    }

    fn effectiveTimeoutMsLocked(self: *const Server) i64 {
        return @max(1000, @as(i64, self.client_timeout_s) * 1000);
    }

    fn timedOutFromClientIdleLocked(self: *const Server) bool {
        const idle = self.client_idle_ms orelse return false;
        return self.state == .result_selection and idle >= self.effectiveTimeoutMsLocked();
    }

    /// `retainStreamedEvent` + `sendSSE`: a result is kept by its index (a later
    /// one with the same index replaces it in place, as a `Map.set` does) and is
    /// sent to the page's stream when there is one.
    fn retainLocked(self: *Server, index: usize, name: []const u8, json: []const u8) Allocator.Error!void {
        for (self.events.items) |*item| {
            if (item.index != index) continue;
            const copy = try self.alloc.dupe(u8, json);
            self.alloc.free(item.json);
            item.json = copy;
            if (!std.mem.eql(u8, item.name, name)) {
                const name_copy = try self.alloc.dupe(u8, name);
                self.alloc.free(item.name);
                item.name = name_copy;
            }
            try self.queueEventLocked(name, json);
            return;
        }
        const copy = try self.alloc.dupe(u8, json);
        errdefer self.alloc.free(copy);
        const name_copy = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(name_copy);
        try self.events.append(self.alloc, .{ .index = index, .name = name_copy, .json = copy });
        try self.queueEventLocked(name, json);
    }

    fn queueEventLocked(self: *Server, name: []const u8, json: []const u8) Allocator.Error!void {
        const sse = self.sse orelse return;
        const payload = try std.fmt.allocPrint(self.alloc, "event: {s}\ndata: {s}\n\n", .{ name, json });
        errdefer self.alloc.free(payload);
        try sse.queue.append(self.alloc, payload);
    }

    fn queueLocked(self: *Server, payload: []const u8) Allocator.Error!void {
        const sse = self.sse orelse return;
        const copy = try self.alloc.dupe(u8, payload);
        errdefer self.alloc.free(copy);
        try sse.queue.append(self.alloc, copy);
    }
};

fn freeSse(alloc: Allocator, sse: *Sse) void {
    for (sse.queue.items) |payload| alloc.free(payload);
    sse.queue.deinit(alloc);
    alloc.destroy(sse);
}

/// Binds 127.0.0.1 on a port the OS picks and starts answering
/// (`startCuratorServer`, `curator-server.ts:193-759`).
pub fn start(alloc: Allocator, options: Options, callbacks: Callbacks) !*Server {
    const self = try alloc.create(Server);
    errdefer alloc.destroy(self);
    var loop = try oauth.Loopback.init(0);
    errdefer loop.deinit();

    const token = try alloc.dupe(u8, options.session_token);
    errdefer alloc.free(token);
    const default_provider = try alloc.dupe(u8, options.default_provider);
    errdefer alloc.free(default_provider);
    const html = try page.render(alloc, .{
        .queries = options.queries,
        .session_token = options.session_token,
        .timeout = options.timeout,
        .available = options.available,
        .default_provider = options.default_provider,
        .search_provider = options.search_provider,
        .summary_models = options.summary_models,
        .default_summary_model = options.default_summary_model,
    });
    errdefer alloc.free(html);
    const url = try std.fmt.allocPrint(alloc, "http://{s}:{d}/?session={s}", .{ url_host, loop.port(), options.session_token });
    errdefer alloc.free(url);

    const now = iog.unixMilli();
    self.* = .{
        .alloc = alloc,
        .loop = loop,
        .url = url,
        .token = token,
        .default_provider = default_provider,
        .available = options.available,
        .page_html = html,
        .callbacks = callbacks,
        .timing = options.timing,
        .timeout_s = options.timeout,
        .last_heartbeat_ms = now,
        .state_changed_ms = now,
        .client_timeout_s = options.timeout,
        .search_stream_done = options.queries.len == 0,
        .next_query_index = @max(options.queries.len, options.initial_result_index_capacity orelse options.queries.len),
    };
    errdefer {
        for (self.initial_queries.items) |query| alloc.free(query);
        self.initial_queries.deinit(alloc);
    }
    for (options.queries) |query| try self.initial_queries.append(alloc, try alloc.dupe(u8, query));

    self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    errdefer {
        self.stop.store(true, .release);
        if (self.accept_thread) |thread| thread.join();
    }
    self.watchdog_thread = try std.Thread.spawn(.{}, watchdogLoop, .{self});
    return self;
}

// ---------------------------------------------------------------------------
// The accept loop and the watchdog
// ---------------------------------------------------------------------------

fn acceptLoop(server: *Server) void {
    while (!server.stop.load(.acquire)) {
        const ready = server.loop.waitReadable(50) catch return;
        if (!ready) continue;
        var peer = server.loop.accept() catch continue;
        if (server.active.load(.acquire) >= max_handlers) {
            peer.close();
            continue;
        }
        _ = server.active.fetchAdd(1, .acq_rel);
        const thread = std.Thread.spawn(.{}, connection, .{ server, peer }) catch {
            _ = server.active.fetchSub(1, .acq_rel);
            peer.close();
            continue;
        };
        thread.detach();
    }
}

/// The interval timer of `startCuratorServer` (`curator-server.ts:700-719`).
fn watchdogLoop(server: *Server) void {
    var waited_ms: i64 = 0;
    while (!server.stop.load(.acquire)) {
        iog.sleepNs(20 * std.time.ns_per_ms) catch return;
        waited_ms += 20;
        if (waited_ms < server.timing.watchdog_interval_ms) continue;
        waited_ms = 0;
        const reason = watchdogDecision(server) orelse continue;
        server.callbacks.on_cancel(server.callbacks.context, reason);
    }
}

/// One tick of the watchdog: the reason the session ends, or null to go on.
fn watchdogDecision(server: *Server) ?CancelReason {
    server.lock();
    defer server.unlock();
    if (server.completed) return null;
    const now = iog.unixMilli();
    if (!server.browser_connected) {
        const no_browser_ms = @max(server.timing.no_browser_min_ms, server.effectiveTimeoutMsLocked());
        if (server.state != .result_selection) return null;
        if (now - server.state_changed_ms <= no_browser_ms) return null;
        if (!server.markCompletedLocked()) return null;
        return .timeout;
    }
    if (server.timedOutFromClientIdleLocked()) {
        if (!server.markCompletedLocked()) return null;
        return .timeout;
    }
    if (now - server.last_heartbeat_ms <= server.timing.stale_threshold_ms) return null;
    const reason: CancelReason = if (server.state == .result_selection) .timeout else .stale;
    if (!server.markCompletedLocked()) return null;
    return reason;
}

// ---------------------------------------------------------------------------
// One connection
// ---------------------------------------------------------------------------

const Request = struct {
    method: []const u8,
    path: []const u8,
    query: []const u8,
    body: []const u8,
    too_large: bool,
    /// For an oversized body: how many bytes it declares and how many arrived
    /// with the head.
    declared: usize = 0,
    have: usize = 0,
};

fn connection(server: *Server, accepted: oauth.Peer) void {
    var peer = accepted;
    defer {
        peer.close();
        _ = server.active.fetchSub(1, .acq_rel);
    }
    if (!peer.isLoopbackPeer()) return;
    var arena_state = std.heap.ArenaAllocator.init(server.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read = readRequest(server, &peer, arena) catch return;
    const request = read orelse return;
    route(server, &peer, arena, request) catch {};
}

/// Reads the request line, the headers and the body up to `Content-Length`.
fn readRequest(server: *Server, peer: *oauth.Peer, arena: Allocator) !?Request {
    var buffer: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    const deadline = iog.unixMilli() + server.timing.read_ms;
    var head_end: ?usize = null;
    while (head_end == null) {
        if (buffer.items.len > max_head_size) return null;
        const left = deadline - iog.unixMilli();
        if (left <= 0) return null;
        const n = peer.read(&chunk, left) catch return null;
        if (n == 0) return null;
        try buffer.appendSlice(arena, chunk[0..n]);
        head_end = std.mem.indexOf(u8, buffer.items, "\r\n\r\n");
    }
    const head = buffer.items[0..head_end.?];
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse head.len;
    const line = head[0..line_end];
    var parts = std.mem.splitScalar(u8, line, ' ');
    // The buffer grows while the body arrives, so what is kept from the head is
    // copied out of it.
    const method = try arena.dupe(u8, parts.next() orelse return null);
    const target = try arena.dupe(u8, parts.next() orelse return null);
    var content_length: usize = 0;
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |header| {
        const colon = std.mem.indexOfScalar(u8, header, ':') orelse continue;
        const name = header[0..colon];
        const value = std.mem.trim(u8, header[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, value, 10) catch return null;
        }
    }
    var path = target;
    var query: []const u8 = "";
    if (std.mem.indexOfScalar(u8, target, '?')) |q| {
        path = target[0..q];
        query = target[q + 1 ..];
    }
    const body_start = head_end.? + 4;
    if (content_length > max_body_size) {
        return .{ .method = method, .path = path, .query = query, .body = "", .too_large = true, .declared = content_length, .have = buffer.items.len - body_start };
    }
    while (buffer.items.len - body_start < content_length) {
        const left = deadline - iog.unixMilli();
        if (left <= 0) return null;
        const n = peer.read(&chunk, left) catch return null;
        if (n == 0) return null;
        try buffer.appendSlice(arena, chunk[0..n]);
    }
    return .{
        .method = method,
        .path = path,
        .query = query,
        .body = buffer.items[body_start .. body_start + content_length],
        .too_large = false,
    };
}

fn statusLine(code: u16) []const u8 {
    return switch (code) {
        200 => "200 OK",
        400 => "400 Bad Request",
        403 => "403 Forbidden",
        404 => "404 Not Found",
        409 => "409 Conflict",
        413 => "413 Payload Too Large",
        else => "500 Internal Server Error",
    };
}

fn sendBytes(peer: *oauth.Peer, arena: Allocator, code: u16, content_type: []const u8, cache_control: []const u8, body: []const u8) !void {
    const head = try std.fmt.allocPrint(arena, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nCache-Control: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ statusLine(code), content_type, cache_control, body.len });
    try peer.writeAll(head);
    try peer.writeAll(body);
}

/// `sendJson` (`curator-server.ts:70-76`).
fn sendJson(peer: *oauth.Peer, arena: Allocator, code: u16, body: []const u8) !void {
    try sendBytes(peer, arena, code, "application/json", "no-store", body);
}

fn sendText(peer: *oauth.Peer, arena: Allocator, code: u16, text: []const u8) !void {
    const head = try std.fmt.allocPrint(arena, "HTTP/1.1 {s}\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ statusLine(code), text.len });
    try peer.writeAll(head);
    try peer.writeAll(text);
}

fn sendFailure(peer: *oauth.Peer, arena: Allocator, code: u16, message: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("{\"ok\":false,\"error\":");
    try writeJsonString(&out.writer, message);
    try out.writer.writeByte('}');
    try sendJson(peer, arena, code, out.written());
}

fn sendOk(peer: *oauth.Peer, arena: Allocator) !void {
    try sendJson(peer, arena, 200, "{\"ok\":true}");
}

/// The value of `session` in a query string, percent-decoded
/// (`url.searchParams.get("session")`).
fn sessionParam(arena: Allocator, query: []const u8) !?[]const u8 {
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        if (!std.mem.eql(u8, pair[0..eq], "session")) continue;
        const raw = if (eq < pair.len) pair[eq + 1 ..] else "";
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            const c = raw[i];
            if (c == '+') {
                try out.append(arena, ' ');
            } else if (c == '%' and i + 2 < raw.len and std.ascii.isHex(raw[i + 1]) and std.ascii.isHex(raw[i + 2])) {
                try out.append(arena, std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16) catch c);
                i += 2;
            } else try out.append(arena, c);
        }
        return out.items;
    }
    return null;
}

/// `token !== sessionToken`, without the early exit.
fn tokenMatches(server: *const Server, candidate: []const u8) bool {
    if (candidate.len != server.token.len) return false;
    var diff: u8 = 0;
    for (candidate, server.token) |a, b| diff |= a ^ b;
    return diff == 0;
}

fn route(server: *Server, peer: *oauth.Peer, arena: Allocator, request: Request) !void {
    const is_get = std.mem.eql(u8, request.method, "GET");
    const is_post = std.mem.eql(u8, request.method, "POST");
    const path = request.path;

    if (is_get and std.mem.eql(u8, path, "/")) {
        const token = try sessionParam(arena, request.query);
        if (token == null or !tokenMatches(server, token.?)) return sendText(peer, arena, 403, "Invalid session");
        server.lock();
        server.touchHeartbeatLocked();
        server.unlock();
        return sendBytes(peer, arena, 200, "text/html; charset=utf-8", "no-store", server.page_html);
    }
    if (is_get and std.mem.eql(u8, path, "/events")) return events(server, peer, arena, request);
    if (is_get and std.mem.eql(u8, path, "/state")) {
        const token = try sessionParam(arena, request.query);
        if (token == null or !tokenMatches(server, token.?)) return sendFailure(peer, arena, 403, "Invalid session");
        var out: std.Io.Writer.Allocating = .init(arena);
        server.lock();
        server.touchHeartbeatLocked();
        try out.writer.writeAll("{\"ok\":true,\"events\":[");
        for (server.events.items, 0..) |item, i| {
            if (i != 0) try out.writer.writeByte(',');
            try out.writer.writeAll("{\"event\":");
            try writeJsonString(&out.writer, item.name);
            try out.writer.print(",\"data\":{s}}}", .{item.json});
        }
        try out.writer.print("],\"done\":{s}}}", .{if (server.search_stream_done) "true" else "false"});
        server.unlock();
        return sendJson(peer, arena, 200, out.written());
    }
    if (is_post) {
        if (std.mem.eql(u8, path, "/heartbeat")) return heartbeat(server, peer, arena, request);
        if (std.mem.eql(u8, path, "/provider")) return providerRoute(server, peer, arena, request);
        if (std.mem.eql(u8, path, "/search")) return search(server, peer, arena, request);
        if (std.mem.eql(u8, path, "/summarize")) return summarize(server, peer, arena, request);
        if (std.mem.eql(u8, path, "/rewrite")) return rewrite(server, peer, arena, request);
        if (std.mem.eql(u8, path, "/submit")) return submit(server, peer, arena, request);
        if (std.mem.eql(u8, path, "/cancel")) return cancel(server, peer, arena, request);
    }
    return sendText(peer, arena, 404, "Not found");
}

// ---------------------------------------------------------------------------
// The body of a POST
// ---------------------------------------------------------------------------

/// `parseBodyOrSend` + `validateToken` (`curator-server.ts:103-112`, `:265-275`):
/// the body as a JSON object whose `token` is the session's, or the answer has
/// been sent and null comes back.
fn authorized(server: *Server, peer: *oauth.Peer, arena: Allocator, request: Request) !?std.json.ObjectMap {
    if (request.too_large) {
        // `req.destroy()` then a 413 into a destroyed socket (`:84-87`, `:108`):
        // here the 413 reaches the client.
        try sendFailure(peer, arena, 413, "Request body too large");
        drainBody(peer, request.declared -| request.have);
        return null;
    }
    const parsed = std.json.parseFromSliceLeaky(Value, arena, request.body, .{}) catch |err| {
        const message = try std.fmt.allocPrint(arena, "Invalid JSON: {s}", .{@errorName(err)});
        try sendFailure(peer, arena, 400, message);
        return null;
    };
    // A body that is not an object is "Invalid body"; the falsy ones (`null`,
    // `0`, `false`, `""`) the package leaves unanswered, and here they get the
    // same answer.
    const object = switch (parsed) {
        .object => |object| object,
        else => {
            try sendFailure(peer, arena, 400, "Invalid body");
            return null;
        },
    };
    const supplied = object.get("token");
    if (supplied == null or supplied.? != .string or !tokenMatches(server, supplied.?.string)) {
        try sendFailure(peer, arena, 403, "Invalid session");
        return null;
    }
    return object;
}

/// Reads and drops the rest of a body the server refused, so the client is
/// still writing it when the connection ends and sees the answer rather than a
/// reset. Bounded: a body larger than a megabyte, or slower than two seconds, is
/// cut off.
fn drainBody(peer: *oauth.Peer, remaining: usize) void {
    var left: usize = @min(remaining, 1024 * 1024);
    const deadline = iog.unixMilli() + 2000;
    var chunk: [4096]u8 = undefined;
    while (left > 0) {
        const wait = deadline - iog.unixMilli();
        if (wait <= 0) return;
        const n = peer.read(&chunk, wait) catch return;
        if (n == 0) return;
        left -|= n;
    }
}

fn numberOf(value: Value) ?f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| if (std.math.isFinite(n)) n else null,
        else => null,
    };
}

fn stringOf(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

/// `normalizeSelectedIndices` (`curator-server.ts:114-147`): the page's
/// selection, deduplicated, or null when it is not a list of valid indices.
fn selectedIndices(arena: Allocator, value: ?Value, allow_empty: bool, max_exclusive: usize) !?[]usize {
    const list = value orelse return null;
    if (list != .array) return null;
    if (!allow_empty and list.array.items.len == 0) return null;
    var out: std.ArrayList(usize) = .empty;
    for (list.array.items) |item| {
        const number = numberOf(item) orelse return null;
        if (number < 0 or @floor(number) != number or number >= @as(f64, @floatFromInt(max_exclusive))) return null;
        const index: usize = @intFromFloat(number);
        if (std.mem.indexOfScalar(usize, out.items, index) != null) continue;
        try out.append(arena, index);
    }
    if (!allow_empty and out.items.len == 0) return null;
    return out.items;
}

/// `normalizeSummaryMeta` (`curator-server.ts:149-191`).
fn summaryMetaOf(value: Value) ?SummaryMeta {
    if (value != .object) return null;
    const meta = value.object;
    const model: ?[]const u8 = blk: {
        const field = meta.get("model") orelse return null;
        break :blk switch (field) {
            .null => null,
            .string => |text| text,
            else => return null,
        };
    };
    const duration = numberOf(meta.get("durationMs") orelse return null) orelse return null;
    if (duration < 0) return null;
    const tokens = numberOf(meta.get("tokenEstimate") orelse return null) orelse return null;
    if (tokens < 0) return null;
    const fallback_used_value = meta.get("fallbackUsed") orelse return null;
    if (fallback_used_value != .bool) return null;
    const fallback_used = fallback_used_value.bool;
    var fallback_reason: ?[]const u8 = null;
    if (meta.get("fallbackReason")) |field| {
        if (field != .string) return null;
        fallback_reason = field.string;
    }
    var phase: ?SummaryMeta.Phase = null;
    if (meta.get("phase")) |field| {
        if (field != .string) return null;
        phase = std.meta.stringToEnum(SummaryMeta.Phase, field.string) orelse return null;
        if (phase.? == .@"deterministic-fallback" and !fallback_used) return null;
        if (phase.? == .@"summary-model" and fallback_used) return null;
    }
    var edited: ?bool = null;
    if (meta.get("edited")) |field| {
        if (field != .bool) return null;
        edited = field.bool;
    }
    return .{
        .model = model,
        .duration_ms = duration,
        .token_estimate = tokens,
        .fallback_used = fallback_used,
        .fallback_reason = fallback_reason,
        .phase = phase,
        .edited = edited,
    };
}

// ---------------------------------------------------------------------------
// JSON the routes write
// ---------------------------------------------------------------------------

/// A string as `JSON.stringify` writes it.
pub fn writeJsonString(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    for (text) |byte| switch (byte) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        0x08 => try w.writeAll("\\b"),
        0x0c => try w.writeAll("\\f"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0x00...0x07, 0x0b, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{byte}),
        else => try w.writeByte(byte),
    };
    try w.writeByte('"');
}

fn writeSources(w: *std.Io.Writer, results: []const Source) !void {
    try w.writeByte('[');
    for (results, 0..) |source, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"title\":");
        try writeJsonString(w, source.title);
        try w.writeAll(",\"url\":");
        try writeJsonString(w, source.url);
        if (source.snippet) |snippet| {
            try w.writeAll(",\"snippet\":");
            try writeJsonString(w, snippet);
        }
        try w.writeAll(",\"domain\":");
        try writeJsonString(w, source.domain);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

/// The keys of a result entry: `answer`, `results`, `provider` and `error`
/// (the spread of `CuratorSearchEntry`).
fn writeEntryFields(w: *std.Io.Writer, entry: Entry) !void {
    try w.writeAll("\"answer\":");
    try writeJsonString(w, entry.answer);
    try w.writeAll(",\"results\":");
    try writeSources(w, entry.results);
    try w.writeAll(",\"provider\":");
    try writeJsonString(w, entry.provider);
    if (entry.@"error") |message| {
        try w.writeAll(",\"error\":");
        try writeJsonString(w, message);
    }
}

/// The `data` of a `result` event (`pushResult`, `curator-server.ts:734-736`):
/// the entry, the query it answers, the slot it belongs to and its index.
fn writeResultData(w: *std.Io.Writer, entry: Entry, query_index: usize, query: []const u8, slot_index: ?usize) !void {
    try w.writeByte('{');
    try writeEntryFields(w, entry);
    try w.writeAll(",\"query\":");
    try writeJsonString(w, query);
    if (slot_index) |slot| try w.print(",\"slotIndex\":{d}", .{slot});
    try w.print(",\"queryIndex\":{d}}}", .{query_index});
}

/// The `data` of a `search-error` event (`curator-server.ts:741`).
fn writeErrorData(w: *std.Io.Writer, query_index: usize, query: []const u8, message: []const u8, provider_id: ?[]const u8, slot_index: ?usize) !void {
    try w.print("{{\"queryIndex\":{d},\"query\":", .{query_index});
    try writeJsonString(w, query);
    try w.writeAll(",\"error\":");
    try writeJsonString(w, message);
    if (provider_id) |id| {
        try w.writeAll(",\"provider\":");
        try writeJsonString(w, id);
    }
    if (slot_index) |slot| try w.print(",\"slotIndex\":{d}", .{slot});
    try w.writeByte('}');
}

fn writeMeta(w: *std.Io.Writer, meta: SummaryMeta) !void {
    try w.writeAll("{\"model\":");
    if (meta.model) |model| try writeJsonString(w, model) else try w.writeAll("null");
    try w.print(",\"durationMs\":{d},\"tokenEstimate\":{d},\"fallbackUsed\":{s}", .{ meta.duration_ms, meta.token_estimate, if (meta.fallback_used) "true" else "false" });
    if (meta.fallback_reason) |reason| {
        try w.writeAll(",\"fallbackReason\":");
        try writeJsonString(w, reason);
    }
    if (meta.phase) |phase| try w.print(",\"phase\":\"{s}\"", .{@tagName(phase)});
    if (meta.edited) |edited| try w.print(",\"edited\":{s}", .{if (edited) "true" else "false"});
    try w.writeByte('}');
}

// ---------------------------------------------------------------------------
// The routes
// ---------------------------------------------------------------------------

/// `GET /events` (`curator-server.ts:377-411`): the page's server-sent event
/// stream. The retained results are replayed first, then the new ones follow
/// until the session ends or a newer page takes the stream over.
fn events(server: *Server, peer: *oauth.Peer, arena: Allocator, request: Request) !void {
    const token = try sessionParam(arena, request.query);
    if (token == null or !tokenMatches(server, token.?)) return sendText(peer, arena, 403, "Invalid session");
    const alloc = server.alloc;
    const mine = try alloc.create(Sse);
    mine.* = .{};
    defer freeSse(alloc, mine);
    const closed = try registerStream(server, mine);
    if (closed) return sendFailure(peer, arena, 409, "No events available");
    try peer.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\nX-Accel-Buffering: no\r\n\r\n");
    var last_write = iog.unixMilli();
    while (true) {
        var batch: std.ArrayList([]u8) = .empty;
        defer {
            for (batch.items) |payload| alloc.free(payload);
            batch.deinit(alloc);
        }
        var finished = false;
        {
            server.lock();
            defer server.unlock();
            const current = server.sse == mine;
            if (current) {
                batch = mine.queue;
                mine.queue = .empty;
            }
            finished = server.completed or !current or server.stop.load(.acquire);
        }
        var write_failed = false;
        for (batch.items) |payload| {
            peer.writeAll(payload) catch {
                write_failed = true;
                break;
            };
            last_write = iog.unixMilli();
        }
        if (write_failed or finished) break;
        if (iog.unixMilli() - last_write >= server.timing.keepalive_ms) {
            peer.writeAll(":keepalive\n\n") catch break;
            last_write = iog.unixMilli();
        }
        if (batch.items.len == 0) iog.sleepNs(10 * std.time.ns_per_ms) catch break;
    }
    // This stream is over: if it is still the current one, there is none.
    server.lock();
    if (server.sse == mine) server.sse = null;
    server.unlock();
}

/// Makes `mine` the page's stream, with the replay of what was retained
/// (`replaySSE`, `:338-343`) queued in it. The replay goes in under the lock
/// that registers the stream, so nothing is missed or sent twice. True when the
/// session is over and there is no stream to give.
fn registerStream(server: *Server, mine: *Sse) !bool {
    const alloc = server.alloc;
    server.lock();
    defer server.unlock();
    if (server.state == .completed) return true;
    // A new stream replaces the old one: the old thread sees it is no longer
    // current and ends, freeing its own queue.
    server.sse = mine;
    for (server.events.items) |item| {
        const payload = try std.fmt.allocPrint(alloc, "event: {s}\ndata: {s}\n\n", .{ item.name, item.json });
        errdefer alloc.free(payload);
        try mine.queue.append(alloc, payload);
    }
    if (server.search_stream_done) {
        const done = try alloc.dupe(u8, "event: done\ndata: {}\n\n");
        errdefer alloc.free(done);
        try mine.queue.append(alloc, done);
    }
    return false;
}

/// `POST /heartbeat` (`curator-server.ts:424-442`).
fn heartbeat(server: *Server, peer: *oauth.Peer, arena: Allocator, request: Request) !void {
    const body = (try authorized(server, peer, arena, request)) orelse return;
    var timed_out = false;
    {
        server.lock();
        defer server.unlock();
        server.touchHeartbeatLocked();
        if (body.get("timeoutSec")) |value| {
            if (numberOf(value)) |seconds| {
                if (seconds > 0) {
                    const clamped: u32 = @intFromFloat(@min(600.0, @floor(seconds)));
                    server.client_timeout_s = clamped;
                }
            }
        }
        if (body.get("idleMs")) |value| {
            if (numberOf(value)) |idle| {
                if (idle >= 0) {
                    const floored: i64 = @intFromFloat(@min(9.0e15, @floor(idle)));
                    server.client_idle_ms = floored;
                }
            }
        }
        timed_out = server.timedOutFromClientIdleLocked();
    }
    try sendOk(peer, arena);
    if (!timed_out) return;
    server.lock();
    const ended = server.markCompletedLocked();
    server.unlock();
    if (ended) server.callbacks.on_cancel(server.callbacks.context, .timeout);
}

/// `isAvailableProvider` (`curator-server.ts:277-312`). The package's list has
/// no `serpapi`, so that provider is never accepted here, whatever is set up.
fn isAvailableProvider(server: *const Server, id: []const u8) bool {
    if (std.mem.eql(u8, id, "serpapi")) return false;
    return server.available.get(id);
}

/// `POST /provider` (`curator-server.ts:444-460`).
fn providerRoute(server: *Server, peer: *oauth.Peer, arena: Allocator, request: Request) !void {
    const body = (try authorized(server, peer, arena, request)) orelse return;
    const id = stringOf(body, "provider") orelse return sendFailure(peer, arena, 400, "Invalid provider");
    if (id.len == 0) return sendFailure(peer, arena, 400, "Invalid provider");
    if (!isAvailableProvider(server, id)) {
        return sendFailure(peer, arena, 400, try std.fmt.allocPrint(arena, "Provider unavailable: {s}", .{id}));
    }
    try sendOk(peer, arena);
    server.callbacks.on_provider_change(server.callbacks.context, id);
}

fn isCompleted(server: *Server) bool {
    server.lock();
    defer server.unlock();
    return server.state == .completed;
}

/// `POST /search` (`curator-server.ts:462-512`).
fn search(server: *Server, peer: *oauth.Peer, arena: Allocator, request: Request) !void {
    const body = (try authorized(server, peer, arena, request)) orelse return;
    if (isCompleted(server)) return sendFailure(peer, arena, 409, "Session closed");
    const raw_query = stringOf(body, "query") orelse return sendFailure(peer, arena, 400, "Invalid query");
    const query = std.mem.trim(u8, raw_query, " \t\r\n");
    if (query.len == 0) return sendFailure(peer, arena, 400, "Invalid query");
    var requested: ?[]const u8 = null;
    if (body.get("provider")) |value| {
        if (value != .string or value.string.len == 0) return sendFailure(peer, arena, 400, "Invalid provider");
        if (!isAvailableProvider(server, value.string)) {
            return sendFailure(peer, arena, 400, try std.fmt.allocPrint(arena, "Provider unavailable: {s}", .{value.string}));
        }
        requested = value.string;
    }
    server.lock();
    const first_index = server.next_query_index;
    server.next_query_index += 1;
    server.touchHeartbeatLocked();
    server.unlock();

    const outcome = try server.callbacks.on_add_search(server.callbacks.context, arena, query, requested);
    const results: []const Entry = switch (outcome) {
        .ok => |list| list,
        .fail => &.{},
    };
    var failure: ?[]const u8 = switch (outcome) {
        .ok => null,
        .fail => |message| message,
    };
    if (failure == null and results.len == 0) failure = "Search returned no provider results";

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (failure) |message| {
        // The catch branch (`:498-510`): one error entry, in the key order of
        // its object literal.
        const entry: Entry = .{ .answer = "", .results = &.{}, .provider = requested orelse server.default_provider, .@"error" = message };
        server.callbacks.on_add_search_results(server.callbacks.context, &.{.{ .entry = entry, .query_index = first_index, .query = query }});
        try w.print("{{\"ok\":true,\"queryIndex\":{d},\"query\":", .{first_index});
        try writeJsonString(w, query);
        try w.writeAll(",\"answer\":\"\",\"results\":[],\"error\":");
        try writeJsonString(w, message);
        try w.writeAll(",\"provider\":");
        try writeJsonString(w, entry.provider);
        try w.print(",\"entries\":[{{\"queryIndex\":{d},\"query\":", .{first_index});
        try writeJsonString(w, query);
        try w.writeAll(",\"answer\":\"\",\"results\":[],\"error\":");
        try writeJsonString(w, message);
        try w.writeAll(",\"provider\":");
        try writeJsonString(w, entry.provider);
        try w.writeAll("}]}");
        return sendJson(peer, arena, 200, out.written());
    }
    const indexed = try arena.alloc(IndexedEntry, results.len);
    for (results, 0..) |entry, i| {
        var index = first_index;
        if (i != 0) {
            server.lock();
            index = server.next_query_index;
            server.next_query_index += 1;
            server.unlock();
        }
        indexed[i] = .{ .entry = entry, .query_index = index, .query = query };
    }
    server.callbacks.on_add_search_results(server.callbacks.context, indexed);
    try w.writeAll("{\"ok\":true,");
    try writeEntryFields(w, indexed[0].entry);
    try w.print(",\"queryIndex\":{d},\"query\":", .{indexed[0].query_index});
    try writeJsonString(w, query);
    try w.writeAll(",\"entries\":[");
    for (indexed, 0..) |item, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeByte('{');
        try writeEntryFields(w, item.entry);
        try w.print(",\"queryIndex\":{d},\"query\":", .{item.query_index});
        try writeJsonString(w, query);
        try w.writeByte('}');
    }
    try w.writeAll("]}");
    try sendJson(peer, arena, 200, out.written());
}

fn trimmedOrNull(text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

/// `POST /summarize` (`curator-server.ts:514-574`).
fn summarize(server: *Server, peer: *oauth.Peer, arena: Allocator, request: Request) !void {
    const body = (try authorized(server, peer, arena, request)) orelse return;
    if (isCompleted(server)) return sendFailure(peer, arena, 409, "Session closed");
    server.lock();
    const max_exclusive = server.next_query_index;
    server.unlock();
    const selected = (try selectedIndices(arena, body.get("selected"), false, max_exclusive)) orelse
        return sendFailure(peer, arena, 400, "Invalid selection");
    var model: ?[]const u8 = null;
    if (body.get("model")) |value| {
        if (value != .string) return sendFailure(peer, arena, 400, "Invalid model");
        model = trimmedOrNull(value.string);
    }
    var feedback: ?[]const u8 = null;
    if (body.get("feedback")) |value| {
        if (value == .string) feedback = trimmedOrNull(value.string);
    }

    // A newer request supersedes the one in flight (`abortInFlightSummarize`).
    const abort = try server.alloc.create(Abort);
    abort.* = .{};
    var seq: u64 = 0;
    {
        server.lock();
        defer server.unlock();
        if (server.summarize_abort) |old| old.flag.store(true, .release);
        server.summarize_abort = abort;
        server.summarize_seq += 1;
        seq = server.summarize_seq;
    }
    const outcome = server.callbacks.on_summarize(server.callbacks.context, arena, selected, model, feedback, &abort.flag) catch |err| {
        releaseAbort(server, abort);
        return err;
    };
    const aborted = abort.flag.load(.acquire);
    var superseded = false;
    {
        server.lock();
        defer server.unlock();
        superseded = seq != server.summarize_seq or server.completed;
        if (server.summarize_abort == abort) server.summarize_abort = null;
    }
    server.alloc.destroy(abort);
    switch (outcome) {
        .ok => |summary| {
            if (superseded) return sendFailure(peer, arena, 409, "Summarize request superseded");
            var out: std.Io.Writer.Allocating = .init(arena);
            try out.writer.writeAll("{\"ok\":true,\"summary\":");
            try writeJsonString(&out.writer, summary.summary);
            try out.writer.writeAll(",\"meta\":");
            try writeMeta(&out.writer, summary.meta);
            try out.writer.writeByte('}');
            try sendJson(peer, arena, 200, out.written());
        },
        .fail => |message| try sendFailure(peer, arena, if (aborted) 409 else 500, message),
    }
}

/// The request is over: its flag leaves the server, whoever owns it now.
fn releaseAbort(server: *Server, abort: *Abort) void {
    server.lock();
    if (server.summarize_abort == abort) server.summarize_abort = null;
    server.unlock();
    server.alloc.destroy(abort);
}

/// `POST /rewrite` (`curator-server.ts:576-601`).
fn rewrite(server: *Server, peer: *oauth.Peer, arena: Allocator, request: Request) !void {
    const body = (try authorized(server, peer, arena, request)) orelse return;
    if (isCompleted(server)) return sendFailure(peer, arena, 409, "Session closed");
    const raw = stringOf(body, "query") orelse return sendFailure(peer, arena, 400, "Invalid query");
    const query = trimmedOrNull(raw) orelse return sendFailure(peer, arena, 400, "Invalid query");
    server.lock();
    server.touchHeartbeatLocked();
    server.unlock();
    switch (try server.callbacks.on_rewrite_query(server.callbacks.context, arena, query)) {
        .ok => |rewritten| {
            var out: std.Io.Writer.Allocating = .init(arena);
            try out.writer.writeAll("{\"ok\":true,\"query\":");
            try writeJsonString(&out.writer, rewritten);
            try out.writer.writeByte('}');
            try sendJson(peer, arena, 200, out.written());
        },
        .fail => |message| try sendFailure(peer, arena, 500, message),
    }
}

/// `POST /submit` (`curator-server.ts:603-658`).
fn submit(server: *Server, peer: *oauth.Peer, arena: Allocator, request: Request) !void {
    const body = (try authorized(server, peer, arena, request)) orelse return;
    server.lock();
    const max_exclusive = server.next_query_index;
    server.unlock();
    const selected = (try selectedIndices(arena, body.get("selected"), true, max_exclusive)) orelse
        return sendFailure(peer, arena, 400, "Invalid selection");
    var summary: ?[]const u8 = null;
    if (body.get("summary")) |value| {
        if (value != .string) return sendFailure(peer, arena, 400, "Invalid summary");
        summary = trimmedOrNull(value.string);
    }
    var summary_meta: ?SummaryMeta = null;
    if (body.get("summaryMeta")) |value| {
        summary_meta = summaryMetaOf(value) orelse return sendFailure(peer, arena, 400, "Invalid summaryMeta");
    }
    const conflict: ?[]const u8 = blk: {
        server.lock();
        defer server.unlock();
        if (server.state != .searching and server.state != .result_selection) break :blk "Cannot submit in current state";
        if (!server.markCompletedLocked()) break :blk "Session closed";
        break :blk null;
    };
    if (conflict) |message| return sendFailure(peer, arena, 409, message);
    const raw_results = if (body.get("rawResults")) |value| value == .bool and value.bool else false;
    const auto_approve = if (body.get("autoApproveRemainingSearches")) |value| value == .bool and value.bool else false;
    try sendOk(peer, arena);
    server.callbacks.on_submit(server.callbacks.context, .{
        .selected = selected,
        .summary = summary,
        .summary_meta = summary_meta,
        .raw_results = raw_results,
        .auto_approve_remaining_searches = auto_approve,
    });
}

/// `POST /cancel` (`curator-server.ts:660-673`).
fn cancel(server: *Server, peer: *oauth.Peer, arena: Allocator, request: Request) !void {
    const body = (try authorized(server, peer, arena, request)) orelse return;
    server.lock();
    const ended = server.markCompletedLocked();
    server.unlock();
    if (!ended) return sendOk(peer, arena);
    const reason: CancelReason = if (stringOf(body, "reason")) |text|
        (if (std.mem.eql(u8, text, "timeout")) .timeout else .user)
    else
        .user;
    try sendOk(peer, arena);
    server.callbacks.on_cancel(server.callbacks.context, reason);
}
