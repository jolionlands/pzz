const std = @import("std");
const data = @embedFile("unicode_nfkc_data.bin");

// Generated, little-endian, unaligned records; format/provenance in
// tools/unicode_nfkc/README.md. Lookups never depend on host endianness.
const class_count = read32(8);
const decomp_count = read32(12);
const scalar_count = read32(16);
const comp_count = read32(20);
const class_at = 24;
const decomp_at = class_at + class_count * 4;
const scalar_at = decomp_at + decomp_count * 6;
const comp_at = scalar_at + scalar_count * 3;

fn read32(at: usize) usize {
    return @as(usize, data[at]) | (@as(usize, data[at + 1]) << 8) |
        (@as(usize, data[at + 2]) << 16) | (@as(usize, data[at + 3]) << 24);
}

fn read21(at: usize) u21 {
    return @as(u21, data[at]) | (@as(u21, data[at + 1]) << 8) |
        (@as(u21, data[at + 2]) << 16);
}

// Lower-bound search over sorted code-point keys.
fn find(cp: u21, start: usize, count: usize, stride: usize) ?usize {
    var lo: usize = 0;
    var hi = count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (read21(start + mid * stride) < cp) lo = mid + 1 else hi = mid;
    }
    const at = start + lo * stride;
    return if (lo < count and read21(at) == cp) at else null;
}

fn combiningClass(cp: u21) u8 {
    return if (find(cp, class_at, class_count, 4)) |at| data[at + 3] else 0;
}

fn decompose(alloc: std.mem.Allocator, scalars: *std.ArrayList(u21), cp: u21) !void {
    // UAX #15, Hangul syllable decomposition (SCount = 19 * 21 * 28).
    if (cp >= 0xac00 and cp < 0xd7a4) {
        const s = cp - 0xac00;
        try scalars.append(alloc, 0x1100 + s / 588);
        try scalars.append(alloc, 0x1161 + s % 588 / 28);
        if (s % 28 != 0) try scalars.append(alloc, 0x11a7 + s % 28);
    } else if (find(cp, decomp_at, decomp_count, 6)) |at| {
        // The generator has recursively expanded BOTH decomposition kinds.
        const offset = @as(usize, data[at + 3]) | (@as(usize, data[at + 4]) << 8);
        for (0..data[at + 5]) |i| try scalars.append(alloc, read21(scalar_at + (offset + i) * 3));
    } else {
        try scalars.append(alloc, cp);
    }
}

fn order(alloc: std.mem.Allocator, scalars: []u21) !void {
    var scratch: []u21 = &.{};
    defer alloc.free(scratch);
    var start: usize = 0;
    while (start < scalars.len) {
        if (combiningClass(scalars[start]) == 0) {
            start += 1;
            continue;
        }
        var end = start + 1;
        var last = combiningClass(scalars[start]);
        var unsorted = false;
        while (end < scalars.len) : (end += 1) {
            const ccc = combiningClass(scalars[end]);
            if (ccc == 0) break;
            unsorted = unsorted or ccc < last;
            last = ccc;
        }
        if (unsorted) {
            // Stable counting sort avoids quadratic behavior for long mark runs.
            // Allocate scratch only if canonical order actually needs repair.
            if (scratch.len == 0) scratch = try alloc.alloc(u21, scalars.len);
            var counts: [256]usize = @splat(0);
            for (scalars[start..end]) |cp| counts[combiningClass(cp)] += 1;
            var offset: usize = 0;
            for (&counts) |*count| {
                const size = count.*;
                count.* = offset;
                offset += size;
            }
            for (scalars[start..end]) |cp| {
                const ccc = combiningClass(cp);
                scratch[counts[ccc]] = cp;
                counts[ccc] += 1;
            }
            @memcpy(scalars[start..end], scratch[0 .. end - start]);
        }
        start = end;
    }
}

fn composite(a: u21, b: u21) ?u21 {
    // Hangul L + V and LV + T composition; TBase itself is not a trailing Jamo.
    if (a >= 0x1100 and a < 0x1113 and b >= 0x1161 and b < 0x1176)
        return 0xac00 + (a - 0x1100) * 588 + (b - 0x1161) * 28;
    if (a >= 0xac00 and a < 0xd7a4 and (a - 0xac00) % 28 == 0 and b > 0x11a7 and b < 0x11c3)
        return a + b - 0x11a7;
    var lo: usize = 0;
    var hi = comp_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const at = comp_at + mid * 9;
        const x = read21(at);
        const y = read21(at + 3);
        if (x < a or (x == a and y < b)) lo = mid + 1 else hi = mid;
    }
    if (lo == comp_count) return null;
    const at = comp_at + lo * 9;
    return if (read21(at) == a and read21(at + 3) == b) read21(at + 6) else null;
}

