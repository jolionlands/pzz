//! The real HTTP transport for native plugin tools (`core/tools/plugin.zig`).
//!
//! One call is one GET over `std.http.Client` with the runtime TLS setup, the
//! system proxy environment, up to `max_redirects` redirects, transparent
//! decompression and a bounded body read. Failures are mapped to the messages
//! Node's fetch raises: `fetch failed`, `This operation was aborted` and, for a
//! body that dies mid-stream, `terminated`.
//!
//! The request runs as a concurrent task beside a watcher, so cancellation and
//! the time bounds interrupt it while it blocks in connect, the header wait or
//! a body read. The bounds are Pi's: undici's 10 s connect timeout, then
//! `headersTimeout` and `bodyTimeout` of `httpIdleTimeoutMs` (default 300 s;
//! the body bound restarts on every network read). A request uses the idle
//! limit in effect when it started, including across redirects. Redirects
//! are dispatched one hop at a time so policy and phase timers apply before
//! each connection. Final response headers are copied into bounded owned
//! metadata before reading the body. Explicit header budgets remain per request.
const std = @import("std");
const oh = @import("ohsnap"){};
const iog = @import("iog");
const tools = @import("../core/tools.zig");
const plugin = @import("../core/tools/plugin.zig");
const whatwg = @import("../core/whatwg_url.zig");
const app_tls = @import("tls.zig");
const http_policy = @import("../core/tools/http_policy.zig");

const Allocator = std.mem.Allocator;
const Reply = plugin.Http.Reply;

/// Pi's default `httpIdleTimeoutMs`.
pub const idle_timeout_ms = @import("../core/providers/deadline.zig").default_idle_ms;
/// undici's default connect timeout (DNS, TCP and TLS).
pub const connect_timeout_ms: u64 = 10_000;
/// Only callers with a cancellation hook need periodic checks.
const poll_ns: i64 = 10 * std.time.ns_per_ms;

const aborted_msg = "This operation was aborted";
const failed_msg = "fetch failed";
const terminated_msg = "terminated";

pub const Client = struct {
    http: plugin.Http = .{ .vt = &plugin.Http.Bind(@This(), fetch).vt },
    ca_file: ?[]const u8 = null,
    /// The header and body idle bound; 0 turns both off, as in Pi.
    idle_ms: std.atomic.Value(u64) = .init(idle_timeout_ms),
    connect_ms: u64 = connect_timeout_ms,

    fn fetch(self: *Client, alloc: Allocator, req: plugin.Http.Request, cancel: ?*tools.CancelSrc) error{OutOfMemory}!Reply {
        if (isCanceled(cancel)) return failure(alloc, .fetch, aborted_msg, .aborted);
        const io = iog.get();
        var job: Job = .{ .client = self, .alloc = alloc, .req = req, .total_deadline = deadlineNs(io, req.timeout_ms), .cancel = cancel };
        job.arm(io, req.connect_timeout_ms orelse self.connect_ms) catch return failure(alloc, .fetch, failed_msg, .timeout);
        // The slot owns a finished reply until it is handed out; a reply that
        // lost the race to the watcher is freed here, after the join below.
        var slot: ?Job.Result = null;
        defer if (slot) |outcome| {
            if (outcome) |reply| reply.deinit(alloc) else |_| {}
        };
        var events: [2]Completion = undefined;
        var selection = std.Io.Select(Completion).init(io, &events);
        defer selection.cancelDiscard();
        // Without a second task nothing could interrupt a stalled request.
        selection.concurrent(.request, Job.run, .{ &job, &slot }) catch return failure(alloc, .fetch, failed_msg, .network);
        selection.concurrent(.interrupted, Job.watch, .{ &job, io, cancel }) catch return failure(alloc, .fetch, failed_msg, .network);
        const winner = selection.await() catch return failure(alloc, job.phase(), aborted_msg, .aborted);
        selection.cancelDiscard();
        switch (winner) {
            .interrupted => |why| return failure(alloc, job.phase(), switch (why) {
                .aborted => aborted_msg,
                .timeout => if (job.phase() == .body) terminated_msg else failed_msg,
            }, switch (why) {
                .aborted => .aborted,
                .timeout => .timeout,
            }),
            .request => {},
        }
        const outcome = slot.?;
        slot = null;
        return outcome catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => failure(alloc, job.phase(), aborted_msg, .aborted),
            error.Timeout => failure(alloc, job.phase(), if (job.phase() == .body) terminated_msg else failed_msg, .timeout),
            error.BodyFailed => failure(alloc, .body, terminated_msg, .network),
            else => failure(alloc, job.phase(), failed_msg, .network),
        };
    }

    fn fetchInner(self: *Client, job: *Job) !Reply {
        const idle_ms = self.idle_ms.load(.acquire);
        const alloc = job.alloc;
        const req = job.req;
        const io = iog.get();
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const ar = scratch.allocator();
        const limits = try HeaderLimits.forRequest(req.max_header_bytes);
        var http = try app_tls.initRuntimeClient(alloc, self.ca_file);
        defer http.deinit();
        if (req.max_header_bytes != 0) http.read_buffer_size = req.max_header_bytes;
        var env_map = try iog.environMap(ar);
        // Old requests keep std's ambient proxy setup. A scoped decision or
        // source-backed remote policy selects its own per-hop proxy below.
        const scoped = req.proxy != null or req.remote_policy != null or req.trust_env_proxy;
        if (!scoped) try http.initDefaultProxies(ar, &env_map);
        var current = try normalizedUrl(ar, req.url);
        const initial = current;
        var method = req.method;
        var body_bytes = req.body;
        var redirects: usize = 0;
        while (true) {
            job.body.store(false, .release);
            try job.arm(io, req.connect_timeout_ms orelse self.connect_ms);
            const href = try hrefAlloc(ar, current);
            const uri = try std.Uri.parse(href);
            const host = http_policy.hostname(current.hostname());
            const port: u16 = current.port orelse if (std.mem.eql(u8, current.scheme, "https")) 443 else 80;
            const decision = if (scoped) try proxyFor(req, &env_map, current, host, port) else ProxyDecision.ambient;
            if (scoped) try configureProxy(&http, ar, decision);
            var remote = req.remote_policy;
            if (remote) |*rule| if (!sameOrigin(initial, current)) {
                rule.allow_loopback = false;
            };
            const addresses = if (remote) |rule| try validateRemote(ar, current, rule, req, &env_map, job.cancel) else null;
            defer if (addresses) |values| ar.free(values);
            var user_agent: ?[]const u8 = null;
            var extra: std.ArrayList(std.http.Header) = .empty;
            for (req.headers) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "user-agent")) user_agent = header.value else try extra.append(ar, .{ .name = header.name, .value = header.value });
            }
            var request = try checkedRequest(&http, ar, uri, method, addresses, host, port, .{
                .keep_alive = false,
                // Never let std reconnect to an unvalidated redirect target or
                // drain an arbitrary redirect body before its policy is checked.
                .redirect_behavior = .unhandled,
                .headers = .{ .user_agent = if (user_agent) |ua| .{ .override = ua } else .default },
                .extra_headers = extra.items,
            });
            defer request.deinit();
            try job.arm(io, idle_ms);
            if (body_bytes) |bytes| {
                request.transfer_encoding = .{ .content_length = bytes.len };
                var send_buf: [8192]u8 = undefined;
                var sending = try request.sendBodyUnflushed(&send_buf);
                try sending.writer.writeAll(bytes);
                try sending.end();
                try request.connection.?.flush();
            } else try request.sendBodiless();
            var response = try request.receiveHead(&.{});
            const code: u16 = @backingInt(response.head.status);
            if (isRedirect(code)) {
                if (req.redirect == .@"error") return error.HttpRedirectForbidden;
                if (req.redirect == .follow) if (try redirectLocation(ar, response.head.iterateHeaders())) |location| {
                    if (redirects >= req.max_redirects) return error.TooManyHttpRedirects;
                    current = try resolveLocation(ar, uri, location);
                    redirects += 1;
                    if (code == 303 or ((code == 301 or code == 302) and method == .post)) {
                        method = .get;
                        body_bytes = null;
                    }
                    // keep_alive=false makes deinit close the socket without
                    // consuming this untrusted intermediate entity.
                    request.connection.?.closing = true;
                    continue;
                };
            }
            // Head pointers die when the body reader starts: copy what is needed first.
            const head: plugin.Http.Head = .{
                .status = @backingInt(response.head.status),
                .status_text = response.head.reason,
                .content_type = response.head.content_type,
                .content_length = response.head.content_length,
            };
            const action = if (req.head_policy) |policy| policy.check(policy.context, head) else .read;
            const body_limit = if (req.head_policy) |policy| if (policy.body_limit) |limit| @min(req.max_body, limit(policy.context, head)) else req.max_body else req.max_body;
            const status = head.status;
            const status_text = try latin1ToUtf8(alloc, head.status_text);
            errdefer alloc.free(status_text);
            const content_length = head.content_length;
            const content_type: ?[]u8 = if (response.head.content_type) |value| try latin1ToUtf8(alloc, value) else null;
            errdefer if (content_type) |bytes| alloc.free(bytes);
            const headers = try collectResponseHeadersLimit(alloc, response.head.iterateHeaders(), limits);
            errdefer freeResponseHeaders(alloc, headers);
            const final_url = try finalUrl(alloc, request.uri);
            errdefer alloc.free(final_url);

            if (action == .skip or method == .head or status == 204 or status == 304) return .{ .response = .{
                .final_url = final_url,
                .status = status,
                .status_text = status_text,
                .headers = headers,
                .content_type = content_type,
                .content_length = content_length,
                .body_state = if (action == .skip) .skipped else .complete,
                .body = try alloc.alloc(u8, 0),
            } };

            try job.arm(io, idle_ms);
            job.body.store(true, .release);
            var transfer_buf: [16384]u8 = undefined;
            var decompress: std.http.Decompress = undefined;
            var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
            const reader = response.readerDecompressing(&transfer_buf, &decompress, &decompress_buf);
            var body: std.ArrayList(u8) = .empty;
            errdefer body.deinit(alloc);
            var body_state: plugin.Http.BodyState = .complete;
            while (true) {
                // Returns as soon as any decoded byte is available, so the idle
                // bound restarts on progress, close to undici's bodyTimeout (which
                // restarts per socket read).
                const got = reader.peekGreedy(1) catch |err| switch (err) {
                    error.EndOfStream => {
                        // The pinned HTTP reader forwards socket EOF even while a
                        // declared Content-Length remains. That is a failed body,
                        // never a successful partial response.
                        switch (request.reader.state) {
                            .body_remaining_content_length => |left| if (left != 0) return error.BodyFailed,
                            .body_remaining_chunk_len => return error.BodyFailed,
                            else => {},
                        }
                        break;
                    },
                    error.ReadFailed => return error.BodyFailed,
                };
                try job.arm(io, idle_ms);
                // Probe one byte beyond the cap so exact-cap EOF stays complete.
                if (body.items.len == body_limit) {
                    body_state = .truncated;
                    break;
                }
                const take = @min(got.len, body_limit - body.items.len);
                try body.appendSlice(alloc, got[0..take]);
                reader.toss(take);
            }
            return .{ .response = .{
                .final_url = final_url,
                .status = status,
                .status_text = status_text,
                .headers = headers,
                .content_length = content_length,
                .body_state = body_state,
                .content_type = content_type,
                .body = try body.toOwnedSlice(alloc),
            } };
        }
    }
};

