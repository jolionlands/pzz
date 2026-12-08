//! The Unicode operations `content-find.ts` (pi-web-access 0.33.0) takes from
//! the JS engine: `String.prototype.normalize("NFD")`, `\p{Diacritic}`,
//! `\p{L}`, `\p{N}`, `toLocaleLowerCase` and `\s`. They come from the vendored
//! quickjs-ng `libunicode.c` (linked as `qjs_lib`), through the ABI of
//! `vendor/quickjs-ng/libunicode.h`; no Unicode table is duplicated here.
//! Text is handled as UTF-16 units, the unit JS indexes and measures in.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// JS string slices preserve lone UTF-16 units in WTF-8 until serialization.
pub const JsSlice = struct { text: []u8, truncated: bool };
pub fn jsSlice(a: Allocator, text: []const u8, max_units: usize) Allocator.Error!JsSlice {
    return jsSliceRange(a, text, 0, max_units);
}
pub fn jsSliceRange(a: Allocator, text: []const u8, start_units: usize, max_units: usize) Allocator.Error!JsSlice {
    const units = std.unicode.wtf8ToWtf16LeAlloc(a, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidWtf8 => blk: {
            const decoded = try jsDecodeUtf8(a, text);
            defer a.free(decoded);
            break :blk std.unicode.wtf8ToWtf16LeAlloc(a, decoded) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidWtf8 => unreachable,
            };
        },
    };
    defer a.free(units);
    const start = @min(units.len, start_units);
    const end = @min(units.len, start +| max_units);
    return .{ .text = try std.unicode.wtf16LeToWtf8Alloc(a, units[start..end]), .truncated = end < units.len };
}
/// Buffer.toString("utf8") / WHATWG UTF-8 replacement decoding.
pub fn jsDecodeUtf8(a: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return a.dupe(u8, bytes);
    // jsjson's decoder owns scratch through the arena, including OOM paths.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const decoded = try @import("../../jsjson.zig").decodeText(arena.allocator(), bytes);
    return a.dupe(u8, decoded);
}
/// The explicit JSON string wrapper for WTF-8; ordinary Unicode APIs stay intact.
pub const JsonString = struct {
    wtf8: []const u8,
    pub fn jsonStringify(self: JsonString, jws: anytype) !void {
        try jws.beginWriteRaw();
        try jws.writer.writeByte('"');
        var start: usize = 0;
        var i: usize = 0;
        while (i < self.wtf8.len) {
            const n = std.unicode.utf8ByteSequenceLength(self.wtf8[i]) catch 0;
            const cp: ?u21 = if (n != 0 and i + n <= self.wtf8.len) std.unicode.wtf8Decode(self.wtf8[i .. i + n]) catch null else null;
            if (cp == null or (cp.? >= 0xd800 and cp.? <= 0xdfff)) {
                try std.json.Stringify.encodeJsonStringChars(self.wtf8[start..i], jws.options, jws.writer);
                try jws.writer.print("\\u{x:0>4}", .{cp orelse 0xfffd});
                i += if (cp != null) n else 1;
                start = i;
            } else i += n;
        }
        try std.json.Stringify.encodeJsonStringChars(self.wtf8[start..], jws.options, jws.writer);
        try jws.writer.writeByte('"');
        jws.endWriteRaw();
    }
};

