//! Lossless Pi document JSON. Strict grammar/string decoding is shared with the
//! streaming parser; numbers remain raw lexemes and object keys keep input order.
const std = @import("std");
const pj = @import("../pi_stream_json.zig");
const strings = @import("../tools/pi_args.zig");

pub const ScalarError = std.Io.Writer.Error || error{ InvalidUtf8, InvalidNumber, Depth, SessionTooLarge };
pub const WriteError = ScalarError || @import("json_depth.zig").Error;

/// All decoded storage belongs to alloc, which must be an arena. No input borrow.
/// The caller owns rollback on failure, matching parseFromSliceLeaky's contract.
pub fn parseLeaky(alloc: std.mem.Allocator, text: []const u8, limits: pj.Limits) pj.StrictError!std.json.Value {
    return pj.parseDocumentLeaky(alloc, text, limits);
}

pub fn check(text: []const u8, limits: pj.Limits) pj.StrictError!void {
    try pj.validateStrict(text, limits);
}

/// Shared scalar projection for both the measuring and emitting writer. Native
/// finite numeric Values retain their existing std JSON spelling; number_string
/// is emitted verbatim after validating its grammar. Only strings need the Pi
/// WTF-8 escape writer. No binary64 round trip or JS index-key reordering occurs.
pub fn scalar(w: *std.Io.Writer, value: anytype) ScalarError!void {
    // Bound validation even when called directly with a writer that immediately
    // refuses output. Tree measurement supplies a tighter remaining-byte bound.
    const input_len = if (@TypeOf(value) == []const u8) value.len else switch (value) {
        .string, .number_string => |text| text.len,
        else => 0,
    };
    if (input_len > @import("json_depth.zig").max_bytes) return error.SessionTooLarge;
    if (@TypeOf(value) == []const u8) {
        _ = try stringSize(value);
        try strings.writeJsonString(w, value);
    } else {
        const v: std.json.Value = value;
        switch (v) {
            .string => |text| try scalar(w, text),
            .number_string => |number| {
                pj.validateNumber(number) catch return error.InvalidNumber;
                try w.writeAll(number);
            },
            .null, .bool, .integer, .float => try std.json.Stringify.value(v, .{}, w),
            .array, .object => return error.Depth, // scalar-only API
        }
    }
}

// Exact expansion of the shared Pi string emitter: quotes, two-byte escapes,
// six-byte control escapes, and three-byte WTF-8 units emitted as \\uXXXX.
// Charge before output, even when the caller's writer has no bound of its own.
pub fn stringSize(text: []const u8) error{ SessionTooLarge, InvalidUtf8 }!usize {
    const limit = @import("json_depth.zig").max_bytes;
    if (text.len > limit - 2) return error.SessionTooLarge;
    var remaining = limit - 2 - text.len;
    var non_ascii = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const byte = text[i];
        if (byte >= 0x80) non_ascii = true;
        const extra: usize = if (byte == 0xed and text.len - i >= 3 and text[i + 1] >= 0xa0 and text[i + 1] <= 0xbf and text[i + 2] >= 0x80 and text[i + 2] <= 0xbf) blk: {
            i += 2;
            break :blk 3;
        } else switch (byte) {
            '"', '\\', 8, 9, 10, 12, 13 => 1,
            0...7, 11, 14...31 => 5,
            else => 0,
        };
        if (extra > remaining) return error.SessionTooLarge;
        remaining -= extra;
    }
    if (non_ascii) try pj.validateString(text);
    return limit - remaining;
}

/// Session-domain writer: before any output, enforce the shared 256 MiB / 64
/// container budget, including repeated DAG children and scalar validation work.
/// max_depth may request a smaller output depth; it cannot enlarge that domain.
pub fn write(w: *std.Io.Writer, value: std.json.Value, max_depth: usize) WriteError!void {
    const depth = @import("json_depth.zig");
    _ = try depth.valueSize(value, 0, depth.max_bytes);
    try writeAt(w, value, max_depth, 0);
}

fn writeAt(w: *std.Io.Writer, value: std.json.Value, max_depth: usize, depth: usize) WriteError!void {
    switch (value) {
        .array => |array| {
            if (depth >= @min(max_depth, 128)) return error.Depth;
            try w.writeByte('[');
            for (array.items, 0..) |child, i| {
                if (i != 0) try w.writeByte(',');
                try writeAt(w, child, max_depth, depth + 1);
            }
            try w.writeByte(']');
        },
        .object => |object| {
            if (depth >= @min(max_depth, 128)) return error.Depth;
            try w.writeByte('{');
            for (object.keys(), object.values(), 0..) |key, child, i| {
                if (i != 0) try w.writeByte(',');
                try scalar(w, key);
                try w.writeByte(':');
                try writeAt(w, child, max_depth, depth + 1);
            }
            try w.writeByte('}');
        },
        else => try scalar(w, value),
    }
}
