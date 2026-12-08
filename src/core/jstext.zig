//! JavaScript string rules that installed Pi behaviour depends on.
const std = @import("std");

/// ECMAScript WhiteSpace and LineTerminator: what String.prototype.trim strips.
pub fn space(cp: u21) bool {
    return switch (cp) {
        0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

/// String.prototype.trim over UTF-8. Node decodes an invalid byte sequence to
/// U+FFFD, which is not white space, so trimming stops at one.
pub fn trim(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[start]) catch break;
        if (n > text.len - start) break;
        const cp = std.unicode.utf8Decode(text[start..][0..n]) catch break;
        if (!space(cp)) break;
        start += n;
    }
    var end = text.len;
    while (end > start) {
        var at = end - 1;
        while (at > start and end - at < 4 and (text[at] & 0xC0) == 0x80) at -= 1;
        // Only a lead byte whose sequence ends exactly at `end` is a code point.
        const n = std.unicode.utf8ByteSequenceLength(text[at]) catch break;
        if (n != end - at) break;
        const cp = std.unicode.utf8Decode(text[at..end]) catch break;
        if (!space(cp)) break;
        end = at;
    }
    return text[start..end];
}

fn digit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

pub const NumberError = error{ InvalidValue, OutputLimit };

/// ECMAScript Number::toString (String(x)) over Ryu shortest digits; only decimal placement and
/// exponent spelling are adapted. NaN is not representable by callers (`error.InvalidValue`).
pub fn numberText(buffer: *[64]u8, number: f64) NumberError![]const u8 {
    if (number == 0) return "0";
    if (std.math.isInf(number)) return if (number < 0) "-Infinity" else "Infinity";
    var scientific_buffer: [64]u8 = undefined;
    const scientific = std.fmt.float.render(&scientific_buffer, @abs(number), .{ .mode = .scientific, .precision = null }) catch return error.OutputLimit;
    const e_index = std.mem.indexOfScalar(u8, scientific, 'e') orelse return error.InvalidValue;
    var digits: [24]u8 = undefined;
    var count: usize = 0;
    for (scientific[0..e_index]) |byte| {
        if (byte == '.') continue;
        if (!digit(byte) or count == digits.len) return error.InvalidValue;
        digits[count] = byte;
        count += 1;
    }
    if (count == 0) return error.InvalidValue;
    var exponent: i32 = 0;
    var exp_start = e_index + 1;
    const negative_exponent = exp_start < scientific.len and scientific[exp_start] == '-';
    if (negative_exponent) exp_start += 1;
    if (exp_start == scientific.len) return error.InvalidValue;
    for (scientific[exp_start..]) |byte| {
        if (!digit(byte)) return error.InvalidValue;
        exponent = exponent * 10 + @as(i32, byte - '0');
    }
    if (negative_exponent) exponent = -exponent;
    var at: usize = 0;
    if (number < 0) {
        buffer[at] = '-';
        at += 1;
    }
    if (exponent >= -6 and exponent <= 20) {
        const point = exponent + 1;
        if (point <= 0) {
            buffer[at] = '0';
            buffer[at + 1] = '.';
            at += 2;
            const zeros: usize = @intCast(-point);
            @memset(buffer[at..][0..zeros], '0');
            at += zeros;
            @memcpy(buffer[at..][0..count], digits[0..count]);
            at += count;
        } else {
            const split: usize = @intCast(point);
            if (split >= count) {
                @memcpy(buffer[at..][0..count], digits[0..count]);
                at += count;
                @memset(buffer[at..][0 .. split - count], '0');
                at += split - count;
            } else {
                @memcpy(buffer[at..][0..split], digits[0..split]);
                at += split;
                buffer[at] = '.';
                at += 1;
                @memcpy(buffer[at..][0 .. count - split], digits[split..count]);
                at += count - split;
            }
        }
    } else {
        buffer[at] = digits[0];
        at += 1;
        if (count > 1) {
            buffer[at] = '.';
            at += 1;
            @memcpy(buffer[at..][0 .. count - 1], digits[1..count]);
            at += count - 1;
        }
        buffer[at] = 'e';
        buffer[at + 1] = if (exponent < 0) '-' else '+';
        at += 2;
        const magnitude: u32 = @intCast(if (exponent < 0) -exponent else exponent);
        const rendered = std.fmt.bufPrint(buffer[at..], "{d}", .{magnitude}) catch return error.OutputLimit;
        at += rendered.len;
    }
    return buffer[0..at];
}

