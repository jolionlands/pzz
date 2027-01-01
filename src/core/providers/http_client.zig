//! Shared HTTP client: auth, retry, SSE streaming, utilities.
//!
//! Providers implement a comptime interface and get connection management,
//! retry with backoff, OAuth refresh, SSE line reading, and error handling
//! for free. Only provider-specific header/body/parsing logic lives outside.
const std = @import("std");
const posix = std.posix;
const iog = @import("iog");
const builtin = @import("builtin");
const PollFd = extern struct { fd: posix.fd_t, events: i16, revents: i16 };
const POLL = if (builtin.os.tag == .windows)
    struct {
        pub const IN: i16 = 0x0300;
        pub const OUT: i16 = 0x0010;
        pub const ERR: i16 = 0x0001;
        pub const HUP: i16 = 0x0002;
        pub const NVAL: i16 = 0x0004;
    }
else
    posix.POLL;
extern "ws2_32" fn WSAPoll(fdArray: [*]PollFd, fds: u32, timeout: i32) callconv(.winapi) i32;
fn pollFds(fds: []PollFd, timeout: i32) !usize {
    if (builtin.os.tag == .windows) {
        const rc = WSAPoll(fds.ptr, @intCast(fds.len), timeout);
        if (rc < 0) return error.PollFailed;
        return @intCast(rc);
    }
    if (builtin.os.tag != .windows) return pollPosix(fds, timeout);
    unreachable;
}

fn pollPosix(fds: []PollFd, timeout: i32) !usize {
    return posix.poll(@ptrCast(fds), timeout);
}
const providers = @import("api.zig");
const auth_mod = @import("auth.zig");
const net_connect = @import("net_connect.zig");
const pi_http_error = @import("pi_http_error.zig");
const audit = @import("../audit.zig");
const utf8 = @import("../utf8.zig");
const el_mod = @import("../event_loop.zig");
const wake_pair = @import("../wake_pair.zig");
pub const EventLoop = el_mod.EventLoop;

/// fd_t sentinel valid on every target (windows fd_t is a HANDLE pointer,
/// so -1 is not representable there).
const invalid_fd: std.posix.fd_t = if (builtin.os.tag == .windows)
    std.os.windows.INVALID_HANDLE_VALUE
else
    -1;

fn fdIsValid(fd: std.posix.fd_t) bool {
    if (builtin.os.tag == .windows) {
        return @intFromPtr(fd) != @intFromPtr(std.os.windows.INVALID_HANDLE_VALUE);
    }
    return fd >= 0;
}
const ElEvent = el_mod.Event;

const base_delay_ms: u64 = 2000;
const max_delay_ms: u64 = 60000;

fn retryDelayMs(attempt: u64) u64 {
    // 2000 * 2^5 already exceeds the cap. Branch before shifting or
    // multiplying so every public u32 retry count is safe, not just 0..3.
    if (attempt >= 5) return max_delay_ms;
    return base_delay_ms * (@as(u64, 1) << @intCast(attempt));
}

// ── The proxy of this run ─────────────────────────────────────────────────

/// The proxy of this run: pi's `httpProxy`.
///
/// The value is set once, at startup, before the first request, and read by
/// the request path. It belongs to the run and not to one client: the
/// providers make their clients in their own modules, and the proxy has to
/// reach all of them.
var run_proxy: std.http.Client.Proxy = undefined;
var run_proxy_set = false;
var proxy_arena: std.heap.ArenaAllocator = undefined;
var proxy_arena_ready = false;

/// Set the proxy of this run.
///
/// `url` is pi's `httpProxy`: one URL for the HTTP and the HTTPS requests,
/// the way pi applies it as `HTTP_PROXY` and `HTTPS_PROXY`. The URL may carry
/// credentials, so it is never printed and never put in an error message: the
/// error names the key, not the value.
pub fn setRunProxy(url: []const u8) !void {
    run_proxy_set = false;
    if (url.len == 0) return error.InvalidProxyUrl;

    // The arena lives as long as the run: the proxy the client reads points
    // into it. It is not freed on purpose, so a client of any provider can
    // use the proxy.
    if (!proxy_arena_ready) {
        proxy_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        proxy_arena_ready = true;
    } else {
        _ = proxy_arena.reset(.retain_capacity);
    }
    const arena = proxy_arena.allocator();

    var env = std.process.Environ.Map.init(arena);
    try env.put("HTTP_PROXY", url);
    try env.put("HTTPS_PROXY", url);

    // The std client reads the proxy the way pi writes it, and it tunnels
    // through it with CONNECT when the request is a TLS one.
    var scratch = std.http.Client{ .allocator = arena, .io = iog.get() };
    defer scratch.deinit();
    try scratch.initDefaultProxies(arena, &env);
    const proxy = scratch.http_proxy orelse return error.InvalidProxyUrl;
    run_proxy = proxy.*;
    run_proxy_set = true;
}

/// Forget the proxy of this run.
pub fn clearRunProxy() void {
    run_proxy_set = false;
}

/// Whether this run has a proxy.
pub fn hasRunProxy() bool {
    return run_proxy_set;
}

/// Apply the proxy of this run to a client.
///
/// The clients that carry the provider traffic are the ones that need it.
pub fn applyRunProxy(client: *std.http.Client) void {
    if (!run_proxy_set) return;
    client.http_proxy = &run_proxy;
    client.https_proxy = &run_proxy;
}

// ── Utility functions ──────────────────────────────────────────────────

pub fn objGet(map: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const val = map.get(key) orelse return null;
    return switch (val) {
        .object => |obj| obj,
        else => null,
    };
}

pub fn strGet(map: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = map.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

pub fn jsonU64(val: ?std.json.Value) u64 {
    const v = val orelse return 0;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else 0,
        .float => |f| if (f >= 0) @intFromFloat(f) else 0,
        else => 0,
    };
}

pub fn sanitizeUtf8(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    return utf8.sanitizeMaybeAlloc(alloc, raw);
}

pub fn writeJsonLossy(alloc: std.mem.Allocator, js: *std.json.Stringify, raw: []const u8) !void {
    try js.write(try utf8.sanitizeMaybeAlloc(alloc, raw));
}

/// Whether a request's own header list already carries a `User-Agent`.
///
/// pi-ai's `getIdentityHeaders` (`utils/identity.js:97-99`) puts one
/// `User-Agent` in the list, and Pi's request path adds no second one, so a pz
/// request that carries an identity has to be sent with exactly one. A caller
/// whose list has none is a request Pi sends none of its own on either (its
/// `postJson` token POST sets only Content-Type and Accept, `pi_oauth.zig`),
/// and it keeps the std client's default — see `retryLoopWithPolicy`.
pub fn hasUserAgent(headers: []const std.http.Header) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "user-agent")) return true;
    }
    return false;
}

// ── Auth management ────────────────────────────────────────────────────

/// Refresh OAuth token for a provider. Tries refresh endpoint first, then
/// falls back to reloading from disk (another process may have refreshed).
pub fn refreshAuth(
    alloc: std.mem.Allocator,
    auth: *auth_mod.Result,
    tag: auth_mod.Provider,
    ca_file: ?[]const u8,
    offline: bool,
    ar: std.mem.Allocator,
) !void {
    const old = auth.auth.oauth;

    if (auth_mod.refreshOAuthForProviderWithHooks(ar, tag, old, .{ .ca_file = ca_file, .offline = offline })) |new_oauth| {
        const auth_ar = auth.arena.allocator();
        const new_access = try auth_ar.dupe(u8, new_oauth.access);
        const new_refresh = try auth_ar.dupe(u8, new_oauth.refresh);
        ar.free(new_oauth.access);
        ar.free(new_oauth.refresh);
        auth.auth = .{ .oauth = .{
            .access = new_access,
            .refresh = new_refresh,
            .expires = new_oauth.expires,
        } };
        return;
    } else |_| {}

    // Refresh failed — reload from disk (another instance may have refreshed)
    var reloaded = auth_mod.loadForProvider(alloc, tag) catch return error.RefreshFailed;
    switch (reloaded.auth) {
        .oauth => |oauth| {
            const now = iog.unixMilli();
            if (now < oauth.expires) {
                auth.deinit();
                auth.* = reloaded;
                return;
            }
        },
        else => {}, // .api_key: no expiry to check, reload cannot help
    }
    reloaded.deinit();
    return error.RefreshFailed;
}