const HeaderLimits = struct {
    fields: usize = plugin.Http.max_response_headers,
    decoded_bytes: usize = plugin.Http.max_response_header_bytes,
    fn forRequest(wire_bytes: usize) !HeaderLimits {
        if (wire_bytes == 0) return .{};
        // Every field consumes at least four wire bytes (a:\r\n). Latin-1
        // decoding can at most double bytes; coalescing replaces CRLF with ", ".
        return .{ .fields = wire_bytes / 4 + 1, .decoded_bytes = std.math.mul(usize, wire_bytes, 2) catch return error.ResponseHeadersTooLarge };
    }
};
const ProxyDecision = union(enum) {
    ambient,
    direct,
    proxy: struct { url: []const u8, scoped: bool },
};
fn proxyFor(req: plugin.Http.Request, env: *const std.process.Environ.Map, url: whatwg.Url, host: []const u8, port: u16) !ProxyDecision {
    if (req.proxy) |value| {
        if (value.len == 0) return .direct;
        if (!http_policy.validProxy(value)) return error.InvalidProxy;
        if (http_policy.scopedBypassed(env, host, port)) return .direct;
        return .{ .proxy = .{ .url = value, .scoped = true } };
    }
    if (http_policy.ambientBypassed(env, host, port)) return .direct;
    const value = http_policy.ambientProxy(env, url.scheme) orelse return .direct;
    return .{ .proxy = .{ .url = value, .scoped = false } };
}
fn configureProxy(http: *std.http.Client, alloc: Allocator, decision: ProxyDecision) !void {
    switch (decision) {
        .ambient => {},
        .direct => {
            http.http_proxy = null;
            http.https_proxy = null;
        },
        .proxy => |choice| {
            const url = try normalizedUrl(alloc, choice.url);
            const uri = try std.Uri.parse(choice.url);
            const authorization = if (uri.user != null or uri.password != null) value: {
                const bytes = try alloc.alloc(u8, std.http.Client.basic_authorization.valueLengthFromUri(uri));
                break :value std.http.Client.basic_authorization.value(uri, bytes);
            } else null;
            const proxy = try alloc.create(std.http.Client.Proxy);
            proxy.* = .{
                .protocol = if (std.mem.eql(u8, url.scheme, "https")) .tls else .plain,
                .host = .{ .bytes = try alloc.dupe(u8, http_policy.hostname(url.hostname())) },
                .port = url.port orelse if (std.mem.eql(u8, url.scheme, "https")) @as(u16, 443) else @as(u16, 80),
                .authorization = authorization,
                // Scoped HTTP uses the absolute-form proxy route used by the
                // pin's curl path; ambient agents and HTTPS retain CONNECT.
                .supports_connect = !choice.scoped,
            };
            const secure = try alloc.create(std.http.Client.Proxy);
            secure.* = proxy.*;
            secure.supports_connect = true;
            http.http_proxy = proxy;
            http.https_proxy = secure;
        },
    }
}
fn normalizedUrl(alloc: Allocator, raw: []const u8) !whatwg.Url {
    const url = try whatwg.parse(alloc, raw);
    if (!std.mem.eql(u8, url.scheme, "http") and !std.mem.eql(u8, url.scheme, "https")) return error.UnsupportedUriScheme;
    if (url.hostname().len == 0) return error.MissingHost;
    return url;
}
fn hrefAlloc(alloc: Allocator, url: whatwg.Url) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(alloc);
    errdefer writer.deinit();
    url.writeHref(&writer.writer, false) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}
