//! PI140-P28: pi 1.4.0's OAuth token refresh for a Pi profile's credentials.
//!
//! Every test here is offline: the token endpoint is a loopback stub that
//! answers with a fixture body and records the request it read, and the profile
//! is a temporary directory. No fixture in this file is a credential, and no
//! test reads or writes a real profile.
const std = @import("std");
const iog = @import("iog");
const pi_auth = @import("pi_auth.zig");
const pi_oauth = @import("pi_oauth.zig");
const cb = @import("oauth_callback.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

/// A loopback token endpoint: one POST, a fixed answer, and the request it read.
const TokenStub = struct {
    server: std.Io.net.Server,
    status: u16,
    reply: []const u8,
    req_buf: [8 * 1024]u8 = undefined,
    req_len: usize = 0,
    hits: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    fn init(status: u16, reply: []const u8) !TokenStub {
        const addr = try iog.net.parseIp("127.0.0.1", 0);
        return .{
            .status = status,
            .reply = reply,
            .server = try addr.listen(iog.get(), .{ .reuse_address = true }),
        };
    }

    fn deinit(self: *TokenStub) void {
        self.server.deinit(iog.get());
        self.* = undefined;
    }

    fn url(self: *const TokenStub, alloc: Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}{s}", .{ self.server.socket.address.getPort(), path });
    }

    fn request(self: *const TokenStub) []const u8 {
        return self.req_buf[0..self.req_len];
    }

    fn hitsCount(self: *const TokenStub) usize {
        return self.hits.load(.monotonic);
    }

    fn send(fd: std.posix.fd_t, bytes: []const u8) !void {
        var off: usize = 0;
        while (off < bytes.len) off += try cb.sockWrite(fd, bytes[off..]);
    }

    fn serve(self: *TokenStub) void {
        var conn = self.server.accept(iog.get()) catch return;
        defer conn.socket.close(iog.get());
        if (self.stop.load(.acquire)) return;
        _ = self.hits.fetchAdd(1, .monotonic);
        const fd = conn.socket.handle;
        var want: usize = std.math.maxInt(usize);
        while (self.req_len < self.req_buf.len) {
            const n = cb.sockRead(fd, self.req_buf[self.req_len..], 30_000) catch return;
            if (n == 0) break;
            self.req_len += n;
            if (want == std.math.maxInt(usize)) {
                if (std.mem.indexOf(u8, self.req_buf[0..self.req_len], "\r\n\r\n")) |head_end| {
                    const head = self.req_buf[0..head_end];
                    const at = std.ascii.findIgnoreCase(head, "content-length:") orelse 0;
                    if (at != 0) {
                        const line = head[at + "content-length:".len .. std.mem.indexOfScalarPos(u8, head, at, '\r') orelse head.len];
                        const body_len = std.fmt.parseInt(usize, std.mem.trim(u8, line, " \t"), 10) catch 0;
                        want = head_end + 4 + body_len;
                    }
                }
            }
            if (self.req_len >= want) break;
        }
        var head_buf: [256]u8 = undefined;
        const head = std.fmt.bufPrint(&head_buf, "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{
            self.status,
            if (self.status == 200) "OK" else "Bad Request",
            self.reply.len,
        }) catch return;
        send(fd, head) catch return;
        send(fd, self.reply) catch return;
        conn.shutdown(iog.get(), .send) catch {};
    }

    /// Unblock the accept and join the thread. Bounded by the accept.
    fn join(self: *TokenStub, thread: std.Thread) void {
        self.stop.store(true, .release);
        var addr: std.Io.net.IpAddress = self.server.socket.address;
        if (addr.connect(iog.get(), .{ .mode = .stream })) |poke| {
            poke.close(iog.get());
        } else |_| {}
        thread.join();
    }
};