fn compose(scalars: []u21) []u21 {
    var starter: ?usize = null;
    var last_ccc: u8 = 0;
    var written: usize = 0;
    for (scalars) |cp| {
        const ccc = combiningClass(cp);
        if (starter) |s| {
            if (last_ccc == 0 or last_ccc < ccc) {
                if (composite(scalars[s], cp)) |combined| {
                    scalars[s] = combined;
                    continue;
                }
            }
        }
        if (ccc == 0) starter = written;
        scalars[written] = cp;
        written += 1;
        last_ccc = ccc;
    }
    return scalars[0..written];
}

/// Return an owned Unicode 17.0 NFKC UTF-8 string. Reject malformed UTF-8.
pub fn normalize(alloc: std.mem.Allocator, utf8: []const u8) ![]u8 {
    const view = std.unicode.Utf8View.init(utf8) catch return error.InvalidUtf8;
    var scalars: std.ArrayList(u21) = .empty;
    defer scalars.deinit(alloc);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| try decompose(alloc, &scalars, cp);
    try order(alloc, scalars.items);
    const normalized = compose(scalars.items);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(alloc);
    for (normalized) |cp| {
        var bytes: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(cp, &bytes);
        try output.appendSlice(alloc, bytes[0..len]);
    }
    return output.toOwnedSlice(alloc);
}

const fixture_inputs = [_][]const u8{
    "",
    "ordinary\r\ntext\x00",
    "\u{ff21}\u{ff42}\u{ff19}",
    "\u{fb03}",
    "\u{1e9b}\u{323}",
    "A\u{315}\u{300}",
    "A\u{305}\u{300}",
    "\u{315}\u{300}",
    "\u{958}",
    "\u{212b}",
    "\u{1100}\u{1161}\u{11a8}",
    "\u{ac00}\u{11a8}",
    "\u{1100}\u{1161}\u{11a7}",
    "\u{1d400}",
    "\u{3131}\u{314f}",
    "\u{1ccd6}",
    "\u{fffd}\u{378}\u{fffe}\u{10ffff}",
    "\u{fe0f}\u{200d}",
    "\u{9c7}\u{9be}",
    "A\u{315}\u{305}\u{300}",
    "\u{1e6e3}\u{316}",
};

test "unicode nfkc Node Unicode17 fixtures" {
    var hex: std.ArrayList(u8) = .empty;
    defer hex.deinit(std.testing.allocator);
    const digits = "0123456789abcdef";
    for (fixture_inputs) |input| {
        const output = try normalize(std.testing.allocator, input);
        defer std.testing.allocator.free(output);
        for (output) |byte| {
            try hex.append(std.testing.allocator, digits[byte >> 4]);
            try hex.append(std.testing.allocator, digits[byte & 15]);
        }
        try hex.append(std.testing.allocator, ';');
    }
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]u8
        \\  ";6f7264696e6172790d0a7465787400;416239;666669;e1b9a9;c380cc95;41cc85cc80;cc80cc95;e0a495e0a4bc;c385;eab081;eab081;eab080e186a7;41;eab080;41;efbfbdcdb8efbfbef48fbfbf;efb88fe2808d;e0a78b;41cc85cc80cc95;cc96f09e9ba3;"
    ).expectEqual(hex.items);
}

test "unicode nfkc rejects malformed UTF8" {
    const malformed = [_][]const u8{
        "\x80", "\xc0\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80",
        "\xf0\x80\x80\x80", "\xf5\x80\x80\x80", "\xe2\x82", "\xe2\x28\xa1",
    };
    for (malformed) |input| {
        const output = normalize(std.testing.allocator, input);
        if (output) |bytes| {
            std.testing.allocator.free(bytes);
            return error.ExpectedInvalidUtf8;
        } else |err| try std.testing.expectEqual(error.InvalidUtf8, err);
    }
}

test "unicode nfkc allocation failure cleanup" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            const result = try normalize(alloc, "\u{fdfa}A\u{315}\u{300}\u{1100}\u{1161}\u{11a8}");
            defer alloc.free(result);
            try std.testing.expect(result.len > 0);
        }
    }.run, .{});
}

test "unicode nfkc returns independent owned output" {
    var input = [_]u8{ 'A', 'B', 'C' };
    const result = try normalize(std.testing.allocator, &input);
    defer std.testing.allocator.free(result);
    result[0] = 'x';
    try std.testing.expectEqual(@as(u8, 'A'), input[0]);
}