fn sameOrigin(first: whatwg.Url, second: whatwg.Url) bool {
    return std.mem.eql(u8, first.scheme, second.scheme) and std.ascii.eqlIgnoreCase(first.hostname(), second.hostname()) and first.port == second.port;
}
fn isRedirect(status: u16) bool {
    return status == 301 or status == 302 or status == 303 or status == 307 or status == 308;
}
fn redirectLocation(alloc: Allocator, source: std.http.HeaderIterator) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var count: usize = 0;
    var it = source;
    while (it.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "location")) {
        if (count > 0) try out.appendSlice(alloc, ", ");
        const text = try latin1ToUtf8(alloc, std.mem.trim(u8, header.value, " \t"));
        defer alloc.free(text);
        try out.appendSlice(alloc, text);
        count += 1;
    };
    if (out.items.len == 0) {
        out.deinit(alloc);
        return null;
    }
    return try out.toOwnedSlice(alloc);
}
fn resolveLocation(alloc: Allocator, base: std.Uri, location: []const u8) !whatwg.Url {
    // HTTP special URLs treat backslashes as separators and ignore ASCII
    // tab/newline. Resolve relative paths before the shared WHATWG normalizer.
    var cleaned: std.ArrayList(u8) = .empty;
    defer cleaned.deinit(alloc);
    for (std.mem.trim(u8, location, " \t\r\n")) |c| {
        if (c == '\t' or c == '\r' or c == '\n') continue;
        try cleaned.append(alloc, if (c == '\\') '/' else c);
    }
    const double = std.math.mul(usize, cleaned.items.len, 2) catch return error.OutOfMemory;
    const capacity = std.math.add(usize, double, base.path.percent_encoded.len + 2) catch return error.OutOfMemory;
    const buffer = try alloc.alloc(u8, capacity);
    defer alloc.free(buffer);
    @memcpy(buffer[0..cleaned.items.len], cleaned.items);
    var remaining = buffer;
    const uri = try base.resolveInPlace(cleaned.items.len, &remaining);
    const resolved = try finalUrl(alloc, uri);
    defer alloc.free(resolved);
    return normalizedUrl(alloc, resolved);
}
fn validateRemote(alloc: Allocator, url: whatwg.Url, remote: plugin.Http.RemotePolicy, req: plugin.Http.Request, env: *const std.process.Environ.Map, cancel: ?*tools.CancelSrc) !?[]std.Io.net.IpAddress {
    if (isCanceled(cancel)) return error.Canceled;
    const host = http_policy.hostname(url.hostname());
    const exempt_localhost = try http_policy.checkHostname(host, remote);
    const ranges = if (exempt_localhost) try alloc.alloc(http_policy.Cidr, 0) else try http_policy.parseRanges(alloc, remote.allow_ranges);
    defer alloc.free(ranges);
    const port = url.port orelse if (std.mem.eql(u8, url.scheme, "https")) @as(u16, 443) else @as(u16, 80);
    const literal: ?std.Io.net.IpAddress = std.Io.net.IpAddress.parse(host, port) catch null;
    if (literal) |address| {
        try http_policy.assertPublic(address, ranges, remote.allow_loopback);
        const values = try alloc.alloc(std.Io.net.IpAddress, 1);
        values[0] = address;
        return values;
    }
    // Trust applies solely to a valid selected ambient proxy, never to an
    // explicit/direct decision and never to literals or internal hostnames.
    if (!exempt_localhost and req.trust_env_proxy and req.proxy == null and http_policy.ambientProxy(env, url.scheme) != null and !http_policy.ambientBypassed(env, host, port)) return null;
    const addresses = if (remote.lookup) |lookup|
        try lookup.resolve_fn(lookup.context, alloc, host, cancel)
    else
        try lookupAll(alloc, host, port);
    errdefer alloc.free(addresses);
    if (addresses.len == 0) return error.NoAddressReturned;
    for (addresses) |*address| {
        address.setPort(port); // The URL, never callback input, owns the port.
        if (!exempt_localhost) try http_policy.assertPublic(address.*, ranges, false);
    }
    if (isCanceled(cancel)) return error.Canceled;
    return addresses;
}
fn lookupAll(alloc: Allocator, host: []const u8, port: u16) ![]std.Io.net.IpAddress {
    const io = iog.get();
    const name = try std.Io.net.HostName.init(host);
    var buffer: [32]std.Io.net.HostName.LookupResult = undefined;
    var queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&buffer);
    var future = io.async(std.Io.net.HostName.lookup, .{ name, io, &queue, .{ .port = port } });
    defer future.cancel(io) catch {};
    var out: std.ArrayList(std.Io.net.IpAddress) = .empty;
    errdefer out.deinit(alloc);
    while (queue.getOne(io)) |result| switch (result) {
        .address => |address| try out.append(alloc, address),
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => try future.await(io),
    }
    return out.toOwnedSlice(alloc);
}
fn literalHost(alloc: Allocator, address: std.Io.net.IpAddress) ![]u8 {
    return switch (address) {
        .ip4 => |ip| std.fmt.allocPrint(alloc, "{d}.{d}.{d}.{d}", .{ ip.bytes[0], ip.bytes[1], ip.bytes[2], ip.bytes[3] }),
        .ip6 => |ip| std.fmt.allocPrint(alloc, "{f}", .{std.Io.net.Ip6Address.Unresolved{ .bytes = ip.bytes, .interface_name = null }}),
    };
}
fn checkedRequest(http: *std.http.Client, alloc: Allocator, uri: std.Uri, method: plugin.Http.Method, addresses: ?[]std.Io.net.IpAddress, host: []const u8, port: u16, options: std.http.Client.RequestOptions) !std.http.Client.Request {
    const verb: std.http.Method = switch (method) {
        .get => .GET,
        .post => .POST,
        .put => .PUT,
        .delete => .DELETE,
        .head => .HEAD,
    };
    const protocol: std.http.Client.Protocol = if (std.mem.eql(u8, uri.scheme, "https")) .tls else .plain;
    const proxy = if (protocol == .tls) http.https_proxy else http.http_proxy;
    if (proxy == null) if (addresses) |values| {
        var last: anyerror = error.NoAddressReturned;
        for (values) |address| {
            const literal = try literalHost(alloc, address);
            defer alloc.free(literal);
            const connection = http.connectTcpOptions(.{
                .host = .{ .bytes = literal },
                .port = port,
                .protocol = protocol,
                // The socket uses the validated literal; TLS/SNI, pooling and
                // HTTP authority retain the requested host without another DNS.
                .proxied_host = .{ .bytes = host },
                .proxied_port = port,
            }) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => {
                    last = err;
                    continue;
                },
            };
            errdefer {
                connection.closing = true;
                http.connection_pool.release(connection, http.io);
            }
            var bound = options;
            bound.connection = connection;
            return http.request(verb, uri, bound);
        }
        return last;
    };
    return http.request(verb, uri, options);
}