/// A fixture JWT carrying one ChatGPT account id: the shape `pi_oauth` reads.
/// Built here so the test never pastes a token.
fn jwt(ar: Allocator, account_id: []const u8) ![]u8 {
    const header = "{\"alg\":\"none\",\"typ\":\"JWT\"}";
    const payload = try std.fmt.allocPrint(
        ar,
        "{{\"{s}\":{{\"chatgpt_account_id\":\"{s}\"}}}}",
        .{ pi_oauth.account_claim_path, account_id },
    );
    return std.fmt.allocPrint(ar, "{s}.{s}.fixture-signature", .{
        try b64(ar, header),
        try b64(ar, payload),
    });
}

fn b64(ar: Allocator, bytes: []const u8) ![]u8 {
    const out = try ar.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(bytes.len));
    _ = std.base64.url_safe_no_pad.Encoder.encode(out, bytes);
    return out;
}

/// Write `bytes` as `<root>/profile/auth.json` and hand back the profile dir.
fn writeProfile(tmp: *std.testing.TmpDir, bytes: []const u8) ![]u8 {
    try iog.makePath(tmp.dir, "profile");
    try iog.writeFile(tmp.dir, "profile/auth.json", bytes);
    return iog.realpathAlloc(testing.allocator, tmp.dir, "profile");
}

fn readProfile(ar: Allocator, profile: []const u8) ![]u8 {
    const path = try std.fs.path.join(ar, &.{ profile, "auth.json" });
    defer ar.free(path);
    const file = try iog.openFileAbsolute(path, .{});
    defer iog.close(file);
    return iog.readFileAllocHandle(ar, file, 1024 * 1024);
}

// ── pi's request, byte for byte ────────────────────────────────────────

test "PI140-P28-oauth-refresh-request-is-pis" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // pi's `refreshAnthropicToken`: a JSON body, pi's client id, and pi's
    // `postJson` headers.
    try testing.expectEqualStrings("https://platform.claude.com/v1/oauth/token", pi_oauth.anthropic_token_url);
    try testing.expectEqualStrings("https://auth.openai.com/oauth/token", pi_oauth.openai_codex_token_url);
    try testing.expectEqualStrings("application/json", pi_oauth.contentType(.anthropic));
    try testing.expectEqualStrings("application/json", pi_oauth.accept(.anthropic).?);
    try testing.expectEqualStrings(
        "{\"grant_type\":\"refresh_token\",\"client_id\":\"9d1c250a-e61b-44d9-88ed-5944d1962f5e\",\"refresh_token\":\"refresh-fixture\"}",
        try pi_oauth.refreshBody(ar, .anthropic, "refresh-fixture"),
    );

    // pi's `refreshOpenAICodexToken`: a URLSearchParams body, in pi's order.
    try testing.expectEqualStrings("application/x-www-form-urlencoded", pi_oauth.contentType(.openai_codex));
    try testing.expect(pi_oauth.accept(.openai_codex) == null);
    try testing.expectEqualStrings(
        "grant_type=refresh_token&refresh_token=refresh-fixture&client_id=app_EMoamEEZ73f0CkXaXp7hrann",
        try pi_oauth.refreshBody(ar, .openai_codex, "refresh-fixture"),
    );
    // A refresh token that needs encoding is encoded the way `URLSearchParams`
    // does it (`+` for a space, percent for the rest).
    try testing.expectEqualStrings(
        "grant_type=refresh_token&refresh_token=a+b%2Fc%3D&client_id=app_EMoamEEZ73f0CkXaXp7hrann",
        try pi_oauth.refreshBody(ar, .openai_codex, "a b/c="),
    );

    // pi's five-minute margin (`DEFAULT_OAUTH_MINIMUM_VALIDITY_MS`).
    try testing.expectEqual(@as(i64, 5 * 60 * 1000), pi_oauth.margin_ms);
    try testing.expect(pi_oauth.expiresSoon(1_000_000, 1_000_001));
    try testing.expect(pi_oauth.expiresSoon(1_000_000, 1_000_000 + pi_oauth.margin_ms));
    try testing.expect(!pi_oauth.expiresSoon(1_000_000, 1_000_000 + pi_oauth.margin_ms + 1));
}

