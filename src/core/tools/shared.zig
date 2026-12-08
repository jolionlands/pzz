//! Shared tool infrastructure: accumulator, error mapping, result builders.
const std = @import("std");
const tools = @import("../tools.zig");

// ── Saturating arithmetic ──────────────────────────────────────────

pub fn satAdd(comptime T: type, a: T, b: anytype) T {
    const wide: T = if (@TypeOf(b) == T)
        b
    else
        std.math.cast(T, b) orelse return std.math.maxInt(T);
    const sum, const ov = @addWithOverflow(a, wide);
    if (ov == 0) return sum;
    return std.math.maxInt(T);
}

pub fn satMul(comptime T: type, a: T, b: T) T {
    const out, const ov = @mulWithOverflow(a, b);
    if (ov == 0) return out;
    return std.math.maxInt(T);
}

// ── Accumulator ────────────────────────────────────────────────────

pub const Acc = struct {
    alloc: std.mem.Allocator,
    limit: usize,
    buf: std.ArrayList(u8) = .empty,
    full_bytes: usize = 0,

    pub fn init(alloc: std.mem.Allocator, limit: usize) Acc {
        return .{ .alloc = alloc, .limit = limit };
    }

    pub fn deinit(self: *Acc) void {
        self.buf.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn append(self: *Acc, data: []const u8) !void {
        self.full_bytes = satAdd(usize, self.full_bytes, data.len);
        if (self.buf.items.len >= self.limit) return;
        const keep = @min(data.len, self.limit - self.buf.items.len);
        if (keep == 0) return;
        try self.buf.appendSlice(self.alloc, data[0..keep]);
    }

    pub fn appendByte(self: *Acc, b: u8) std.mem.Allocator.Error!void {
        self.full_bytes = satAdd(usize, self.full_bytes, @as(usize, 1));
        if (self.buf.items.len >= self.limit) return;
        try self.buf.append(self.alloc, b);
    }

    pub fn takeOwned(self: *Acc) ![]u8 {
        const out = try self.buf.toOwnedSlice(self.alloc);
        self.buf = .empty;
        return out;
    }
};

// ── Error mapping ──────────────────────────────────────────────────

pub const FsErr = error{
    NotFound,
    Denied,
    TooLarge,
    Io,
    OutOfMemory,
};

/// Superset FS error mapper: covers open/read/write/dir/seek.
pub fn mapFsErr(err: anyerror) FsErr {
    return switch (err) {
        error.FileNotFound, error.NotDir => error.NotFound,
        error.AccessDenied,
        error.PermissionDenied,
        error.ReadOnlyFileSystem,
        error.LockViolation,
        error.SymLinkLoop,
        => error.Denied,
        error.FileTooBig => error.TooLarge,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Io,
    };
}

// ── Result helpers ─────────────────────────────────────────────────

/// Build a tools.Result with stdout data + optional truncation meta.
pub fn buildResult(
    alloc: std.mem.Allocator,
    call_id: []const u8,
    now_ms: i64,
    data: []u8,
    max_bytes: usize,
    full_bytes: usize,
) error{OutOfMemory}!tools.Result {
    const meta = tools.truncate.metaFor(max_bytes, full_bytes);
    var meta_chunk: ?[]u8 = null;
    if (meta) |m| {
        meta_chunk = try tools.truncate.metaJsonAlloc(alloc, .stdout, m);
    }
    errdefer if (meta_chunk) |chunk| alloc.free(chunk);

    const out_len: usize = 1 + @as(usize, @intFromBool(meta_chunk != null));
    const out = try alloc.alloc(tools.Output, out_len);
    errdefer alloc.free(out);

    out[0] = .{
        .call_id = call_id,
        .seq = 0,
        .at_ms = now_ms,
        .stream = .stdout,
        .chunk = data,
        .owned = true,
        .truncated = meta != null,
    };

    if (meta_chunk) |chunk| {
        out[1] = .{
            .call_id = call_id,
            .seq = 1,
            .at_ms = now_ms,
            .stream = .meta,
            .chunk = chunk,
            .owned = true,
            .truncated = false,
        };
        meta_chunk = null;
    }

    return .{
        .call_id = call_id,
        .started_at_ms = now_ms,
        .ended_at_ms = now_ms,
        .out = out,
        .out_owned = true,
        .final = .{
            .ok = .{ .code = 0 },
        },
    };
}

/// Build a tools.Result from an already-sliced Truncated (for agent/skill pattern).
pub fn buildSlicedResult(
    alloc: std.mem.Allocator,
    call_id: []const u8,
    now_ms: i64,
    slice: tools.truncate.Truncated,
) error{OutOfMemory}!tools.Result {
    const data = try alloc.dupe(u8, slice.chunk);
    errdefer alloc.free(data);

    var meta_chunk: ?[]u8 = null;
    if (slice.meta) |meta| {
        meta_chunk = try tools.truncate.metaJsonAlloc(alloc, .stdout, meta);
    }
    errdefer if (meta_chunk) |chunk| alloc.free(chunk);

    const out_len: usize = 1 + @as(usize, @intFromBool(meta_chunk != null));
    const out = try alloc.alloc(tools.Output, out_len);
    errdefer alloc.free(out);

    out[0] = .{
        .call_id = call_id,
        .seq = 0,
        .at_ms = now_ms,
        .stream = .stdout,
        .chunk = data,
        .owned = true,
        .truncated = slice.truncated,
    };

    if (meta_chunk) |chunk| {
        out[1] = .{
            .call_id = call_id,
            .seq = 1,
            .at_ms = now_ms,
            .stream = .meta,
            .chunk = chunk,
            .owned = true,
            .truncated = false,
        };
    }

    return .{
        .call_id = call_id,
        .started_at_ms = now_ms,
        .ended_at_ms = now_ms,
        .out = out,
        .out_owned = true,
        .final = .{
            .ok = .{ .code = 0 },
        },
    };
}

/// Free a tools.Result whose out slice is owned.
pub fn deinitResult(alloc: std.mem.Allocator, res: tools.Result) void {
    const owner = res.allocator orelse alloc;
    if (res.details_owned) if (res.details_json) |json| owner.free(json);
    if (res.structured_owned) if (res.structured_json) |json| owner.free(json);
    if (res.images_owned) {
        for (res.images) |image| {
            owner.free(image.mime_type);
            owner.free(image.data);
        }
        owner.free(res.images);
    }
    if (!res.out_owned) return;
    for (res.out) |out| {
        out.deinit(owner);
    }
    owner.free(res.out);
}

/// Construct a failed result (no output chunks).
pub fn fail(call: tools.Call, kind: tools.Result.ErrKind, msg: []const u8) tools.Result {
    return .{
        .call_id = call.id,
        .started_at_ms = call.at_ms,
        .ended_at_ms = call.at_ms,
        .out = &.{},
        .final = .{
            .failed = .{
                .kind = kind,
                .msg = msg,
            },
        },
    };
}

/// No-op event sink for tests.
pub fn noopSink() *tools.Sink {
    const Impl = struct {
        sink: tools.Sink = .{ .vt = &Bind.vt },
        fn push(_: *@This(), _: tools.Event) !void {}
        const Bind = tools.Sink.Bind(@This(), push);
    };
    const S = struct {
        var impl: Impl = .{};
    };
    return &S.impl.sink;
}

// ── Tool timing ─────────────────────────────────────────────────────────────

/// The buffer `formatToolDuration` and `toolTimerText` need. The longest text
/// is `Elapsed 2562047788015h 30m 7s` (30 bytes).
pub const timer_buf_len: usize = 32;

/// Pi's `formatToolDuration` (`core/tools/render-utils.js`): the bare duration
/// of a tool call — `4.2s` below a minute, `1m 30s` below an hour and
/// `2h 3m 4s` above.
///
/// Pi divides the milliseconds by 1000 as an IEEE double and rounds that
/// double to one decimal place, so the binary representation shows through at
/// the halves: 150 ms is `0.1s` (not `0.2s`) and 250 ms is `0.3s`.
pub fn formatToolDuration(buf: []u8, ms: i64) []const u8 {
    var tmp: [timer_buf_len]u8 = undefined;
    const text = formatDuration(&tmp, ms);
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..n];
}

