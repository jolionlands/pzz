//! Google authorized_user and service_account ADC, matching gemini-adc.ts.
//! Credentials and tokens are never included in diagnostics.
const std = @import("std");
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const credential = @import("web_access_credential.zig");
const config_mod = @import("web_access_pdf_config.zig");
const common = @import("web_access_pdf_http.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const token_endpoint = "https://oauth2.googleapis.com/token";
pub const Selected = struct { path: []const u8, project: []const u8, location: []const u8 };
pub const Outcome = union(enum) { ok: []const u8, failed: []const u8 };

fn normalized(value: ?[]const u8) ?[]const u8 {
    const v = credential.trim(value orelse return null);
    return if (v.len == 0) null else v;
}

pub fn select(ctx: *const plugin.Ctx, alloc: Allocator, config: config_mod.Config, explicit_base: bool, key_source: bool) Allocator.Error!?Selected {
    if (!std.ascii.eqlIgnoreCase(credential.trim(config.gemini_auth orelse ""), "adc") or explicit_base or key_source) return null;
    const project = normalized(config.gemini_project) orelse normalized(try ctx.env.getOwned(alloc, "GOOGLE_CLOUD_PROJECT")) orelse normalized(try ctx.env.getOwned(alloc, "GCLOUD_PROJECT")) orelse return null;
    const location = normalized(config.gemini_location) orelse normalized(try ctx.env.getOwned(alloc, "GOOGLE_CLOUD_LOCATION")) orelse return null;
    const path = normalized(try ctx.env.getOwned(alloc, "GOOGLE_APPLICATION_CREDENTIALS")) orelse blk: {
        const home = (try ctx.env.getOwned(alloc, "HOME")) orelse (try ctx.env.getOwned(alloc, "USERPROFILE")) orelse return null;
        break :blk try std.fs.path.join(alloc, &.{ home, ".config", "gcloud", "application_default_credentials.json" });
    };
    const file = iog.openFile(std.Io.Dir.cwd(), path, .{}) catch return null;
    iog.close(file);
    return .{ .path = path, .project = project, .location = location };
}

pub fn apiBase(alloc: Allocator, selected: Selected) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(alloc, "https://aiplatform.googleapis.com/v1/projects/{s}/locations/{s}/publishers/google", .{ try common.encode(alloc, selected.project, false), try common.encode(alloc, selected.location, false) });
}