/// Write `String(number)`; NaN is `error.InvalidValue`.
pub fn writeNumber(w: *std.Io.Writer, number: f64) (NumberError || std.Io.Writer.Error)!void {
    var buffer: [64]u8 = undefined;
    try w.writeAll(try numberText(&buffer, number));
}

test "jstext trim strips JS white space and stops at invalid UTF-8" {
    const Case = struct { in: []const u8, out: []const u8 };
    for ([_]Case{
        .{ .in = "", .out = "" },
        .{ .in = " \t\n\r\x0b\x0c x \t", .out = "x" },
        .{ .in = "\u{a0}\u{feff}\u{3000}2\u{2028}\u{2029}\u{1680}\u{2000}\u{200a}\u{202f}\u{205f}", .out = "2" },
        .{ .in = "\u{180e}5", .out = "\u{180e}5" },
        .{ .in = "5\x80", .out = "5\x80" },
        .{ .in = "\x80\xa0", .out = "\x80\xa0" },
        .{ .in = "\xc2\x80\x80", .out = "\xc2\x80\x80" },
        .{ .in = "x\x80\x80\x80\x80", .out = "x\x80\x80\x80\x80" },
        .{ .in = "\xa0", .out = "\xa0" },
        .{ .in = " \xc0\xa0 ", .out = "\xc0\xa0" },
        .{ .in = " \xed\xa0\x80 ", .out = "\xed\xa0\x80" },
        .{ .in = "\xc2", .out = "\xc2" },
        .{ .in = " a\xc2\xa0", .out = "a" },
    }) |case| {
        errdefer std.debug.print("jstext trim {any}\n", .{case.in});
        try std.testing.expectEqualStrings(case.out, trim(case.in));
    }
}

test "jstext writeNumber follows Number::toString" {
    const Case = struct { n: f64, out: []const u8 };
    const inf = std.math.inf(f64);
    for ([_]Case{
        .{ .n = 0, .out = "0" },
        .{ .n = -0.0, .out = "0" },
        .{ .n = 5, .out = "5" },
        .{ .n = -1.5, .out = "-1.5" },
        .{ .n = 0.1, .out = "0.1" },
        .{ .n = 1e21, .out = "1e+21" },
        .{ .n = 1e20, .out = "100000000000000000000" },
        .{ .n = 1e-6, .out = "0.000001" },
        .{ .n = 1e-7, .out = "1e-7" },
        .{ .n = 1.5e-7, .out = "1.5e-7" },
        .{ .n = 1048576, .out = "1048576" },
        .{ .n = 123456.789, .out = "123456.789" },
        .{ .n = 5e-324, .out = "5e-324" },
        .{ .n = 9007199254740992, .out = "9007199254740992" },
        .{ .n = 1.7976931348623157e308, .out = "1.7976931348623157e+308" },
        .{ .n = 0.30000000000000004, .out = "0.30000000000000004" },
        .{ .n = inf, .out = "Infinity" },
        .{ .n = -inf, .out = "-Infinity" },
    }) |case| {
        var buf: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try writeNumber(&w, case.n);
        try std.testing.expectEqualStrings(case.out, w.buffered());
    }
}

pub const TextError = error{ InvalidDigits, InvalidValue, InputLimit, OutputLimit, CannotConvertToPrimitive };
pub const max_text_bytes = 1024 * 1024;
pub const max_values = 65536;
pub const max_depth = 32;

/// Number.prototype.toFixed over the exact binary64 value. The caller owns the
/// buffer. Scaling uses integers, so decimal half cases do not round twice.
pub fn toFixed(buffer: *[128]u8, number: f64, digits: u8) TextError![]const u8 {
    if (digits > 100) return error.InvalidDigits;
    if (std.math.isNan(number)) return "NaN";
    if (std.math.isInf(number) or @abs(number) >= 1e21) {
        var small: [64]u8 = undefined;
        const rendered = try numberText(&small, number);
        @memcpy(buffer[0..rendered.len], rendered);
        return buffer[0..rendered.len];
    }
    const bits: u64 = @bitCast(@abs(number));
    const exponent = (bits >> 52) & 0x7ff;
    var scaled: u512 = bits & 0xfffffffffffff;
    const power: i32 = if (exponent == 0) -1074 else p: {
        scaled |= @as(u512, 1) << 52;
        break :p @as(i32, @intCast(exponent)) - 1023 - 52;
    };
    for (0..digits) |_| scaled *= 5;
    const shift = power + digits;
    if (shift >= 0) {
        scaled <<= @intCast(shift);
    } else {
        const right: u32 = @intCast(-shift);
        if (right >= 512) {
            scaled = 0;
        } else {
            const half = @as(u512, 1) << @as(u9, @intCast(right - 1));
            const round_up = scaled & (half * 2 - 1) >= half;
            scaled >>= @intCast(right);
            if (round_up) scaled += 1;
        }
    }
    var reverse: [128]u8 = undefined;
    var count: usize = 0;
    while (true) {
        reverse[count] = '0' + @as(u8, @intCast(scaled % 10));
        count += 1;
        scaled /= 10;
        if (scaled == 0) break;
    }
    while (count <= digits) : (count += 1) reverse[count] = '0';
    var at: usize = 0;
    if (number < 0) {
        buffer[at] = '-';
        at += 1;
    }
    while (count > 0) {
        if (count == digits and digits != 0) {
            buffer[at] = '.';
            at += 1;
        }
        count -= 1;
        buffer[at] = reverse[count];
        at += 1;
    }
    return buffer[0..at];
}