// ── An expired token is refreshed ──────────────────────────────────────

test "PI140-P28-oauth-refresh-an-expired-token" {
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try writeProfile(&tmp,
        \\{"anthropic":{"type":"oauth","access":"sk-ant-oat01-expired","refresh":"refresh-old","expires":1000},
        \\ "openai-codex":{"type":"oauth","access":"codex-access","refresh":"codex-refresh","expires":4102444800000}}
    );
    defer a.free(profile);
    const auth_path = try std.fs.path.join(a, &.{ profile, "auth.json" });
    defer a.free(auth_path);

    // pi's answer: a new pair and a lifetime measured from now.
    var stub = try TokenStub.init(200, "{\"access_token\":\"sk-ant-oat01-fresh\",\"refresh_token\":\"refresh-new\",\"expires_in\":3600}");
    defer stub.deinit();
    const url = try stub.url(a, "/v1/oauth/token");
    defer a.free(url);

    // The clock the margin is measured against is the caller's: the new
    // credential has an hour, less pi's five minutes.
    const now_ms: i64 = 1_800_000_000_000;
    const thread = try std.Thread.spawn(.{}, TokenStub.serve, .{&stub});
    var file = try pi_auth.load(a, auth_path);
    defer file.deinit();
    const stored = file.get("anthropic").?.oauth;
    const outcome = try pi_oauth.ensureFresh(a, auth_path, .anthropic, stored, .{
        .endpoints = .{ .anthropic = url },
        .now_ms = struct {
            fn now() i64 {
                return 1_800_000_000_000;
            }
        }.now,
    });
    stub.join(thread);

    const fresh = switch (outcome) {
        .credential => |c| c,
        .failed => |text| {
            std.debug.print("unexpected failure: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
    };
    defer pi_oauth.freeCredential(a, fresh);
    try testing.expectEqualStrings("sk-ant-oat01-fresh", fresh.access);
    try testing.expectEqualStrings("refresh-new", fresh.refresh);
    try testing.expectEqual(now_ms + 3600 * 1000 - pi_oauth.margin_ms, fresh.expires);
    try testing.expect(fresh.account_id == null);

    // pi's request, on the wire: one JSON POST of pi's body.
    const req = stub.request();
    try testing.expect(std.mem.startsWith(u8, req, "POST /v1/oauth/token HTTP/1.1\r\n"));
    try testing.expect(std.mem.indexOf(u8, req, "Content-Type: application/json") != null);
    try testing.expect(std.mem.indexOf(u8, req, "Accept: application/json") != null);
    const body = req[std.mem.indexOf(u8, req, "\r\n\r\n").? + 4 ..];
    try testing.expectEqualStrings(
        "{\"grant_type\":\"refresh_token\",\"client_id\":\"9d1c250a-e61b-44d9-88ed-5944d1962f5e\",\"refresh_token\":\"refresh-old\"}",
        body,
    );
}

test "PI140-P28-oauth-refresh-writes-pis-credential-and-keeps-every-entry" {
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try writeProfile(&tmp,
        \\{"acme":{"type":"api_key","key":"sk-literal","env":{"ACME_TOKEN":"literal-value"}},
        \\ "anthropic":{"type":"oauth","access":"sk-ant-oat01-expired","refresh":"refresh-old","expires":1000},
        \\ "openai-codex":{"type":"oauth","access":"codex-access","refresh":"codex-refresh","expires":4102444800000}}
    );
    defer a.free(profile);
    const auth_path = try std.fs.path.join(a, &.{ profile, "auth.json" });
    defer a.free(auth_path);

    var stub = try TokenStub.init(200, "{\"access_token\":\"sk-ant-oat01-fresh\",\"refresh_token\":\"refresh-new\",\"expires_in\":3600}");
    defer stub.deinit();
    const url = try stub.url(a, "/v1/oauth/token");
    defer a.free(url);

    const thread = try std.Thread.spawn(.{}, TokenStub.serve, .{&stub});
    var file = try pi_auth.load(a, auth_path);
    defer file.deinit();
    const outcome = try pi_oauth.ensureFresh(a, auth_path, .anthropic, file.get("anthropic").?.oauth, .{
        .endpoints = .{ .anthropic = url },
    });
    stub.join(thread);
    const fresh = switch (outcome) {
        .credential => |c| c,
        .failed => return error.TestUnexpectedResult,
    };
    defer pi_oauth.freeCredential(a, fresh);

    // The file: pi's `JSON.stringify(data, null, 2)`, the refreshed credential
    // under the provider id, every other entry where it was.
    const text = try readProfile(a, profile);
    defer a.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "{\n  \"acme\": {\n    \"type\": \"api_key\",\n    \"key\": \"sk-literal\",\n    \"env\": {\n      \"ACME_TOKEN\": \"literal-value\"\n    }\n  },\n  \"anthropic\": {\n"));
    try testing.expect(std.mem.indexOf(u8, text, "\"openai-codex\": {\n    \"type\": \"oauth\",\n    \"access\": \"codex-access\",\n    \"refresh\": \"codex-refresh\",\n    \"expires\": 4102444800000\n  }") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"access\": \"sk-ant-oat01-fresh\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"refresh\": \"refresh-new\"") != null);
    // The old credential is gone from the file, not left beside the new one.
    try testing.expect(std.mem.indexOf(u8, text, "sk-ant-oat01-expired") == null);

    var reloaded = try pi_auth.load(a, auth_path);
    defer reloaded.deinit();
    try testing.expectEqual(@as(usize, 3), reloaded.entries.len);
    try testing.expectEqualStrings("sk-ant-oat01-fresh", reloaded.get("anthropic").?.oauth.access);
    try testing.expectEqualStrings("codex-refresh", reloaded.get("openai-codex").?.oauth.refresh);
    try testing.expectEqualStrings("sk-literal", reloaded.get("acme").?.api_key.spec);
}