/// Proactive pre-request refresh: if token looks expired, try refreshing.
/// When refresh fails AND the token is expired, propagates the error
/// (sending an expired token is pointless). When the token might still
/// be valid, logs and continues.
pub fn tryProactiveRefresh(
    alloc: std.mem.Allocator,
    auth: *auth_mod.Result,
    tag: auth_mod.Provider,
    ca_file: ?[]const u8,
    offline: bool,
    ar: std.mem.Allocator,
) !void {
    if (auth.auth != .oauth) return;
    const now = iog.unixMilli();
    if (now < auth.auth.oauth.expires) return;
    refreshAuth(alloc, auth, tag, ca_file, offline, ar) catch |err| {
        // Token is expired and refresh failed — no point sending it
        if (now >= auth.auth.oauth.expires) return err;
        // Proactive refresh failed but token not yet expired — continue with current token.
    };
}

// ── Retry loop ─────────────────────────────────────────────────────────

/// Interruptible sleeper backed by EventLoop.
/// Registers a cancel pipe fd and uses EventLoop.wait with timeout
/// for both backoff delays and cancel responsiveness.
pub const RealSleeper = struct {
    cancel_fd: std.posix.fd_t = invalid_fd,
    el: ?*EventLoop = null,

    /// Wait using EventLoop with timeout. The cancel fd (if set) is
    /// already registered with the event loop, so a cancel signal
    /// will interrupt the wait immediately.
    /// Falls back to poll on cancel_fd when no event loop is available.
    pub fn sleep(self: *RealSleeper, ms: u64) void {
        const timeout: i32 = if (ms > std.math.maxInt(i32))
            std.math.maxInt(i32)
        else
            @intCast(ms);

        if (self.el) |el| {
            var buf: [el_mod.max_events]ElEvent = undefined;
            _ = el.wait(timeout, &buf) catch return;
            return;
        }

        // Always poll on cancel_fd — never use Thread.sleep.
        // If cancel_fd is not set, use a process-wide wake pair (pipe2 on
        // posix, loopback UDP socketpair on windows — wake_pair.zig) whose
        // write end is never written, so poll simply times out (closing it
        // would HUP the read end).
        const fd = if (fdIsValid(self.cancel_fd)) self.cancel_fd else selfPipeFd();
        var fds = [1]PollFd{.{
            .fd = wake_pair.asSocket(fd),
            .events = POLL.IN,
            .revents = 0,
        }};
        _ = pollFds(&fds, timeout) catch return;
    }

    /// Return the read end of a process-wide wake pair used as a pollable fd
    /// when no cancel_fd or event loop is available. The write end is
    /// intentionally leaked — never written, so poll simply times out.
    fn selfPipeFd() std.posix.fd_t {
        const S = struct {
            var fd: std.posix.fd_t = invalid_fd;
            var mu: std.Io.Mutex = .init;
        };
        // Fast path: already initialized.
        if (fdIsValid(@atomicLoad(std.posix.fd_t, &S.fd, .acquire))) return S.fd;
        // Uncancelable: a short section, and two callers that both went on would each make
        // a wake pair and leak one.
        S.mu.lockUncancelable(iog.get());
        defer S.mu.unlock(iog.get());
        // Double-check after acquiring lock.
        if (fdIsValid(S.fd)) return S.fd;
        const pair = wake_pair.make() catch return invalid_fd;
        @atomicStore(std.posix.fd_t, &S.fd, pair[0], .release);
        return pair[0];
    }
};

/// Execute the retry loop: connect, send, receive head, handle 401/429/5xx.
///
/// On 401 with OAuth, refreshes the token and calls `rebuildHdrs` to get
/// new provider-specific headers before retrying. On 401 without OAuth,
/// propagates immediately (no retry).
pub fn retryLoop(
    stream: anytype,
    http: *std.http.Client,
    uri: std.Uri,
    body: []const u8,
    hdrs: *std.ArrayListUnmanaged(std.http.Header),
    auth: *auth_mod.Result,
    alloc: std.mem.Allocator,
    tag: auth_mod.Provider,
    ca_file: ?[]const u8,
    offline: bool,
    ar: std.mem.Allocator,
    sleeper: anytype,
    rebuildHdrs: *const fn (*auth_mod.Result, std.mem.Allocator) anyerror!std.ArrayListUnmanaged(std.http.Header),
    cancel: ?*providers.CancelPoll,
) !void {
    return retryLoopWithPolicy(stream, http, uri, body, hdrs, auth, alloc, tag, ca_file, offline, ar, sleeper, rebuildHdrs, cancel, .{});
}

const pi_retry = @import("pi_retry.zig");

fn statusDelay(head: std.http.Client.Response.Head, attempt: u64, policy: RequestPolicy) !?u64 {
    const status: u16 = @intFromEnum(head.status);
    const settings = providers.start_interrupt.provider_retry;
    const budget = settings.max_retries orelse {
        if (attempt >= policy.max_retries or !(status == 429 or (status >= 500 and status < 600))) return null;
        return retryDelayMs(attempt);
    };
    // Never replay successful requests, redirects or authentication exchanges.
    if (attempt >= budget or status < 400 or status == 401) return null;
    var failure: pi_retry.Failure = .{ .status = status, .retry_index = @intCast(attempt) };
    var milliseconds: ?[]const u8 = null;
    var retry_after: ?[]const u8 = null;
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "x-should-retry")) {
            if (std.mem.eql(u8, h.value, "true")) failure.should_retry = true;
            if (std.mem.eql(u8, h.value, "false")) failure.should_retry = false;
        } else if (std.ascii.eqlIgnoreCase(h.name, "retry-after-ms")) {
            milliseconds = h.value;
        } else if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            retry_after = h.value;
        }
    }
    if (milliseconds != null or retry_after != null) {
        failure.server_delay_ms = pi_retry.serverDelayMs(milliseconds, retry_after, iog.unixMilli());
    }
    var seed: u16 = undefined;
    iog.randomBytes(std.mem.asBytes(&seed));
    switch (pi_retry.step(settings, budget - @as(u32, @intCast(attempt)), failure, &.{}, @as(f64, @floatFromInt(seed)) / 65536)) {
        .fail => return null,
        .server_delay_exceeded => return error.ProviderRetryDelayExceeded,
        .retry_after_ms => |delay| {
            // After the provider cap, match Node's setTimeout overflow behavior
            // even if the cap was explicitly disabled.
            if (delay > std.math.maxInt(i32)) return 1;
            return @intFromFloat(delay);
        },
    }
}

/// The std client reports a failed socket as a bare `ReadFailed` or
/// `WriteFailed` and keeps the cause on the connection (`std/http/Client.zig`,
/// `Request.receiveHead`: "the `Connection.getReadError` method ... can be
/// used to get more detailed information"). A reset or timeout while the
/// request is sent or its head is awaited (a VPN switch, a dropped Wi-Fi) has
/// to reach `pi_http_error.transportText` as that socket error, so the turn
/// gets "Connection error." and the retry. A failure with no socket cause (TLS
/// record, decoder) keeps its bare name and its fatal path.
pub const SocketCause = std.Io.net.Stream.Reader.Error || std.Io.net.Stream.Writer.Error || error{ ReadFailed, WriteFailed, SendProgressUnknown };

pub fn readCause(conn: ?*const std.http.Client.Connection) SocketCause {
    if (net_connect.blind) return error.SendProgressUnknown;
    const c = conn orelse return error.ReadFailed;
    return c.stream_reader.err orelse error.ReadFailed;
}

pub fn writeCause(conn: ?*const std.http.Client.Connection) SocketCause {
    if (net_connect.blind) return error.SendProgressUnknown;
    const c = conn orelse return error.WriteFailed;
    return c.stream_writer.err orelse error.WriteFailed;
}

fn checkCanceled(cancel: ?*providers.CancelPoll) !void {
    if (cancel) |c| if (c.isCanceled()) return error.Canceled;
    if (providers.start_interrupt.cancel) |c| if (c.isCanceled()) return error.Canceled;
}

