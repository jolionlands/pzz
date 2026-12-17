//! Local dictation status. Keep the draft on screen and the microphone state
//! above it. No transcript or audio lives in the display state.
const std = @import("std");
const frame = @import("frame.zig");
const theme = @import("theme.zig");

pub const Phase = enum { opening, listening, stopping, decoding, slow };

pub const Meter = struct {
    phase: Phase = .opening,
    shortcut: ?[]const u8 = null,
    seconds_left: u8 = 0,
    levels: [20]u8 = @splat(0),

    pub fn push(self: *Meter, level: u8) void {
        std.mem.copyForwards(u8, self.levels[0 .. self.levels.len - 1], self.levels[1..]);
        self.levels[self.levels.len - 1] = level;
    }

    pub fn draw(self: *const Meter, f: *frame.Frame, y: usize) !void {
        const w = f.w;
        if (w == 0 or y >= f.h) return;
        const pal = theme.get();
        const recording = self.phase == .listening;
        const pad: usize = if (w >= 26) 1 else 0;
        const label = switch (self.phase) {
            .opening => "Opening mic",
            .listening => "Listening",
            .stopping => "Stopping mic",
            .decoding, .slow => "Transcribing",
        };
        const active = pal.style(if (recording) .err else .accent, .{});
        var title = pal.style(.text, .{});
        title.bold = true;
        const dim = pal.style(.muted, .{});
        const accent = pal.style(.accent, .{});
        var x = pad;
        if (w >= 22) x += try f.write(x, y, if (recording) "● " else "◌ ", active);
        x += try f.write(x, y, label, title);
        var buf: [16]u8 = undefined;
        const clock = if (recording)
            try std.fmt.bufPrint(&buf, "{d}s left", .{self.seconds_left})
        else if (w < 24)
            try std.fmt.bufPrint(&buf, "{d}s", .{self.seconds_left})
        else
            try std.fmt.bufPrint(&buf, "{d}s max", .{self.seconds_left});
        const right = w -| (pad + clock.len);
        if (right > x) {
            _ = try f.write(right, y, clock, if (self.seconds_left <= 5) pal.style(.warning, .{}) else dim);
            if (recording and right >= x + 6) {
                const cols = @min(self.levels.len, right - x - 2);
                const levels = self.levels[self.levels.len - cols ..];
                const bars = [_]u21{ '▁', '▂', '▃', '▄', '▅', '▆', '▇', '█' };
                for (levels, 0..) |level, i| {
                    const bar = @min(bars.len - 1, level / 13);
                    try f.set(x + 1 + i, y, bars[bar], if (level == 0) dim else accent);
                }
                if (right >= x + cols + 14 and self.seconds_left <= 28 and std.mem.allEqual(u8, &self.levels, 0))
                    _ = try f.write(x + cols + 3, y, "No signal", pal.style(.warning, .{}));
            } else if (right >= x + 23) {
                const note = switch (self.phase) {
                    .opening => "Please wait",
                    .decoding => "Mic off",
                    .slow => "Slower CPU · Mic off",
                    else => "",
                };
                _ = try f.write(x + 2, y, note, dim);
            }
        }
        if (y + 1 >= f.h) return;
        var hint_buffer: [64]u8 = undefined;
        const available = w -| 2 * pad;
        const hint = if (!recording)
            "Esc  Cancel"
        else if (available < "Enter Finish Esc Cancel".len)
            "Enter End Esc Drop"
        else if (self.shortcut) |key| blk: {
            if (available >= key.len + " / Enter  Finish    Esc  Cancel".len)
                break :blk try std.fmt.bufPrint(&hint_buffer, "{s} / Enter  Finish    Esc  Cancel", .{key});
            break :blk try std.fmt.bufPrint(&hint_buffer, "{s} Finish Esc Cancel", .{key});
        } else "Enter Finish Esc Cancel";
        const end = pad + try f.write(pad, y + 1, hint, accent);
        const privacy = "Offline · English";
        const cols = try std.unicode.utf8CountCodepoints(privacy);
        if (w >= end + cols + pad + 3) _ = try f.write(w - pad - cols, y + 1, privacy, dim);
    }
};