const Why = enum { aborted, timeout };
const Completion = union(enum) { request: void, interrupted: Why };

/// One fetch shared by the request task and its watcher.
const Job = struct {
    const Result = anyerror!Reply;

    client: *Client,
    alloc: Allocator,
    req: plugin.Http.Request,
    cancel: ?*tools.CancelSrc = null,
    /// Awake-clock nanoseconds after which the watcher gives up.
    total_deadline: i64,
    deadline: i64 = std.math.maxInt(i64),
    timer_mu: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// The head has arrived: failures now belong to the body.
    body: std.atomic.Value(bool) = .init(false),

    fn arm(job: *Job, io: std.Io, ms: u64) error{Timeout}!void {
        job.timer_mu.lockUncancelable(io);
        defer job.timer_mu.unlock(io);
        const now = nowNs(io);
        if (now >= job.deadline or now >= job.total_deadline) return error.Timeout;
        const until: i64 = if (ms == 0) std.math.maxInt(i64) else until: {
            const span = std.math.mul(i64, std.math.cast(i64, ms) orelse std.math.maxInt(i64), std.time.ns_per_ms) catch std.math.maxInt(i64);
            break :until now +| span;
        };
        const next = @min(job.total_deadline, until);
        if (next < job.deadline) job.changed.signal(io);
        job.deadline = next;
    }

    fn phase(job: *Job) plugin.Http.Phase {
        return if (job.body.load(.acquire)) .body else .fetch;
    }

    fn run(job: *Job, slot: *?Result) void {
        // A complete response or EOF can win the scheduler race against
        // the watcher. Check the clock at publication too. Only this task
        // writes the deadline once the fetch starts.
        const result = job.client.fetchInner(job);
        if (nowNs(iog.get()) >= job.deadline) {
            if (result) |reply| reply.deinit(job.alloc) else |err| {
                if (err == error.OutOfMemory) {
                    slot.* = err;
                    return;
                }
            }
            slot.* = error.Timeout;
            return;
        }
        slot.* = result;
    }

    fn watch(job: *Job, io: std.Io, cancel: ?*tools.CancelSrc) Why {
        job.timer_mu.lockUncancelable(io);
        defer job.timer_mu.unlock(io);
        const interval: i64 = if (cancel == null) std.time.ns_per_day else poll_ns;
        while (true) {
            if (isCanceled(cancel)) return .aborted;
            const left = job.deadline -| nowNs(io);
            if (left <= 0) return .timeout;
            job.changed.waitTimeout(io, &job.timer_mu, .{ .duration = .{
                .raw = .fromNanoseconds(@min(left, interval)),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return .aborted,
            };
        }
    }
};

fn nowNs(io: std.Io) i64 {
    return std.math.cast(i64, std.Io.Clock.now(.awake, io).nanoseconds) orelse std.math.maxInt(i64);
}

fn deadlineNs(io: std.Io, timeout_ms: ?u64) i64 {
    const ms = timeout_ms orelse return std.math.maxInt(i64);
    const span = std.math.mul(i64, std.math.cast(i64, ms) orelse std.math.maxInt(i64), std.time.ns_per_ms) catch std.math.maxInt(i64);
    return nowNs(io) +| span;
}

fn isCanceled(cancel: ?*tools.CancelSrc) bool {
    return if (cancel) |source| source.isCanceled() else false;
}

fn failure(alloc: Allocator, phase: plugin.Http.Phase, message: []const u8, reason: plugin.Http.FailureReason) error{OutOfMemory}!Reply {
    return .{ .failed = .{ .phase = phase, .message = try alloc.dupe(u8, message), .reason = reason } };
}

/// Header bytes are Latin-1 to JavaScript.
fn latin1ToUtf8(alloc: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (bytes) |b| {
        if (b < 0x80) {
            try out.append(alloc, b);
        } else {
            try out.append(alloc, 0xC0 | (b >> 6));
            try out.append(alloc, 0x80 | (b & 0x3F));
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Own the final field list before std.http reuses the head buffer. Fetch's
/// Headers.get joins repeated values and exposes Latin-1 bytes as Unicode.
fn collectResponseHeaders(alloc: Allocator, source: std.http.HeaderIterator) ![]plugin.Http.ResponseHeader {
    return collectResponseHeadersLimit(alloc, source, .{});
}
fn collectResponseHeadersLimit(alloc: Allocator, source: std.http.HeaderIterator, limits: HeaderLimits) ![]plugin.Http.ResponseHeader {
    var headers: std.ArrayList(plugin.Http.ResponseHeader) = .empty;
    errdefer {
        for (headers.items) |entry| {
            alloc.free(entry.name);
            alloc.free(entry.value);
        }
        headers.deinit(alloc);
    }
    var decoded_bytes: usize = 0;
    var it = source;
    while (it.next()) |raw| {
        var found: ?usize = null;
        for (headers.items, 0..) |entry, i| {
            if (std.ascii.eqlIgnoreCase(entry.name, raw.name)) {
                found = i;
                break;
            }
        }
        if (found == null and headers.items.len == limits.fields)
            return error.ResponseHeadersTooLarge;
        const name_cost = if (found == null) raw.name.len else @as(usize, 2);
        if (name_cost > limits.decoded_bytes - decoded_bytes)
            return error.ResponseHeadersTooLarge;
        const value = std.mem.trim(u8, raw.value, " \t");
        var value_cost: usize = 0;
        const room = limits.decoded_bytes - decoded_bytes - name_cost;
        for (value) |b| {
            const cost: usize = if (b < 0x80) 1 else 2;
            if (cost > room - value_cost) return error.ResponseHeadersTooLarge;
            value_cost += cost;
        }
        if (found) |i| {
            const old = headers.items[i].value;
            const joined = try alloc.alloc(u8, old.len + 2 + value_cost);
            @memcpy(joined[0..old.len], old);
            @memcpy(joined[old.len..][0..2], ", ");
            latin1Into(joined[old.len + 2 ..], value);
            alloc.free(old);
            headers.items[i].value = joined;
        } else {
            const name = try alloc.dupe(u8, raw.name);
            errdefer alloc.free(name);
            for (name) |*b| b.* = std.ascii.toLower(b.*);
            const owned_value = try alloc.alloc(u8, value_cost);
            errdefer alloc.free(owned_value);
            latin1Into(owned_value, value);
            try headers.append(alloc, .{ .name = name, .value = owned_value });
        }
        decoded_bytes += name_cost + value_cost;
    }
    return headers.toOwnedSlice(alloc);
}

fn latin1Into(out: []u8, bytes: []const u8) void {
    var at: usize = 0;
    for (bytes) |b| {
        if (b < 0x80) {
            out[at] = b;
            at += 1;
        } else {
            out[at] = 0xC0 | (b >> 6);
            out[at + 1] = 0x80 | (b & 0x3F);
            at += 2;
        }
    }
    std.debug.assert(at == out.len);
}

fn freeResponseHeaders(alloc: Allocator, headers: []plugin.Http.ResponseHeader) void {
    for (headers) |entry| {
        alloc.free(entry.name);
        alloc.free(entry.value);
    }
    alloc.free(headers);
}

/// The request URL after redirects, normalized like `Response.url` (no fragment).
fn finalUrl(alloc: Allocator, uri: std.Uri) ![]u8 {
    var rendered: std.Io.Writer.Allocating = .init(alloc);
    defer rendered.deinit();
    uri.writeToStream(&rendered.writer, .{ .scheme = true, .authority = true, .path = true, .query = true }) catch return error.OutOfMemory;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    if (whatwg.parse(arena.allocator(), rendered.written())) |url| {
        var href: std.Io.Writer.Allocating = .init(alloc);
        errdefer href.deinit();
        url.writeHref(&href.writer, false) catch return error.OutOfMemory;
        return href.toOwnedSlice();
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // std.Uri accepted what WHATWG rejects: report what was requested.
        error.InvalidUrl => return rendered.toOwnedSlice(),
    }
}

// ---------------------------------------------------------------------------
// Tests: a loopback HTTP server. `P16 ` prefix.
// ---------------------------------------------------------------------------

const http_mock = @import("../test/http_mock.zig");
const web_fetch = @import("../core/tools/plugins/web_fetch.zig");

const test_headers = [_]plugin.Http.Header{
    .{ .name = "User-Agent", .value = web_fetch.user_agent },
    .{ .name = "Accept", .value = web_fetch.accept },
};

fn testRequest(url: []const u8, max_body: usize) plugin.Http.Request {
    return .{ .url = url, .headers = &test_headers, .max_redirects = 20, .max_body = max_body };
}

test "P16 loopback transport follows a redirect and reports status, headers and final URL" {
    const alloc = std.testing.allocator;
    var resps = [_]http_mock.Response{
        .{ .status = "302 Found", .headers = &.{"Location: /final?x=1#frag"} },
        .{ .status = "404 Not Found", .headers = &.{"Content-Type: text/html; charset=utf-8"}, .body = "<p>gone</p>" },
    };
    var server = try http_mock.Server.initSeq(alloc, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const start = try server.urlAlloc(alloc, "/start");
    defer alloc.free(start);
    const final = try server.urlAlloc(alloc, "/final?x=1");
    defer alloc.free(final);
    var client: Client = .{};
    const reply = try client.http.fetch(alloc, testRequest(start, 1000), null);
    defer reply.deinit(alloc);
    try server.join(thread);
    const ok = reply.response;
    try std.testing.expectEqual(@as(u16, 404), ok.status);
    try std.testing.expectEqualStrings("text/html; charset=utf-8", ok.content_type.?);
    try std.testing.expectEqualStrings("<p>gone</p>", ok.body);
    try std.testing.expectEqualStrings(final, ok.final_url.?);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expect(std.mem.startsWith(u8, server.request(0), "GET /start HTTP/1.1"));
    try std.testing.expect(std.mem.startsWith(u8, server.request(1), "GET /final?x=1 HTTP/1.1"));
    for (0..2) |i| {
        try std.testing.expect(iog.indexOfIgnoreCase(server.request(i), "\r\nuser-agent: pi-coding-agent/web-fetch\r\n") != null);
        try std.testing.expect(iog.indexOfIgnoreCase(server.request(i), "\r\naccept: " ++ web_fetch.accept ++ "\r\n") != null);
    }
}

test "P16 loopback transport stops reading at max_body" {
    const alloc = std.testing.allocator;
    const big: [5000]u8 = @splat('a');
    var resps = [_]http_mock.Response{.{ .status = "200 OK", .headers = &.{"Content-Type: text/plain"}, .body = &big }};
    var server = try http_mock.Server.initSeq(alloc, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(alloc, "/big");
    defer alloc.free(url);
    var client: Client = .{};
    const reply = try client.http.fetch(alloc, testRequest(url, 4100), null);
    defer reply.deinit(alloc);
    server.join(thread) catch {}; // the server may see the client close early
    try std.testing.expectEqual(@as(usize, 4100), reply.response.body.len);
}

test "P16 loopback end to end through the web_fetch handler" {
    const alloc = std.testing.allocator;
    var resps = [_]http_mock.Response{.{ .status = "200 OK", .headers = &.{"Content-Type: text/html"}, .body = "<html><body><script>x</script><p>Hello &amp; bye</p></body></html>" }};
    var server = try http_mock.Server.initSeq(alloc, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(alloc, "/page");
    defer alloc.free(url);
    const Env = struct {
        allow: ?[]const u8,
        fn get(context: ?*const anyopaque, name: []const u8) ?[]const u8 {
            const self: *const @This() = @ptrCast(@alignCast(context.?));
            return if (std.mem.eql(u8, name, "PI_WEB_ALLOW_PRIVATE")) self.allow else null;
        }
    };
    var client: Client = .{};
    var denied_env: Env = .{ .allow = null };
    const params_text = try std.fmt.allocPrint(alloc, "{{\"url\":\"{s}\"}}", .{url});
    defer alloc.free(params_text);
    const params = try std.json.parseFromSlice(std.json.Value, alloc, params_text, .{});
    defer params.deinit();
    // Loopback is private: blocked without the override, and the server sees nothing.
    {
        const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &client.http, .env = .{ .context = &denied_env, .get_fn = Env.get } };
        const blocked = try web_fetch.spec.handler(&ctx, params.value);
        defer blocked.deinit(alloc);
        try std.testing.expect(blocked.is_err and std.mem.startsWith(u8, blocked.text, "Blocked: \"127.0.0.1\""));
    }
    var allow_env: Env = .{ .allow = "1" };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &client.http, .env = .{ .context = &allow_env, .get_fn = Env.get } };
    const done = try web_fetch.spec.handler(&ctx, params.value);
    defer done.deinit(alloc);
    try server.join(thread);
    try std.testing.expect(!done.is_err);
    try std.testing.expect(std.mem.endsWith(u8, done.text, "Content-Type: text/html\n[HTML tags stripped]\n\nHello & bye"));
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "P16 loopback transport maps refusal and cancellation to Node messages" {
    const alloc = std.testing.allocator;
    var resps = [_]http_mock.Response{.{}};
    var server = try http_mock.Server.initSeq(alloc, &resps);
    const url = try server.urlAlloc(alloc, "/closed");
    defer alloc.free(url);
    server.deinit(); // nothing listens on the port any more
    var client: Client = .{};
    const refused = try client.http.fetch(alloc, testRequest(url, 100), null);
    defer refused.deinit(alloc);
    try std.testing.expectEqual(plugin.Http.Phase.fetch, refused.failed.phase);
    try std.testing.expectEqualStrings("fetch failed", refused.failed.message);

    const Aborted = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), isOn).vt },
        fn isOn(_: *@This()) bool {
            return true;
        }
    };
    var aborted: Aborted = .{};
    const canceled = try client.http.fetch(alloc, testRequest(url, 100), &aborted.cancel_src);
    defer canceled.deinit(alloc);
    try std.testing.expectEqualStrings("This operation was aborted", canceled.failed.message);
}

/// Accepts one connection, reads the request head, writes `head` and then
/// holds the connection open, silent, until released.
const Stall = struct {
    server: std.Io.net.Server,
    head: []const u8,
    release: std.atomic.Value(bool) = .init(false),
    accepted: std.atomic.Value(bool) = .init(false),
    close_after_head: bool = false,

    fn init(head: []const u8) !Stall {
        const addr = try iog.net.parseIp("127.0.0.1", 0);
        return .{ .server = try addr.listen(iog.get(), .{ .reuse_address = true }), .head = head };
    }

    fn run(self: *Stall) void {
        var conn = self.server.accept(iog.get()) catch return;
        defer conn.close(iog.get());
        self.accepted.store(true, .release);
        if (self.release.load(.acquire)) return;
        var rbuf: [4096]u8 = undefined;
        var r = conn.reader(iog.get(), &rbuf);
        while (true) {
            const line = r.interface.takeDelimiterInclusive('\n') catch return;
            if (line.len == 2 and line[0] == '\r') break;
        }
        if (self.head.len != 0) {
            var wbuf: [512]u8 = undefined;
            var w = conn.writer(iog.get(), &wbuf);
            w.interface.writeAll(self.head) catch return;
            w.interface.flush() catch return;
        }
        if (self.close_after_head) return;
        while (!self.release.load(.acquire)) iog.sleepNs(5 * std.time.ns_per_ms) catch return;
    }

    fn wake(self: *Stall) void {
        var address = self.server.socket.address;
        const poke = address.connect(iog.get(), .{ .mode = .stream }) catch |err|
            std.debug.panic("could not wake HTTP test listener: {s}", .{@errorName(err)});
        poke.close(iog.get());
    }

    fn stop(self: *Stall) void {
        self.release.store(true, .release);
        // A deadline can expire before the client connects. Wake accept
        // before joining, keeping the listener alive on Windows as well.
        if (!self.accepted.load(.acquire)) self.wake();
    }

    fn finish(self: *Stall, thread: std.Thread) void {
        self.stop();
        thread.join();
        self.server.deinit(iog.get());
    }

    fn url(self: *const Stall, alloc: Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/stall", .{self.server.socket.address.getPort()});
    }
};

test "PZZ HTTP idle plugin progress cannot renew an expired phase" {
    const io = iog.get();
    var client: Client = .{};
    var job: Job = .{
        .client = &client,
        .alloc = std.testing.allocator,
        .req = testRequest("http://127.0.0.1/", 100),
        .total_deadline = std.math.maxInt(i64),
    };
    const expired = nowNs(io) - 1;
    job.deadline = expired;
    try std.testing.expectError(error.Timeout, job.arm(io, 5000));
    try std.testing.expectError(error.Timeout, job.arm(io, 0));
    try std.testing.expectEqual(expired, job.deadline);
}

fn elapsedMs(start: i64) i64 {
    return @divTrunc(nowNs(iog.get()) - start, std.time.ns_per_ms);
}

test "P16 transport gives up on a silent server after the header bound with Node's message" {
    const alloc = std.testing.allocator;
    var stall = try Stall.init("");
    const thread = try std.Thread.spawn(.{}, Stall.run, .{&stall});
    defer stall.finish(thread);
    const url = try stall.url(alloc);
    defer alloc.free(url);
    var client: Client = .{ .idle_ms = .init(150) };
    const start = nowNs(iog.get());
    const reply = try client.http.fetch(alloc, testRequest(url, 100), null);
    defer reply.deinit(alloc);
    try std.testing.expectEqual(plugin.Http.Phase.fetch, reply.failed.phase);
    try std.testing.expectEqualStrings("fetch failed", reply.failed.message);
    // The configured 150 ms header bound ended the wait, not the 10 s connect
    // bound or the 300 s default.
    const took = elapsedMs(start);
    try std.testing.expect(took >= 150 and took < 5_000);
}

test "P16 transport ends a body that stops arriving as terminated" {
    const alloc = std.testing.allocator;
    var stall = try Stall.init("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 100\r\n\r\npartial");
    const thread = try std.Thread.spawn(.{}, Stall.run, .{&stall});
    defer stall.finish(thread);
    const url = try stall.url(alloc);
    defer alloc.free(url);
    var client: Client = .{ .idle_ms = .init(150) };
    const reply = try client.http.fetch(alloc, testRequest(url, 1000), null);
    defer reply.deinit(alloc);
    try std.testing.expectEqual(plugin.Http.Phase.body, reply.failed.phase);
    try std.testing.expectEqualStrings("terminated", reply.failed.message);
}

test "P16 cancellation interrupts a request blocked in the header wait" {
    const alloc = std.testing.allocator;
    var stall = try Stall.init("");
    const thread = try std.Thread.spawn(.{}, Stall.run, .{&stall});
    defer stall.finish(thread);
    const url = try stall.url(alloc);
    defer alloc.free(url);
    const Later = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), isOn).vt },
        at: i64,
        fn isOn(self: *@This()) bool {
            return nowNs(iog.get()) >= self.at;
        }
    };
    const start = nowNs(iog.get());
    var later: Later = .{ .at = start + 100 * std.time.ns_per_ms };
    // The bounds are far away: only the cancellation can end this call.
    var client: Client = .{ .idle_ms = .init(60_000) };
    const reply = try client.http.fetch(alloc, testRequest(url, 100), &later.cancel_src);
    defer reply.deinit(alloc);
    try std.testing.expectEqual(plugin.Http.Phase.fetch, reply.failed.phase);
    try std.testing.expectEqualStrings("This operation was aborted", reply.failed.message);
    try std.testing.expect(elapsedMs(start) < 10_000);
}

