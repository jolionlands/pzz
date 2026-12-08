//! Datalab PDF conversion (`datalab-pdf-extract.ts`): upload, confirm, convert,
//! poll, then a bounded independent best-effort delete. The synchronous native
//! transport may wait for cleanup; the source launches cleanup in the background.
const std = @import("std");
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const pdf_config = @import("web_access_pdf_config.zig");
const credential = @import("web_access_credential.zig");
const common = @import("web_access_pdf_http.zig");
const jstext = @import("../../jstext.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Header = plugin.Http.Header;

pub const default_base = "https://www.datalab.to/api/v1";
const prefix = "Datalab PDF conversion ";
const max_response = 4 * 1024 * 1024;

pub const Result = struct { markdown: []const u8, pages: usize };
pub const Outcome = union(enum) { ok: Result, failed: []const u8 };

const Json = union(enum) { object: std.json.ObjectMap, failed: []const u8 };

const Call = struct {
    ctx: *const plugin.Ctx,
    arena: Allocator,
    key: []const u8,
    deadline: i64,

    fn fail(self: Call, comptime fmt: []const u8, args: anytype) Allocator.Error!Json {
        return .{ .failed = try std.fmt.allocPrint(self.arena, fmt, args) };
    }

    fn redact(self: Call, text: []const u8) Allocator.Error![]const u8 {
        return common.redact(self.arena, text, &.{self.key});
    }

    /// One JSON call; non-2xx, redirects, oversize and bad JSON are failures.
    fn json(self: Call, method: plugin.Http.Method, url: []const u8, headers: []const Header, body: ?[]const u8) Allocator.Error!Json {
        const http = self.ctx.http orelse return self.fail("{s}failed: the run has no HTTP transport", .{prefix});
        if (self.ctx.canceled()) return .{ .failed = "Aborted" };
        if (common.now() >= self.deadline) return .{ .failed = prefix ++ "timed out" };
        const reply = try http.fetch(self.arena, .{ .url = url, .headers = headers, .method = method, .body = body, .max_redirects = 0, .max_body = max_response + 1, .timeout_ms = common.remaining(self.deadline), .head_policy = .{ .check = responsePolicy } }, self.ctx.cancel);
        const response = switch (reply) {
            .failed => |f| return self.fail("{s}failed: {s}", .{ prefix, try self.redact(f.message) }),
            .response => |r| r,
        };
        if (response.body.len > max_response or response.body_state != .complete) return self.fail("{s}response too large", .{prefix});
        if (response.status < 200 or response.status > 299) {
            const redacted = try self.redact(response.body);
            const snippet = redacted[0..@min(300, redacted.len)];
            const reason = response.status_text orelse "";
            if (snippet.len == 0) return self.fail("{s}failed: HTTP {d} {s}", .{ prefix, response.status, reason });
            return self.fail("{s}failed: HTTP {d} {s}: {s}", .{ prefix, response.status, reason, snippet });
        }
        const parsed = std.json.parseFromSliceLeaky(Value, self.arena, response.body, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail("{s}returned invalid JSON", .{prefix}),
        };
        if (parsed != .object) return self.fail("{s}returned invalid JSON object", .{prefix});
        return .{ .object = parsed.object };
    }
};

fn responsePolicy(_: ?*anyopaque, head: plugin.Http.Head) plugin.Http.BodyAction {
    return if ((head.content_length orelse 0) > max_response) .skip else .read;
}

fn unreadBody(_: ?*anyopaque, _: plugin.Http.Head) plugin.Http.BodyAction {
    // Source checks put.ok without awaiting put.text()/arrayBuffer(). In
    // particular, a slow, missing or malformed response body cannot fail PUT.
    return .skip;
}

fn str(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = object.get(name) orelse return null;
    return if (v == .string and credential.trim(v.string).len != 0) credential.trim(v.string) else null;
}

/// `file_id` may arrive as a string or a number.
fn fileId(arena: Allocator, object: std.json.ObjectMap) Allocator.Error!?[]const u8 {
    const v = object.get("file_id") orelse return null;
    if (v == .string) {
        const value = credential.trim(v.string);
        return if (value.len != 0) value else null;
    }
    // JSON.parse produces an IEEE-754 Number even for integral JSON tokens.
    // String(number) also canonicalizes -0 and uses JavaScript's exponent bounds.
    const number: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return null,
    };
    if (!std.math.isFinite(number)) return null;
    var buffer: [64]u8 = undefined;
    const text = jstext.numberText(&buffer, number) catch unreachable;
    return try arena.dupe(u8, text);
}

/// `datalabFilename` (`datalab-pdf-extract.ts:558`).
pub fn filename(arena: Allocator, title: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_dash = false;
    for (title) |c| {
        const lower = std.ascii.toLower(c);
        if (std.ascii.isAlphanumeric(lower)) {
            if (pending_dash and out.items.len != 0) try out.append(arena, '-');
            pending_dash = false;
            try out.append(arena, lower);
        } else if (std.ascii.isWhitespace(c) or c == '-') pending_dash = true;
    }
    if (out.items.len > 60) out.shrinkRetainingCapacity(60);
    while (out.items.len != 0 and out.items[out.items.len - 1] == '-') out.shrinkRetainingCapacity(out.items.len - 1);
    return if (out.items.len == 0) "document" else out.items;
}