/// The duration text without the `Took`/`Elapsed` label. The buffer is
/// statically large enough for every duration an `i64` of milliseconds can
/// produce, so the formatting cannot fail.
fn formatDuration(buf: *[timer_buf_len]u8, ms: i64) []const u8 {
    const clamped: u64 = if (ms <= 0) 0 else @as(u64, @intCast(ms));
    if (clamped < 60_000) {
        const tenths = tenthsOfSecond(clamped);
        return std.fmt.bufPrint(buf, "{d}.{d}s", .{ tenths / 10, tenths % 10 }) catch unreachable;
    }
    const total_seconds = clamped / 1000;
    const minutes = total_seconds / 60;
    const remainder = total_seconds % 60;
    if (minutes < 60) return std.fmt.bufPrint(buf, "{d}m {d}s", .{ minutes, remainder }) catch unreachable;
    return std.fmt.bufPrint(buf, "{d}h {d}m {d}s", .{ minutes / 60, minutes % 60, remainder }) catch unreachable;
}

/// `(ms / 1000).toFixed(1)`, exactly: Pi rounds the double to one decimal
/// place and picks the larger of two equally close candidates, so a tie rounds
/// away from zero and the double's binary representation decides the halves.
fn tenthsOfSecond(ms: u64) u64 {
    std.debug.assert(ms < 60_000);
    if (ms == 0) return 0;
    const seconds = @as(f64, @floatFromInt(ms)) / 1000.0;
    const bits: u64 = @bitCast(seconds);
    const biased: u64 = (bits >> 52) & 0x7ff;
    const mantissa = (bits & ((@as(u64, 1) << 52) - 1)) | (@as(u64, 1) << 52);
    // seconds < 60, so the double's exponent is negative and the value is
    // `mantissa * 2^-exp` exactly.
    const exp: u7 = @intCast(1075 - @as(i32, @intCast(biased)));
    const num: u128 = @as(u128, mantissa) * 10;
    const den: u128 = @as(u128, 1) << exp;
    var tenths = num / den;
    if (2 * (num % den) >= den) tenths += 1;
    return @intCast(tenths);
}