test "P23 PDF transport sends PUT bodies and bodiless DELETE requests" {
    const a = std.testing.allocator;
    var steps = [_]http_mock.Step{
        .{ .expect = .{ .method = "PUT", .target = "/store" }, .resp = .{ .status = "200 OK", .body = "stored" } },
        .{ .expect = .{ .method = "DELETE", .target = "/file" }, .resp = .{ .status = "204 No Content" } },
    };
    var server = try http_mock.Server.init(a, &steps);
    defer server.deinit();
    const thread = try server.spawn();
    var client: Client = .{};
    const put_url = try server.urlAlloc(a, "/store");
    defer a.free(put_url);
    var put_req = testRequest(put_url, 1000);
    put_req.method = .put;
    put_req.body = "%PDF-fixture";
    const put_reply = try client.http.fetch(a, put_req, null);
    defer put_reply.deinit(a);
    try std.testing.expect(put_reply == .response);
    try std.testing.expectEqual(@as(u16, 200), put_reply.response.status);
    const delete_url = try server.urlAlloc(a, "/file");
    defer a.free(delete_url);
    var delete_req = testRequest(delete_url, 1000);
    delete_req.method = .delete;
    const delete_reply = try client.http.fetch(a, delete_req, null);
    defer delete_reply.deinit(a);
    try server.join(thread);
    try std.testing.expect(delete_reply == .response);
    try std.testing.expectEqual(@as(u16, 204), delete_reply.response.status);
    try std.testing.expect(std.mem.endsWith(u8, server.request(0), "\r\n\r\n%PDF-fixture"));
    try std.testing.expect(std.mem.endsWith(u8, server.request(1), "\r\n\r\n"));
}

