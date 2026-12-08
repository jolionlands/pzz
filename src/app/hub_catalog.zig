//! The hub's live model catalog: the bounded fetch, pz's cache of it, and the
//! refresh that runs beside the TUI.
//!
//! - **Fetch.** `GET <base minus /v1>/api/router/providers`
//!   (`Connection.refresh_url`), the route Pi's `/hub-refresh` reads
//!   (`provider-hub.ts`). It is bounded by `Connection.refresh_timeout_ms`
//!   (at most 4 s). The token is sent only to the configured base's origin
//!   (`hub.resolveToken` checks the target before it reads the token), and
//!   a redirect is refused, never followed. The answer is checked and reduced
//!   with `hub.reduceLive`.
//! - **Cache.** `<home>/.pz/hub-catalog.json`, pz's own state: never the
//!   Pi profile, never the Hub checkout. The first line is a header
//!   (`{"schema":1,"base_url":...,"fetched_at_ms":...,"models":N}`), the rest
//!   the reduced catalog. A cache written for another hub (another base URL)
//!   is not used. The file is replaced atomically.
//! - **Refresher.** One fetch on a thread of its own; the TUI polls it on its
//!   frame clock and applies the catalog between turns.
const std = @import("std");
const iog = @import("iog");
const hub = @import("../core/providers/hub.zig");
const fs_secure = @import("../core/fs_secure.zig");
const tls = @import("tls.zig");

const Allocator = std.mem.Allocator;

pub const cache_rel_path = ".pz/hub-catalog.json";
/// Largest live document read. The hub's full catalog is a few MB.
pub const max_live_bytes: usize = 16 * 1024 * 1024;
const cache_schema: i64 = 1;
const max_header_bytes: usize = 4096;

/// The cache file under `home`. The caller owns the path.
pub fn cachePath(alloc: Allocator, home: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(alloc, &.{ home, cache_rel_path });
}