pub const RequestPolicy = struct {
    /// HTTP status retry budget; zero disables 429/5xx retries.
    /// Keeps the native default and the existing OAuth refresh attempt accounting.
    max_retries: u32 = 3,
    /// Refuse redirects before processing Location or replaying headers.
    reject_redirects: bool = false,
};

pub fn retryLoopWithPolicy(
    stream: anytype,
    http: *std.http.Client,
    uri: std.Uri,
    body: []const u8,
    hdrs: *std.ArrayListUnmanaged(std.http.Header),
    auth: *auth_mod.Result,
    alloc: std.mem.Allocator,
    tag: auth_mod.Provider,
    ca_file: ?[]const u8,
    offline: bool,
    ar: std.mem.Allocator,
    sleeper: anytype,
    rebuildHdrs: *const fn (*auth_mod.Result, std.mem.Allocator) anyerror!std.ArrayListUnmanaged(std.http.Header),
    cancel: ?*providers.CancelPoll,
    policy: RequestPolicy,
) !void {
    // The proxy of the run reaches every provider: the clients are made in
    // the provider modules, and the request path is the one place all of them
    // come through.
    applyRunProxy(http);
    // NET-1: the connect deadline is Pi's (undici's 10 s), applied to the io
    // of this one request path. A `baseUrl` that drops packets is a
    // connection error in 10 s, not a minute of silence.
    http.io = net_connect.boundedIo(http.io);

    // Proactive refresh: check token expiry before first attempt
    try tryProactiveRefresh(alloc, auth, tag, ca_file, offline, ar);

    // OAuth refresh continues this same counter, including when the public
    // u32 retry budget is exhausted. Widen rather than wrap or clamp it.
    var attempt: u64 = 0;
    var did_refresh = false;
    while (true) {
        try checkCanceled(cancel);

        var options: std.http.Client.RequestOptions = .{
            .extra_headers = hdrs.items,
            .keep_alive = false,
            // SSE streams must not be compressed: we read lines incrementally
            // and gzip content-encoding destroys the SSE framing.
            //
            // `user_agent`: the std client writes `zig/<version> (std.http)` of
            // its own beside whatever `extra_headers` holds. When the list
            // already carries pz's (`identity.zig`, Pi's `identity.js:98`), the
            // request must reach the wire with that one header only — Pi sends
            // one — so the std default is omitted. A request with no
            // `User-Agent` of pz's keeps the std default, which is what Pi's
            // equivalent path does: its `postJson` token POST sets only
            // Content-Type and Accept (`pi_oauth.zig:516-524`) and Node's
            // undici fills in its own `user-agent: node` (measured on Node
            // v20.19.2). One header either way, never two and never none.
            .headers = .{
                .accept_encoding = .omit,
                .user_agent = if (hasUserAgent(hdrs.items)) .omit else .default,
            },
        };
        if (policy.reject_redirects) options.redirect_behavior = .not_allowed;
        // The only `error.Timeout` this call can raise is the connect: the
        // request has no connection yet. Report it as the connection failure
        // it is, so a user sees `Connection error. Could not reach <host>.`
        // and not pi's `Request timed out.`, which is about a live request.
        stream.req = http.request(.POST, uri, options) catch |err| switch (err) {
            error.Timeout => return error.ConnectTimedOut,
            else => |e| return e,
        };

        // The request holds a connection in the http client's pool. Every
        // error path below has to release it: a request that is still active
        // when the client is deinited trips the client's own assert ("There
        // are still active requests") and takes the process down. The paths
        // that hand the response to the caller clear the flag instead.
        var release_req = true;
        defer if (release_req) {
            // A failed write can leave the reader in .ready; the damaged
            // connection must not go back to the pool for the next turn.
            if (stream.req.connection) |conn| conn.closing = true;
            stream.req.deinit();
        };

        stream.req.transfer_encoding = .{ .content_length = body.len };
        net_connect.queued = body.len;
        defer net_connect.queued = 0;
        // Every write below fails only with `WriteFailed`; the cause is on the
        // connection.
        var bw = stream.req.sendBodyUnflushed(&stream.send_buf) catch return writeCause(stream.req.connection);
        bw.writer.writeAll(body) catch return writeCause(stream.req.connection);
        bw.end() catch return writeCause(stream.req.connection);
        stream.req.connection.?.flush() catch return writeCause(stream.req.connection);
        net_connect.queued = 0;

        stream.response = stream.req.receiveHead(&stream.redir_buf) catch |err| switch (err) {
            error.ReadFailed => return readCause(stream.req.connection),
            else => |e| return e,
        };
        const status_int: u16 = @intFromEnum(stream.response.head.status);

        // On 401 without OAuth: no refresh possible, propagate immediately.
        // The response belongs to the caller now, so the request must stay
        // alive.
        if (status_int == 401 and auth.auth != .oauth) {
            release_req = false;
            break;
        }

        // On 401 with OAuth, try refreshing token once
        if (status_int == 401 and auth.auth == .oauth and !did_refresh) {
            did_refresh = true;
            if (refreshAuth(alloc, auth, tag, ca_file, offline, ar)) {
                try drainResponse(stream, ar);
                stream.req.deinit();
                release_req = false;
                hdrs.* = try rebuildHdrs(auth, ar);
                // A token refresh does not consume an explicit Pi retry.
                if (providers.start_interrupt.provider_retry.max_retries == null) attempt += 1;
                continue;
            } else |_| {
                return error.RefreshFailed;
            }
        }

        const delay = try statusDelay(stream.response.head, attempt, policy) orelse {
            release_req = false;
            break;
        };

        try drainResponse(stream, ar);
        stream.req.deinit();
        release_req = false;

        attempt += 1;
        try checkCanceled(cancel);
        // A deadline can expire while there is no socket for the watchdog
        // to interrupt. Bound each sleep when startup has a cancellation poll.
        var left = delay;
        while (left > 0) {
            const chunk = if (providers.start_interrupt.cancel != null) @min(left, 50) else left;
            sleeper.sleep(chunk);
            try checkCanceled(cancel);
            left -= chunk;
        }
    }
}

pub fn drainResponse(stream: anytype, ar: std.mem.Allocator) error{OutOfMemory}!void {
    const rdr = stream.response.reader(&stream.transfer_buf);
    _ = rdr.allocRemaining(ar, .limited(16384)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {}, // I/O errors acceptable: response body being discarded before retry
    };
}

// ── Base URL parsing for custom endpoints ──────────────────────────────

/// The parts of a custom endpoint's base URL.
///
/// The built-in clients have their host and path hard-wired. A provider the
/// user configures names its own, so the same split the OpenAI-compatible
/// client uses lives here: scheme, host, port, and the path prefix the
/// endpoint puts in front of its route.
pub const BaseUrl = struct {
    scheme: []const u8 = "https",
    host: []const u8 = "",
    port: ?u16 = null,
    /// The path prefix, without a leading or trailing slash.
    prefix: []const u8 = "",

    pub fn parse(url: []const u8) BaseUrl {
        var self = BaseUrl{};
        if (url.len == 0) return self;

        // A base URL carries neither query nor fragment; cut them off so they
        // can never end up inside the path.
        var rest = url;
        if (std.mem.indexOfAny(u8, rest, "?#")) |cut| rest = rest[0..cut];

        if (std.mem.indexOf(u8, rest, "://")) |at| {
            self.scheme = rest[0..at];
            rest = rest[at + 3 ..];
        }

        var authority = rest;
        if (std.mem.indexOfScalar(u8, rest, '/')) |at| {
            authority = rest[0..at];
            self.prefix = rest[at + 1 ..];
            // A trailing slash would otherwise double up when the route is
            // appended.
            if (self.prefix.len > 0 and self.prefix[self.prefix.len - 1] == '/') {
                self.prefix = self.prefix[0 .. self.prefix.len - 1];
            }
        }

        // Credentials in the URL are never sent; drop any userinfo.
        if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority = authority[at + 1 ..];

        self.host = authority;
        if (splitPort(authority)) |split| {
            self.host = split.host;
            self.port = split.port;
        }
        return self;
    }

    pub fn supportedScheme(self: BaseUrl) bool {
        return std.ascii.eqlIgnoreCase(self.scheme, "http") or
            std.ascii.eqlIgnoreCase(self.scheme, "https");
    }

    /// The request path: the prefix plus `route`. `route` starts with a
    /// slash. The result is owned by the caller.
    pub fn path(self: BaseUrl, alloc: std.mem.Allocator, route: []const u8) ![]u8 {
        if (self.prefix.len == 0) return alloc.dupe(u8, route);
        return std.fmt.allocPrint(alloc, "/{s}{s}", .{ self.prefix, route });
    }
};

