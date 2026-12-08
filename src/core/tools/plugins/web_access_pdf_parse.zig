//! Bounded PDF object syntax; arena-owned values, strict string/container parsing.
const std = @import("std");
pub const Allocator = std.mem.Allocator;
pub const Error = error{ OutOfMemory, InvalidPdf, PdfLimit, UnsupportedFilter, UnsupportedFont, EncryptedPdf, InvalidText };
pub const Ref = struct { id: u32, generation: u16 };
pub const Entry = struct { key: []const u8, value: Value };
pub const Value = union(enum) {
    null,
    boolean: bool,
    number: f64,
    name: []const u8,
    string: []const u8,
    array: []const Value,
    dict: []const Entry,
    ref: Ref,
    word: []const u8,
    pub fn get(self: Value, key: []const u8) ?Value {
        if (self != .dict) return null;
        var i = self.dict.len;
        while (i != 0) {
            i -= 1;
            if (std.mem.eql(u8, self.dict[i].key, key)) return self.dict[i].value;
        }
        return null;
    }
    pub fn named(self: Value, name: []const u8) bool {
        return self == .name and std.mem.eql(u8, self.name, name);
    }
    pub fn integer(self: Value) ?usize {
        if (self != .number or !std.math.isFinite(self.number) or self.number < 0 or self.number > 1_000_000_000 or @floor(self.number) != self.number) return null;
        return @intFromFloat(self.number);
    }
};
pub const Kind = enum { eof, name, string, number, word, array_open, array_close, dict_open, dict_close };
pub const Token = struct { kind: Kind, bytes: []const u8 = "" };
pub fn white(c: u8) bool {
    return c == 0 or c == 9 or c == 10 or c == 12 or c == 13 or c == 32;
}
fn delimiter(c: u8) bool {
    return white(c) or std.mem.indexOfScalar(u8, "()<>[]{}/%", c) != null;
}
pub fn hex(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}
pub const Parser = struct {
    alloc: Allocator,
    data: []const u8,
    pos: usize = 0,
    steps: usize = 0,
    pub fn space(self: *Parser) void {
        while (self.pos < self.data.len) {
            if (white(self.data[self.pos])) self.pos += 1 else if (self.data[self.pos] == '%') {
                while (self.pos < self.data.len and self.data[self.pos] != '\r' and self.data[self.pos] != '\n') self.pos += 1;
            } else break;
        }
    }
    pub fn next(self: *Parser) Error!Token {
        self.steps += 1;
        if (self.steps > 2_000_000) return error.PdfLimit;
        self.space();
        if (self.pos == self.data.len) return .{ .kind = .eof };
        const start = self.pos;
        self.pos += 1;
        return switch (self.data[start]) {
            '[' => .{ .kind = .array_open },
            ']' => .{ .kind = .array_close },
            '(' => .{ .kind = .string, .bytes = try self.literal() },
            '<' => if (self.pos < self.data.len and self.data[self.pos] == '<') blk: {
                self.pos += 1;
                break :blk .{ .kind = .dict_open };
            } else .{ .kind = .string, .bytes = try self.hexString() },
            '>' => if (self.pos < self.data.len and self.data[self.pos] == '>') blk: {
                self.pos += 1;
                break :blk .{ .kind = .dict_close };
            } else error.InvalidPdf,
            '/' => blk: {
                var out: std.ArrayList(u8) = .empty;
                while (self.pos < self.data.len and !delimiter(self.data[self.pos])) {
                    const c = self.data[self.pos];
                    self.pos += 1;
                    if (c == '#') {
                        if (self.pos + 1 >= self.data.len) return error.InvalidPdf;
                        const hi = hex(self.data[self.pos]) orelse return error.InvalidPdf;
                        const lo = hex(self.data[self.pos + 1]) orelse return error.InvalidPdf;
                        self.pos += 2;
                        try out.append(self.alloc, hi * 16 + lo);
                    } else try out.append(self.alloc, c);
                }
                break :blk .{ .kind = .name, .bytes = out.items };
            },
            else => blk: {
                while (self.pos < self.data.len and !delimiter(self.data[self.pos])) self.pos += 1;
                const bytes = self.data[start..self.pos];
                const numeric = std.mem.indexOfScalar(u8, "+-.0123456789", bytes[0]) != null;
                break :blk .{ .kind = if (numeric) .number else .word, .bytes = bytes };
            },
        };
    }
    fn literal(self: *Parser) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var depth: usize = 1;
        while (self.pos < self.data.len) {
            var c = self.data[self.pos];
            self.pos += 1;
            switch (c) {
                '(' => depth += 1,
                ')' => {
                    depth -= 1;
                    if (depth == 0) return out.items;
                },
                '\\' => {
                    if (self.pos == self.data.len) return error.InvalidPdf;
                    c = self.data[self.pos];
                    self.pos += 1;
                    c = switch (c) {
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        'b' => 8,
                        'f' => 12,
                        '\r', '\n' => {
                            if (c == '\r' and self.pos < self.data.len and self.data[self.pos] == '\n') self.pos += 1;
                            continue;
                        },
                        '0'...'7' => blk: {
                            var n: u16 = c - '0';
                            var count: usize = 1;
                            while (count < 3 and self.pos < self.data.len and self.data[self.pos] >= '0' and self.data[self.pos] <= '7') : (count += 1) {
                                n = n * 8 + self.data[self.pos] - '0';
                                self.pos += 1;
                            }
                            break :blk @truncate(n);
                        },
                        else => c,
                    };
                },
                '\r' => {
                    if (self.pos < self.data.len and self.data[self.pos] == '\n') self.pos += 1;
                    c = '\n';
                },
                else => {},
            }
            try out.append(self.alloc, c);
        }
        return error.InvalidPdf;
    }
    fn hexString(self: *Parser) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var high: ?u8 = null;
        while (self.pos < self.data.len) {
            const c = self.data[self.pos];
            self.pos += 1;
            if (c == '>') {
                if (high) |h| try out.append(self.alloc, h * 16);
                return out.items;
            }
            if (white(c)) continue;
            const n = hex(c) orelse return error.InvalidPdf;
            if (high) |h| {
                try out.append(self.alloc, h * 16 + n);
                high = null;
            } else high = n;
        }
        return error.InvalidPdf;
    }
    pub fn value(self: *Parser, depth: usize) Error!Value {
        if (depth > 100) return error.PdfLimit;
        const tok = try self.next();
        return switch (tok.kind) {
            .name => .{ .name = tok.bytes },
            .string => .{ .string = tok.bytes },
            .word => if (std.mem.eql(u8, tok.bytes, "null")) .null else if (std.mem.eql(u8, tok.bytes, "true")) .{ .boolean = true } else if (std.mem.eql(u8, tok.bytes, "false")) .{ .boolean = false } else .{ .word = tok.bytes },
            .number => blk: {
                const n = std.fmt.parseFloat(f64, tok.bytes) catch return error.InvalidPdf;
                if (!std.math.isFinite(n)) return error.InvalidPdf;
                const saved = self.pos;
                const second = try self.next();
                if (second.kind == .number) {
                    const third = try self.next();
                    if (third.kind == .word and std.mem.eql(u8, third.bytes, "R")) {
                        const id = std.fmt.parseInt(u32, tok.bytes, 10) catch return error.InvalidPdf;
                        const gen = std.fmt.parseInt(u16, second.bytes, 10) catch return error.InvalidPdf;
                        break :blk .{ .ref = .{ .id = id, .generation = gen } };
                    }
                }
                self.pos = saved;
                break :blk .{ .number = n };
            },
            .array_open => blk: {
                var values: std.ArrayList(Value) = .empty;
                while (true) {
                    const saved = self.pos;
                    const t = try self.next();
                    if (t.kind == .array_close) break;
                    if (t.kind == .eof) return error.InvalidPdf;
                    self.pos = saved;
                    try values.append(self.alloc, try self.value(depth + 1));
                }
                break :blk .{ .array = values.items };
            },
            .dict_open => blk: {
                var entries: std.ArrayList(Entry) = .empty;
                while (true) {
                    const key = try self.next();
                    if (key.kind == .dict_close) break;
                    if (key.kind != .name) return error.InvalidPdf;
                    try entries.append(self.alloc, .{ .key = key.bytes, .value = try self.value(depth + 1) });
                }
                break :blk .{ .dict = entries.items };
            },
            else => error.InvalidPdf,
        };
    }
};
pub fn appendCodepoint(alloc: Allocator, out: *std.ArrayList(u8), cp: u21) Error!void {
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidText;
    try out.appendSlice(alloc, buf[0..len]);
}
pub fn utf16(alloc: Allocator, bytes: []const u8, little: bool) Error![]const u8 {
    if (bytes.len % 2 != 0) return error.InvalidText;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) : (i += 2) {
        const unit = std.mem.readInt(u16, bytes[i..][0..2], if (little) .little else .big);
        var cp: u21 = unit;
        if (unit >= 0xd800 and unit <= 0xdbff) {
            i += 2;
            if (i >= bytes.len) return error.InvalidText;
            const low = std.mem.readInt(u16, bytes[i..][0..2], if (little) .little else .big);
            if (low < 0xdc00 or low > 0xdfff) return error.InvalidText;
            cp = 0x10000 + (@as(u21, unit - 0xd800) << 10) + (low - 0xdc00);
        } else if (unit >= 0xdc00 and unit <= 0xdfff) return error.InvalidText;
        try appendCodepoint(alloc, &out, cp);
    }
    return out.items;
}