/// What one fetch needs. The connection and the reader are borrowed for the
/// call.
pub const Fetch = struct {
    connection: hub.Connection,
    reader: hub.SecretReader,
    /// The run's CA bundle for an https hub; null uses the system roots.
    ca_file: ?[]const u8 = null,
    /// Ends the fetch early (pz is quitting).
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// The live catalog from the hub, checked and reduced. The caller owns it.
pub fn fetch(alloc: Allocator, f: Fetch) !hub.LiveCatalog {
    const raw = try fetchRaw(alloc, f);
    defer alloc.free(raw);
    return hub.reduceLive(alloc, raw);
}

/// One line that says why a refresh failed, for the user. It names the
/// reason, never the URL or the token.
pub fn failureText(err: anyerror) []const u8 {
    return switch (err) {
        error.Timeout => "the hub did not answer within 4 s",
        error.Canceled => "canceled",
        error.Redirected => "the hub answered with a redirect, which pz does not follow",
        error.HttpUnauthorized => "the hub refused the token",
        error.HttpStatus => "the hub answered with an error status",
        error.BodyTooLarge => "the catalog is larger than pz reads",
        error.InvalidLiveCatalog => "the hub's answer is not a model catalog",
        error.EmptyLiveCatalog => "Hub returned no available models",
        error.CredentialOriginMismatch => "the token may not be sent to this endpoint",
        error.CredentialReadFailed, error.InvalidToken => "no usable Hub token",
        error.ConnectionRefused => "the hub refused the connection",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

const Completion = union(enum) { request: void, interrupted: anyerror };
const GetResult = anyerror![]u8;

fn fetchRaw(alloc: Allocator, f: Fetch) ![]u8 {
    if (f.cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    const io = iog.get();
    const now = std.Io.Clock.now(.awake, io);
    const Ns = @TypeOf(now.nanoseconds);
    const span: Ns = @as(Ns, f.connection.refresh_timeout_ms) * std.time.ns_per_ms;
    const deadline: std.Io.Timestamp = .{ .nanoseconds = now.nanoseconds + span };
    var slot: ?GetResult = null;
    defer clearSlot(alloc, &slot);
    var events: [2]Completion = undefined;
    var selection = std.Io.Select(Completion).init(io, &events);
    // Joins the request before the slot and the borrowed connection die.
    defer selection.cancelDiscard();
    try selection.concurrent(.request, runGet, .{ alloc, f, &slot });
    try selection.concurrent(.interrupted, waitInterrupt, .{ io, deadline, f.cancel });
    const winner = try selection.await();
    selection.cancelDiscard();
    switch (winner) {
        .interrupted => |err| return err,
        .request => {},
    }
    // A result that came in after the deadline does not count.
    if (std.Io.Clock.now(.awake, io).nanoseconds >= deadline.nanoseconds) return error.Timeout;
    const outcome = slot orelse return error.RequestIncomplete;
    slot = null;
    return outcome;
}

fn clearSlot(alloc: Allocator, slot: *?GetResult) void {
    const outcome = slot.* orelse return;
    if (outcome) |bytes| alloc.free(bytes) else |_| {
        // The error that won is the one returned.
    }
    slot.* = null;
}

fn waitInterrupt(io: std.Io, deadline: std.Io.Timestamp, cancel: ?*const std.atomic.Value(bool)) anyerror {
    while (true) {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
        const remaining = deadline.nanoseconds - std.Io.Clock.now(.awake, io).nanoseconds;
        if (remaining <= 0) return error.Timeout;
        const ns = if (cancel != null) @min(remaining, 10 * std.time.ns_per_ms) else remaining;
        try std.Io.sleep(io, .fromNanoseconds(ns), .awake);
    }
}

fn runGet(alloc: Allocator, f: Fetch, slot: *?GetResult) void {
    slot.* = get(alloc, f);
}

/// An empty literal is a provider entry without a key: the request goes out
/// without a token (a hub that needs one answers 401).
fn hasToken(credential: hub.Credential) bool {
    return switch (credential) {
        .literal => |bytes| bytes.len != 0,
        else => true,
    };
}

fn get(alloc: Allocator, f: Fetch) ![]u8 {
    const url = f.connection.refresh_url;
    var auth: ?[]u8 = null;
    defer if (auth) |value| {
        std.crypto.secureZero(u8, value);
        alloc.free(value);
    };
    if (hasToken(f.connection.credential)) {
        var secret = try hub.resolveToken(alloc, f.connection, url, f.reader);
        defer secret.deinit();
        auth = try std.fmt.allocPrint(alloc, "Bearer {s}", .{secret.bytes});
    } else try hub.checkTarget(f.connection, url);

    var http = if (std.mem.startsWith(u8, url, "https://"))
        try tls.initClient(alloc, f.ca_file)
    else
        std.http.Client{ .allocator = alloc, .io = iog.get(), .now = iog.nowTs() };
    defer http.deinit();

    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(alloc);
    try headers.append(alloc, .{ .name = "Accept", .value = "application/json" });
    if (auth) |value| try headers.append(alloc, .{ .name = "Authorization", .value = value });
    for (f.connection.headers) |header| try headers.append(alloc, .{ .name = header.name, .value = header.value });

    var req = try http.request(.GET, try std.Uri.parse(url), .{
        .extra_headers = headers.items,
        .keep_alive = false,
        // A redirect could hand the token to another host: it comes back
        // here, and is refused.
        .redirect_behavior = .unhandled,
    });
    defer req.deinit();
    try req.sendBodiless();
    var head_buf: [8192]u8 = undefined;
    var resp = try req.receiveHead(&head_buf);
    const status = resp.head.status;
    if (status.class() == .redirect) return error.Redirected;
    if ((status == .unauthorized or status == .forbidden) and auth != null) return error.HttpUnauthorized;
    if (status.class() != .success) return error.HttpStatus;
    var transfer_buf: [16384]u8 = undefined;
    var decomp: std.http.Decompress = undefined;
    var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = resp.readerDecompressing(&transfer_buf, &decomp, &decomp_buf);
    return reader.allocRemaining(alloc, .limited(max_live_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.BodyTooLarge,
        else => return err,
    };
}

// ── The cache ──────────────────────────────────────────────────────────────

/// A cache file read for one hub.
pub const Cached = struct {
    /// The whole file.
    bytes: []u8,
    /// The reduced catalog, a slice of `bytes`.
    catalog: []const u8,
    fetched_at_ms: i64,
    models: usize,

    pub fn deinit(self: *Cached, alloc: Allocator) void {
        alloc.free(self.bytes);
        self.* = undefined;
    }
};

pub const CacheRead = union(enum) {
    /// No cache file yet.
    none,
    /// The cache was written for another hub (another base URL).
    other_hub,
    ok: Cached,
};

const Header = struct {
    schema: i64,
    base_url: []const u8,
    fetched_at_ms: i64,
    models: usize,
};

/// The cache at `path`, when it was written for the hub at `base_url` (the
/// normalized `Connection.base_url`). A file that is not a cache is
/// `error.InvalidCache`; its catalog part is checked when it is merged.
pub fn readCache(alloc: Allocator, path: []const u8, base_url: []const u8) !CacheRead {
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .none,
        else => return err,
    };
    defer iog.close(file);
    const bytes = iog.readFileAllocHandle(alloc, file, max_live_bytes + max_header_bytes) catch |err| switch (err) {
        error.StreamTooLong => return error.InvalidCache,
        else => return err,
    };
    errdefer alloc.free(bytes);
    const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.InvalidCache;
    if (end > max_header_bytes) return error.InvalidCache;
    const parsed = std.json.parseFromSlice(Header, alloc, bytes[0..end], .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCache,
    };
    defer parsed.deinit();
    if (parsed.value.schema != cache_schema) return error.InvalidCache;
    if (!std.mem.eql(u8, parsed.value.base_url, base_url)) {
        alloc.free(bytes);
        return .other_hub;
    }
    return .{ .ok = .{
        .bytes = bytes,
        .catalog = bytes[end + 1 ..],
        .fetched_at_ms = parsed.value.fetched_at_ms,
        .models = parsed.value.models,
    } };
}

/// Replace the cache at `path` with `live`, fetched from `base_url`.
pub fn writeCache(alloc: Allocator, path: []const u8, base_url: []const u8, live: hub.LiveCatalog, now_ms: i64) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const header: Header = .{ .schema = cache_schema, .base_url = base_url, .fetched_at_ms = now_ms, .models = live.models };
    // The allocating writer fails only when its allocation does.
    writeCacheText(&out.writer, header, live.json) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    try writeAtomic(alloc, path, out.written());
}

fn writeCacheText(w: *std.Io.Writer, header: Header, catalog: []const u8) std.Io.Writer.Error!void {
    try std.json.Stringify.value(header, .{}, w);
    try w.writeByte('\n');
    try w.writeAll(catalog);
}

fn writeAtomic(alloc: Allocator, path: []const u8, payload: []const u8) !void {
    const dir_path = std.fs.path.dirname(path) orelse return error.NoCacheDirectory;
    const leaf = std.fs.path.basename(path);
    iog.makeDirAbsolute(dir_path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir = try std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{});
    defer dir.close(iog.get());
    var nonce: [8]u8 = undefined;
    iog.randomBytes(&nonce);
    const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
    const tmp = try std.fmt.allocPrint(alloc, ".{s}.{s}.tmp", .{ leaf, @as([]const u8, &nonce_hex) });
    defer alloc.free(tmp);
    var file = try fs_secure.createConfined(dir, tmp, .{ .exclusive = true });
    var open = true;
    errdefer {
        if (open) file.close(iog.get());
        // The error being returned is the one the caller reports; a temporary
        // file that cannot be removed as well is named here.
        dir.deleteFile(iog.get(), tmp) catch |cleanup| std.log.warn("hub catalog: cannot remove {s}: {s}", .{ tmp, @errorName(cleanup) });
    }
    try file.writeStreamingAll(iog.get(), payload);
    try file.sync(iog.get());
    file.close(iog.get());
    open = false;
    try dir.rename(tmp, dir, leaf, iog.get());
}

/// Fetch the live catalog and write it to the cache: what `/hub-refresh`
/// and the background refresh do. The model count on success.
pub fn refreshCache(alloc: Allocator, f: Fetch, cache_path: []const u8) !usize {
    var live = try fetch(alloc, f);
    defer live.deinit(alloc);
    try writeCache(alloc, cache_path, f.connection.base_url, live, iog.unixMilli());
    return live.models;
}

// ── The refresh beside the TUI ─────────────────────────────────────────────

/// A deep copy of a connection for a thread that outlives the run's prepared
/// state (a `/reload` replaces that state while a fetch may run).
fn copyConnection(ar: Allocator, connection: hub.Connection) Allocator.Error!hub.Connection {
    var out = connection;
    out.base_url = try ar.dupe(u8, connection.base_url);
    out.mcp_url = try ar.dupe(u8, connection.mcp_url);
    out.origin = try ar.dupe(u8, connection.origin);
    out.mcp_origin = try ar.dupe(u8, connection.mcp_origin);
    out.refresh_url = try ar.dupe(u8, connection.refresh_url);
    out.credential = switch (connection.credential) {
        .file => |value| .{ .file = try ar.dupe(u8, value) },
        .environment => |value| .{ .environment = try ar.dupe(u8, value) },
        .automatic_local => |value| .{ .automatic_local = try ar.dupe(u8, value) },
        .literal => |value| .{ .literal = try ar.dupe(u8, value) },
    };
    const headers = try ar.alloc(hub.Header, connection.headers.len);
    for (connection.headers, headers) |source, *destination| destination.* = .{
        .name = try ar.dupe(u8, source.name),
        .value = try ar.dupe(u8, source.value),
    };
    out.headers = headers;
    return out;
}

/// One refresh at a time, on a thread; the UI thread starts it and polls it.
pub const Refresher = struct {
    pub const Outcome = union(enum) {
        /// The cache holds the new catalog; the number of models it lists.
        ok: usize,
        failed: anyerror,
    };

    alloc: Allocator,
    thread: ?std.Thread = null,
    arena: ?std.heap.ArenaAllocator = null,
    /// The arena's copy of a literal credential (the token itself), wiped
    /// before the arena goes.
    token: ?[]const u8 = null,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    /// Written by the thread before `done` is set.
    outcome: Outcome = .{ .ok = 0 },
    /// The refresh was asked for by `/hub-refresh` (its outcome is always
    /// reported), not started at startup.
    asked: bool = false,

    pub fn running(self: *const Refresher) bool {
        return self.thread != null;
    }

    /// Start a refresh. False when one is already running.
    pub fn start(self: *Refresher, f: Fetch, cache_path: []const u8, asked: bool) !bool {
        if (self.thread != null) {
            self.asked = self.asked or asked;
            return false;
        }
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();
        const ar = arena.allocator();
        var job = f;
        job.connection = try copyConnection(ar, f.connection);
        // The copied literal token is wiped before its arena is freed, on
        // the error paths below as in `releaseJob`.
        const token: ?[]const u8 = switch (job.connection.credential) {
            .literal => |bytes| bytes,
            else => null,
        };
        errdefer if (token) |bytes| std.crypto.secureZero(u8, @constCast(bytes));
        job.ca_file = if (f.ca_file) |path| try ar.dupe(u8, path) else null;
        job.cancel = &self.cancel;
        const path = try ar.dupe(u8, cache_path);
        self.done.store(false, .release);
        self.cancel.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, work, .{ self, job, path });
        self.arena = arena;
        self.token = token;
        self.asked = asked;
        return true;
    }

    fn work(self: *Refresher, job: Fetch, cache_path: []const u8) void {
        self.outcome = if (refreshCache(self.alloc, job, cache_path)) |count| .{ .ok = count } else |err| .{ .failed = err };
        self.done.store(true, .release);
    }

    /// The outcome of a finished refresh, once; null while it runs or when
    /// none was started.
    pub fn poll(self: *Refresher) ?Outcome {
        const thread = self.thread orelse return null;
        if (!self.done.load(.acquire)) return null;
        thread.join();
        self.thread = null;
        self.releaseJob();
        return self.outcome;
    }

    fn releaseJob(self: *Refresher) void {
        if (self.token) |bytes| std.crypto.secureZero(u8, @constCast(bytes));
        self.token = null;
        if (self.arena) |*arena| arena.deinit();
        self.arena = null;
    }

    /// Ends a running refresh (pz is quitting) and waits for it.
    pub fn deinit(self: *Refresher) void {
        if (self.thread) |thread| {
            self.cancel.store(true, .release);
            thread.join();
            self.thread = null;
        }
        self.releaseJob();
    }
};

// ── Tests ──────────────────────────────────────────────────────────────────

const http_mock = @import("../test/http_mock.zig");
const testing = std.testing;

const test_token = "b5-test-token-0123456789";
const live_body =
    \\{"providers":[{"name":"hub01","has_key":true,"fallback":false,"api_base":"http://198.51.100.1:18000/v1","default_model":"qwen3.8-27b-nvfp4","models":["qwen4-35b-a3b"],"models_detailed":[{"id":"qwen4-35b-a3b","context_length":524288,"tools":true}]},{"name":"spare","has_key":false,"models":["nothing"]}],"count":2,"hidden_providers":[]}
;

fn testRoute(alloc: Allocator, base_url: []const u8, timeout_ms: u32, token: []const u8) !hub.Route {
    return hub.prepareRoute(alloc, .{ .base_url = base_url, .timeout_ms = timeout_ms, .identity = "laptop", .client_host = "b5-host", .credential = .{} }, .{ .literal = token });
}

fn testReader() hub.SecretReader {
    return .{ .context = null, .read = struct {
        fn read(_: ?*anyopaque, credential: hub.Credential, destination: []u8) anyerror!usize {
            const bytes = switch (credential) {
                .literal => |value| value,
                else => return error.CredentialReadFailed,
            };
            @memcpy(destination[0..bytes.len], bytes);
            return bytes.len;
        }
    }.read };
}

test "B5-FETCH the live fetch reads the hub's catalog with the token and the identity, and reduces it" {
    const alloc = testing.allocator;
    var server = try http_mock.Server.init(alloc, &.{.{
        .expect = .{ .method = "GET", .target = "/api/router/providers" },
        .resp = .{ .headers = &.{"Content-Type: application/json"}, .body = live_body },
    }});
    defer server.deinit();
    const thread = try server.spawn();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);
    var route = try testRoute(alloc, base, 4000, test_token);
    defer route.deinit();
    var live = fetch(alloc, .{ .connection = route.connection, .reader = testReader() }) catch |err| {
        // The fetch's error is the one the test reports; the stub's own
        // failure, if any, is named beside it.
        server.join(thread) catch |join_err| std.debug.print("B5-FETCH: the stub failed too: {s}\n", .{@errorName(join_err)});
        return err;
    };
    defer live.deinit(alloc);
    try server.join(thread);
    // hub01's two lanes; the provider without a key lists nothing.
    try testing.expectEqual(@as(usize, 2), live.models);
    try testing.expect(std.mem.indexOf(u8, live.json, "api_base") == null);
    const request = server.request(0);
    try testing.expectEqualStrings("Bearer " ++ test_token, http_mock.header(request, "authorization").?);
    try testing.expectEqualStrings("laptop", http_mock.header(request, "x-hub-identity").?);
}

test "B5-FETCH-TIMEOUT a hub that never answers ends the fetch at its bound" {
    const alloc = testing.allocator;
    // A listener that never accepts: the connection completes in the
    // kernel's backlog and the request is never answered.
    const addr = try iog.net.parseIp("127.0.0.1", 0);
    var listener = try addr.listen(iog.get(), .{ .reuse_address = true });
    defer listener.deinit(iog.get());
    const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
    defer alloc.free(base);
    var route = try testRoute(alloc, base, 300, test_token);
    defer route.deinit();
    try testing.expectEqual(@as(u32, 300), route.connection.refresh_timeout_ms);
    const started = iog.unixMilli();
    try testing.expectError(error.Timeout, fetch(alloc, .{ .connection = route.connection, .reader = testReader() }));
    // Bounded: the fetch ends near its 300 ms, never at a socket's own timeout.
    try testing.expect(iog.unixMilli() - started < 3000);
}

test "B5-FETCH-REDIRECT a redirect is refused and the token never reaches the other host" {
    const alloc = testing.allocator;
    var other = try http_mock.Server.init(alloc, &.{.{ .resp = .{ .body = live_body } }});
    defer other.deinit();
    const other_thread = try other.spawn();
    const location = try std.fmt.allocPrint(alloc, "Location: http://127.0.0.1:{d}/api/router/providers", .{other.port()});
    defer alloc.free(location);
    var srv = try http_mock.Server.init(alloc, &.{.{
        .expect = .{ .method = "GET", .target = "/api/router/providers" },
        .resp = .{ .status = "302 Found", .headers = &.{location} },
    }});
    defer srv.deinit();
    const hub_thread = try srv.spawn();
    const base = try srv.urlAlloc(alloc, "/v1");
    defer alloc.free(base);
    var route = try testRoute(alloc, base, 4000, test_token);
    defer route.deinit();
    const got = fetch(alloc, .{ .connection = route.connection, .reader = testReader() });
    try srv.join(hub_thread);
    try other.join(other_thread);
    try testing.expectError(error.Redirected, got);
    try testing.expectEqual(@as(usize, 1), srv.requestCount());
    try testing.expectEqual(@as(usize, 0), other.requestCount());
}

test "B5-FETCH-EMPTY an answer that lists no model is refused and is not a catalog" {
    const alloc = testing.allocator;
    var server = try http_mock.Server.initSeq(alloc, &.{
        .{ .body = "{\"providers\":[{\"name\":\"spare\",\"has_key\":false,\"models\":[\"x\"]}]}" },
        .{ .body = "<html>proxy error</html>" },
        .{ .status = "401 Unauthorized", .body = "{}" },
    });
    defer server.deinit();
    const thread = try server.spawn();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);
    var route = try testRoute(alloc, base, 4000, test_token);
    defer route.deinit();
    const f: Fetch = .{ .connection = route.connection, .reader = testReader() };
    const empty = fetch(alloc, f);
    const html = fetch(alloc, f);
    const refused = fetch(alloc, f);
    try server.join(thread);
    try testing.expectError(error.EmptyLiveCatalog, empty);
    try testing.expectError(error.InvalidLiveCatalog, html);
    try testing.expectError(error.HttpUnauthorized, refused);
}