/// `host` or `host:port`, written into `buf`: the endpoint a report names.
/// Null when the name does not fit, which only drops the name, never the
/// message around it.
pub fn hostPort(base: BaseUrl, buf: []u8) ?[]const u8 {
    if (base.host.len == 0) return null;
    if (base.port) |port| return std.fmt.bufPrint(buf, "{s}:{d}", .{ base.host, port }) catch null;
    if (base.host.len > buf.len) return null;
    @memcpy(buf[0..base.host.len], base.host);
    return buf[0..base.host.len];
}

const PortSplit = struct {
    host: []const u8,
    port: u16,
};

/// Splits `host:port`, ignoring the colons of a bracketed IPv6 literal.
fn splitPort(authority: []const u8) ?PortSplit {
    const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return null;
    if (std.mem.indexOfScalar(u8, authority, ']')) |bracket| {
        if (colon < bracket) return null;
    }
    const digits = authority[colon + 1 ..];
    if (digits.len == 0 or digits.len > 5) return null;
    var port: u16 = 0;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
        port = port * 10 + (c - '0');
    }
    return .{ .host = authority[0..colon], .port = port };
}

// ── Error body handling ────────────────────────────────────────────────

/// Read and format error body from non-200 response. Provider-specific
/// `extractMsg` extracts a human-readable message from the raw body;
/// pass `null` to use the full body.
///
/// The text is pi's (`error-body.js` `formatProviderError`): the status and
/// the provider's own message. `secrets` are the credentials the request
/// carried; they are removed by value, so a message that merely mentions a
/// key field stays readable and the credential itself does not.
pub fn formatErrBody(
    stream: anytype,
    ar: std.mem.Allocator,
    extractMsg: ?*const fn ([]const u8) ?[]const u8,
    secrets: []const []const u8,
) !void {
    stream.err_mode = true;
    var decomp: std.http.Decompress = undefined;
    var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const rdr = stream.response.readerDecompressing(
        &stream.transfer_buf,
        &decomp,
        &decomp_buf,
    );
    const err_body = rdr.allocRemaining(ar, .limited(16384)) catch
        try ar.dupe(u8, "unknown error");
    const status_int: u16 = @intFromEnum(stream.response.head.status);
    const safe_body = sanitizeUtf8(ar, err_body) catch "unknown error";
    const msg = if (extractMsg) |f| (f(safe_body) orelse safe_body) else safe_body;
    const redacted = try redactSecretsAlloc(ar, msg, secrets);
    stream.err_text = try std.fmt.allocPrint(ar, "{d} {s}", .{ status_int, redacted });
}

/// Read the error body and compose Pi 1.4.0's text for a dialect
/// (`pi_http_error.format`), then remove the credentials by value.
///
/// A Pi-profile run shows what pi shows. The dialect decides how the provider's
/// error object becomes text: `anthropic-messages` prints the Anthropic SDK's
/// message, `google-generative-ai` the @google/genai one,
/// `openai-responses`/`azure-openai-responses` the openai SDK's error under
/// the provider's prefix. The one deliberate difference from pi is that the
/// credential an endpoint echoes back is replaced by the audit trail's marker
/// (PROV-3), never printed.
pub fn formatPiErrBody(
    stream: anytype,
    ar: std.mem.Allocator,
    kind: pi_http_error.Kind,
    provider: []const u8,
    secrets: []const []const u8,
) !void {
    stream.err_mode = true;
    const head = stream.response.head;
    // Read the head's content-type before the body reader consumes anything:
    // the SDKs make the same JSON/non-JSON decision before they parse.
    const json_content_type = contentTypeIsJson(head);
    var decomp: std.http.Decompress = undefined;
    var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const rdr = stream.response.readerDecompressing(
        &stream.transfer_buf,
        &decomp,
        &decomp_buf,
    );
    const body = rdr.allocRemaining(ar, .limited(pi_http_error.max_body_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.ErrorBodyTooLarge,
        else => return err,
    };
    if (body.len > pi_http_error.max_body_bytes) return error.ErrorBodyTooLarge;
    const status: u16 = @intFromEnum(head.status);
    const text = try pi_http_error.format(ar, kind, .{
        .status = status,
        .status_text = head.status.phrase() orelse "",
        .body = body,
        .json_content_type = json_content_type,
        .provider = provider,
    });
    stream.err_text = try redactSecretsAlloc(ar, text, secrets);
}

/// `content-type` carries JSON — the @google/genai client's own test before it
/// parses an error body (`throwErrorIfNotOK` in the vendored client).
fn contentTypeIsJson(head: std.http.Client.Response.Head) bool {
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "content-type")) continue;
        return std.mem.indexOf(u8, h.value, "application/json") != null;
    }
    return false;
}

/// The credential strings a request carried, so an error report redacts them
/// by value instead of redacting the provider's whole message.
/// pi shows the provider's own error text; pz keeps that text and removes the
/// one secret an endpoint may echo back.
pub fn credentialTexts(ar: std.mem.Allocator, auth: *auth_mod.Result) ![]const []const u8 {
    return switch (auth.auth) {
        .api_key => |key| if (key.len == 0) try ar.dupe([]const u8, &.{}) else try ar.dupe([]const u8, &.{key}),
        .oauth => |oauth| try ar.dupe([]const u8, &.{ oauth.access, oauth.refresh }),
    };
}

/// `text` with every occurrence of a secret replaced by the audit trail's
/// `[secret:<hash>]` marker, so the credential is as unreadable in a report as
/// it is in the log and the rest of the message stays readable.
pub fn redactSecretsAlloc(ar: std.mem.Allocator, text: []const u8, secrets: []const []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(ar);
    var rest = text;
    while (rest.len > 0) {
        var next: ?struct { at: usize, secret: []const u8 } = null;
        for (secrets) |secret| {
            if (secret.len == 0) continue;
            const at = std.mem.indexOf(u8, rest, secret) orelse continue;
            if (next == null or at < next.?.at) next = .{ .at = at, .secret = secret };
        }
        const hit = next orelse {
            try out.appendSlice(ar, rest);
            break;
        };
        try out.appendSlice(ar, rest[0..hit.at]);
        const marker = try audit.redactTextAlloc(ar, hit.secret, .secret);
        defer ar.free(marker);
        try out.appendSlice(ar, marker);
        rest = rest[hit.at + hit.secret.len ..];
    }
    return out.toOwnedSlice(ar);
}

// ── SSE next() implementation ──────────────────────────────────────────

/// Hard cap on a single SSE line when it exceeds the reader's fixed transfer
/// buffer (16 KiB). Keeps runaway streams bounded while allowing large tool
/// argument or reasoning deltas (commonly > 16 KiB) to stream cleanly.
pub const default_max_sse_line_bytes: usize = 4 * 1024 * 1024;

pub const SseLine = struct {
    slice: []const u8,
    owned: bool = false,

    pub fn deinit(self: SseLine, alloc: std.mem.Allocator) void {
        if (self.owned) alloc.free(self.slice);
    }
};