fn originOf(url: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, url, "://") orelse return null;
    const end = std.mem.indexOfAnyPos(u8, url, at + 3, "/?#") orelse url.len;
    return url[0..end];
}

fn countPages(markdown: []const u8) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, markdown, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "<!-- Page ") or !std.mem.endsWith(u8, line, " -->")) continue;
        const digits = line["<!-- Page ".len .. line.len - 4];
        if (digits.len != 0 and std.mem.indexOfNone(u8, digits, "0123456789") == null) n += 1;
    }
    return n;
}

fn finish(call: Call, object: std.json.ObjectMap) Allocator.Error!Outcome {
    const raw = if (object.get("markdown")) |m| (if (m == .string) m.string else "") else "";
    const markdown = std.mem.trim(u8, raw, " \t\r\n");
    if (markdown.len == 0) return .{ .failed = try std.fmt.allocPrint(call.arena, "{s}returned empty markdown", .{prefix}) };
    var pages = countPages(markdown);
    if (object.get("page_count")) |p| switch (p) {
        .integer => |i| if (i > 0) {
            pages = @intCast(i);
        },
        .float => |f| if (std.math.isFinite(f) and f > 0 and f < @as(f64, @floatFromInt(std.math.maxInt(usize)))) {
            pages = @intFromFloat(@floor(f));
        },
        else => {},
    };
    return .{ .ok = .{ .markdown = markdown, .pages = pages } };
}