/// parseInt(text, 10); null represents NaN, not zero. Infinities and -0 survive.
/// This lexical conversion allocates nothing; callers bound their input reads.
pub fn parseInt10(input: []const u8) ?f64 {
    const text = trim(input);
    var at: usize = 0;
    if (at < text.len and (text[at] == '+' or text[at] == '-')) at += 1;
    const start = at;
    while (at < text.len and digit(text[at])) : (at += 1) {}
    if (at == start) return null;
    return std.fmt.parseFloat(f64, text[0..at]) catch null;
}

const StringWriter = struct {
    writer: *std.Io.Writer,
    bytes: usize = 0,
    values: usize = 0,
    fn emit(self: *StringWriter, text: []const u8) (TextError || std.Io.Writer.Error)!void {
        if (text.len > max_text_bytes - self.bytes) return error.OutputLimit;
        try self.writer.writeAll(text);
        self.bytes += text.len;
    }
    fn value(self: *StringWriter, v: std.json.Value, depth: usize) (TextError || std.Io.Writer.Error)!void {
        if (depth > max_depth or self.values == max_values) return error.InputLimit;
        self.values += 1;
        switch (v) {
            .null => try self.emit("null"),
            .bool => |b| try self.emit(if (b) "true" else "false"),
            .string => |s| {
                try validText(s);
                try self.emit(s);
            },
            .integer => |n| try self.number(@floatFromInt(n)),
            .float => |n| try self.number(n),
            .number_string => |s| {
                try validText(s);
                try self.number(std.fmt.parseFloat(f64, s) catch return error.InvalidValue);
            },
            .object => |o| {
                // A JSON own property cannot be callable. It shadows the normal
                // Object.prototype.toString, and valueOf still returns an object.
                if (o.contains("toString")) return error.CannotConvertToPrimitive;
                try self.emit("[object Object]");
            },
            .array => |a| for (a.items, 0..) |v2, i| {
                if (i != 0) try self.emit(",");
                if (v2 != .null) {
                    try self.value(v2, depth + 1);
                } else {
                    if (depth == max_depth or self.values == max_values) return error.InputLimit;
                    self.values += 1;
                }
            },
        }
    }
    fn number(self: *StringWriter, n: f64) (TextError || std.Io.Writer.Error)!void {
        if (std.math.isNan(n)) return self.emit("NaN");
        var buf: [64]u8 = undefined;
        try self.emit(try numberText(&buf, n));
    }
};

/// String(value) for JSON-shaped live values. Numbers remain binary64 and strings
/// remain WTF-8. Writes may be partial on an error; use a staging writer if atomic
/// output is needed. No input is retained. Bounded by the public limits above.
pub fn toStringValue(writer: *std.Io.Writer, v: std.json.Value) (TextError || std.Io.Writer.Error)!void {
    var context: StringWriter = .{ .writer = writer };
    try context.value(v, 0);
}

fn validText(text: []const u8) TextError!void {
    if (text.len > max_text_bytes) return error.InputLimit;
    if (!std.unicode.wtf8ValidateSlice(text)) return error.InvalidValue;
}