/// Reads one '\n'-delimited SSE line up to `max_bytes`.
/// Fast path returns a zero-copy slice directly from `rdr`'s buffer.
/// When a line spans beyond `rdr`'s fixed transfer buffer, accumulates chunks
/// into `alloc` until '\n' or EOF, returning `error.StreamTooLong` only if
/// the assembled line exceeds `max_bytes`.
pub fn readSseLine(
    alloc: std.mem.Allocator,
    rdr: *std.Io.Reader,
    max_bytes: usize,
) error{ ReadFailed, StreamTooLong, OutOfMemory }!?SseLine {
    // takeDelimiter consumes the '\n' it stops at. takeDelimiterExclusive
    // leaves the delimiter in the buffer, so the next read starts on it,
    // returns an empty line, and the SSE loop never ends.
    if (rdr.takeDelimiter('\n')) |maybe_line| {
        const line = maybe_line orelse return null;
        if (line.len > max_bytes) return error.StreamTooLong;
        return .{ .slice = line, .owned = false };
    } else |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
        error.StreamTooLong => {},
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    while (true) {
        const chunk = rdr.buffered();
        if (chunk.len == 0) return error.StreamTooLong;
        if (chunk.len > max_bytes - out.items.len) return error.StreamTooLong;
        try out.appendSlice(alloc, chunk);
        rdr.toss(chunk.len);

        if (rdr.takeDelimiter('\n')) |maybe_tail| {
            if (maybe_tail) |tail| {
                if (tail.len > max_bytes - out.items.len) return error.StreamTooLong;
                try out.appendSlice(alloc, tail);
            }
            return .{ .slice = try out.toOwnedSlice(alloc), .owned = true };
        } else |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
            error.StreamTooLong => continue,
        }
    }
}

/// Shared `next()` implementation for SSE streams. Handles pending events,
/// error mode, arena reset, and SSE line reading. Delegates actual data
/// parsing to the provider-specific `parseSseData` method.
///
/// Ownership contract: event data (text, thinking, tool_call slices) points
/// into the stream's arena. The arena resets on each `next()` call, so callers
/// MUST consume or dupe event data before calling `next()` again.
pub fn sseNext(self: anytype) anyerror!?providers.Event {
    if (self.pending) |ev| {
        self.pending = null;
        return ev;
    }
    if (self.queue.items.len > 0) return self.queue.orderedRemove(0);

    if (self.done) return null;

    if (self.err_mode) {
        self.err_mode = false;
        self.done = true;
        self.pending = .{ .stop = .{ .reason = .err } };
        return .{ .err = self.err_text orelse "unknown error" };
    }

    // Reset per-frame arena: previous event strings already consumed by caller.
    _ = self.arena.reset(.retain_capacity);

    while (true) {
        const rdr = self.body_rdr orelse {
            self.done = true;
            return null;
        };

        const maybe_line = readSseLine(self.alloc, rdr, self.max_line_bytes) catch |err| switch (err) {
            error.ReadFailed => {
                self.done = true;
                return null;
            },
            error.StreamTooLong => {
                // An incomplete event must not disappear and let a later
                // record make the provider response look successful.
                self.done = true;
                return error.StreamTooLong;
            },
            error.OutOfMemory => {
                self.done = true;
                return error.OutOfMemory;
            },
        };
        const line = maybe_line orelse {
            self.done = true;
            return null;
        };
        defer line.deinit(self.alloc);

        const raw = std.mem.trimEnd(u8, line.slice, "\r");
        if (try processSseLine(self, raw)) |ev| return ev;
    }
}

/// Process a single SSE line. Returns an event if one was parsed, null to continue.
fn processSseLine(self: anytype, raw: []const u8) anyerror!?providers.Event {
    const data = if (std.mem.startsWith(u8, raw, "data: "))
        raw["data: ".len..]
    else if (std.mem.startsWith(u8, raw, "data:"))
        std.mem.trimStart(u8, raw["data:".len..], " ")
    else
        return null;

    if (std.mem.eql(u8, data, "[DONE]")) return null;

    // pi-ai `onProviderStreamEvent`: once per raw provider event, before this
    // dialect's decoder sees it. `[DONE]` is SSE's own sentinel, not an event.
    emitProviderEvent(self, data);

    const ar = self.arena.allocator();
    const data_copy = try ar.dupe(u8, data);

    const ev = self.parseSseData(data_copy) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return ev;
}

// ── pi-ai `onProviderStreamEvent` ──────────────────────────────────────

/// One armed observer: the caller's observer and a copy of the model the
/// request named, heap-allocated so the request may be gone by the first event.
pub const ObserverSlot = struct {
    observer: providers.StreamObserver,
    provider: []u8,
    model: []u8,
};

/// Arms a stream's `onProviderStreamEvent` observer from the request's options.
///
/// Called by every client when it builds its stream. A request that names no
/// observer arms nothing and costs nothing. On error the stream is left
/// unarmed, so the caller's cleanup path has nothing extra to do.
pub fn armObserver(stream: anytype, alloc: std.mem.Allocator, req: providers.Request) std.mem.Allocator.Error!void {
    const observer = req.opts.on_provider_stream_event orelse return;
    const slot = try alloc.create(ObserverSlot);
    errdefer alloc.destroy(slot);
    slot.* = .{
        .observer = observer,
        .provider = try alloc.dupe(u8, req.provider orelse ""),
        .model = try alloc.dupe(u8, req.model),
    };
    stream.observer = slot;
}

/// Releases a stream's armed observer, if any.
pub fn dropObserver(stream: anytype, alloc: std.mem.Allocator) void {
    const slot = stream.observer orelse return;
    alloc.free(slot.provider);
    alloc.free(slot.model);
    alloc.destroy(slot);
    stream.observer = null;
}

/// Hands one raw provider event to the armed observer.
///
/// An observer that fails cannot break the stream: the error is dropped, the
/// way a watch never steers the turn. (pi awaits its observer inside the
/// stream's own try block; pz's rule is that an observer is never a
/// participant, so a broken exporter cannot end a reply.)
fn emitProviderEvent(self: anytype, data: []const u8) void {
    const slot = self.observer orelse return;
    slot.observer.call(slot.observer.ctx, .{
        .raw = data,
        .model = slot.model,
        .provider = slot.provider,
    }) catch {};
}

// ── Shared JSON error extraction ───────────────────────────────────────

/// Extract "message" from JSON error bodies. Works for both Anthropic
/// `{"type":"error","error":{"message":"..."}}` and OpenAI
/// `{"error":{"message":"..."}}` formats.
///
/// Handles escaped quotes in the message value by scanning for the
/// closing unescaped `"`.
pub fn extractJsonErrMsg(body: []const u8) ?[]const u8 {
    const needle = "\"message\":\"";
    const start = (std.mem.indexOf(u8, body, needle) orelse return null) + needle.len;
    // Scan for unescaped closing quote
    var i: usize = start;
    while (i < body.len) : (i += 1) {
        if (body[i] == '\\') {
            i += 1; // skip escaped char
            continue;
        }
        if (body[i] == '"') {
            const msg = body[start..i];
            return if (msg.len > 0) msg else null;
        }
    }
    return null;
}

// ── SseClient generic ─────────────────────────────────────────────────