test "P23-JS UTF16 truncation preserves a split surrogate and escapes it in JSON" {
    const oh = @import("ohsnap"){};
    const a = std.testing.allocator;
    const clipped = try jsSlice(a, "A😀Z", 2);
    defer a.free(clipped.text);
    try std.testing.expect(clipped.truncated);
    const json = try std.json.Stringify.valueAlloc(a, .{ .text = JsonString{ .wtf8 = clipped.text } }, .{});
    defer a.free(json);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"text":"A\ud83d"}"
    ).expectEqual(json);
}
test "P23-JS Buffer UTF8 decoder replaces a maximal invalid prefix once" {
    const oh = @import("ohsnap"){};
    const a = std.testing.allocator;
    const decoded = try jsDecodeUtf8(a, &.{ 0xe2, 0x82, '(', 0xff });
    defer a.free(decoded);
    const json = try std.json.Stringify.valueAlloc(a, JsonString{ .wtf8 = decoded }, .{});
    defer a.free(json);
    try oh.snap(@src(),
        \\[]u8
        \\  ""�(�""
    ).expectEqual(json);
}
test "P23-JS range slicing preserves a leading low surrogate and clamps overflow" {
    const oh = @import("ohsnap"){};
    const a = std.testing.allocator;
    const clipped = try jsSliceRange(a, "A😀Z", 2, 1);
    defer a.free(clipped.text);
    try std.testing.expect(clipped.truncated);
    const json = try std.json.Stringify.valueAlloc(a, JsonString{ .wtf8 = clipped.text }, .{});
    defer a.free(json);
    try oh.snap(@src(),
        \\[]u8
        \\  ""\ude00""
    ).expectEqual(json);
    const beyond = try jsSliceRange(a, "A😀Z", std.math.maxInt(usize), std.math.maxInt(usize));
    defer a.free(beyond.text);
    try std.testing.expectEqual(@as(usize, 0), beyond.text.len);
    try std.testing.expect(!beyond.truncated);
}

fn jsHelpersOom(a: Allocator) !void {
    const decoded = try jsDecodeUtf8(a, &.{ 0xe2, 0x82, '(', 0xff });
    defer a.free(decoded);
    const clipped = try jsSliceRange(a, "A😀Z", 2, 1);
    defer a.free(clipped.text);
    const json = try std.json.Stringify.valueAlloc(a, JsonString{ .wtf8 = clipped.text }, .{ .escape_unicode = true });
    defer a.free(json);
}
test "P23-JS helpers release every allocation on failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, jsHelpersOom, .{});
}

const ReallocFn = *const fn (?*anyopaque, ?*anyopaque, usize) callconv(.c) ?*anyopaque;

const CharRange = extern struct {
    len: c_int,
    size: c_int,
    points: ?[*]u32,
    mem_opaque: ?*anyopaque,
    realloc_func: ?ReallocFn,
};

extern "c" fn realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque;
extern "c" fn free(ptr: ?*anyopaque) void;
extern fn cr_init(cr: *CharRange, opaque_: ?*anyopaque, f: ?ReallocFn) void;
extern fn cr_free(cr: *CharRange) void;
extern fn lre_case_conv(res: *[3]u32, c: u32, conv_type: c_int) c_int;
extern fn lre_is_cased(c: u32) bool;
extern fn lre_is_case_ignorable(c: u32) bool;
extern fn lre_is_white_space(c: u32) bool;
extern fn unicode_normalize(dst: *?[*]u32, src: ?[*]const u32, len: c_int, kind: c_int, opaque_: ?*anyopaque, f: ReallocFn) c_int;
extern fn unicode_general_category(cr: *CharRange, name: [*:0]const u8) c_int;
extern fn unicode_prop(cr: *CharRange, name: [*:0]const u8) c_int;

fn reallocCb(_: ?*anyopaque, ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    if (size == 0) {
        free(ptr);
        return null;
    }
    return realloc(ptr, size);
}

/// `\p{L}`, `\p{N}` and `\p{Diacritic}` as sorted half-open point ranges.
pub const Classes = struct {
    letter: CharRange,
    number: CharRange,
    diacritic: CharRange,

    pub fn init() !Classes {
        var c: Classes = undefined;
        cr_init(&c.letter, null, reallocCb);
        cr_init(&c.number, null, reallocCb);
        cr_init(&c.diacritic, null, reallocCb);
        errdefer c.deinit();
        if (unicode_general_category(&c.letter, "L") != 0) return error.UnicodeTable;
        if (unicode_general_category(&c.number, "N") != 0) return error.UnicodeTable;
        if (unicode_prop(&c.diacritic, "Diacritic") != 0) return error.UnicodeTable;
        return c;
    }

    pub fn deinit(self: *Classes) void {
        cr_free(&self.letter);
        cr_free(&self.number);
        cr_free(&self.diacritic);
    }

    pub fn isTokenChar(self: *const Classes, cp: u32) bool {
        return inRange(&self.letter, cp) or inRange(&self.number, cp);
    }
};