test "P23-IO HTTP reports reason phrase declared length and body truncation" {
    const a = std.testing.allocator;
    var resps = [_]http_mock.Response{.{ .status = "404 Custom Missing", .headers = &.{"Content-Type: application/pdf"}, .body = "123456789" }};
    var server = try http_mock.Server.initSeq(a, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(a, "/large");
    defer a.free(url);
    var client: Client = .{};
    const reply = try client.http.fetch(a, testRequest(url, 4), null);
    defer reply.deinit(a);
    try server.join(thread);
    try std.testing.expectEqual(plugin.Http.BodyState.truncated, reply.response.body_state);
    try std.testing.expectEqual(@as(?u64, 9), reply.response.content_length);
    try std.testing.expectEqualStrings("Custom Missing", reply.response.status_text.?);
    try std.testing.expectEqualStrings("1234", reply.response.body);
}

test "P23-IO HTTP exact cap EOF is complete" {
    const a = std.testing.allocator;
    var resps = [_]http_mock.Response{.{ .body = "1234" }};
    var server = try http_mock.Server.initSeq(a, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(a, "/exact");
    defer a.free(url);
    var client: Client = .{};
    const reply = try client.http.fetch(a, testRequest(url, 4), null);
    defer reply.deinit(a);
    try server.join(thread);
    try std.testing.expectEqual(plugin.Http.BodyState.complete, reply.response.body_state);
    try std.testing.expectEqualStrings("1234", reply.response.body);
}

test "P23-IO HTTP header policy skips disabled or oversized bodies before a read" {
    const Policy = struct {
        called: bool = false,
        disabled: bool,
        fn check(context: ?*anyopaque, head: plugin.Http.Head) plugin.Http.BodyAction {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.called = head.status == 200 and head.content_length == 100 and head.content_type != null;
            return if (self.disabled or (head.content_length orelse 0) > 16) .skip else .read;
        }
    };
    const a = std.testing.allocator;
    for ([_]bool{ true, false }) |disabled| {
        var stall = try Stall.init("HTTP/1.1 200 OK\r\nContent-Type: application/pdf\r\nContent-Length: 100\r\n\r\n");
        const thread = try std.Thread.spawn(.{}, Stall.run, .{&stall});
        defer stall.finish(thread);
        const url = try stall.url(a);
        defer a.free(url);
        var client: Client = .{ .idle_ms = .init(150) };
        var policy: Policy = .{ .disabled = disabled };
        var req = testRequest(url, 1000);
        req.head_policy = .{ .context = &policy, .check = Policy.check };
        const reply = try client.http.fetch(a, req, null);
        defer reply.deinit(a);
        try std.testing.expect(policy.called);
        try std.testing.expect(reply == .response);
        try std.testing.expectEqual(plugin.Http.BodyState.skipped, reply.response.body_state);
        try std.testing.expectEqual(@as(usize, 0), reply.response.body.len);
    }
}

test "P23-IO HTTP releases the listener if the deadline wins before connect" {
    const Probe = struct {
        fn run(stall: *Stall, done: *std.Io.Event) void {
            defer done.set(iog.get());
            stall.run();
        }
    };
    var stall = try Stall.init("");
    defer stall.server.deinit(iog.get());
    var done: std.Io.Event = .unset;
    const thread = try std.Thread.spawn(.{}, Probe.run, .{ &stall, &done });
    defer thread.join();
    // A regression must report Timeout instead of hanging the whole suite.
    errdefer stall.wake();
    stall.stop();
    try done.waitTimeout(iog.get(), .{ .duration = .{ .raw = .fromMilliseconds(2000), .clock = .awake } });
}

test "P23-IO HTTP per request deadline bounds a silent header wait" {
    const a = std.testing.allocator;
    var stall = try Stall.init("");
    const thread = try std.Thread.spawn(.{}, Stall.run, .{&stall});
    defer stall.finish(thread);
    const url = try stall.url(a);
    defer a.free(url);
    var client: Client = .{ .idle_ms = .init(400) };
    var req = testRequest(url, 100);
    req.timeout_ms = 50;
    const start = nowNs(iog.get());
    const reply = try client.http.fetch(a, req, null);
    defer reply.deinit(a);
    try std.testing.expect(elapsedMs(start) < 250);
    try std.testing.expectEqual(plugin.Http.FailureReason.timeout, reply.failed.reason);
}

test "P23-IO HTTP broken body remains a network failure" {
    const a = std.testing.allocator;
    var stall = try Stall.init("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial");
    stall.close_after_head = true;
    const thread = try std.Thread.spawn(.{}, Stall.run, .{&stall});
    defer stall.finish(thread);
    const url = try stall.url(a);
    defer a.free(url);
    var client: Client = .{};
    const reply = try client.http.fetch(a, testRequest(url, 100), null);
    defer reply.deinit(a);
    try std.testing.expect(reply == .failed);
    try std.testing.expectEqual(plugin.Http.Phase.body, reply.failed.phase);
    try std.testing.expectEqual(plugin.Http.FailureReason.network, reply.failed.reason);
}

test "P23-CAP final MIME selects PDF or HTML body cap beneath the absolute ceiling" {
    const Policy = struct {
        fn check(_: ?*anyopaque, _: plugin.Http.Head) plugin.Http.BodyAction {
            return .read;
        }
        fn limit(_: ?*anyopaque, head: plugin.Http.Head) usize {
            return if (std.mem.eql(u8, head.content_type orelse "", "application/pdf")) 8 * 1024 * 1024 else 5 * 1024 * 1024;
        }
    };
    const a = std.testing.allocator;
    const bytes = try a.alloc(u8, 5 * 1024 * 1024 + 17);
    defer a.free(bytes);
    @memset(bytes, 'x');
    for ([_]bool{ true, false }) |is_pdf| {
        var resps = [_]http_mock.Response{.{ .headers = if (is_pdf) &.{"Content-Type: application/pdf"} else &.{"Content-Type: text/html"}, .body = bytes }};
        var server = try http_mock.Server.initSeq(a, &resps);
        defer server.deinit();
        const thread = try server.spawn();
        const url = try server.urlAlloc(a, "/extensionless");
        defer a.free(url);
        var client: Client = .{};
        var req = testRequest(url, 9 * 1024 * 1024);
        req.head_policy = .{ .check = Policy.check, .body_limit = Policy.limit };
        const reply = try client.http.fetch(a, req, null);
        defer reply.deinit(a);
        try server.join(thread);
        try std.testing.expect(reply == .response);
        try std.testing.expectEqual(if (is_pdf) plugin.Http.BodyState.complete else .truncated, reply.response.body_state);
        try std.testing.expectEqual(if (is_pdf) bytes.len else 5 * 1024 * 1024, reply.response.body.len);
    }
}

test "P23-CAP callback cannot raise request ceiling and default policy stays unchanged" {
    const Policy = struct {
        fn check(_: ?*anyopaque, _: plugin.Http.Head) plugin.Http.BodyAction {
            return .read;
        }
        fn limit(_: ?*anyopaque, _: plugin.Http.Head) usize {
            return 9999;
        }
    };
    const a = std.testing.allocator;
    for ([_]bool{ true, false }) |with_policy| {
        var resps = [_]http_mock.Response{.{ .body = "123456789" }};
        var server = try http_mock.Server.initSeq(a, &resps);
        defer server.deinit();
        const thread = try server.spawn();
        const url = try server.urlAlloc(a, "/ceiling");
        defer a.free(url);
        var client: Client = .{};
        var req = testRequest(url, 4);
        if (with_policy) req.head_policy = .{ .check = Policy.check, .body_limit = Policy.limit };
        const reply = try client.http.fetch(a, req, null);
        defer reply.deinit(a);
        try server.join(thread);
        try std.testing.expectEqual(plugin.Http.BodyState.truncated, reply.response.body_state);
        try std.testing.expectEqualStrings("1234", reply.response.body);
    }
}

test "P23-HEAD final response headers own upload metadata and coalesce names" {
    const a = std.testing.allocator;
    var responses = [_]http_mock.Response{.{ .headers = &.{
        "X-Goog-Upload-Url: https://upload.invalid/public-session",
        "X-Public-List: alpha",
        "x-public-list: beta",
        "X-Public-Latin: \xe9",
    }, .body = "ok" }};
    var server = try http_mock.Server.initSeq(a, &responses);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(a, "/public-upload");
    defer a.free(url);
    var client: Client = .{};
    const reply = try client.http.fetch(a, testRequest(url, 100), null);
    defer reply.deinit(a);
    try server.join(thread);
    try std.testing.expect(reply == .response);
    const audit = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{
        .upload = reply.response.header("x-goog-upload-url"),
        .list = reply.response.header("X-PUBLIC-LIST"),
        .latin = reply.response.header("x-public-latin"),
        .absent = reply.response.header("missing-public-header"),
        .status = reply.response.status,
        .body = reply.response.body,
    }, .{})});
    defer a.free(audit);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"upload":"https://upload.invalid/public-session","list":"alpha, beta","latin":"é","absent":null,"status":200,"body":"ok"}"
    ).expectEqual(audit);
}

