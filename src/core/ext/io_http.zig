//! Bounded HTTP port for the Pi-profile host. A call owns its connection and
//! always joins the request before returning, including timeout/cancel races.
const std = @import("std");
const iog = @import("iog");
const ports = @import("io.zig");
const jstext = @import("../jstext.zig");
const whatwg = @import("../whatwg_url.zig");
const Allocator = std.mem.Allocator;

pub const Http = struct {
    context: ?*anyopaque = null,
    fetch_fn: *const fn (Http, Allocator, Request) anyerror!Response = nativeFetch,
    pub const Request = struct {
        url: []const u8,
        method: std.http.Method = .GET,
        body: ?[]const u8 = null,
        headers: []const std.http.Header = &.{},
        env: ?*const std.process.Environ.Map = null,
        deadline_ms: u64 = 30000,
        cancel: ?*const ports.Cancel = null,
        max_body: usize = max_bytes,
    };
    pub const max_bytes = 16 * 1024 * 1024;
    pub const Response = struct {
        status: u16,
        body: []u8,
        pub fn deinit(self: Response, alloc: Allocator) void { alloc.free(self.body); }
    };
    fn nativeFetch(_: Http, alloc: Allocator, request: Request) !Response {
        if (request.max_body > max_bytes or request.headers.len > 128) return error.InvalidHttpInput;
        if (request.body) |body| if (body.len > max_bytes) return error.BodyTooLarge;
        {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            _ = try parsedTarget(arena.allocator(), request.url);
        }
        var bytes: usize = 0;
        for (request.headers) |header| {
            if (header.name.len == 0) return error.InvalidHttpInput;
            for (header.name) |c| {
                if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return error.InvalidHttpInput;
            }
            for (header.value) |c| {
                if ((c < 32 and c != '\t') or c == 127) return error.InvalidHttpInput;
            }
            bytes = std.math.add(usize, bytes, header.name.len) catch return error.InvalidHttpInput;
            bytes = std.math.add(usize, bytes, header.value.len) catch return error.InvalidHttpInput;
            if (bytes > 65536) return error.InvalidHttpInput;
        }
        const io = iog.get();
        try io.checkCancel();
        if (request.cancel) |cancel| if (cancel.isSet()) return error.Canceled;
        const at = std.Io.Clock.now(.awake, io).nanoseconds;
        const Ns = @TypeOf(at);
        const span = std.math.mul(Ns, @as(Ns, request.deadline_ms), std.time.ns_per_ms) catch return error.InvalidDeadline;
        const until = std.math.add(Ns, at, span) catch return error.InvalidDeadline;
        if (until <= at) return error.DeadlineExceeded;
        var job: Job = .{ .alloc = alloc, .request = request };
        var slot: ?Job.Result = null;
        defer if (slot) |outcome| {
            if (outcome) |response| response.deinit(alloc) else |_| {
                // A losing request error is superseded by the winning deadline.
            }
        };
        const Event = union(enum) { request: void, interrupted: anyerror };
        var events: [2]Event = undefined;
        var select = std.Io.Select(Event).init(io, &events);
        defer select.cancelDiscard();
        try select.concurrent(.request, Job.run, .{ &job, &slot });
        try select.concurrent(.interrupted, Job.watch, .{ request.cancel, until });
        const winner = try select.await();
        select.cancelDiscard();
        switch (winner) {
            .interrupted => |err| return err,
            .request => {},
        }
        try io.checkCancel();
        if (request.cancel) |cancel| if (cancel.isSet()) return error.Canceled;
        if (std.Io.Clock.now(.awake, io).nanoseconds >= until) return error.DeadlineExceeded;
        const outcome = slot orelse return error.RequestIncomplete;
        slot = null;
        return outcome;
    }

    const Job = struct {
        const Result = anyerror!Response;
        alloc: Allocator,
        request: Request,
        fn run(self: *Job, slot: *?Result) void { slot.* = self.fetch(); }
        fn watch(cancel: ?*const ports.Cancel, until: i96) anyerror {
            while (true) {
                if (cancel) |c| if (c.isSet()) return error.Canceled;
                const left = until - std.Io.Clock.now(.awake, iog.get()).nanoseconds;
                if (left <= 0) return error.DeadlineExceeded;
                std.Io.sleep(iog.get(), .fromNanoseconds(@min(left, 5 * std.time.ns_per_ms)), .awake) catch |err| return err;
            }
        }
        fn fetch(self: *Job) !Response {
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            var client: std.http.Client = .{ .allocator = self.alloc, .io = iog.get() };
            defer client.deinit();
            var inherited: ?ports.Env.Snapshot = null;
            defer if (inherited) |*env| env.deinit();
            const env = self.request.env orelse blk: {
                inherited = try ports.Env.capture(arena.allocator());
                break :blk &inherited.?.map;
            };
            try ports.Env.check(env);
            if (try proxyFor(arena.allocator(), self.request.url, env)) |proxy| {
                var proxy_env = std.process.Environ.Map.init(arena.allocator());
                defer proxy_env.deinit();
                try proxy_env.put("HTTP_PROXY", proxy);
                try proxy_env.put("HTTPS_PROXY", proxy);
                try client.initDefaultProxies(arena.allocator(), &proxy_env);
            }
            const uri = try std.Uri.parse(try (try parsedTarget(arena.allocator(), self.request.url)).hrefAlloc(arena.allocator()));
            var req = try client.request(self.request.method, uri, .{
                .keep_alive = false,
                .redirect_behavior = .not_allowed,
                .extra_headers = self.request.headers,
            });
            defer req.deinit();
            if (self.request.body) |body| try req.sendBodyComplete(try arena.allocator().dupe(u8, body)) else try req.sendBodiless();
            var head_buf: [8192]u8 = undefined;
            var response = req.receiveHead(&head_buf) catch |err| switch (err) {
                error.TooManyHttpRedirects, error.RedirectRequiresResend => return error.RedirectRefused,
                else => return err,
            };
            const status: u16 = @intFromEnum(response.head.status);
            switch (status) {
                301, 302, 303, 307, 308 => return error.RedirectRefused,
                else => {},
            }
            var transfer_buf: [16384]u8 = undefined;
            var decomp: std.http.Decompress = undefined;
            var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
            const reader = response.readerDecompressing(&transfer_buf, &decomp, &decomp_buf);
            const body = reader.allocRemaining(self.alloc, .limited(self.request.max_body)) catch |err| switch (err) {
                error.StreamTooLong => return error.BodyTooLarge,
                else => return err,
            };
            return .{ .status = status, .body = body };
        }
    };

    fn parsedTarget(alloc: Allocator, url: []const u8) !whatwg.Url {
        if (url.len > 32768 or std.mem.indexOfScalar(u8, url, 0) != null) return error.InvalidHttpInput;
        const parsed = try whatwg.parse(alloc, url);
        if (!std.ascii.eqlIgnoreCase(parsed.scheme, "http") and !std.ascii.eqlIgnoreCase(parsed.scheme, "https")) return error.UnsupportedProtocol;
        if (parsed.host == null) return error.MissingHost;
        return parsed;
    }
    /// pi-ai/dist/utils/node-http-proxy.js:10-17,33-113. This is per-target:
    /// never hand std's environment loader a NO_PROXY list it does not match.
    pub fn proxyFor(alloc: Allocator, url: []const u8, env: *const std.process.Environ.Map) !?[]u8 {
        try ports.Env.check(env);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const uri = try parsedTarget(arena.allocator(), url);
        const host = stripBrackets(uri.hostname());
        const explicit_port = uri.port orelse 0;
        // Pi uses parseInt(url.port) || DEFAULT_PROXY_PORTS[protocol], so zero
        // also selects the default for NO_PROXY matching (not the connection).
        const port: u16 = if (explicit_port != 0) explicit_port else if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
        if (noProxy(host, port, envValue(env, "no_proxy", "NO_PROXY"))) return null;
        const specific = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) envValue(env, "https_proxy", "HTTPS_PROXY") else envValue(env, "http_proxy", "HTTP_PROXY");
        const value = if (specific.len != 0) specific else envValue(env, "all_proxy", "ALL_PROXY");
        if (value.len == 0) return null;
        const result = if (std.mem.indexOf(u8, value, "://") == null) try std.fmt.allocPrint(alloc, "{s}://{s}", .{ uri.scheme, value }) else try alloc.dupe(u8, value);
        errdefer alloc.free(result);
        const parsed = std.Uri.parse(result) catch return error.InvalidProxyUrl;
        if (!std.ascii.eqlIgnoreCase(parsed.scheme, "http") and !std.ascii.eqlIgnoreCase(parsed.scheme, "https")) return error.UnsupportedProxyProtocol;
        if (parsed.host == null) return error.InvalidProxyUrl;
        return result;
    }
    fn envValue(env: *const std.process.Environ.Map, lower: []const u8, upper: []const u8) []const u8 {
        if (env.get(lower)) |value| if (value.len != 0) return value;
        if (env.get(upper)) |value| if (value.len != 0) return value;
        return "";
    }
    fn stripBrackets(host: []const u8) []const u8 {
        return if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    }
    const Entry = struct { host: []const u8, port: i64 = 0 };
    fn parsePort(text: []const u8) ?i64 {
        var n: usize = 0;
        if (text.len != 0 and (text[0] == '+' or text[0] == '-')) n += 1;
        const start = n;
        while (n < text.len and std.ascii.isDigit(text[n])) : (n += 1) {}
        if (start == n) return null;
        // Overlarge JS Number ports cannot match a TCP port.
        return std.fmt.parseInt(i64, text[0..n], 10) catch std.math.maxInt(i64);
    }
    fn entry(text: []const u8) Entry {
        if (text[0] == '[') if (std.mem.indexOfScalar(u8, text, ']')) |end| {
            return .{ .host = text[1..end], .port = if (end + 1 < text.len and text[end + 1] == ':') parsePort(text[end + 2 ..]) orelse 0 else 0 };
        };
        if (std.mem.indexOfScalar(u8, text, ':')) |colon| {
            if (std.mem.lastIndexOfScalar(u8, text, ':') == colon) if (parsePort(text[colon + 1 ..])) |p| return .{ .host = text[0..colon], .port = p };
        }
        return .{ .host = text };
    }
    fn separator(text: []const u8) usize {
        if (text[0] == ',') return 1;
        const n = std.unicode.utf8ByteSequenceLength(text[0]) catch return 0;
        if (n > text.len) return 0;
        const cp = std.unicode.utf8Decode(text[0..n]) catch return 0;
        return if (jstext.space(cp)) n else 0;
    }
    fn noProxy(host: []const u8, port: u16, list: []const u8) bool {
        if (std.mem.eql(u8, list, "*")) return true;
        var at: usize = 0;
        while (at < list.len) {
            const skip = separator(list[at..]);
            if (skip != 0) { at += skip; continue; }
            const start = at;
            at += 1;
            while (at < list.len and separator(list[at..]) == 0) : (at += 1) {}
            const parsed = entry(list[start..at]);
            if (parsed.port != 0 and parsed.port != port) continue;
            var domain = stripBrackets(parsed.host);
            if (std.mem.startsWith(u8, domain, "*.")) domain = domain[2..] else if (domain.len != 0 and (domain[0] == '.' or domain[0] == '*')) domain = domain[1..];
            if (domain.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(host, domain)) return true;
            if (host.len > domain.len and host[host.len - domain.len - 1] == '.' and std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain)) return true;
        }
        return false;
    }
};