fn inRange(cr: *const CharRange, cp: u32) bool {
    const pts = (cr.points orelse return false)[0..@intCast(cr.len)];
    var lo: usize = 0;
    var hi: usize = pts.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (pts[mid] <= cp) lo = mid + 1 else hi = mid;
    }
    return lo % 2 == 1;
}

/// General_Category=P/S, used by Gemini's duplicate-title comparison. These
/// range objects own the library allocation and never share mutable C state.
pub const TitleClasses = struct {
    punctuation: CharRange,
    symbol: CharRange,

    pub fn init() Allocator.Error!TitleClasses {
        var c: TitleClasses = undefined;
        cr_init(&c.punctuation, null, reallocCb);
        cr_init(&c.symbol, null, reallocCb);
        errdefer c.deinit();
        // Both category names are constants supported by libunicode; its only
        // possible failure for these names is an allocation failure.
        if (unicode_general_category(&c.punctuation, "P") != 0) return error.OutOfMemory;
        if (unicode_general_category(&c.symbol, "S") != 0) return error.OutOfMemory;
        return c;
    }

    pub fn deinit(self: *TitleClasses) void {
        cr_free(&self.punctuation);
        cr_free(&self.symbol);
    }

    pub fn isPunctuationOrSymbol(self: *const TitleClasses, cp: u32) bool {
        return inRange(&self.punctuation, cp) or inRange(&self.symbol, cp);
    }
};

/// `value.normalize("NFKC").toLocaleLowerCase().replace(/[`*_~]/g, "")`
/// followed by removal of P/S/ECMAScript whitespace, from gemini-pdf-extract.ts.
pub fn normalizeTitle(a: Allocator, text: []const u8) Allocator.Error![]u8 {
    const units = try utf16FromUtf8(a, text);
    defer a.free(units);
    const cps = try toCps(a, units);
    defer a.free(cps);
    var dst: ?[*]u32 = null;
    const n = unicode_normalize(&dst, cps.ptr, @intCast(cps.len), 2, null, reallocCb);
    if (n < 0) return error.OutOfMemory;
    defer _ = reallocCb(null, dst, 0);
    const normalized: []const u32 = if (dst) |d| d[0..@intCast(n)] else &.{};
    const low = try lowerCps(a, normalized);
    defer a.free(low);
    var classes = try TitleClasses.init();
    defer classes.deinit();
    var kept: std.ArrayList(u32) = .empty;
    defer kept.deinit(a);
    for (low) |cp| {
        if (classes.isPunctuationOrSymbol(cp) or isJsSpace(cp)) continue;
        try kept.append(a, cp);
    }
    const result = try fromCps(a, kept.items);
    defer a.free(result);
    // Scalars came from libunicode, and utf8FromUtf16 replaces lone surrogates.
    return utf8FromUtf16(a, result) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
}

/// `\s` and `String.prototype.trim`: White_Space plus the byte order mark.
pub fn isJsSpace(c: u32) bool {
    if (c < 128) return c == ' ' or (c >= 9 and c <= 13);
    // Unicode White_Space includes NEL; ECMAScript's WhiteSpace +
    // LineTerminator production deliberately excludes it and includes BOM.
    return c == 0xFEFF or (c != 0x85 and lre_is_white_space(c));
}

