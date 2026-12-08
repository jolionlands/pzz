//! PDF character decoding: Encoding selects boundaries; ToUnicode maps numeric
//! codes. Simple encoding/Differences tables are prepared once per decoder.
//! Primary source for the default font fallback: unpdf@1.6.2, bundled PDFjs
//! 5.6.205 / ada343803945d977b9a1be8e72184b0422f8e5d1, evaluator.js1344-1374,
//! 3847-4064 and fonts.js3389-3454/3618-3627. No cMapUrl is configured by the
//! package's getDocumentProxy call. Missing built-in maps use ErrorFont's empty
//! glyph list; document allocation and resource-limit errors remain errors.
const std = @import("std");
const syntax = @import("web_access_pdf_parse.zig");
const cmap_mod = @import("web_access_pdf_cmap.zig");
const font_data = @import("web_access_pdf_font_data.zig");
const metrics_mod = @import("web_access_pdf_metrics.zig");
const Allocator = std.mem.Allocator;
const Error = syntax.Error;
const Value = syntax.Value;

pub const Decoder = struct {
    alloc: Allocator,
    font: Value,
    unicode_map: ?cmap_mod.Map = null,
    encoding_map: ?cmap_mod.Map = null,
    identity: bool = false,
    unicode_identity: bool = false,
    error_font: bool = false,
    simple: ?*const [256][]const u8 = null,
    legacy_widths: ?*const [256]f64 = null,
    legacy_text: ?*const [256][]const u8 = null,

    pub fn init(alloc: Allocator, font: Value, to_unicode: ?[]const u8) Error!Decoder {
        return initEncoding(alloc, font, to_unicode, null);
    }

    pub fn initEncoding(alloc: Allocator, font: Value, to_unicode: ?[]const u8, encoding: ?[]const u8) Error!Decoder {
        var self: Decoder = .{ .alloc = alloc, .font = font };
        if (to_unicode) |data| self.unicode_map = try cmap_mod.Map.parse(alloc, data, true);
        var composite = (font.get("Subtype") orelse @as(Value, .null)).named("Type0");
        var chosen_unicode = font.get("ToUnicode");
        if (composite) {
            var descendant = font.get("DescendantFonts") orelse @as(Value, .null);
            if (descendant == .array and descendant.array.len != 0) descendant = descendant.array[0];
            if (descendant.get("ToUnicode")) |value| chosen_unicode = value;
            // evaluator.translateFont's descriptor-absent compatibility branch
            // omits composite/cMap/cidEncoding properties. Font.charsToGlyphs
            // consequently consumes bytes, even for an outer Type0 Identity-H.
            const descriptor = descendant.get("FontDescriptor") orelse @as(Value, .null);
            if (descendant == .dict and descriptor == .null) {
                const base_font = descendant.get("BaseFont") orelse return errorFont(alloc, font);
                if (base_font != .name) return errorFont(alloc, font);
                self.font = descendant;
                composite = false;
                const metrics = try metrics_mod.prepare(alloc, base_font.name);
                const widths = try alloc.create([256]f64);
                self.simple = try simpleTable(alloc, descendant, metrics, widths);
                if (descendant.get("Widths")) |declared| if (declared == .array) {
                    @memset(widths, metrics.default_width);
                    const first = (descendant.get("FirstChar") orelse @as(Value, .null)).integer() orelse 0;
                    for (declared.array, 0..) |value, i| if (first <= 255 and i <= 255 - first and value == .number) {
                        widths[first + i] = value.number;
                    };
                };
                self.legacy_widths = widths;
            }
        }
        if (chosen_unicode) |value| if (value == .name) {
            if (!cmap_mod.isIdentity(value.name)) return errorFont(alloc, font);
            self.unicode_identity = true;
        };
        if (composite) {
            if (encoding) |data| {
                self.encoding_map = cmap_mod.Map.parse(alloc, data, false) catch |err| switch (err) {
                    // A built-in usecmap cannot load without the default
                    // source path's missing cMapUrl. This is font translation
                    // failure, not a document parse/limit/OOM recovery.
                    error.UnsupportedFont => return errorFont(alloc, font),
                    else => return err,
                };
            } else {
                const value = font.get("Encoding") orelse return errorFont(alloc, font);
                if (value != .name or !cmap_mod.isIdentity(value.name)) return errorFont(alloc, font);
                self.identity = true;
            }
            const has_unicode = self.unicode_identity or (if (self.unicode_map) |m| m.mappings.count() != 0 or m.identity else false);
            if (!has_unicode) {
                // buildToUnicode first accepts an explicit map, then fetches
                // Adobe's known collection maps. Other collections use the
                // character code (not the CID) as their Unicode identity.
                if (try needsCollectionMap(alloc, font)) return errorFont(alloc, font);
                self.unicode_identity = true;
            }
        } else if (self.simple == null) self.simple = try simpleTable(alloc, self.font, null, null);
        if (self.legacy_widths != null) {
            const table = try alloc.create([256][]const u8);
            for (table, 0..) |*entry, byte| {
                var out: std.ArrayList(u8) = .empty;
                try self.append(&out, &.{@intCast(byte)});
                entry.* = out.items;
            }
            self.legacy_text = table;
        }
        return self;
    }

    fn errorFont(alloc: Allocator, font: Value) Decoder {
        return .{ .alloc = alloc, .font = font, .error_font = true };
    }

    pub fn append(self: *Decoder, out: *std.ArrayList(u8), bytes: []const u8) Error!void {
        if (self.error_font) return;
        var at: usize = 0;
        while (at < bytes.len) {
            const decoded: cmap_mod.Code = if (self.encoding_map) |*map| map.read(bytes[at..]) else if (self.identity) .{ .value = @as(u32, bytes[at]) * 256 + (if (at + 1 < bytes.len) bytes[at + 1] else @as(u8, 0)), .len = 2 } else .{ .value = bytes[at], .len = 1 };
            at += decoded.len;
            if (self.unicode_map) |*map| {
                if (map.mappings.get(decoded.value)) |text| {
                    if (text.len != 0) try out.appendSlice(self.alloc, text) else try cmap_mod.appendPoint(self.alloc, out, @as(u16, @truncate(decoded.value)));
                    continue;
                }
                if (map.identity) {
                    try cmap_mod.appendPoint(self.alloc, out, @as(u16, @truncate(decoded.value)));
                    continue;
                }
            }
            if (self.unicode_identity) {
                try cmap_mod.appendPoint(self.alloc, out, @as(u16, @truncate(decoded.value)));
            } else if (self.simple) |table| {
                if (self.unicode_map == null or self.unicode_map.?.mappings.count() == 0 or self.font.get("Encoding") != null) {
                    try out.appendSlice(self.alloc, table[@intCast(decoded.value)]);
                } else try cmap_mod.appendPoint(self.alloc, out, @as(u16, @truncate(decoded.value)));
            } else try cmap_mod.appendPoint(self.alloc, out, @as(u16, @truncate(decoded.value)));
        }
    }
};