// ── Codex: the account id comes from the new token ─────────────────────

test "PI140-P28-oauth-refresh-codex-carries-the-new-account-id" {
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const old_token = try jwt(ar, "acct-old");
    const new_token = try jwt(ar, "acct-new");
    const stored_json = try std.fmt.allocPrint(ar,
        "{{\"openai-codex\":{{\"type\":\"oauth\",\"access\":\"{s}\",\"refresh\":\"codex-refresh\",\"expires\":1000,\"accountId\":\"acct-old\"}}}}",
        .{old_token},
    );
    const profile = try writeProfile(&tmp, stored_json);
    defer a.free(profile);
    const auth_path = try std.fs.path.join(a, &.{ profile, "auth.json" });
    defer a.free(auth_path);

    const reply = try std.fmt.allocPrint(ar, "{{\"access_token\":\"{s}\",\"refresh_token\":\"codex-refresh-new\",\"expires_in\":7200}}", .{new_token});
    var stub = try TokenStub.init(200, reply);
    defer stub.deinit();
    const url = try stub.url(a, "/oauth/token");
    defer a.free(url);

    const now_ms: i64 = 1_800_000_000_000;
    const thread = try std.Thread.spawn(.{}, TokenStub.serve, .{&stub});
    var file = try pi_auth.load(a, auth_path);
    defer file.deinit();
    const stored = file.get("openai-codex").?.oauth;
    try testing.expectEqualStrings("acct-old", stored.account_id.?);
    const outcome = try pi_oauth.ensureFresh(a, auth_path, .openai_codex, stored, .{
        .endpoints = .{ .openai_codex = url },
        .now_ms = struct {
            fn now() i64 {
                return 1_800_000_000_000;
            }
        }.now,
    });
    stub.join(thread);

    const fresh = switch (outcome) {
        .credential => |c| c,
        .failed => |text| {
            std.debug.print("unexpected failure: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
    };
    // pi's codex flow stores the account id of the token it just received.
    defer pi_oauth.freeCredential(a, fresh);
    try testing.expectEqualStrings("acct-new", fresh.account_id.?);
    try testing.expectEqualStrings(new_token, fresh.access);
    // pi's codex `expires` carries no margin.
    try testing.expectEqual(now_ms + 7200 * 1000, fresh.expires);

    // The form body pi sends, and its content type.
    const req = stub.request();
    try testing.expect(std.mem.indexOf(u8, req, "Content-Type: application/x-www-form-urlencoded") != null);
    try testing.expect(std.ascii.findIgnoreCase(req, "\r\nAccept:") == null);
    const body = req[std.mem.indexOf(u8, req, "\r\n\r\n").? + 4 ..];
    try testing.expectEqualStrings(
        "grant_type=refresh_token&refresh_token=codex-refresh&client_id=app_EMoamEEZ73f0CkXaXp7hrann",
        body,
    );

    // The file keeps pi's field order, `accountId` included.
    const text = try readProfile(a, profile);
    defer a.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"expires\": ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"accountId\": \"acct-new\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "acct-old") == null);
}

// ── The lock: one refresh, under pi's lock ─────────────────────────────

test "PI140-P28-oauth-refresh-takes-pis-lock-and-a-winner-is-used-as-it-is" {
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try writeProfile(&tmp,
        \\{"anthropic":{"type":"oauth","access":"sk-ant-oat01-expired","refresh":"refresh-old","expires":1000}}
    );
    defer a.free(profile);
    const auth_path = try std.fs.path.join(a, &.{ profile, "auth.json" });
    defer a.free(auth_path);

    // A token endpoint nothing should reach: the credential another holder
    // writes is the one this call must use.
    var stub = try TokenStub.init(200, "{\"access_token\":\"must-not-be-used\",\"refresh_token\":\"x\",\"expires_in\":3600}");
    defer stub.deinit();
    const url = try stub.url(a, "/v1/oauth/token");
    defer a.free(url);
    const thread = try std.Thread.spawn(.{}, TokenStub.serve, .{&stub});

    // Another writer takes pi's lock, then writes a credential measured from
    // this test's clock, then releases.
    const Holder = struct {
        auth_path: []const u8,
        locked: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            const lock_path = pi_auth.lockPath(std.heap.smp_allocator, self.auth_path) catch return;
            defer std.heap.smp_allocator.free(lock_path);
            var held = pi_auth.Lock.acquire(std.heap.smp_allocator, lock_path, .{}) catch return;
            self.locked.store(true, .release);
            // pi's read-modify-write, holding the lock.
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            pi_auth.writeLocked(arena.allocator(), self.auth_path, "anthropic", .{ .oauth = .{
                .access = "sk-ant-oat01-from-the-winner",
                .refresh = "refresh-winner",
                .expires = iog.unixMilli() + 3600 * 1000,
            } }) catch {};
            // Hold it long enough that the waiter must wait for it.
            iog.sleepNs(40 * std.time.ns_per_ms) catch {};
            held.release();
        }
    };
    var holder = Holder{ .auth_path = auth_path };
    const holder_thread = try std.Thread.spawn(.{}, Holder.run, .{&holder});
    // Bounded: the holder locks as its first step.
    var waited: u32 = 0;
    while (!holder.locked.load(.acquire) and waited < 5000) : (waited += 1)
        try iog.sleepNs(std.time.ns_per_ms);
    try testing.expect(holder.locked.load(.acquire));

    var file = try pi_auth.load(a, auth_path);
    defer file.deinit();
    const outcome = try pi_oauth.ensureFresh(a, auth_path, .anthropic, file.get("anthropic").?.oauth, .{
        .endpoints = .{ .anthropic = url },
        .lock = .{ .wait_ms = 30_000, .retry_ms = 1 },
    });
    holder_thread.join();
    stub.join(thread);

    const fresh = switch (outcome) {
        .credential => |c| c,
        .failed => |text| {
            std.debug.print("unexpected failure: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
    };
    // The winner's credential, and the token endpoint was never called: pi's
    // double-checked locking refreshes once, not twice.
    defer pi_oauth.freeCredential(a, fresh);
    try testing.expectEqualStrings("sk-ant-oat01-from-the-winner", fresh.access);
    try testing.expectEqualStrings("refresh-winner", fresh.refresh);
    try testing.expectEqual(@as(usize, 0), stub.hitsCount());

    // The lock is gone: a later writer takes it.
    const lock_path = try pi_auth.lockPath(a, auth_path);
    defer a.free(lock_path);
    try testing.expectError(error.FileNotFound, iog.accessAbsolute(lock_path, .{}));
}

test "PI140-P28-oauth-refresh-waits-out-a-lock-and-gives-up-bounded" {
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try writeProfile(&tmp,
        \\{"anthropic":{"type":"oauth","access":"sk-ant-oat01-expired","refresh":"refresh-old","expires":1000}}
    );
    defer a.free(profile);
    const auth_path = try std.fs.path.join(a, &.{ profile, "auth.json" });
    defer a.free(auth_path);

    // A lock another process holds and does not release in time: pi's wait is
    // bounded, and so is this one (`error.AuthStoreBusy`, never a hang).
    const lock_path = try pi_auth.lockPath(a, auth_path);
    defer a.free(lock_path);
    var held = try pi_auth.Lock.acquire(a, lock_path, .{});
    defer held.release();

    var stub = try TokenStub.init(200, "{}");
    defer stub.deinit();
    const url = try stub.url(a, "/v1/oauth/token");
    defer a.free(url);
    const thread = try std.Thread.spawn(.{}, TokenStub.serve, .{&stub});

    var file = try pi_auth.load(a, auth_path);
    defer file.deinit();
    const started = iog.unixMilli();
    try testing.expectError(error.AuthStoreBusy, pi_oauth.ensureFresh(a, auth_path, .anthropic, file.get("anthropic").?.oauth, .{
        .endpoints = .{ .anthropic = url },
        .lock = .{ .wait_ms = 60, .retry_ms = 1 },
    }));
    stub.join(thread);
    try testing.expectEqual(@as(usize, 0), stub.hitsCount());
    // Bounded: the wait ended near its deadline, not at some default.
    try testing.expect(iog.unixMilli() - started < 5000);
}

// ── A failed refresh is pi's text ──────────────────────────────────────

test "PI140-P28-oauth-refresh-failure-is-pis-text" {
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try writeProfile(&tmp,
        \\{"anthropic":{"type":"oauth","access":"sk-ant-oat01-expired","refresh":"refresh-old","expires":1000}}
    );
    defer a.free(profile);
    const auth_path = try std.fs.path.join(a, &.{ profile, "auth.json" });
    defer a.free(auth_path);

    var stub = try TokenStub.init(400, "{\"error\":\"invalid_grant\"}");
    defer stub.deinit();
    const url = try stub.url(a, "/v1/oauth/token");
    defer a.free(url);

    const thread = try std.Thread.spawn(.{}, TokenStub.serve, .{&stub});
    var file = try pi_auth.load(a, auth_path);
    defer file.deinit();
    const outcome = try pi_oauth.ensureFresh(a, auth_path, .anthropic, file.get("anthropic").?.oauth, .{
        .endpoints = .{ .anthropic = url },
    });
    stub.join(thread);

    // pi's chain: `OAuth refresh failed for <id>: <the provider's own text>`.
    const expected = try std.fmt.allocPrint(a,
        "OAuth refresh failed for anthropic: Anthropic token refresh request failed. url={s}; details=HTTP request failed. status=400; url={s}; body={{\"error\":\"invalid_grant\"}}",
        .{ url, url },
    );
    defer a.free(expected);
    const text = switch (outcome) {
        .failed => |f| f,
        .credential => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings(expected, text);
    // The report reads the same text (`lastFailure`).
    try testing.expectEqualStrings(expected, pi_oauth.lastFailure().?);

    // The credential that failed stays in the file: pi writes only a
    // successful refresh, so the next run can try it again.
    const on_disk = try readProfile(a, profile);
    defer a.free(on_disk);
    try testing.expect(std.mem.indexOf(u8, on_disk, "sk-ant-oat01-expired") != null);

    // The codex flow names its own failure the way pi does.
    var codex_stub = try TokenStub.init(400, "nope");
    defer codex_stub.deinit();
    const codex_url = try codex_stub.url(a, "/oauth/token");
    defer a.free(codex_url);
    const codex_thread = try std.Thread.spawn(.{}, TokenStub.serve, .{&codex_stub});
    const codex_outcome = try pi_oauth.refresh(a, .openai_codex, .{
        .access = "sk-ant-oat01-expired",
        .refresh = "codex-refresh",
        .expires = 1000,
    }, .{ .endpoints = .{ .openai_codex = codex_url } });
    codex_stub.join(codex_thread);
    try testing.expectEqualStrings(
        "OAuth refresh failed for openai-codex: OpenAI Codex token refresh failed (400): nope",
        switch (codex_outcome) {
            .failed => |f| f,
            .credential => return error.TestUnexpectedResult,
        },
    );
}

test "PI140-P28-oauth-refresh-a-token-that-already-has-time-is-not-refreshed" {
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try writeProfile(&tmp,
        \\{"anthropic":{"type":"oauth","access":"sk-ant-oat01-live","refresh":"refresh-live","expires":4102444800000}}
    );
    defer a.free(profile);
    const auth_path = try std.fs.path.join(a, &.{ profile, "auth.json" });
    defer a.free(auth_path);

    var stub = try TokenStub.init(200, "{}");
    defer stub.deinit();
    const url = try stub.url(a, "/v1/oauth/token");
    defer a.free(url);
    const thread = try std.Thread.spawn(.{}, TokenStub.serve, .{&stub});

    var file = try pi_auth.load(a, auth_path);
    defer file.deinit();
    const stored = file.get("anthropic").?.oauth;
    const outcome = try pi_oauth.ensureFresh(a, auth_path, .anthropic, stored, .{ .endpoints = .{ .anthropic = url } });
    stub.join(thread);

    // The stored credential, unchanged, and no request: pi refreshes a
    // credential that is about to expire, not one that is live.
    const live = switch (outcome) {
        .credential => |c| c,
        .failed => return error.TestUnexpectedResult,
    };
    defer pi_oauth.freeCredential(a, live);
    try testing.expectEqualStrings("sk-ant-oat01-live", live.access);
    try testing.expectEqual(@as(usize, 0), stub.hitsCount());
}

test "PI140-P28-oauth-account-id-comes-from-the-token" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const token = try jwt(ar, "acct-fixture");
    try testing.expectEqualStrings("acct-fixture", try pi_oauth.codexAccountId(ar, token));
    // A token that is not the claim's JWT carries no account id.
    try testing.expectError(error.FailedAccountId, pi_oauth.codexAccountId(ar, "not-a-jwt"));
    try testing.expectError(error.FailedAccountId, pi_oauth.codexAccountId(ar, "a.b.c.d"));
    try testing.expectError(error.FailedAccountId, pi_oauth.codexAccountId(ar, "aaa.bbb.ccc"));
    const no_claim = try std.fmt.allocPrint(ar, "{s}.{s}.sig", .{ try b64(ar, "{}"), try b64(ar, "{}") });
    try testing.expectError(error.FailedAccountId, pi_oauth.codexAccountId(ar, no_claim));
}