/// Convert `pdf` (the downloaded bytes). `title` names the uploaded file.
pub fn convert(ctx: *const plugin.Ctx, arena: Allocator, config: pdf_config.Config, pdf: []const u8, title: []const u8) Allocator.Error!Outcome {
    const env = ctx.env;
    const resolved = try credential.resolve(ctx, arena, "Datalab", config.datalab_key, try env.getOwned(arena, "DATALAB_API_KEY"));
    const key = switch (resolved) {
        .failed => |m| return .{ .failed = m },
        .value => |v| v orelse return .{ .failed = "Datalab PDF conversion requires a configured Datalab API key" },
    };
    const base_raw = credential.trim((try env.getOwned(arena, "DATALAB_API_BASE")) orelse "");
    const base = std.mem.trimEnd(u8, if (base_raw.len == 0) default_base else base_raw, "/");
    const api_origin = common.origin(arena, base) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = "Failed to parse DATALAB_API_BASE: expected an absolute URL" },
    };
    const location_raw = credential.trim((try env.getOwned(arena, "DATALAB_PROCESSING_LOCATION")) orelse "");
    const location = if (location_raw.len == 0) "us" else try std.ascii.allocLowerString(arena, location_raw);
    if (!std.mem.eql(u8, location, "us") and !std.mem.eql(u8, location, "eu")) {
        return .{ .failed = try std.fmt.allocPrint(arena, "Failed to parse DATALAB_PROCESSING_LOCATION: expected \"eu\" or \"us\", got \"{s}\"", .{location_raw}) };
    }
    const mode = config.datalab_mode orelse "balanced";
    if (!std.mem.eql(u8, mode, "fast") and !std.mem.eql(u8, mode, "balanced") and !std.mem.eql(u8, mode, "accurate")) {
        return .{ .failed = try std.fmt.allocPrint(arena, "Failed to parse datalab mode: expected \"fast\", \"balanced\", or \"accurate\", got \"{s}\"", .{mode}) };
    }
    const call: Call = .{ .ctx = ctx, .arena = arena, .key = key, .deadline = common.now() + @as(i64, @intCast(config.timeout_ms)) };
    const auth = [_]Header{.{ .name = "x-api-key", .value = key }};
    const json_headers = [_]Header{ .{ .name = "x-api-key", .value = key }, .{ .name = "content-type", .value = "application/json" } };
    var file_id: ?[]const u8 = null;
    defer if (file_id) |id| deleteFile(call, base, id);

    const upload_body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .filename = try std.fmt.allocPrint(arena, "{s}.pdf", .{try filename(arena, title)}), .content_type = "application/pdf", .processing_location = location }, .{})});
    const upload = switch (try call.json(.post, try std.fmt.allocPrint(arena, "{s}/files/upload", .{base}), &json_headers, upload_body)) {
        .failed => |m| return .{ .failed = m },
        .object => |o| o,
    };
    const upload_url = str(upload, "upload_url") orelse return .{ .failed = prefix ++ "failed: missing upload_url" };
    file_id = try fileId(arena, upload) orelse return .{ .failed = prefix ++ "failed: missing file_id" };

    const put_headers = [_]Header{.{ .name = "content-type", .value = "application/pdf" }};
    const http = ctx.http orelse return .{ .failed = prefix ++ "failed: the run has no HTTP transport" };
    if (ctx.canceled()) return .{ .failed = "Aborted" };
    if (common.now() >= call.deadline) return .{ .failed = prefix ++ "timed out" };
    const put = try http.fetch(arena, .{ .url = upload_url, .headers = &put_headers, .method = .put, .body = pdf, .max_redirects = 0, .max_body = max_response + 1, .timeout_ms = common.remaining(call.deadline), .head_policy = .{ .check = unreadBody } }, ctx.cancel);
    switch (put) {
        .failed => |f| return .{ .failed = try std.fmt.allocPrint(arena, "Datalab PDF upload failed: {s}", .{try call.redact(f.message)}) },
        .response => |r| if (r.status < 200 or r.status > 299) {
            return .{ .failed = try std.fmt.allocPrint(arena, "Datalab PDF upload failed: HTTP {d} {s}", .{ r.status, r.status_text orelse "" }) };
        },
    }

    const confirmed = switch (try call.json(.get, try std.fmt.allocPrint(arena, "{s}/files/{s}/confirm", .{ base, try common.encode(arena, file_id.?, false) }), &auth, null)) {
        .failed => |m| return .{ .failed = m },
        .object => |o| o,
    };
    file_id = (try fileId(arena, confirmed)) orelse file_id;
    const reference = str(confirmed, "reference") orelse str(upload, "reference") orelse return .{ .failed = prefix ++ "failed: missing file reference" };

    const boundary = "pzDatalabBoundary7d3f";
    const form = try std.fmt.allocPrint(arena, "--{0s}\r\nContent-Disposition: form-data; name=\"file_url\"\r\n\r\n{1s}\r\n--{0s}\r\nContent-Disposition: form-data; name=\"output_format\"\r\n\r\nmarkdown\r\n--{0s}\r\nContent-Disposition: form-data; name=\"mode\"\r\n\r\n{2s}\r\n--{0s}\r\nContent-Disposition: form-data; name=\"max_pages\"\r\n\r\n{3d}\r\n--{0s}\r\nContent-Disposition: form-data; name=\"paginate\"\r\n\r\ntrue\r\n--{0s}--\r\n", .{ boundary, reference, mode, config.max_pages });
    const form_headers = [_]Header{ .{ .name = "x-api-key", .value = key }, .{ .name = "content-type", .value = "multipart/form-data; boundary=" ++ boundary } };
    var current = switch (try call.json(.post, try std.fmt.allocPrint(arena, "{s}/convert", .{base}), &form_headers, form)) {
        .failed => |m| return .{ .failed = m },
        .object => |o| o,
    };
    var check_url: ?[]const u8 = null;
    while (true) {
        const status = str(current, "status") orelse "";
        if (std.mem.eql(u8, status, "complete")) return finish(call, current);
        if (std.mem.eql(u8, status, "failed")) {
            return .{ .failed = try std.fmt.allocPrint(arena, "{s}failed: {s}", .{ prefix, try call.redact(str(current, "error") orelse "unknown error") }) };
        }
        if (check_url == null) {
            const check = str(current, "request_check_url") orelse return .{ .failed = prefix ++ "failed: missing request_check_url" };
            check_url = common.resolve(arena, base, check) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .failed = prefix ++ "failed: invalid request_check_url" },
            };
            const check_origin = common.origin(arena, check_url.?) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .failed = prefix ++ "failed: invalid request_check_url" },
            };
            if (!std.mem.eql(u8, check_origin, api_origin)) return .{ .failed = prefix ++ "failed: request_check_url has an unexpected origin" };
        }
        if (common.now() >= call.deadline) return .{ .failed = prefix ++ "timed out" };
        const until = @min(call.deadline, common.now() + 1500);
        while (common.now() < until) {
            if (ctx.canceled()) return .{ .failed = "Aborted" };
            iog.sleepNs(@as(u64, @intCast(@max(1, @min(25, until - common.now())))) * std.time.ns_per_ms) catch return .{ .failed = "Aborted" };
        }
        if (ctx.canceled()) return .{ .failed = "Aborted" };
        if (common.now() >= call.deadline) return .{ .failed = prefix ++ "timed out" };
        current = switch (try call.json(.get, check_url.?, &auth, null)) {
            .failed => |m| return .{ .failed = m },
            .object => |o| o,
        };
    }
}

/// Best-effort `DELETE <base>/files/<id>`; the package ignores its outcome.
fn deleteFile(call: Call, base: []const u8, id: []const u8) void {
    const http = call.ctx.http orelse return;
    const encoded = common.encode(call.arena, id, false) catch return;
    const url = std.fmt.allocPrint(call.arena, "{s}/files/{s}", .{ base, encoded }) catch return;
    const headers = [_]Header{.{ .name = "x-api-key", .value = call.key }};
    // Source deliberately ignores all cleanup errors. Its independent deadline
    // and signal preserve an original parse/upload/cancel result unchanged.
    const reply = http.fetch(call.arena, .{ .url = url, .headers = &headers, .method = .delete, .max_redirects = 0, .max_body = 4096, .timeout_ms = 5000 }, null) catch return;
    reply.deinit(call.arena);
}