fn needsCollectionMap(alloc: Allocator, font: Value) Error!bool {
    var descendant = font.get("DescendantFonts") orelse return false;
    if (descendant == .array) {
        if (descendant.array.len == 0) return false;
        descendant = descendant.array[0];
    }
    const info = descendant.get("CIDSystemInfo") orelse return false;
    const registry = info.get("Registry") orelse return false;
    const ordering = info.get("Ordering") orelse return false;
    if (registry != .string or ordering != .string) return false;
    if (!std.mem.eql(u8, try metadata(alloc, registry.string), "Adobe")) return false;
    const name = try metadata(alloc, ordering.string);
    for ([_][]const u8{ "GB1", "CNS1", "Japan1", "Korea1" }) |known| if (std.mem.eql(u8, name, known)) return true;
    return false;
}

fn textPoint(alloc: Allocator, cp: u21) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try cmap_mod.appendPoint(alloc, &out, cp);
    return out.items;
}

fn prefixHex(text: []const u8) ?u32 {
    var at: usize = 0;
    if (text.len != 0 and text[0] == '+') at = 1;
    const start = at;
    var n: u32 = 0;
    while (at < text.len) : (at += 1) {
        const digit: u32 = syntax.hex(text[at]) orelse break;
        if (n > (std.math.maxInt(u32) - digit) / 16) return null;
        n = n * 16 + digit;
    }
    return if (at != start) n else null;
}