/// Pi's tool render context timing fields (`core/tools/render-utils.js`).
pub const ToolTimer = struct {
    /// `context.durationMs`: the recorded execution time of a final result.
    duration_ms: ?i64 = null,
    /// `context.state.startedAt`: when the row's clock started.
    started_at_ms: ?i64 = null,
    /// `context.state.endedAt`: the latched end of the row's clock.
    ended_at_ms: ?i64 = null,
    /// `context.isPartial`: the result is a progress update, not the final one.
    is_partial: bool = false,
    /// `context.isError`: an errored result is never partial.
    is_error: bool = false,
    /// The clock reading Pi takes from `Date.now()`.
    now_ms: i64 = 0,
};

/// Pi's `toolTimerText`: `Elapsed 4.2s` while the result is partial, `Took
/// 4.2s` once it is final, and null when the row has neither a start time nor
/// a recorded duration.
pub fn toolTimerText(buf: []u8, timer: ToolTimer) ?[]const u8 {
    // A final result's recorded duration wins: it is monotonic and survives
    // reloads. The row's own clock is the fallback.
    if (!timer.is_partial) {
        if (timer.duration_ms) |ms| return timerLabel(buf, "Took ", ms);
    }
    const started = timer.started_at_ms orelse return null;
    // Pi latches `state.endedAt` once the result is final or an error, so a
    // re-render keeps the same reading.
    const end = if (!timer.is_partial or timer.is_error)
        (timer.ended_at_ms orelse timer.now_ms)
    else
        timer.now_ms;
    return timerLabel(buf, if (timer.is_partial) "Elapsed " else "Took ", end - started);
}

/// The labelled duration text, e.g. `Took 4.2s`.
fn timerLabel(buf: []u8, label: []const u8, ms: i64) []const u8 {
    if (buf.len < label.len) return buf[0..0];
    @memcpy(buf[0..label.len], label);
    const rest = formatToolDuration(buf[label.len..], ms);
    return buf[0 .. label.len + rest.len];
}

// ── Tests ──────────────────────────────────────────────────────────

