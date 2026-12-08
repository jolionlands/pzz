//! Native youtube-extract.ts/video-extract.ts frame subprocess boundary.
const std = @import("std");
const plugin = @import("../plugin.zig");
const media = @import("web_access_media.zig");
const proc = @import("../pi_proc.zig");
const js = @import("../../jstext.zig");
const uni = @import("web_access_unicode.zig");
const A = std.mem.Allocator;
pub const Error = A.Error || error{RequestUnsupported};
pub const StreamInfo = struct {
    stream_url: []u8,
    duration: ?f64,
    pub fn deinit(self: StreamInfo, a: A) void {
        a.free(self.stream_url);
    }
};
pub const InfoOutcome = union(enum) {
    ok: StreamInfo,
    failed: []u8,
    pub fn deinit(self: InfoOutcome, a: A) void {
        switch (self) {
            .ok => |v| v.deinit(a),
            .failed => |v| a.free(v),
        }
    }
};
pub const FrameOutcome = union(enum) {
    ok: media.Image,
    failed: []u8,
    pub fn deinit(self: FrameOutcome, a: A) void {
        switch (self) {
            .ok => |v| v.deinit(a),
            .failed => |v| a.free(v),
        }
    }
};
pub const Frames = struct {
    frames: []media.Frame,
    duration: ?f64,
    message: ?[]u8 = null,
    pub fn deinit(self: Frames, a: A) void {
        for (self.frames) |v| v.deinit(a);
        a.free(self.frames);
        if (self.message) |v| a.free(v);
    }
};
pub const DurationOutcome = union(enum) {
    seconds: f64,
    failed: []u8,
    pub fn deinit(self: DurationOutcome, a: A) void {
        if (self == .failed) a.free(self.failed);
    }
};
const Command = union(enum) { ok: proc.RunResult, failed: []u8 };
const Tool = enum { yt_dlp, ffmpeg, ffprobe };