/// Comptime generic that provides a shared Client + SseStream for any
/// provider. Config must supply:
///   - `provider_tag: auth_mod.Provider` — .anthropic or .openai
///   - `api_host: []const u8`, `api_path: []const u8`
///   - `ExtFields: type` — provider-specific SseStream fields
///   - `ext_init: fn() ExtFields` — initializer for ext fields
///   - `ext_deinit: fn(*Self, std.mem.Allocator) void` — cleanup
///   - `ext_reset: fn(*Self) void` — reset for test reuse
///   - `buildAuthHeaders: fn(*auth_mod.Result, std.mem.Allocator) anyerror!HdrList`
///   - `buildBody: fn(std.mem.Allocator, providers.Request) ![]u8`
///   - `parseSseData: fn(*Self, []const u8) anyerror!?providers.Event`
///
/// A provider whose headers depend on the request (the Anthropic beta
/// header, which the request's tools and thinking level decide) also
/// declares `buildAuthHeadersFor: fn(*auth_mod.Result, providers.Request,
/// std.mem.Allocator) anyerror!HdrList`; that one builds the headers.
pub fn SseClient(comptime Cfg: type) type {
    return struct {
        const Self = @This();

        pub const Stream = SseStream(Cfg);

        alloc: std.mem.Allocator,
        auth: auth_mod.Result,
        provider: providers.Provider = .{ .vt = &provider_vt },
        http: std.http.Client,
        ca_file: ?[]u8,
        /// The endpoint of the request: the host `Cfg` ships with, or the
        /// `baseUrl` a models.json entry patched the provider with. `base`
        /// borrows `base_url`, which is why the string is kept next to it.
        base_url: ?[]u8 = null,
        base: BaseUrl = BaseUrl.parse(Cfg.default_base_url),
        /// `--offline`: no token refresh, which would be a request to the auth server.
        offline: bool = false,
        el: ?*EventLoop = null,
        cancel: ?*providers.CancelPoll = null,

        /// The endpoint `Cfg` ships with: the provider's own host and route.
        fn builtinBase() BaseUrl {
            return BaseUrl.parse(Cfg.default_base_url);
        }

        pub fn init(alloc: std.mem.Allocator, hooks: auth_mod.Hooks) !Self {
            var auth_res = try auth_mod.loadForProviderWithHooks(alloc, Cfg.provider_tag, hooks);
            errdefer auth_res.deinit();
            const ca_dup = if (hooks.ca_file) |path| try alloc.dupe(u8, path) else null;
            errdefer if (ca_dup) |path| alloc.free(path);
            return .{
                .alloc = alloc,
                .auth = auth_res,
                .http = .{ .allocator = alloc, .io = iog.get() },
                .ca_file = ca_dup,
                .base = builtinBase(),
                .offline = hooks.offline,
            };
        }

        /// Client over a credential the caller already resolved (`--api-key`),
        /// without reading stored or environment credentials. Takes ownership
        /// of `auth_res`, including on error.
        pub fn initWithAuth(alloc: std.mem.Allocator, auth_res: auth_mod.Result, ca_file: ?[]const u8) !Self {
            var owned = auth_res;
            errdefer owned.deinit();
            const ca_dup = if (ca_file) |path| try alloc.dupe(u8, path) else null;
            errdefer if (ca_dup) |path| alloc.free(path);
            return .{
                .alloc = alloc,
                .auth = owned,
                .http = .{ .allocator = alloc, .io = iog.get() },
                .ca_file = ca_dup,
                .base = builtinBase(),
            };
        }

        /// Point the client at `url` instead of the host `Cfg` ships with.
        ///
        /// pi's models.json `baseUrl` reaches the provider's built-in models as
        /// well as its own (`model-config.js`: "Also applies to the provider's
        /// built-in models"), so a profile that patches the built-in provider's
        /// endpoint is called where it says. The route is the one `Cfg` names,
        /// appended to the base the way the provider's SDK appends it. A URL
        /// without a host, or with a scheme pz cannot speak, is refused here
        /// rather than on the first turn.
        pub fn setBaseUrl(self: *Self, url: []const u8) !void {
            const owned = try self.alloc.dupe(u8, url);
            errdefer self.alloc.free(owned);
            const base = BaseUrl.parse(owned);
            if (base.host.len == 0) return error.InvalidEndpoint;
            if (!base.supportedScheme()) return error.InvalidEndpoint;
            if (self.base_url) |old| self.alloc.free(old);
            self.base_url = owned;
            self.base = base;
        }

        pub fn deinit(self: *Self) void {
            self.http.deinit();
            self.auth.deinit();
            if (self.ca_file) |path| self.alloc.free(path);
            if (self.base_url) |url| self.alloc.free(url);
        }

        pub fn isSub(self: *const Self) bool {
            return self.auth.auth == .oauth;
        }

        /// The host this client posts to, for a report that has to name it
        /// (`Provider.Vt.endpoint`).
        fn endpointName(p: *providers.Provider, buf: []u8) ?[]const u8 {
            const self: *Self = @alignCast(@fieldParentPtr("provider", p));
            return hostPort(self.base, buf);
        }

        const provider_vt = providers.Provider.Vt{
            .start = providerStart,
            .endpoint = endpointName,
        };

        /// The request's headers. A provider whose headers depend on the
        /// request declares `buildAuthHeadersFor`; the others build the same
        /// headers for every request.
        fn buildHeaders(
            auth: *auth_mod.Result,
            req: providers.Request,
            ar: std.mem.Allocator,
        ) anyerror!std.ArrayListUnmanaged(std.http.Header) {
            if (@hasDecl(Cfg, "buildAuthHeadersFor")) {
                return Cfg.buildAuthHeadersFor(auth, req, ar);
            }
            return Cfg.buildAuthHeaders(auth, ar);
        }

        fn providerStart(p: *providers.Provider, req: providers.Request) anyerror!*providers.Stream {
            // The client is recovered from the address of its own `provider`
            // field: `Provider` is not the first field of the client, so a
            // pointer cast would read another field's bytes as the allocator.
            const self: *Self = @alignCast(@fieldParentPtr("provider", p));
            const stream = try self.alloc.create(Stream);
            stream.* = Stream.initFields(self.alloc);
            errdefer {
                stream.arena.deinit();
                self.alloc.destroy(stream);
            }
            // pi-ai `onProviderStreamEvent`: a request that names an observer
            // arms it here, and the stream hands it every raw event.
            try armObserver(stream, self.alloc, req);
            errdefer dropObserver(stream, self.alloc);

            const ar = stream.arena.allocator();

            const body = try Cfg.buildBody(ar, req, self.auth.auth == .oauth);
            var hdrs = try buildHeaders(&self.auth, req, ar);

            const path = try self.base.path(ar, Cfg.route);
            const uri = std.Uri{
                .scheme = self.base.scheme,
                .host = .{ .raw = self.base.host },
                .port = self.base.port,
                .path = .{ .raw = path },
            };

            var slp = RealSleeper{ .el = self.el };
            try retryLoop(stream, &self.http, uri, body, &hdrs, &self.auth, self.alloc, Cfg.provider_tag, self.ca_file, self.offline, ar, &slp, Cfg.buildAuthHeaders, self.cancel);

            if (stream.response.head.status != .ok) {
                const secrets = try credentialTexts(ar, &self.auth);
                // A Pi-profile run prints what pi prints for this dialect: the
                // built-in Anthropic endpoint through the Anthropic SDK's own
                // message, the built-in OpenAI Responses endpoint through
                // `formatProviderError` under `OpenAI API error`. A native run
                // keeps pz's extraction.
                if (req.pi_profile) {
                    switch (Cfg.provider_tag) {
                        .anthropic => try formatPiErrBody(stream, ar, .anthropic_messages, "anthropic", secrets),
                        .openai => try formatPiErrBody(stream, ar, .openai_responses, "openai", secrets),
                        // The SseClient's two Pi dialects are Anthropic and OpenAI
                        // Responses; a Google Pi-profile run has its own client.
                        .google, .google_gemini_cli, .google_antigravity => try formatErrBody(stream, ar, extractJsonErrMsg, secrets),
                    }
                } else {
                    try formatErrBody(stream, ar, extractJsonErrMsg, secrets);
                }
            } else {
                stream.body_rdr = stream.response.reader(&stream.transfer_buf);
            }

            return &stream.stream;
        }
    };
}