fn jsNumber(text: []const u8) ?f64 {
    if (text.len > 2 and text[0] == '0') {
        const base: u8 = switch (text[1]) {
            'x', 'X' => 16,
            'b', 'B' => 2,
            'o', 'O' => 8,
            else => 0,
        };
        if (base != 0) return @floatFromInt(std.fmt.parseInt(u32, text[2..], base) catch return null);
    }
    return std.fmt.parseFloat(f64, text) catch null;
}

fn recoveredCode(name: []const u8, force_hex: bool) ?u21 {
    var code: ?f64 = null;
    if ((name.len == 3 and name[0] == 'G') or (name.len == 5 and name[0] == 'g')) {
        if (prefixHex(name[1..])) |n| code = @floatFromInt(n);
    } else if (name.len >= 3 and name.len <= 4 and (name[0] == 'C' or name[0] == 'c')) {
        if (force_hex) {
            if (prefixHex(name[1..])) |n| code = @floatFromInt(n);
        } else code = jsNumber(name[1..]);
    } else if (name.len >= 5 and name.len <= 7 and name[0] == 'u') {
        const hex = if (name.len == 7 and std.mem.startsWith(u8, name, "uni")) name[3..] else name[1..];
        for (hex) |byte| if (std.ascii.isLower(byte)) return null;
        if (prefixHex(hex)) |n| code = @floatFromInt(n);
    }
    const n = code orelse return null;
    return if (std.math.isFinite(n) and n > 0 and n <= 0x10ffff and @floor(n) == n) @intFromFloat(n) else null;
}