test "satAdd usize overflow saturates" {
    try std.testing.expectEqual(std.math.maxInt(usize), satAdd(usize, std.math.maxInt(usize), @as(usize, 1)));
    try std.testing.expectEqual(@as(usize, 5), satAdd(usize, @as(usize, 2), @as(usize, 3)));
}

test "satAdd u32 overflow saturates" {
    try std.testing.expectEqual(std.math.maxInt(u32), satAdd(u32, std.math.maxInt(u32), @as(u32, 1)));
    try std.testing.expectEqual(@as(u32, 10), satAdd(u32, @as(u32, 7), @as(u32, 3)));
}

test "satMul usize overflow saturates" {
    try std.testing.expectEqual(std.math.maxInt(usize), satMul(usize, std.math.maxInt(usize), 2));
    try std.testing.expectEqual(@as(usize, 6), satMul(usize, 2, 3));
}

test "Acc truncates at limit" {
    var acc = Acc.init(std.testing.allocator, 5);
    defer acc.deinit();
    try acc.append("abc");
    try acc.append("defgh");
    try std.testing.expectEqual(@as(usize, 8), acc.full_bytes);
    const out = try acc.takeOwned();
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("abcde", out);
}

test "Acc appendByte truncates at limit" {
    var acc = Acc.init(std.testing.allocator, 2);
    defer acc.deinit();
    try acc.appendByte('a');
    try acc.appendByte('b');
    try acc.appendByte('c');
    try std.testing.expectEqual(@as(usize, 3), acc.full_bytes);
    const out = try acc.takeOwned();
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("ab", out);
}

test "buildResult no truncation" {
    const data = try std.testing.allocator.dupe(u8, "hello");
    const res = try buildResult(std.testing.allocator, "t1", 10, data, 100, 5);
    defer deinitResult(std.testing.allocator, res);
    try std.testing.expectEqual(@as(usize, 1), res.out.len);
    try std.testing.expectEqualStrings("hello", res.out[0].chunk);
    try std.testing.expect(!res.out[0].truncated);
}

test "buildResult with truncation" {
    const data = try std.testing.allocator.dupe(u8, "he");
    const res = try buildResult(std.testing.allocator, "t2", 10, data, 2, 100);
    defer deinitResult(std.testing.allocator, res);
    try std.testing.expectEqual(@as(usize, 2), res.out.len);
    try std.testing.expect(res.out[0].truncated);
    try std.testing.expectEqual(tools.Output.Stream.meta, res.out[1].stream);
}

test "fail builds failed result" {
    const call: tools.Call = .{
        .id = "f1",
        .kind = .read,
        .args = .{ .read = .{ .path = "x" } },
        .src = .model,
        .at_ms = 5,
    };
    const res = fail(call, .not_found, "gone");
    try std.testing.expectEqualStrings("f1", res.call_id);
    try std.testing.expectEqualStrings("gone", res.final.failed.msg);
}

test "mapFsErr maps known errors" {
    try std.testing.expectEqual(FsErr.NotFound, mapFsErr(error.FileNotFound));
    try std.testing.expectEqual(FsErr.NotFound, mapFsErr(error.NotDir));
    try std.testing.expectEqual(FsErr.Denied, mapFsErr(error.AccessDenied));
    try std.testing.expectEqual(FsErr.Denied, mapFsErr(error.SymLinkLoop));
    try std.testing.expectEqual(FsErr.TooLarge, mapFsErr(error.FileTooBig));
    try std.testing.expectEqual(FsErr.OutOfMemory, mapFsErr(error.OutOfMemory));
    try std.testing.expectEqual(FsErr.Io, mapFsErr(error.Unexpected));
}