test "B5-CACHE the cache keeps the reduced catalog for its hub and refuses a damaged file" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try cachePath(alloc, root);
    defer alloc.free(path);
    // No file yet.
    try testing.expect((try readCache(alloc, path, "http://hub.test/v1")) == .none);
    var live = try hub.reduceLive(alloc, live_body);
    defer live.deinit(alloc);
    try writeCache(alloc, path, "http://hub.test/v1", live, 1_796_500_000_000);
    var read = try readCache(alloc, path, "http://hub.test/v1");
    switch (read) {
        .ok => |*cached| {
            defer cached.deinit(alloc);
            try testing.expectEqualStrings(live.json, cached.catalog);
            try testing.expectEqual(@as(usize, 2), cached.models);
            try testing.expectEqual(@as(i64, 1_796_500_000_000), cached.fetched_at_ms);
        },
        else => return error.TestUnexpectedResult,
    }
    // Written for another hub: not used.
    try testing.expect((try readCache(alloc, path, "http://other.test/v1")) == .other_hub);
    // Not a cache: refused by name.
    try iog.writeFile(tmp.dir, ".pz/hub-catalog.json", "{\"schema\":2}\n{}");
    try testing.expectError(error.InvalidCache, readCache(alloc, path, "http://hub.test/v1"));
    try iog.writeFile(tmp.dir, ".pz/hub-catalog.json", "no header line");
    try testing.expectError(error.InvalidCache, readCache(alloc, path, "http://hub.test/v1"));
}