/// Comptime generic SseStream with shared fields + provider-specific ext.
pub fn SseStream(comptime Cfg: type) type {
    return struct {
        const Self = @This();

        // Embedded stream vtable
        stream: providers.Stream = .{ .vt = &stream_vt },
        aborter: providers.Aborter = .{ .vt = &aborter_vt },

        // Shared fields
        alloc: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        req: std.http.Client.Request,
        response: std.http.Client.Response,
        send_buf: [1024]u8,
        transfer_buf: [16384]u8,
        redir_buf: [0]u8,
        body_rdr: ?*std.Io.Reader,
        max_line_bytes: usize = default_max_sse_line_bytes,

        // Common SSE state
        in_tok: u64,
        out_tok: u64,
        cache_read: u64,
        tool_name: std.ArrayListUnmanaged(u8),
        tool_args: std.ArrayListUnmanaged(u8),
        in_tool: bool,
        done: bool,
        err_mode: bool,
        err_text: ?[]const u8,
        pending: ?providers.Event,
        /// pi-ai's `onProviderStreamEvent`, armed from the request's options at
        /// start and released with the stream. Null when the request named none.
        observer: ?*ObserverSlot = null,
        /// Events a single SSE line produced beyond the first. Drained in
        /// order by `sseNext` before any further line is read.
        queue: std.ArrayListUnmanaged(providers.Event) = .empty,

        // Provider-specific fields
        ext: Cfg.ExtFields,

        const stream_vt = providers.Stream.Vt{
            .next = streamNext,
            .deinit = streamDeinit,
            .aborter = streamAborter,
        };

        const aborter_vt = providers.Aborter.Bind(Self, doAbort).vt;

        fn streamAborter(s: *providers.Stream) *providers.Aborter {
            const self: *Self = @fieldParentPtr("stream", s);
            return &self.aborter;
        }

        fn doAbort(self: *Self) void {
            if (self.req.connection) |conn| net_connect.interruptSocket(conn.stream_reader.stream.socket.handle);
        }

        fn streamNext(s: *providers.Stream) anyerror!?providers.Event {
            const self: *Self = @fieldParentPtr("stream", s);
            return sseNext(self);
        }

        fn streamDeinit(s: *providers.Stream) void {
            const self: *Self = @fieldParentPtr("stream", s);
            const alloc = self.alloc;
            Cfg.ext_deinit(self, alloc);
            dropObserver(self, alloc);
            self.queue.deinit(alloc);
            self.tool_name.deinit(alloc);
            self.tool_args.deinit(alloc);
            self.req.deinit();
            self.arena.deinit();
            alloc.destroy(self);
        }


        pub fn initFields(alloc: std.mem.Allocator) Self {
            return .{
                .alloc = alloc,
                .arena = std.heap.ArenaAllocator.init(alloc),
                .req = undefined,
                .response = undefined,
                .send_buf = undefined,
                .transfer_buf = undefined,
                .redir_buf = .{},
                .body_rdr = null,
                .in_tok = 0,
                .out_tok = 0,
                .cache_read = 0,
                .tool_name = .empty,
                .tool_args = .empty,
                .in_tool = false,
                .done = false,
                .err_mode = false,
                .err_text = null,
                .pending = null,
                .observer = null,
                .ext = Cfg.ext_init(),
            };
        }

        pub fn next(self: *Self) anyerror!?providers.Event {
            return sseNext(self);
        }

        pub fn parseSseData(self: *Self, data: []const u8) anyerror!?providers.Event {
            return Cfg.parseSseData(self, data);
        }

        pub fn deinit(self: *Self) void {
            streamDeinit(&self.stream);
        }

        pub fn abort(self: *Self) void {
            doAbort(self);
        }
    };
}

// ── Test helpers ───────────────────────────────────────────────────────

pub fn testStream(comptime Cfg: type) SseStream(Cfg) {
    return SseStream(Cfg).initFields(testing.allocator);
}

pub fn testParse(comptime Cfg: type, stream: *SseStream(Cfg), data: []const u8) !?providers.Event {
    const ar = stream.arena.allocator();
    const copy = try ar.dupe(u8, data);
    return stream.parseSseData(copy);
}

pub fn resetParserState(comptime Cfg: type, stream: *SseStream(Cfg)) void {
    _ = stream.arena.reset(.retain_capacity);
    stream.in_tok = 0;
    stream.out_tok = 0;
    stream.cache_read = 0;
    stream.in_tool = false;
    stream.done = false;
    stream.err_mode = false;
    stream.err_text = null;
    stream.pending = null;
    stream.tool_name.clearRetainingCapacity();
    stream.tool_args.clearRetainingCapacity();
    Cfg.ext_reset(stream);
}

pub fn expectSnap(comptime src: std.builtin.SourceLocation, got: []u8, comptime want: []const u8) !void {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    try oh.snap(src, want).expectEqual(got);
}

pub fn randSafeToken(rnd: std.Random, buf: []u8) []const u8 {
    const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789_-";
    const n = rnd.intRangeAtMost(usize, 1, buf.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const idx = rnd.intRangeLessThan(usize, 0, alphabet.len);
        buf[i] = alphabet[idx];
    }
    return buf[0..n];
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

test "c06 http policy: capped backoff is safe at arithmetic boundaries" {
    const Case = struct { attempt: u64, delay: u64 };
    const cases = [_]Case{
        .{ .attempt = 0, .delay = 2000 },
        .{ .attempt = 1, .delay = 4000 },
        .{ .attempt = 2, .delay = 8000 },
        .{ .attempt = 4, .delay = 32000 },
        .{ .attempt = 5, .delay = 60000 },
        // The old multiply overflows at 54; a u64 shift count fails at 64.
        .{ .attempt = 53, .delay = 60000 },
        .{ .attempt = 54, .delay = 60000 },
        .{ .attempt = 63, .delay = 60000 },
        .{ .attempt = 64, .delay = 60000 },
        .{ .attempt = std.math.maxInt(u32), .delay = 60000 },
        .{ .attempt = @as(u64, std.math.maxInt(u32)) + 1, .delay = 60000 },
        .{ .attempt = std.math.maxInt(u64), .delay = 60000 },
    };
    for (cases) |case| try testing.expectEqual(case.delay, retryDelayMs(case.attempt));
}

test "objGet returns object or null" {
    const ar = testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, ar, "{\"a\":{\"b\":1},\"c\":\"str\"}", .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expect(objGet(root, "a") != null);
    try testing.expect(objGet(root, "c") == null);
    try testing.expect(objGet(root, "missing") == null);
}

test "strGet returns string or null" {
    const ar = testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, ar, "{\"s\":\"val\",\"n\":42}", .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqualStrings("val", strGet(root, "s").?);
    try testing.expect(strGet(root, "n") == null);
    try testing.expect(strGet(root, "nope") == null);
}

test "jsonU64 handles all value types" {
    try testing.expectEqual(@as(u64, 42), jsonU64(.{ .integer = 42 }));
    try testing.expectEqual(@as(u64, 0), jsonU64(.{ .integer = -5 }));
    try testing.expectEqual(@as(u64, 3), jsonU64(.{ .float = 3.7 }));
    try testing.expectEqual(@as(u64, 0), jsonU64(.{ .float = -1.0 }));
    try testing.expectEqual(@as(u64, 0), jsonU64(.{ .bool = true }));
    try testing.expectEqual(@as(u64, 0), jsonU64(null));
}

test "sanitizeUtf8 replaces invalid bytes" {
    const result = try sanitizeUtf8(testing.allocator, "ab\xfe\xffcd");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("ab??cd", result);
}

test "sanitizeUtf8 passes through valid" {
    const result = try sanitizeUtf8(testing.allocator, "hello");
    try testing.expectEqualStrings("hello", result);
}

test "extractJsonErrMsg extracts message from error JSON" {
    const msg = extractJsonErrMsg(
        \\{"type":"error","error":{"type":"invalid_request","message":"bad input"}}
    );
    try testing.expect(msg != null);
    try testing.expectEqualStrings("bad input", msg.?);
}

test "extractJsonErrMsg handles escaped quotes" {
    const msg = extractJsonErrMsg(
        \\{"error":{"message":"got a \"quoted\" thing"}}
    );
    try testing.expect(msg != null);
    try testing.expectEqualStrings("got a \\\"quoted\\\" thing", msg.?);
}

test "extractJsonErrMsg returns null on non-error JSON" {
    try testing.expect(extractJsonErrMsg("{}") == null);
    try testing.expect(extractJsonErrMsg("plain text") == null);
}

test "extractJsonErrMsg openai format" {
    const msg = extractJsonErrMsg(
        \\{"error":{"message":"rate limit exceeded","type":"rate_limit_error"}}
    );
    try testing.expect(msg != null);
    try testing.expectEqualStrings("rate limit exceeded", msg.?);
}

test "w5s: pi's httpProxy reaches the HTTP client" {
    defer clearRunProxy();
    try setRunProxy("http://127.0.0.1:7890");
    try testing.expect(hasRunProxy());

    var client = std.http.Client{ .allocator = testing.allocator, .io = iog.get() };
    defer client.deinit();
    applyRunProxy(&client);

    // The proxy is the one of both the HTTP and the HTTPS requests, the way
    // pi applies it.
    try testing.expect(client.http_proxy != null);
    try testing.expect(client.https_proxy != null);
    try testing.expectEqualStrings("127.0.0.1", client.http_proxy.?.host.bytes);
    try testing.expectEqual(@as(u16, 7890), client.http_proxy.?.port);
    try testing.expectEqualStrings("127.0.0.1", client.https_proxy.?.host.bytes);
}

test "w5s: the credentials of the proxy reach the client" {
    defer clearRunProxy();
    try setRunProxy("http://u:p@127.0.0.1:7890");

    var client = std.http.Client{ .allocator = testing.allocator, .io = iog.get() };
    defer client.deinit();
    applyRunProxy(&client);

    // The credentials are carried as the basic authorization of the proxy.
    // The URL itself is never printed.
    try testing.expect(client.http_proxy.?.authorization != null);
}

test "w5s: a proxy URL that pz cannot use is refused" {
    defer clearRunProxy();

    // A scheme pz cannot speak: the proxy of a SOCKS tunnel.
    try testing.expectError(error.InvalidProxyUrl, setRunProxy("socks5://127.0.0.1:1080"));
    try testing.expect(!hasRunProxy());

    // An empty URL is no proxy at all.
    try testing.expectError(error.InvalidProxyUrl, setRunProxy(""));
    try testing.expect(!hasRunProxy());
}

test "w5s: a run without a proxy leaves the client alone" {
    defer clearRunProxy();
    clearRunProxy();

    var client = std.http.Client{ .allocator = testing.allocator, .io = iog.get() };
    defer client.deinit();
    applyRunProxy(&client);

    try testing.expect(client.http_proxy == null);
    try testing.expect(client.https_proxy == null);
}

test "INT19: a request's own User-Agent is found in any case, and nothing else is" {
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "User-Agent", .value = "pi/1.4.0 (linux; zig/0.17.0; x64)" },
    };
    try testing.expect(hasUserAgent(&headers));

    // The Claude Code identity of an OAuth Anthropic request is spelled in the
    // lower case (`anthropic.zig`), which is the same header on the wire.
    const lowercase = [_]std.http.Header{.{ .name = "user-agent", .value = "claude-cli/2.1.0" }};
    try testing.expect(hasUserAgent(&lowercase));

    // Attribution headers are not the identity: an OpenRouter request without
    // a `User-Agent` of its own keeps the std default.
    const others = [_]std.http.Header{
        .{ .name = "HTTP-Referer", .value = "https://pi.dev" },
        .{ .name = "x-user-agent-hint", .value = "not a User-Agent" },
    };
    try testing.expect(!hasUserAgent(&others));
    try testing.expect(!hasUserAgent(&.{}));
}