test "PI140-P07-tool-duration" {
    var buf: [timer_buf_len]u8 = undefined;
    // The three shapes the parity backlog names.
    try std.testing.expectEqualStrings("0.4s", formatToolDuration(&buf, 400));
    try std.testing.expectEqualStrings("1m 5s", formatToolDuration(&buf, 65_000));
    try std.testing.expectEqualStrings("1h 2m 3s", formatToolDuration(&buf, 3_723_000));
    // Pi's thresholds: a minute is `1m 0s`, an hour is `1h 0m 0s`, and the
    // sub-minute branch rounds up to `60.0s` instead of switching to minutes.
    try std.testing.expectEqualStrings("59.9s", formatToolDuration(&buf, 59_900));
    try std.testing.expectEqualStrings("60.0s", formatToolDuration(&buf, 59_950));
    try std.testing.expectEqualStrings("1m 0s", formatToolDuration(&buf, 60_000));
    try std.testing.expectEqualStrings("59m 59s", formatToolDuration(&buf, 3_599_999));
    try std.testing.expectEqualStrings("1h 0m 0s", formatToolDuration(&buf, 3_600_000));
    // Pi rounds the double `(ms / 1000)` to one decimal, halves away from zero.
    try std.testing.expectEqualStrings("0.1s", formatToolDuration(&buf, 150));
    try std.testing.expectEqualStrings("0.3s", formatToolDuration(&buf, 250));
    try std.testing.expectEqualStrings("0.3s", formatToolDuration(&buf, 350));
    try std.testing.expectEqualStrings("1.3s", formatToolDuration(&buf, 1_250));
    // A negative duration never reaches Pi: its sources clamp at zero.
    try std.testing.expectEqualStrings("0.0s", formatToolDuration(&buf, -1));
    // The longest duration fits the buffer the timer helpers promise.
    const longest = formatToolDuration(&buf, std.math.maxInt(i64));
    try std.testing.expect(longest.len + "Elapsed ".len <= timer_buf_len);
}

// The oracle corpus is Pi 1.4.0's own `formatToolDuration` output, generated
// by tools/pi_duration_oracle.mjs from the shipped render-utils.js.
test "PI140-P07-tool-duration-oracle" {
    const duration_reference = @embedFile("pi_duration_reference.json");
    const duration_reference_sha256 = "d1a76d79156f1a0f4df961afc7fe535d7c30803de773f781d228a6b852f5f676";
    const duration_reference_cases: usize = 2807;

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(duration_reference, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(duration_reference_sha256, &hex);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, alloc, duration_reference, .{});
    var buf: [timer_buf_len]u8 = undefined;
    var checked: usize = 0;
    for (root.object.get("cases").?.array.items) |row| {
        const ms = row.object.get("ms").?.integer;
        const expected = row.object.get("text").?.string;
        try std.testing.expectEqualStrings(expected, formatToolDuration(&buf, ms));
        checked += 1;
    }
    try std.testing.expectEqual(duration_reference_cases, checked);
}

test "PI140-P07-tool-duration-timer-text" {
    var buf: [timer_buf_len]u8 = undefined;
    // A final result's recorded duration wins over the row's clock.
    try std.testing.expectEqualStrings(
        "Took 0.4s",
        toolTimerText(&buf, .{ .duration_ms = 400, .started_at_ms = 1_000, .now_ms = 1_400 }).?,
    );
    // The row's own clock is the fallback for results stored without one.
    try std.testing.expectEqualStrings(
        "Took 0.4s",
        toolTimerText(&buf, .{ .started_at_ms = 1_000, .now_ms = 1_400 }).?,
    );
    // A partial result shows the running clock as `Elapsed`.
    try std.testing.expectEqualStrings(
        "Elapsed 1.5s",
        toolTimerText(&buf, .{ .started_at_ms = 1_000, .now_ms = 2_500, .is_partial = true }).?,
    );
    // A partial result ignores the recorded duration; only a final one uses it.
    try std.testing.expectEqualStrings(
        "Elapsed 1.5s",
        toolTimerText(&buf, .{ .duration_ms = 400, .started_at_ms = 1_000, .now_ms = 2_500, .is_partial = true }).?,
    );
    // No clock and no recorded duration: no timing line at all.
    try std.testing.expect(toolTimerText(&buf, .{ .now_ms = 1_400 }) == null);
    // The latched end of the clock keeps a re-render's reading stable.
    try std.testing.expectEqualStrings(
        "Took 0.4s",
        toolTimerText(&buf, .{ .started_at_ms = 1_000, .ended_at_ms = 1_400, .now_ms = 9_999 }).?,
    );
}