fn toolOf(program: []const u8) Tool {
    if (std.mem.eql(u8, program, "yt-dlp")) return .yt_dlp;
    if (std.mem.eql(u8, program, "ffmpeg")) return .ffmpeg;
    return .ffprobe;
}
fn programName(tool: Tool) []const u8 {
    return switch (tool) {
        .yt_dlp => "yt-dlp",
        .ffmpeg => "ffmpeg",
        .ffprobe => "ffprobe",
    };
}
fn shortError(a: A, raw: []const u8) A.Error![]u8 {
    const decoded = try uni.jsDecodeUtf8(a, raw);
    defer a.free(decoded);
    var collapsed: std.ArrayList(u8) = .empty;
    defer collapsed.deinit(a);
    var at: usize = 0;
    var space = false;
    while (at < decoded.len) {
        const n = std.unicode.utf8ByteSequenceLength(decoded[at]) catch unreachable;
        const cp = std.unicode.utf8Decode(decoded[at..][0..n]) catch unreachable;
        if (js.space(cp)) {
            space = collapsed.items.len > 0;
        } else {
            if (space) try collapsed.append(a, ' ');
            space = false;
            try collapsed.appendSlice(a, decoded[at..][0..n]);
        }
        at += n;
    }
    return (try uni.jsSlice(a, collapsed.items, 200)).text;
}
fn mapFailure(a: A, tool: Tool, stderr: []const u8, message: []const u8, missing: bool, timeout: bool) A.Error![]u8 {
    if (missing) return a.dupe(u8, switch (tool) {
        .yt_dlp => "yt-dlp is not installed. Install with: brew install yt-dlp",
        .ffmpeg => "ffmpeg is not installed. Install with: brew install ffmpeg",
        .ffprobe => "ffprobe is not installed. Install ffmpeg which includes ffprobe",
    });
    if (timeout and tool != .ffprobe) return a.dupe(u8, if (tool == .yt_dlp) "yt-dlp timed out fetching video info" else "ffmpeg timed out extracting frame");
    if (tool == .ffmpeg and std.mem.indexOf(u8, stderr, "403") != null) return a.dupe(u8, "Stream URL returned 403 — may have expired, try again");
    if (tool == .yt_dlp) {
        const lower = try a.dupe(u8, stderr);
        defer a.free(lower);
        for (lower) |*b| b.* = std.ascii.toLower(b.*);
        const needles = [_][]const u8{ "private", "sign in", "not available", "live" };
        const messages = [_][]const u8{ "Video is private or unavailable", "Video is age-restricted and requires authentication", "Video is unavailable in your region or has been removed", "Cannot extract frames from a live stream" };
        for (needles, messages) |needle, mapped| if (std.mem.indexOf(u8, lower, needle) != null) return a.dupe(u8, mapped);
    }
    const snippet = try shortError(a, if (stderr.len > 0) stderr else message);
    defer a.free(snippet);
    return if (snippet.len > 0) std.fmt.allocPrint(a, "{s} failed: {s}", .{ programName(tool), snippet }) else std.fmt.allocPrint(a, "{s} failed", .{programName(tool)});
}
fn run(ctx: *const plugin.Ctx, argv: []const []const u8, timeout_ms: u64, limit: usize) Error!Command {
    const a = ctx.alloc;
    const tool = toolOf(argv[0]);
    // These source functions have no AbortSignal argument. Their synchronous
    // children inherit the environment and own only their direct child.
    const result = ctx.proc.request(a, .{ .argv = argv, .timeout_ms = timeout_ms, .stdout_limit = limit, .stderr_limit = limit }) catch |err| {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.RequestUnsupported => return error.RequestUnsupported,
            else => {},
        }
        const missing = err == error.FileNotFound;
        const timeout = err == error.TimedOut;
        const code: []const u8 = if (timeout) "ETIMEDOUT" else if (err == error.StreamTooLong or err == error.OutputTooLarge) "ENOBUFS" else if (err == error.AccessDenied or err == error.PermissionDenied) "EACCES" else @errorName(err);
        const message = try std.fmt.allocPrint(a, "spawnSync {s} {s}", .{ argv[0], code });
        defer a.free(message);
        return .{ .failed = try mapFailure(a, tool, "", message, missing, timeout) };
    };
    if (result.code != null and result.code.? == 0) return .{ .ok = result };
    defer result.deinit(a);
    const command = try std.mem.join(a, " ", argv);
    defer a.free(command);
    const message = try std.fmt.allocPrint(a, "Command failed: {s}", .{command});
    defer a.free(message);
    return .{ .failed = try mapFailure(a, tool, result.stderr, message, false, false) };
}
/// Number.parseFloat's longest decimal prefix (as used for duration output).
fn parseFloatPrefix(raw: []const u8) ?f64 {
    const text = js.trim(raw);
    var at: usize = 0;
    if (at < text.len and (text[at] == '+' or text[at] == '-')) at += 1;
    if (std.mem.startsWith(u8, text[at..], "Infinity")) return null;
    var digits: usize = 0;
    while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) digits += 1;
    if (at < text.len and text[at] == '.') {
        at += 1;
        while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) digits += 1;
    }
    if (digits == 0) return null;
    if (at < text.len and (text[at] == 'e' or text[at] == 'E')) {
        var exponent = at + 1;
        if (exponent < text.len and (text[exponent] == '+' or text[exponent] == '-')) exponent += 1;
        const start = exponent;
        while (exponent < text.len and std.ascii.isDigit(text[exponent])) : (exponent += 1) {}
        if (exponent > start) at = exponent;
    }
    const number = std.fmt.parseFloat(f64, text[0..at]) catch return null;
    return if (std.math.isFinite(number)) number else null;
}
fn numberText(buffer: *[64]u8, n: f64) []const u8 {
    if (std.math.isNan(n)) return "NaN";
    // Every finite f64 and Infinity fit the fixed ECMAScript formatter buffer.
    return js.numberText(buffer, n) catch unreachable;
}
pub fn formatSeconds(a: A, seconds: f64) A.Error![]u8 {
    const h = @floor(seconds / 3600);
    const m = @floor(@rem(seconds, 3600) / 60);
    const s = @rem(seconds, 60);
    var hb: [64]u8 = undefined;
    var mb: [64]u8 = undefined;
    var sb: [64]u8 = undefined;
    const ht = numberText(&hb, h);
    const mt = numberText(&mb, m);
    const st = numberText(&sb, s);
    return if (h > 0) std.fmt.allocPrint(a, "{s}:{s}{s}:{s}{s}", .{ ht, if (mt.len < 2) "0" else "", mt, if (st.len < 2) "0" else "", st }) else std.fmt.allocPrint(a, "{s}:{s}{s}", .{ mt, if (st.len < 2) "0" else "", st });
}
pub fn youtubeInfo(ctx: *const plugin.Ctx, video_id: []const u8) Error!InfoOutcome {
    const a = ctx.alloc;
    const url = try std.fmt.allocPrint(a, "https://www.youtube.com/watch?v={s}", .{video_id});
    defer a.free(url);
    const command = try run(ctx, &.{ "yt-dlp", "--print", "duration", "-g", url }, 15_000, 1024 * 1024);
    if (command == .failed) return .{ .failed = command.failed };
    defer command.ok.deinit(a);
    const decoded = try uni.jsDecodeUtf8(a, command.ok.stdout);
    defer a.free(decoded);
    var lines = std.mem.splitScalar(u8, js.trim(decoded), '\n');
    const raw_duration = js.trim(lines.next() orelse "");
    const stream_url = js.trim(lines.next() orelse "");
    if (stream_url.len == 0) return .{ .failed = try a.dupe(u8, "yt-dlp failed: missing stream URL") };
    return .{ .ok = .{ .stream_url = try a.dupe(u8, stream_url), .duration = parseFloatPrefix(raw_duration) } };
}
fn frame(ctx: *const plugin.Ctx, input: []const u8, seconds: f64, timeout_ms: u64) Error!FrameOutcome {
    const a = ctx.alloc;
    var buffer: [64]u8 = undefined;
    const command = try run(ctx, &.{ "ffmpeg", "-ss", numberText(&buffer, seconds), "-i", input, "-frames:v", "1", "-f", "image2pipe", "-vcodec", "mjpeg", "pipe:1" }, timeout_ms, 5 * 1024 * 1024);
    if (command == .failed) return .{ .failed = command.failed };
    defer command.ok.deinit(a);
    if (command.ok.stdout.len == 0) return .{ .failed = try a.dupe(u8, "ffmpeg failed: empty output") };
    const encoder = std.base64.standard.Encoder;
    const data = try a.alloc(u8, encoder.calcSize(command.ok.stdout.len));
    errdefer a.free(data);
    _ = encoder.encode(data, command.ok.stdout);
    return .{ .ok = .{ .data = data, .mime = try a.dupe(u8, "image/jpeg") } };
}
pub fn youtubeFrame(ctx: *const plugin.Ctx, video_id: []const u8, seconds: f64, stream_info: ?StreamInfo) Error!FrameOutcome {
    if (stream_info) |info| return frame(ctx, info.stream_url, seconds, 30_000);
    const info = try youtubeInfo(ctx, video_id);
    if (info == .failed) return .{ .failed = info.failed };
    defer info.deinit(ctx.alloc);
    return frame(ctx, info.ok.stream_url, seconds, 30_000);
}
pub fn youtubeFrames(ctx: *const plugin.Ctx, video_id: []const u8, timestamps: []const f64, stream_info: ?StreamInfo) Error!Frames {
    const a = ctx.alloc;
    var fetched: ?StreamInfo = null;
    defer if (fetched) |v| v.deinit(a);
    const info = stream_info orelse blk: {
        const result = try youtubeInfo(ctx, video_id);
        if (result == .failed) {
            errdefer a.free(result.failed);
            return .{ .frames = try a.alloc(media.Frame, 0), .duration = null, .message = result.failed };
        }
        fetched = result.ok;
        break :blk result.ok;
    };
    var out: std.ArrayList(media.Frame) = .empty;
    errdefer {
        for (out.items) |v| v.deinit(a);
        out.deinit(a);
    }
    var first_error: ?[]u8 = null;
    errdefer if (first_error) |v| a.free(v);
    // The source callbacks call execFileSync before yielding, so execution is
    // sequential even though its Promise.all preserves the requested order.
    for (timestamps) |seconds| {
        const result = try frame(ctx, info.stream_url, seconds, 30_000);
        switch (result) {
            .failed => |v| if (first_error == null) {
                first_error = v;
            } else {
                a.free(v);
            },
            .ok => |image| {
                const timestamp = formatSeconds(a, seconds) catch |err| {
                    image.deinit(a);
                    return err;
                };
                out.append(a, .{ .image = image, .timestamp = timestamp }) catch |err| {
                    image.deinit(a);
                    a.free(timestamp);
                    return err;
                };
            },
        }
    }
    const owned = try out.toOwnedSlice(a);
    if (owned.len > 0) {
        if (first_error) |v| a.free(v);
        first_error = null;
    }
    return .{ .frames = owned, .duration = info.duration, .message = first_error };
}
pub fn localFrame(ctx: *const plugin.Ctx, path: []const u8, seconds: f64) Error!FrameOutcome {
    return frame(ctx, path, seconds, 10_000);
}
pub fn localDuration(ctx: *const plugin.Ctx, path: []const u8) Error!DurationOutcome {
    const a = ctx.alloc;
    const command = try run(ctx, &.{ "ffprobe", "-v", "quiet", "-show_entries", "format=duration", "-of", "csv=p=0", path }, 10_000, 1024 * 1024);
    if (command == .failed) return .{ .failed = command.failed };
    defer command.ok.deinit(a);
    const decoded = try uni.jsDecodeUtf8(a, command.ok.stdout);
    defer a.free(decoded);
    return if (parseFloatPrefix(decoded)) |seconds| .{ .seconds = seconds } else .{ .failed = try a.dupe(u8, "ffprobe failed: invalid duration output") };
}