// The source shares one refreshed token. This bounded cache also keys it by ADC
// bytes, preventing a changed profile from receiving a previous profile's token.
var cache_lock: std.atomic.Value(bool) = .init(false);
var cache_key: [32]u8 = @splat(0);
var cache_token: [16384]u8 = undefined;
var cache_len: usize = 0;
var cache_expires: i64 = 0;
fn lock() void {
    while (cache_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}
fn unlock() void {
    cache_lock.store(false, .release);
}

fn failed(alloc: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!Outcome {
    return .{ .failed = try std.fmt.allocPrint(alloc, fmt, args) };
}
fn string(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = object.get(name) orelse return null;
    return if (v == .string) normalized(v.string) else null;
}
fn parseFailure(alloc: Allocator, path: []const u8, detail: []const u8) Allocator.Error!Outcome {
    return failed(alloc, "Failed to parse Google Application Default Credentials file at {s}: {s}", .{ path, detail });
}

pub fn accessToken(ctx: *const plugin.Ctx, alloc: Allocator, selected: Selected, deadline: i64) Allocator.Error!Outcome {
    const file = iog.openFile(std.Io.Dir.cwd(), selected.path, .{}) catch |err| return failed(alloc, "Google Application Default Credentials file could not be read at {s}: {s}", .{ selected.path, @errorName(err) });
    defer iog.close(file);
    const raw = iog.readFileAllocHandle(alloc, file, 1 << 20) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return parseFailure(alloc, selected.path, @errorName(err)),
    };
    var key: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &key, .{});
    lock();
    if (cache_len != 0 and cache_expires > common.now() and std.mem.eql(u8, &key, &cache_key)) {
        const result = alloc.dupe(u8, cache_token[0..cache_len]);
        unlock();
        return .{ .ok = try result };
    }
    unlock();
    const parsed = std.json.parseFromSliceLeaky(Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return parseFailure(alloc, selected.path, "invalid JSON"),
    };
    if (parsed != .object) return parseFailure(alloc, selected.path, "credential root must be an object");
    const object = parsed.object;
    const kind = string(object, "type") orelse "authorized_user";
    var secrets: std.ArrayList(?[]const u8) = .empty;
    var endpoint: []const u8 = token_endpoint;
    const body = if (std.mem.eql(u8, kind, "authorized_user")) blk: {
        var fields: [3][]const u8 = undefined;
        inline for (.{ "client_id", "client_secret", "refresh_token" }, 0..) |field, i| {
            fields[i] = string(object, field) orelse return parseFailure(alloc, selected.path, "Gemini ADC authorized_user file is missing " ++ field);
            try secrets.append(alloc, fields[i]);
        }
        break :blk try std.fmt.allocPrint(alloc, "client_id={s}&client_secret={s}&refresh_token={s}&grant_type=refresh_token", .{ try common.encode(alloc, fields[0], true), try common.encode(alloc, fields[1], true), try common.encode(alloc, fields[2], true) });
    } else if (std.mem.eql(u8, kind, "service_account")) blk: {
        const email = string(object, "client_email") orelse return parseFailure(alloc, selected.path, "Gemini ADC service_account file is missing client_email");
        const private_key = string(object, "private_key") orelse return parseFailure(alloc, selected.path, "Gemini ADC service_account file is missing private_key");
        try secrets.append(alloc, private_key);
        const assertion = jwt(alloc, email, private_key, @divFloor(common.now(), 1000)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return parseFailure(alloc, selected.path, "invalid RSA private_key"),
        };
        try secrets.append(alloc, assertion);
        endpoint = string(object, "token_uri") orelse token_endpoint;
        break :blk try std.fmt.allocPrint(alloc, "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion={s}", .{try common.encode(alloc, assertion, true)});
    } else return failed(alloc, "Gemini ADC unsupported credential type \"{s}\" (expected authorized_user or service_account)", .{kind});
    if (ctx.canceled()) return .{ .failed = "Aborted" };
    if (common.now() >= deadline) return .{ .failed = "Gemini ADC token exchange timed out" };
    const http = ctx.http orelse return .{ .failed = "Gemini ADC token exchange has no HTTP transport" };
    const reply = try http.fetch(alloc, .{
        .url = endpoint,
        .method = .post,
        .body = body,
        .headers = &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }},
        .timeout_ms = common.remaining(deadline),
        .max_redirects = 0,
        .max_body = 1 << 20,
    }, ctx.cancel);
    const response = switch (reply) {
        .failed => |f| return failed(alloc, "Gemini ADC token exchange failed: {s}", .{try common.redact(alloc, f.message, secrets.items)}),
        .response => |r| r,
    };
    // Both ADC exchanges await res.text() before inspecting res.ok. An
    // incomplete response is a transport/body failure, not rejected credentials.
    if (response.body_state != .complete) return .{ .failed = "Gemini ADC token exchange response too large" };
    if (response.status < 200 or response.status > 299) {
        if (response.status == 400 or response.status == 401 or response.status == 403) return .{ .failed = try credential.message(alloc, "Gemini ADC", .@"oauth-credential-rejected") };
        const detail = try common.redact(alloc, response.body, secrets.items);
        return failed(alloc, "Gemini ADC token exchange failed ({d}): {s}", .{ response.status, detail[0..@min(300, detail.len)] });
    }
    const token_json = std.json.parseFromSliceLeaky(Value, alloc, response.body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = "Gemini ADC token exchange returned invalid JSON" },
    };
    if (token_json != .object) return .{ .failed = "Gemini ADC token exchange returned a non-object response" };
    const token = string(token_json.object, "access_token") orelse return .{ .failed = "Gemini ADC token exchange returned no access_token" };
    var expiry: f64 = 3600;
    if (token_json.object.get("expires_in")) |v| switch (v) {
        .integer => |n| expiry = @floatFromInt(n),
        .float => |n| if (std.math.isFinite(n)) {
            expiry = n;
        } else return .{ .failed = "Gemini ADC token exchange returned invalid expires_in" },
        else => return .{ .failed = "Gemini ADC token exchange returned invalid expires_in" },
    };
    const ttl: i64 = @intFromFloat(@max(60000, @min(expiry * 1000 - 60000, 365 * 86400000)));
    if (token.len <= cache_token.len) {
        lock();
        cache_key = key;
        @memcpy(cache_token[0..token.len], token);
        cache_len = token.len;
        cache_expires = common.now() + ttl;
        unlock();
    }
    return .{ .ok = token };
}

fn base64url(alloc: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const out = try alloc.alloc(u8, encoder.calcSize(bytes.len));
    return encoder.encode(out, bytes);
}

pub fn jwt(alloc: Allocator, email: []const u8, pem: []const u8, now_seconds: i64) (Allocator.Error || error{InvalidPrivateKey})![]const u8 {
    const header = try base64url(alloc, "{\"alg\":\"RS256\",\"typ\":\"JWT\"}");
    const claims = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(.{ .iss = email, .scope = "https://www.googleapis.com/auth/cloud-platform", .aud = token_endpoint, .iat = now_seconds, .exp = now_seconds + 3600 }, .{})});
    const assertion = try std.fmt.allocPrint(alloc, "{s}.{s}", .{ header, try base64url(alloc, claims) });
    const signature = try rsaSign(alloc, pem, assertion);
    return std.fmt.allocPrint(alloc, "{s}.{s}", .{ assertion, try base64url(alloc, signature) });
}