test "B5B-HOSTILE-REFRESH a hostile answer to the background refresh fails it by name, never a crash" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try cachePath(alloc, root);
    defer alloc.free(path);
    for ([_]usize{ 300, 100_000 }) |depth| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(alloc);
        try body.appendSlice(alloc, "{\"providers\":[{\"name\":\"hub01\",\"has_key\":true,\"models\":[\"q4\"],\"models_detailed\":[{\"id\":\"q4\",\"probe\":");
        try body.appendNTimes(alloc, '[', depth);
        try body.appendNTimes(alloc, ']', depth);
        try body.appendSlice(alloc, "}]}]}");
        var server = try http_mock.Server.init(alloc, &.{.{
            .expect = .{ .method = "GET", .target = "/api/router/providers" },
            .resp = .{ .body = body.items },
        }});
        defer server.deinit();
        const thread = try server.spawn();
        const base = try server.urlAlloc(alloc, "/v1");
        defer alloc.free(base);
        var route = try testRoute(alloc, base, 4000, test_token);
        defer route.deinit();
        var refresher: Refresher = .{ .alloc = alloc };
        defer refresher.deinit();
        try testing.expect(try refresher.start(.{ .connection = route.connection, .reader = testReader() }, path, true));
        var outcome: ?Refresher.Outcome = null;
        const deadline = iog.unixMilli() + 10_000;
        while (outcome == null and iog.unixMilli() < deadline) {
            outcome = refresher.poll();
            if (outcome == null) try iog.sleepNs(10 * std.time.ns_per_ms);
        }
        try server.join(thread);
        const got = outcome orelse return error.TestUnexpectedResult;
        try testing.expect(got == .failed);
        try testing.expectEqual(@as(anyerror, error.InvalidLiveCatalog), got.failed);
        // Nothing was cached.
        var read = try readCache(alloc, path, base);
        switch (read) {
            .none => {},
            .ok => |*cached| {
                cached.deinit(alloc);
                return error.TestUnexpectedResult;
            },
            .other_hub => return error.TestUnexpectedResult,
        }
    }
}

