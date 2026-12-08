//! Pinned TypeScript oracle snapshots; only external subprocesses are captured.
const std = @import("std");
const oh = @import("ohsnap"){};
const plugin = @import("../plugin.zig");
const proc = @import("../pi_proc.zig");
const frames = @import("web_access_video_frames.zig");
const uni = @import("web_access_unicode.zig");
const pj = @import("../../session/pi_json.zig");
const A = std.mem.Allocator;
const Value = std.json.Value;
fn get(v: Value, key: []const u8) Value {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}
fn text(v: Value) []const u8 {
    return if (v == .string) v.string else "";
}
fn array(v: Value) []Value {
    return if (v == .array) v.array.items else &.{};
}
fn number(v: Value) f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |n| std.fmt.parseFloat(f64, n) catch 0,
        else => 0,
    };
}
fn bytes(a: A, value: Value, plain: []const u8, encoded: []const u8) ![]u8 {
    const v = get(value, encoded);
    if (v != .string) return a.dupe(u8, text(get(value, plain)));
    const decoder = std.base64.standard.Decoder;
    const out = try a.alloc(u8, try decoder.calcSizeForSlice(v.string));
    try decoder.decode(out, v.string);
    return out;
}
const Trace = struct { program: []const u8, args: []const []const u8, timeout_ms: ?u64, stdout_limit: usize, stderr_limit: usize };
const Public = struct {
    a: A,
    replies: []Value,
    next: usize = 0,
    trace: std.ArrayList(Trace) = .empty,
    fn request(raw: ?*anyopaque, a: A, req: proc.Request) !proc.RunResult {
        const self: *Public = @ptrCast(@alignCast(raw.?));
        try std.testing.expect(req.env_map == null and req.cancel == null and !req.tree and !req.discard_output);
        const argv = try self.a.alloc([]const u8, req.argv.len);
        for (argv, req.argv) |*out, v| out.* = try self.a.dupe(u8, v);
        try self.trace.append(self.a, .{ .program = argv[0], .args = argv[1..], .timeout_ms = req.timeout_ms, .stdout_limit = req.stdout_limit, .stderr_limit = req.stderr_limit });
        if (self.next >= self.replies.len) return error.UnexpectedPublicProcess;
        const v = self.replies[self.next];
        self.next += 1;
        const thrown = text(get(v, "throw"));
        if (std.mem.eql(u8, thrown, "ENOENT")) return error.FileNotFound;
        if (std.mem.eql(u8, thrown, "ETIMEDOUT")) return error.TimedOut;
        const stdout = try bytes(a, v, "stdout", "stdoutBase64");
        errdefer a.free(stdout);
        const stderr = try bytes(a, v, "stderr", "stderrBase64");
        errdefer a.free(stderr);
        return .{ .stdout = stdout, .stderr = stderr, .code = if (get(v, "exit") == .null) 0 else @intFromFloat(number(get(v, "exit"))) };
    }
    fn legacy(_: ?*anyopaque, _: A, _: []const []const u8) proc.RunError!proc.RunResult {
        return error.SpawnFailed;
    }
    fn runner(self: *Public) proc.Runner {
        return .{ .ctx = self, .run_fn = legacy, .request_fn = request };
    }
};
fn fixture(a: A, name: []const u8) !Value {
    const all = try pj.parseLeaky(a, @embedFile("web_access_video_frames_fixtures.json"), .{});
    for (all.array.items) |v| if (std.mem.eql(u8, text(get(v, "name")), name)) return v;
    return error.MissingPublicFixture;
}
fn frameWire(a: A, r: frames.FrameOutcome, trace: []const Trace) ![]u8 {
    return switch (r) {
        .ok => |v| std.json.Stringify.valueAlloc(a, .{ .result = .{ .data = v.data, .mimeType = v.mime }, .trace = trace }, .{}),
        .failed => |v| std.json.Stringify.valueAlloc(a, .{ .result = .{ .@"error" = uni.JsonString{ .wtf8 = v } }, .trace = trace }, .{}),
    };
}
fn runCase(a: A, name: []const u8) ![]u8 {
    const input = get(try fixture(a, name), "input");
    var public: Public = .{ .a = a, .replies = array(get(input, "replies")) };
    const ctx: plugin.Ctx = .{ .alloc = a, .proc = public.runner() };
    const op = text(get(input, "op"));
    const info = get(input, "info");
    const supplied: ?frames.StreamInfo = if (info == .object) .{ .stream_url = try a.dupe(u8, text(get(info, "streamUrl"))), .duration = if (get(info, "duration") == .null) null else number(get(info, "duration")) } else null;
    defer if (supplied) |v| v.deinit(a);
    const result = blk: {
        if (std.mem.eql(u8, op, "info")) {
            const r = try frames.youtubeInfo(&ctx, "abcdefghijk");
            defer r.deinit(a);
            break :blk switch (r) {
                .ok => |v| try std.json.Stringify.valueAlloc(a, .{ .result = .{ .streamUrl = uni.JsonString{ .wtf8 = v.stream_url }, .duration = v.duration }, .trace = public.trace.items }, .{}),
                .failed => |v| try std.json.Stringify.valueAlloc(a, .{ .result = .{ .@"error" = uni.JsonString{ .wtf8 = v } }, .trace = public.trace.items }, .{}),
            };
        }
        if (std.mem.eql(u8, op, "youtube_frame") or std.mem.eql(u8, op, "local_frame")) {
            const r = if (std.mem.eql(u8, op, "local_frame")) try frames.localFrame(&ctx, text(get(input, "path")), number(get(input, "seconds"))) else try frames.youtubeFrame(&ctx, "abcdefghijk", number(get(input, "seconds")), supplied);
            defer r.deinit(a);
            break :blk try frameWire(a, r, public.trace.items);
        }
        if (std.mem.eql(u8, op, "youtube_frames")) {
            const times = try a.alloc(f64, array(get(input, "timestamps")).len);
            for (times, array(get(input, "timestamps"))) |*out, v| out.* = number(v);
            const r = try frames.youtubeFrames(&ctx, "abcdefghijk", times, supplied);
            defer r.deinit(a);
            const WireFrame = struct { data: []const u8, mimeType: []const u8, timestamp: uni.JsonString };
            const wire = try a.alloc(WireFrame, r.frames.len);
            for (wire, r.frames) |*out, v| out.* = .{ .data = v.image.data, .mimeType = v.image.mime, .timestamp = .{ .wtf8 = v.timestamp } };
            break :blk try std.json.Stringify.valueAlloc(a, .{ .result = .{ .frames = wire, .duration = r.duration, .@"error" = if (r.message) |m| uni.JsonString{ .wtf8 = m } else null }, .trace = public.trace.items }, .{});
        }
        if (std.mem.eql(u8, op, "duration")) {
            const r = try frames.localDuration(&ctx, text(get(input, "path")));
            defer r.deinit(a);
            break :blk switch (r) {
                .seconds => |v| try std.json.Stringify.valueAlloc(a, .{ .result = v, .trace = public.trace.items }, .{}),
                .failed => |v| try std.json.Stringify.valueAlloc(a, .{ .result = .{ .@"error" = uni.JsonString{ .wtf8 = v } }, .trace = public.trace.items }, .{}),
            };
        }
        return error.InvalidPublicOperation;
    };
    return result;
}
fn expectCase(name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actual = try runCase(a, name);
    const expected = text(get(try fixture(a, name), "expected"));
    try oh.snap(@src(), try std.fmt.allocPrint(a, "[]u8\n  \"{s}\"", .{expected})).expectEqual(actual);
}
test "P23-FRAME info fraction prefix" {
    try expectCase("info_fraction_prefix");
}
test "P23-FRAME info NA duration" {
    try expectCase("info_na");
}
test "P23-FRAME info infinity duration" {
    try expectCase("info_infinity");
}
test "P23-FRAME info missing URL" {
    try expectCase("info_missing_url");
}
test "P23-FRAME info exponent" {
    try expectCase("info_exponent");
}
test "P23-FRAME info missing tool" {
    try expectCase("info_missing_tool");
}
test "P23-FRAME info timeout" {
    try expectCase("info_timeout");
}
test "P23-FRAME info private" {
    try expectCase("info_private");
}
test "P23-FRAME info authentication" {
    try expectCase("info_sign_in");
}
test "P23-FRAME info unavailable" {
    try expectCase("info_region");
}
test "P23-FRAME info live" {
    try expectCase("info_live");
}
test "P23-FRAME info UTF16 error limit" {
    try expectCase("info_error_utf16");
}
test "P23-FRAME supplied stream" {
    try expectCase("frame_supplied_info");
}
test "P23-FRAME fetch stream metadata" {
    try expectCase("frame_fetches_info");
}
test "P23-FRAME empty output" {
    try expectCase("frame_empty");
}
test "P23-FRAME HTTP403" {
    try expectCase("frame_403");
}
test "P23-FRAME ffmpeg timeout" {
    try expectCase("frame_timeout");
}
test "P23-FRAME ffmpeg missing" {
    try expectCase("frame_missing_tool");
}
test "P23-FRAME stderr UTF8 replacement" {
    try expectCase("frame_error_decodes_utf8");
}
test "P23-FRAME partial frames preserve order" {
    try expectCase("frames_order_partial");
}
test "P23-FRAME all frames failed" {
    try expectCase("frames_all_failed");
}
test "P23-FRAME empty frame request" {
    try expectCase("frames_empty_request");
}
test "P23-FRAME metadata failure before frames" {
    try expectCase("frames_info_error");
}
test "P23-FRAME local file" {
    try expectCase("local_frame");
}
test "P23-FRAME local exponent seconds" {
    try expectCase("local_frame_exponent");
}
test "P23-FRAME duration numeric prefix" {
    try expectCase("duration_prefix");
}
test "P23-FRAME duration invalid" {
    try expectCase("duration_invalid");
}
test "P23-FRAME duration infinity" {
    try expectCase("duration_infinity");
}
test "P23-FRAME ffprobe missing" {
    try expectCase("duration_missing_tool");
}
test "P23-FRAME ffprobe error" {
    try expectCase("duration_error");
}