const Der = struct {
    bytes: []const u8,
    at: usize = 0,
    fn item(self: *Der, tag: u8) error{InvalidPrivateKey}![]const u8 {
        if (self.at + 2 > self.bytes.len or self.bytes[self.at] != tag) return error.InvalidPrivateKey;
        self.at += 1;
        const first = self.bytes[self.at];
        self.at += 1;
        var len: usize = first;
        if (first & 0x80 != 0) {
            const n = first & 0x7f;
            if (n == 0 or n > 4 or self.at + n > self.bytes.len or self.bytes[self.at] == 0) return error.InvalidPrivateKey;
            len = 0;
            for (self.bytes[self.at..][0..n]) |b| len = (len << 8) | b;
            self.at += n;
            if (len < 128) return error.InvalidPrivateKey;
        }
        if (len > self.bytes.len - self.at) return error.InvalidPrivateKey;
        const value = self.bytes[self.at..][0..len];
        self.at += len;
        return value;
    }
    fn integer(self: *Der) error{InvalidPrivateKey}![]const u8 {
        var value = try self.item(2);
        if (value.len == 0 or value[0] & 0x80 != 0) return error.InvalidPrivateKey;
        if (value.len > 1 and value[0] == 0) {
            if (value[1] & 0x80 == 0) return error.InvalidPrivateKey;
            value = value[1..];
        }
        return value;
    }
};

fn rsaSign(alloc: Allocator, pem: []const u8, text: []const u8) (Allocator.Error || error{InvalidPrivateKey})![]const u8 {
    if (pem.len > 16384) return error.InvalidPrivateKey;
    const pkcs8 = std.mem.startsWith(u8, pem, "-----BEGIN PRIVATE KEY-----");
    const label = if (pkcs8) "PRIVATE KEY" else "RSA PRIVATE KEY";
    const begin = try std.fmt.allocPrint(alloc, "-----BEGIN {s}-----", .{label});
    const end = try std.fmt.allocPrint(alloc, "-----END {s}-----", .{label});
    if (!std.mem.startsWith(u8, pem, begin)) return error.InvalidPrivateKey;
    const end_at = std.mem.indexOf(u8, pem, end) orelse return error.InvalidPrivateKey;
    var encoded: std.ArrayList(u8) = .empty;
    for (pem[begin.len..end_at]) |b| if (!std.ascii.isWhitespace(b)) {
        try encoded.append(alloc, b);
    };
    const decoder = std.base64.standard.Decoder;
    const der_bytes = try alloc.alloc(u8, decoder.calcSizeForSlice(encoded.items) catch return error.InvalidPrivateKey);
    decoder.decode(der_bytes, encoded.items) catch return error.InvalidPrivateKey;
    var outer: Der = .{ .bytes = der_bytes };
    var sequence: Der = .{ .bytes = try outer.item(0x30) };
    if (outer.at != outer.bytes.len) return error.InvalidPrivateKey;
    if (pkcs8) {
        const version = try sequence.integer();
        if (!std.mem.eql(u8, version, &.{0})) return error.InvalidPrivateKey;
        var algorithm: Der = .{ .bytes = try sequence.item(0x30) };
        const oid = try algorithm.item(6);
        if (!std.mem.eql(u8, oid, &.{ 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 1, 1 })) return error.InvalidPrivateKey;
        var inner: Der = .{ .bytes = try sequence.item(4) };
        sequence = .{ .bytes = try inner.item(0x30) };
        if (inner.at != inner.bytes.len) return error.InvalidPrivateKey;
    }
    const version = try sequence.integer();
    if (!std.mem.eql(u8, version, &.{0})) return error.InvalidPrivateKey;
    const modulus_bytes = try sequence.integer();
    const public_exponent = try sequence.integer();
    const private_exponent = try sequence.integer();
    for (0..5) |_| _ = try sequence.integer();
    if (sequence.at != sequence.bytes.len or modulus_bytes.len < 128 or modulus_bytes.len > 1024 or private_exponent.len > modulus_bytes.len or public_exponent.len > 8) return error.InvalidPrivateKey;
    const Modulus = std.crypto.ff.Modulus(8192);
    const modulus = Modulus.fromBytes(modulus_bytes, .big) catch return error.InvalidPrivateKey;
    const encoded_message = try alloc.alloc(u8, modulus_bytes.len);
    @memset(encoded_message, 0xff);
    encoded_message[0] = 0;
    encoded_message[1] = 1;
    const digest_info = "\x30\x31\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x01\x05\x00\x04\x20";
    const digest_at = encoded_message.len - 32;
    const info_at = digest_at - digest_info.len;
    encoded_message[info_at - 1] = 0;
    @memcpy(encoded_message[info_at..digest_at], digest_info);
    std.crypto.hash.sha2.Sha256.hash(text, encoded_message[digest_at..][0..32], .{});
    const message = Modulus.Fe.fromBytes(modulus, encoded_message, .big) catch return error.InvalidPrivateKey;
    const signature = modulus.powWithEncodedExponent(message, private_exponent, .big) catch return error.InvalidPrivateKey;
    const checked = modulus.powWithEncodedPublicExponent(signature, public_exponent, .big) catch return error.InvalidPrivateKey;
    if (!checked.eql(message)) return error.InvalidPrivateKey;
    const result = try alloc.alloc(u8, modulus_bytes.len);
    signature.toBytes(result, .big) catch return error.InvalidPrivateKey;
    return result;
}