test "P23-HEAD excessive unique response fields fail before metadata can escape" {
    const a = std.testing.allocator;
    var fields: [129][]const u8 = undefined;
    for (&fields, 0..) |*field, i| field.* = try std.fmt.allocPrint(a, "X-Public-{d}: v", .{i});
    defer for (fields) |field| a.free(field);
    var responses = [_]http_mock.Response{.{ .headers = &fields, .body = "public" }};
    var server = try http_mock.Server.initSeq(a, &responses);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(a, "/excessive-fields");
    defer a.free(url);
    var client: Client = .{};
    const reply = try client.http.fetch(a, testRequest(url, 100), null);
    defer reply.deinit(a);
    try server.join(thread);
    try std.testing.expect(reply == .failed);
    try std.testing.expectEqual(plugin.Http.Phase.fetch, reply.failed.phase);
}

test "P23-HEAD Latin1 expansion is bounded by decoded response metadata bytes" {
    const a = std.testing.allocator;
    const value = try a.alloc(u8, 5000);
    defer a.free(value);
    @memset(value, 0xff);
    const field = try std.fmt.allocPrint(a, "X-Public-Large: {s}", .{value});
    defer a.free(field);
    var responses = [_]http_mock.Response{.{ .headers = &.{field}, .body = "public" }};
    var server = try http_mock.Server.initSeq(a, &responses);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(a, "/expanded-fields");
    defer a.free(url);
    var client: Client = .{};
    const reply = try client.http.fetch(a, testRequest(url, 100), null);
    defer reply.deinit(a);
    try server.join(thread);
    try std.testing.expect(reply == .failed);
    try std.testing.expectEqual(plugin.Http.Phase.fetch, reply.failed.phase);
}