fn units(allocator: std.mem.Allocator, text: []const u8) (TextError || std.mem.Allocator.Error)![]u16 {
    try validText(text);
    return std.unicode.wtf8ToWtf16LeAlloc(allocator, text) catch |err| switch (err) {
        error.InvalidWtf8 => error.InvalidValue,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// String.slice(0, count) in UTF-16 units. The returned owned WTF-8 can end in a
/// lone surrogate. Caller frees it with allocator; input is never retained.
pub fn utf16Prefix(allocator: std.mem.Allocator, text: []const u8, count: usize) (TextError || std.mem.Allocator.Error)![]u8 {
    const u = try units(allocator, text);
    defer allocator.free(u);
    return std.unicode.wtf16LeToWtf8Alloc(allocator, u[0..@min(count, u.len)]);
}

/// Node's UTF-8 conversion for process argv: each unpaired UTF-16 unit becomes
/// U+FFFD. This is a serialization boundary, separate from JS string slicing.
/// The returned bytes are owned by allocator and never borrow input.
pub fn argvText(allocator: std.mem.Allocator, text: []const u8) (TextError || std.mem.Allocator.Error)![]u8 {
    const u = try units(allocator, text);
    defer allocator.free(u);
    var i: usize = 0;
    while (i < u.len) : (i += 1) {
        const cp = std.mem.littleToNative(u16, u[i]);
        if (cp >= 0xd800 and cp <= 0xdbff) {
            if (i + 1 < u.len) {
                const low = std.mem.littleToNative(u16, u[i + 1]);
                if (low >= 0xdc00 and low <= 0xdfff) {
                    i += 1;
                    continue;
                }
            }
            u[i] = std.mem.nativeToLittle(u16, 0xfffd);
        } else if (cp >= 0xdc00 and cp <= 0xdfff) u[i] = std.mem.nativeToLittle(u16, 0xfffd);
    }
    return std.unicode.wtf16LeToWtf8Alloc(allocator, u);
}

fn sep(byte: u8, windows: bool) bool {
    return byte == '/' or (windows and byte == '\\');
}
fn drive(byte: u8) bool {
    return std.ascii.isAlphabetic(byte);
}
fn reserved(text: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return false;
    return reservedName(text[0..colon]);
}
fn reservedName(name: []const u8) bool {
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9", "COM\xc2\xb9", "COM\xc2\xb2", "COM\xc2\xb3", "LPT\xc2\xb9", "LPT\xc2\xb2", "LPT\xc2\xb3" }) |r| {
        if (std.ascii.eqlIgnoreCase(name, r)) return true;
    }
    return false;
}

/// node:path.{win32,posix}.join, purely lexical. Both return owned
/// WTF-8; no filesystem, environment or current-directory lookup occurs.
pub fn winJoin(allocator: std.mem.Allocator, parts: []const []const u8) (TextError || std.mem.Allocator.Error)![]u8 {
    return join(allocator, parts, true);
}
pub fn posixJoin(allocator: std.mem.Allocator, parts: []const []const u8) (TextError || std.mem.Allocator.Error)![]u8 {
    return join(allocator, parts, false);
}

// Mirrors the pinned Node25.9 path join/normalize decisions. ASCII separators
// and device syntax are identical in UTF-16 and WTF-8; other units stay opaque.
fn join(allocator: std.mem.Allocator, parts: []const []const u8, windows: bool) (TextError || std.mem.Allocator.Error)![]u8 {
    if (parts.len > max_values) return error.InputLimit;
    var length: usize = 0;
    var first: []const u8 = "";
    var nonempty: usize = 0;
    for (parts) |p| {
        try validText(p);
        if (p.len == 0) continue;
        if (first.len == 0) first = p;
        if (p.len > max_text_bytes - length) return error.InputLimit;
        length += p.len;
        nonempty += 1;
    }
    if (nonempty == 0) return allocator.dupe(u8, ".");
    if (nonempty - 1 > max_text_bytes - length) return error.InputLimit;
    length += nonempty - 1;
    const combined = try allocator.alloc(u8, length);
    defer allocator.free(combined);
    var at: usize = 0;
    const separator: u8 = if (windows) '\\' else '/';
    for (parts) |p| {
        if (p.len == 0) continue;
        if (at != 0) {
            combined[at] = separator;
            at += 1;
        }
        @memcpy(combined[at..][0..p.len], p);
        at += p.len;
    }
    var path: []const u8 = combined;
    if (windows) {
        const unc = first.len > 2 and sep(first[0], true) and sep(first[1], true) and !sep(first[2], true);
        if (!unc) {
            var slash_count: usize = 0;
            while (slash_count < path.len and sep(path[slash_count], true)) : (slash_count += 1) {}
            if (slash_count >= 2) path = path[slash_count - 1 ..];
        }
        // Node25.9 deliberately skips normalization for a reserved-name colon
        // in any backslash-delimited component, then changes forward slashes.
        var components = std.mem.splitScalar(u8, path, '\\');
        while (components.next()) |part| if (reserved(part)) {
            const result = try allocator.dupe(u8, path);
            for (result) |*b| if (b.* == '/') {
                b.* = '\\';
            };
            return result;
        };
    }
    // normalize() returns a single character before its colon/device guards.
    if (windows and path.len == 1) return allocator.dupe(u8, if (path[0] == '/') "\\" else path);
    var root_end: usize = 0;
    var device: []const u8 = "";
    var question_device = false;
    var server: []const u8 = "";
    var share: []const u8 = "";
    var absolute = sep(path[0], windows);
    if (windows and absolute) {
        if (path.len > 1 and sep(path[1], true)) {
            var i: usize = 2;
            const start = i;
            while (i < path.len and !sep(path[i], true)) : (i += 1) {}
            if (i > start and i < path.len) {
                const possible_server = path[start..i];
                while (i < path.len and sep(path[i], true)) : (i += 1) {}
                const share_start = i;
                while (i < path.len and !sep(path[i], true)) : (i += 1) {}
                if (i > share_start) {
                    if (std.mem.eql(u8, possible_server, ".") or std.mem.eql(u8, possible_server, "?")) {
                        device = path[0..3];
                        root_end = 4;
                        if (reserved(path[4..])) {
                            question_device = true;
                            const colon = std.mem.indexOfScalar(u8, path[4..], ':').?;
                            device = path[0 .. 5 + colon];
                            root_end = device.len;
                        }
                    } else {
                        server = possible_server;
                        share = path[share_start..i];
                        root_end = i;
                    }
                }
            }
        } else root_end = 1;
    } else if (windows and path.len >= 2 and drive(path[0]) and path[1] == ':') {
        device = path[0..2];
        root_end = 2;
        if (path.len > 2 and sep(path[2], true)) {
            absolute = true;
            root_end = 3;
        }
    } else if (!windows and absolute) root_end = 1;
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);
    var i = root_end;
    while (i < path.len) {
        while (i < path.len and sep(path[i], windows)) : (i += 1) {}
        const start = i;
        while (i < path.len and !sep(path[i], windows)) : (i += 1) {}
        const segment = path[start..i];
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (segments.items.len > 0 and !std.mem.eql(u8, segments.items[segments.items.len - 1], "..")) {
                _ = segments.pop();
                continue;
            }
            if (absolute) continue;
        }
        if (segments.items.len == max_values) return error.InputLimit;
        try segments.append(allocator, segment);
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;
    // Node's normalization guards against turning an unrooted colon path into
    // a drive-qualified path after removing dot segments.
    var guard = false;
    if (windows and !absolute and device.len == 0) {
        if (std.mem.indexOfScalar(u8, path, ':') != null) {
            if (segments.items.len > 0) {
                const p = segments.items[0];
                guard = p.len >= 2 and drive(p[0]) and p[1] == ':';
            }
            for (path, 0..) |b, index| if (b == ':' and (index + 1 == path.len or sep(path[index + 1], true))) {
                guard = true;
            };
        }
    }
    // The pinned implementation passes indexOf(':') to slice even when it
    // returns -1: the last UTF-16 unit is then excluded. Preserve that measured
    // quirk (for example CONx becomes .\CONx); a final astral pair leaves a
    // high surrogate and cannot produce a reserved name.
    if (windows and std.mem.indexOfScalar(u8, path, ':') == null) {
        var last = path.len - 1;
        while (last > 0 and (path[last] & 0xc0) == 0x80) last -= 1;
        if (path.len - last < 4 and reservedName(path[0..last])) guard = true;
    }
    if (guard) w.writeAll(".\\") catch return error.OutOfMemory;
    if (server.len > 0) {
        w.writeAll("\\\\") catch return error.OutOfMemory;
        w.writeAll(server) catch return error.OutOfMemory;
        w.writeByte('\\') catch return error.OutOfMemory;
        w.writeAll(share) catch return error.OutOfMemory;
    } else for (device, 0..) |byte, index| {
        w.writeByte(if (question_device and index == 2) '?' else if (byte == '/') '\\' else byte) catch return error.OutOfMemory;
    }
    if (absolute) w.writeByte(separator) catch return error.OutOfMemory;
    if (segments.items.len == 0 and !absolute) w.writeByte('.') catch return error.OutOfMemory;
    for (segments.items, 0..) |segment, index| {
        if (index > 0) w.writeByte(separator) catch return error.OutOfMemory;
        w.writeAll(segment) catch return error.OutOfMemory;
    }
    if (sep(path[path.len - 1], windows) and (segments.items.len > 0 or !absolute)) w.writeByte(separator) catch return error.OutOfMemory;
    if (out.written().len > max_text_bytes + 8) return error.OutputLimit;
    return out.toOwnedSlice();
}