test "readSseLine streams records larger than the transfer buffer and enforces max_bytes" {
    const alloc = testing.allocator;

    // 24 KiB payload (larger than the 16 KiB transfer_buf) read through an 80-byte buffer.
    const big = try alloc.alloc(u8, 24 * 1024);
    defer alloc.free(big);
    @memset(big, 'a');

    var stream_bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer stream_bytes.deinit(alloc);
    try stream_bytes.appendSlice(alloc, "data: ");
    try stream_bytes.appendSlice(alloc, big);
    try stream_bytes.appendSlice(alloc, "\r\n");
    try stream_bytes.appendSlice(alloc, "data: tail\n");

    var src = std.Io.Reader.fixed(stream_bytes.items);
    var buf: [80]u8 = undefined;
    var rdr = src.limited(.unlimited, &buf);

    const first = (try readSseLine(alloc, &rdr.interface, default_max_sse_line_bytes)) orelse
        return error.TestUnexpectedResult;
    defer first.deinit(alloc);
    try testing.expect(first.owned);
    const trimmed = std.mem.trimEnd(u8, first.slice, "\r");
    try testing.expect(std.mem.startsWith(u8, trimmed, "data: "));
    try testing.expectEqualStrings(big, trimmed["data: ".len..]);

    const second = (try readSseLine(alloc, &rdr.interface, default_max_sse_line_bytes)) orelse
        return error.TestUnexpectedResult;
    defer second.deinit(alloc);
    try testing.expect(!second.owned);
    try testing.expectEqualStrings("data: tail", second.slice);
    try testing.expect((try readSseLine(alloc, &rdr.interface, default_max_sse_line_bytes)) == null);

    // Exact multiple of buffer size (160 bytes) with no trailing newline.
    var exact_eof: [160]u8 = undefined;
    @memset(&exact_eof, 'x');
    var src2 = std.Io.Reader.fixed(&exact_eof);
    var buf2: [80]u8 = undefined;
    var rdr2 = src2.limited(.unlimited, &buf2);
    const line2 = (try readSseLine(alloc, &rdr2.interface, 160)) orelse return error.TestUnexpectedResult;
    defer line2.deinit(alloc);
    try testing.expectEqualStrings(&exact_eof, line2.slice);
    try testing.expect((try readSseLine(alloc, &rdr2.interface, 160)) == null);

    // Exact max_bytes boundary (80 bytes + '\n') with an 80-byte buffer.
    var exact_nl: [81]u8 = undefined;
    @memset(exact_nl[0..80], 'y');
    exact_nl[80] = '\n';
    var src3 = std.Io.Reader.fixed(&exact_nl);
    var buf3: [80]u8 = undefined;
    var rdr3 = src3.limited(.unlimited, &buf3);
    const line3 = (try readSseLine(alloc, &rdr3.interface, 80)) orelse return error.TestUnexpectedResult;
    defer line3.deinit(alloc);
    try testing.expectEqualStrings(exact_nl[0..80], line3.slice);
    try testing.expect((try readSseLine(alloc, &rdr3.interface, 80)) == null);

    // Exceeding max_bytes fails with StreamTooLong without leaking.
    var src4 = std.Io.Reader.fixed(&exact_eof);
    var buf4: [80]u8 = undefined;
    var rdr4 = src4.limited(.unlimited, &buf4);
    try testing.expectError(error.StreamTooLong, readSseLine(alloc, &rdr4.interface, 120));
}

test "sseNext streams >16KiB event through 80-byte buffer and enforces max_line_bytes" {
    const EchoCfg = struct {
        pub const ExtFields = struct {};
        pub fn ext_init() ExtFields {
            return .{};
        }
        pub fn ext_deinit(_: *SseStream(@This()), _: std.mem.Allocator) void {}
        pub fn ext_reset(_: *SseStream(@This())) void {}
        pub fn parseSseData(_: *SseStream(@This()), data: []const u8) anyerror!?providers.Event {
            return .{ .text = data };
        }
    };

    const alloc = testing.allocator;
    const big = try alloc.alloc(u8, 24 * 1024);
    defer alloc.free(big);
    @memset(big, 'z');

    var body_bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer body_bytes.deinit(alloc);
    try body_bytes.appendSlice(alloc, "data: ");
    try body_bytes.appendSlice(alloc, big);
    try body_bytes.appendSlice(alloc, "\n\ndata: ok\n\n");

    var src = std.Io.Reader.fixed(body_bytes.items);
    var buf: [80]u8 = undefined;
    var limited = src.limited(.unlimited, &buf);
    var stream = testStream(EchoCfg);
    defer stream.arena.deinit();
    stream.body_rdr = &limited.interface;

    const ev1 = (try stream.stream.next()) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(big, ev1.text);
    const ev2 = (try stream.stream.next()) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("ok", ev2.text);
    try testing.expect((try stream.stream.next()) == null);
    try testing.expect(stream.done);

    // Tight max_line_bytes still aborts with StreamTooLong and marks stream done.
    var src_over = std.Io.Reader.fixed(body_bytes.items);
    var buf_over: [80]u8 = undefined;
    var limited_over = src_over.limited(.unlimited, &buf_over);
    var stream_over = testStream(EchoCfg);
    defer stream_over.arena.deinit();
    stream_over.body_rdr = &limited_over.interface;
    stream_over.max_line_bytes = 80;

    try testing.expectError(error.StreamTooLong, stream_over.stream.next());
    try testing.expect((try stream_over.stream.next()) == null);
    try testing.expect(stream_over.done);
}