fn headerAllocationCase(alloc: Allocator) !void {
    const fields = try collectResponseHeaders(alloc, .init("HTTP/1.1 200 OK\r\nX-Public: alpha\r\nx-public: b\xe9ta\r\nOther: value\r\n\r\n"));
    defer freeResponseHeaders(alloc, fields);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expectEqualStrings("x-public", fields[0].name);
    try std.testing.expectEqualStrings("alpha, b\xc3\xa9ta", fields[0].value);
    try std.testing.expectEqualStrings("value", fields[1].value);
}

test "P23-HEAD response metadata frees every partial allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, headerAllocationCase, .{});
}

test "HTTP-FINAL ambient proxy trust bypasses only eligible hostname preflight" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("HTTP_PROXY", "http://proxy.public.invalid:8080");
    const Lookup = struct {
        calls: usize = 0,
        fn resolve(raw: ?*anyopaque, _: Allocator, _: []const u8, _: ?*tools.CancelSrc) ![]std.Io.net.IpAddress {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            return error.PublicLookupFailure;
        }
    };
    var lookup: Lookup = .{};
    const remote: plugin.Http.RemotePolicy = .{ .lookup = .{ .context = &lookup, .resolve_fn = Lookup.resolve } };
    var req: plugin.Http.Request = .{ .url = "http://public.invalid/data", .headers = &.{}, .max_redirects = 0, .max_body = 16, .trust_env_proxy = true };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const url = try normalizedUrl(ar, req.url);
    try std.testing.expect((try validateRemote(a, url, remote, req, &env, null)) == null);
    try std.testing.expectEqual(@as(usize, 0), lookup.calls);
    req.trust_env_proxy = false;
    try std.testing.expectError(error.PublicLookupFailure, validateRemote(a, url, remote, req, &env, null));
    req.trust_env_proxy = true;
    req.proxy = "";
    try std.testing.expectError(error.PublicLookupFailure, validateRemote(a, url, remote, req, &env, null));
    req.proxy = "http://explicit.invalid";
    try std.testing.expectError(error.PublicLookupFailure, validateRemote(a, url, remote, req, &env, null));
    req.proxy = null;
    try env.put("NO_PROXY", "public.invalid");
    try std.testing.expectError(error.PublicLookupFailure, validateRemote(a, url, remote, req, &env, null));
    try std.testing.expectEqual(@as(usize, 4), lookup.calls);
    const loopback = try normalizedUrl(ar, "http://127.0.0.1/");
    try std.testing.expectError(error.BlockedInternalAddress, validateRemote(a, loopback, remote, req, &env, null));
    const internal = try normalizedUrl(ar, "http://sub.localhost/");
    try std.testing.expectError(error.BlockedInternalHostname, validateRemote(a, internal, remote, req, &env, null));
}