/// UTF-8 to UTF-16; a malformed byte becomes U+FFFD, as a lossy decode.
pub fn utf16FromUtf8(a: Allocator, s: []const u8) ![]u16 {
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        const cp: ?u21 = if (n != 0 and i + n <= s.len) std.unicode.utf8Decode(s[i .. i + n]) catch null else null;
        if (cp) |c| {
            try appendCp(&out, a, c);
            i += n;
        } else {
            try out.append(a, 0xFFFD);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

fn appendCp(out: *std.ArrayList(u16), a: Allocator, c: u32) !void {
    if (c >= 0x10000) {
        const v = c - 0x10000;
        try out.append(a, @intCast(0xD800 + (v >> 10)));
        try out.append(a, @intCast(0xDC00 + (v & 0x3FF)));
    } else try out.append(a, @intCast(c));
}

/// UTF-16 to UTF-8; a lone surrogate becomes U+FFFD, as JS encoding does.
pub fn utf8FromUtf16(a: Allocator, s: []const u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    var buf: [4]u8 = undefined;
    while (i < s.len) {
        var c: u32 = s[i];
        i += 1;
        if (c >= 0xD800 and c <= 0xDBFF and i < s.len and s[i] >= 0xDC00 and s[i] <= 0xDFFF) {
            c = 0x10000 + ((c - 0xD800) << 10) + (s[i] - 0xDC00);
            i += 1;
        } else if (c >= 0xD800 and c <= 0xDFFF) c = 0xFFFD;
        const n = try std.unicode.utf8Encode(@intCast(c), &buf);
        try out.appendSlice(a, buf[0..n]);
    }
    return out.toOwnedSlice(a);
}

pub fn toCps(a: Allocator, s: []const u16) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        var c: u32 = s[i];
        i += 1;
        if (c >= 0xD800 and c <= 0xDBFF and i < s.len and s[i] >= 0xDC00 and s[i] <= 0xDFFF) {
            c = 0x10000 + ((c - 0xD800) << 10) + (s[i] - 0xDC00);
            i += 1;
        }
        try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

pub fn fromCps(a: Allocator, cps: []const u32) ![]u16 {
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(a);
    for (cps) |c| try appendCp(&out, a, c);
    return out.toOwnedSlice(a);
}

/// `toLocaleLowerCase` (root locale) over code points: full case mapping, and
/// the Final_Sigma rule of ECMA-262 (`quickjs.c` `js_string_toLowerCase`).
fn lowerCps(a: Allocator, cps: []const u32) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(a);
    for (cps, 0..) |c, i| {
        if (c == 0x3A3) {
            try out.append(a, if (finalSigma(cps, i)) 0x3C2 else 0x3C3);
            continue;
        }
        var res: [3]u32 = undefined;
        const n: usize = @intCast(lre_case_conv(&res, c, 1));
        try out.appendSlice(a, res[0..n]);
    }
    return out.toOwnedSlice(a);
}

fn finalSigma(cps: []const u32, at: usize) bool {
    var before = false;
    var i = at;
    while (i > 0) {
        i -= 1;
        if (lre_is_case_ignorable(cps[i])) continue;
        before = lre_is_cased(cps[i]);
        break;
    }
    if (!before) return false;
    for (cps[at + 1 ..]) |c| {
        if (lre_is_case_ignorable(c)) continue;
        return !lre_is_cased(c);
    }
    return true;
}

pub fn lower(a: Allocator, s: []const u16) ![]u16 {
    const cps = try toCps(a, s);
    defer a.free(cps);
    const low = try lowerCps(a, cps);
    defer a.free(low);
    return fromCps(a, low);
}

/// `value.normalize("NFD").replace(/\p{Diacritic}/gu, "").toLocaleLowerCase()`.
pub fn normalize(a: Allocator, classes: *const Classes, s: []const u16) ![]u16 {
    const cps = try toCps(a, s);
    defer a.free(cps);
    var dst: ?[*]u32 = null;
    const n = unicode_normalize(&dst, cps.ptr, @intCast(cps.len), 1, null, reallocCb);
    if (n < 0) return error.OutOfMemory;
    defer _ = reallocCb(null, dst, 0);
    var kept: std.ArrayList(u32) = .empty;
    defer kept.deinit(a);
    if (dst) |d| for (d[0..@intCast(n)]) |c| {
        if (!inRange(&classes.diacritic, c)) try kept.append(a, c);
    };
    const low = try lowerCps(a, kept.items);
    defer a.free(low);
    return fromCps(a, low);
}