test "B5-REFRESHER the background refresh writes the cache and reports once" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try cachePath(alloc, root);
    defer alloc.free(path);
    var server = try http_mock.Server.init(alloc, &.{.{
        .expect = .{ .method = "GET", .target = "/api/router/providers" },
        .resp = .{ .body = live_body },
    }});
    defer server.deinit();
    const thread = try server.spawn();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);
    var route = try testRoute(alloc, base, 4000, test_token);
    var refresher: Refresher = .{ .alloc = alloc };
    defer refresher.deinit();
    try testing.expect(try refresher.start(.{ .connection = route.connection, .reader = testReader() }, path, true));
    // The refresher copied the connection: the run's state may go meanwhile.
    route.deinit();
    try testing.expect(!try refresher.start(.{ .connection = undefined, .reader = testReader() }, path, false));
    var outcome: ?Refresher.Outcome = null;
    const deadline = iog.unixMilli() + 10_000;
    while (outcome == null and iog.unixMilli() < deadline) {
        outcome = refresher.poll();
        if (outcome == null) try iog.sleepNs(10 * std.time.ns_per_ms);
    }
    try server.join(thread);
    try testing.expectEqual(Refresher.Outcome{ .ok = 2 }, outcome orelse return error.TestUnexpectedResult);
    try testing.expect(refresher.asked);
    try testing.expect(refresher.poll() == null);
    var read = try readCache(alloc, path, base);
    switch (read) {
        .ok => |*cached| cached.deinit(alloc),
        else => return error.TestUnexpectedResult,
    }
}
