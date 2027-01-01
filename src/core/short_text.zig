//! A short single-line text kept by value: what a live UI row says about a
//! running job. It borrows nothing, so a row can outlive the job's memory, and
//! its unused bytes are zero, so two rows compare byte for byte.
const std = @import("std");

pub fn Short(comptime cap: usize) type {
    comptime std.debug.assert(cap <= std.math.maxInt(u8));
    return struct {
        const Self = @This();

        buf: [cap]u8 = @splat(0),
        len: u8 = 0,

        pub fn from(value: []const u8) Self {
            var out = Self{};
            out.set(value);
            return out;
        }

        /// Keeps the first line, cut at a character. Bytes that are not UTF-8
        /// and control characters become one space, and spaces collapse: the
        /// text is drawn on one row of a terminal.
        pub fn set(self: *Self, value: []const u8) void {
            self.* = .{};
            var i: usize = 0;
            while (i < value.len) {
                // The unchecked decoder needs a lead byte and all of its tail.
                const n = std.unicode.utf8ByteSequenceLength(value[i]) catch 0;
                const whole = n != 0 and n <= value.len - i;
                const cp: u21 = if (whole) std.unicode.utf8Decode(value[i..][0..n]) catch ' ' else ' ';
                const bytes = if (cp == ' ') " " else value[i..][0..n];
                i += if (cp == ' ') 1 else n;
                if (cp == '\n' or cp == '\r') {
                    if (self.len == 0) continue;
                    break;
                }
                if (cp <= ' ' or (cp >= 0x7f and cp < 0xa0)) {
                    if (self.len == 0 or self.buf[self.len - 1] == ' ') continue;
                    if (self.len == cap) break;
                    self.buf[self.len] = ' ';
                    self.len += 1;
                    continue;
                }
                if (self.len + bytes.len > cap) break;
                @memcpy(self.buf[self.len..][0..bytes.len], bytes);
                self.len += @intCast(bytes.len);
            }
            while (self.len > 0 and self.buf[self.len - 1] == ' ') {
                self.len -= 1;
                self.buf[self.len] = 0;
            }
        }

        pub fn text(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

/// The line that names a task: its first line that says something, without the
/// Markdown marks in front of it.
pub fn title(task: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, task, '\n');
    while (lines.next()) |line| {
        const said = std.mem.trimStart(u8, std.mem.trim(u8, line, " \t\r"), "#*->_` \t");
        if (said.len != 0) return std.mem.trimEnd(u8, said, "*_`: \t");
    }
    return "";
}

test "a short text is one clean line cut at a character" {
    const T = Short(8);
    try std.testing.expectEqualStrings("a b", T.from("\n  a\t\x1b b \nnext").text());
    try std.testing.expectEqualStrings("\u{6d77}\u{6d77}", T.from("\u{6d77}\u{6d77}\u{6d77}").text());
    // A broken sequence is one space; the bytes after its first are read again.
    try std.testing.expectEqualStrings("x (y", T.from("x\xe2\x28y").text());
    // Windows-1252 text and a sequence that the end cuts off.
    try std.testing.expectEqualStrings("sch n", T.from("sch\xf6n").text());
    try std.testing.expectEqualStrings("canci n", T.from("canci\xf3n").text());
    for (0..256) |lead| for (0..5) |tail| {
        var bytes: [5]u8 = @splat(0x80);
        bytes[0] = @intCast(lead);
        const kept = T.from(bytes[0..tail]);
        try std.testing.expect(std.unicode.utf8ValidateSlice(kept.text()));
    };
    try std.testing.expectEqualStrings("", T.from("").text());
    try std.testing.expect(std.meta.eql(T.from("longer text"), T.from("longer t")));
}

test "a task's title is its first line that says something" {
    try std.testing.expectEqualStrings("Survey the papers", title("\n\n## Survey the papers:\nThen more"));
    try std.testing.expectEqualStrings("Goal", title("---\n**Goal**\n"));
    try std.testing.expectEqualStrings("", title("\n---\n"));
}