fn simpleTable(alloc: Allocator, font: Value, metrics: ?metrics_mod.Metrics, widths: ?*[256]f64) Error!*const [256][]const u8 {
    const subtype = font.get("Subtype") orelse @as(Value, .null);
    const descriptor = font.get("FontDescriptor") orelse @as(Value, .null);
    const flags = (descriptor.get("Flags") orelse @as(Value, .null)).integer() orelse 0;
    const embedded = descriptor.get("FontFile") != null or descriptor.get("FontFile2") != null or descriptor.get("FontFile3") != null;
    var base_font = font.get("BaseFont") orelse @as(Value, .null);
    if (base_font == .name) if (std.mem.indexOfScalar(u8, base_font.name, '+')) |plus| {
        base_font = .{ .name = base_font.name[plus + 1 ..] };
    };
    const symbol = base_font.named("Symbol");
    const dingbats = base_font.named("ZapfDingbats");
    const encoding = font.get("Encoding") orelse @as(Value, .null);
    const raw_base = if (encoding == .dict) encoding.get("BaseEncoding") orelse @as(Value, .null) else encoding;
    const explicit_base = raw_base.named("WinAnsiEncoding") or raw_base.named("MacRomanEncoding") or raw_base.named("MacExpertEncoding");
    const base: []const u8 = if ((symbol or dingbats) and !embedded) (if (symbol) "SymbolSetEncoding" else "ZapfDingbatsEncoding") else if (explicit_base) raw_base.name else if (flags & 4 != 0) "MacRomanEncoding" else if (subtype.named("TrueType") and flags & 32 == 0) "WinAnsiEncoding" else "StandardEncoding";
    const table = try alloc.create([256][]const u8);
    if (widths) |prepared| if (metrics) |m| {
        for (prepared, 0..) |*width, byte| width.* = m.glyph(metrics_mod.encodingGlyph(base, @intCast(byte))) orelse m.default_width;
    };
    for (table, 0..) |*entry, byte| {
        entry.* = if (font_data.encoded(@intCast(byte), base)) |cp| try textPoint(alloc, cp) else if (!embedded and subtype.named("Type1")) " " else try textPoint(alloc, @intCast(byte));
    }
    const differences = encoding.get("Differences") orelse return table;
    if (differences != .array) return error.InvalidPdf;
    var names: [256]?[]const u8 = @splat(null);
    var index: usize = 0;
    for (differences.array) |value| switch (value) {
        .number => index = value.integer() orelse return error.InvalidPdf,
        .name => |name| {
            if (index < names.len) names[index] = name;
            index += 1;
        },
        else => return error.InvalidPdf,
    };
    var force_hex = false;
    for (names) |optional| if (optional) |name| {
        if (name.len >= 3 and name.len <= 4 and (name[0] == 'C' or name[0] == 'c') and jsNumber(name[1..]) == null and prefixHex(name[1..]) != null) force_hex = true;
    };
    for (names, 0..) |optional, byte| if (optional) |name| {
        if (widths) |prepared| if (metrics) |m| {
            if (m.glyph(name)) |width| if (width != 0) {
                prepared[byte] = width;
            };
        };
        if (std.mem.eql(u8, name, ".notdef")) {
            // _simpleFontToUnicode leaves the default map unchanged. The
            // missing Type1 font's glyph override changes only its rendering
            // character, retaining Unicode (or the raw unmapped charcode).
            if (font_data.encoded(@intCast(byte), base) == null) table[byte] = try textPoint(alloc, @intCast(byte));
            continue;
        }
        if (font_data.lookup(name)) |cp| {
            table[byte] = try textPoint(alloc, cp);
        } else if (recoveredCode(name, force_hex)) |cp| {
            if (explicit_base and cp == byte) {
                if (font_data.encoded(@intCast(byte), base)) |mapped| {
                    table[byte] = try textPoint(alloc, mapped);
                    continue;
                }
            }
            table[byte] = try textPoint(alloc, cp);
        } else if (std.mem.eql(u8, name, "f_h")) {
            table[byte] = "fh";
        } else if (std.mem.eql(u8, name, "f_t")) {
            table[byte] = "ft";
        } else if (std.mem.eql(u8, name, "T_h")) {
            table[byte] = "Th";
        } else table[byte] = try textPoint(alloc, @intCast(byte));
    };
    return table;
}

pub fn metadata(alloc: Allocator, bytes: []const u8) Error![]const u8 {
    if (std.mem.startsWith(u8, bytes, "\xfe\xff")) return syntax.utf16(alloc, bytes[2..], false);
    if (std.mem.startsWith(u8, bytes, "\xff\xfe")) return syntax.utf16(alloc, bytes[2..], true);
    if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) return bytes[3..];
    var out: std.ArrayList(u8) = .empty;
    const special = [_]u21{ 0x2022, 0x2020, 0x2021, 0x2026, 0x2014, 0x2013, 0x192, 0x2044, 0x2039, 0x203a, 0x2212, 0x2030, 0x201e, 0x201c, 0x201d, 0x2018, 0x2019, 0x201a, 0x2122, 0xfb01, 0xfb02, 0x141, 0x152, 0x160, 0x178, 0x17d, 0x131, 0x142, 0x153, 0x161, 0x17e, 0xfffd };
    for (bytes) |b| try syntax.appendCodepoint(alloc, &out, if (b >= 128 and b < 160) special[b - 128] else if (b == 160) 0x20ac else b);
    return out.items;
}
